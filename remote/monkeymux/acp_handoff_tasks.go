package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"
)

// A handed-off task is an ordinary native chat the bridge started: a second
// bridge with its own MonkeyMux window, which the user can open, answer and
// write to like any other. The bridge that owns the calling agent keeps the
// task here, drives the other agent's turns and hands each result back:
// as the answer of a tool call that is waiting for it, and otherwise as a new
// message to the calling agent once that agent is idle.
//
// Tasks live as long as the calling chat's bridge. They need no client: the
// rules a client would apply are fixed when it configures the bridge.
//
//   - Permissions: a handed-off chat approves on its own exactly when the
//     calling chat does, never more. Anything left to ask is answered by the
//     user in that chat; the calling agent is only told the task is waiting.
//   - Results: one result is handed over once. Reading it through a tool
//     call cancels the message that would have carried it, and results that
//     end while the agent is busy arrive together.
//   - Stop: the user stopping the calling agent stops its running tasks and
//     drops the results it was owed, which stay readable through task_status.
const (
	handoffMaxRunningTasks = 4
	handoffMaxTrackedTasks = 64
	handoffMaxTaskRunes    = 100_000
	handoffMaxTitleRunes   = 80
	handoffMaxResultRunes  = 30_000
	// handoffWakeInlineRunes bounds the results one message carries. A
	// result that does not fit is left for task_status.
	handoffWakeInlineRunes = 48_000
	handoffMaxWaitSeconds  = 40
)

var (
	// handoffConfigTimeout is how long a call waits for the client's first
	// configure, which follows the session setup that offered the tools.
	handoffConfigTimeout = 10 * time.Second
	handoffLaunchTimeout = 20 * time.Second
	handoffSetupTimeout  = 2 * time.Minute
	handoffWaitPoll      = 500 * time.Millisecond
)

type handoffTaskStatus int

const (
	handoffTaskRunning handoffTaskStatus = iota
	handoffTaskFinished
	handoffTaskCancelled
	handoffTaskFailed
)

type handoffTask struct {
	id      string
	session string
	agent   handoffAgent
	title   string
	cwd     string
	child   *acpBridge

	// The rest is guarded by the bridge state's mu.
	childSession string
	status       handoffTaskStatus
	result       string
	turn         int
	// delivered is set once the calling agent was given the current result.
	delivered bool
	// quiet drops the message that would carry the current result.
	quiet bool
	// stopRequested ends the current turn as stopped.
	stopRequested bool
	// waiters counts tool calls waiting for the current turn; delivering
	// counts answers carrying its result that are not yet written.
	waiters    int
	delivering int
	settled    chan struct{}
}

func handoffFailure(text string) handoffCallOutcome {
	return handoffCallOutcome{Text: text, IsError: true}
}

func handoffClip(text string, maxRunes int) string {
	if utf8.RuneCountInString(text) <= maxRunes {
		return text
	}
	return string([]rune(text)[:maxRunes])
}

func handoffTitle(title string, task string) string {
	title = strings.Join(strings.Fields(title), " ")
	if title == "" {
		title = strings.Join(strings.Fields(task), " ")
	}
	if utf8.RuneCountInString(title) > handoffMaxTitleRunes {
		title = handoffClip(title, handoffMaxTitleRunes-1) + "…"
	}
	return title
}

func handoffResultText(text string) string {
	if utf8.RuneCountInString(text) <= handoffMaxResultRunes {
		return text
	}
	return handoffClip(text, handoffMaxResultRunes) +
		"\n\n[Cut here: the message was longer. The rest is in its chat.]"
}

// matchHandoffAgent finds the agent a caller named: by id, label or alias,
// or by the start of one label.
func matchHandoffAgent(agents []handoffAgent, name string) *handoffAgent {
	wanted := strings.ToLower(strings.TrimSpace(name))
	if wanted == "" {
		return nil
	}
	for index := range agents {
		agent := &agents[index]
		if strings.ToLower(agent.ID) == wanted || strings.ToLower(agent.Label) == wanted ||
			strings.ToLower(agent.ProviderID) == wanted {
			return agent
		}
		for _, alias := range agent.Aliases {
			if strings.ToLower(alias) == wanted {
				return agent
			}
		}
	}
	var found *handoffAgent
	for index := range agents {
		if strings.HasPrefix(strings.ToLower(agents[index].Label), wanted) {
			if found != nil {
				return nil
			}
			found = &agents[index]
		}
	}
	return found
}

// awaitConfig returns the client's configuration, waiting a little for the
// first one.
func (s *handoffBridgeState) awaitConfig(ctx context.Context) *handoffConfig {
	timer := time.NewTimer(handoffConfigTimeout)
	defer timer.Stop()
	select {
	case <-s.configured:
	case <-timer.C:
	case <-ctx.Done():
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.config
}

func (s *handoffBridgeState) tasksOfLocked(session string) []*handoffTask {
	var tasks []*handoffTask
	for _, task := range s.tasks {
		if task.session == session {
			tasks = append(tasks, task)
		}
	}
	return tasks
}

func (s *handoffBridgeState) findLocked(session string, id string) *handoffTask {
	id = strings.ToLower(strings.TrimSpace(id))
	for _, task := range s.tasks {
		if task.session == session && task.id == id {
			return task
		}
	}
	return nil
}

func handoffStatusWord(task *handoffTask, blocked string) string {
	switch task.status {
	case handoffTaskFinished:
		return "finished"
	case handoffTaskFailed:
		return "did not finish"
	case handoffTaskCancelled:
		return "stopped"
	}
	switch blocked {
	case "permission":
		return "waiting for the user to approve a request in its chat"
	case "input":
		return "waiting for the user to answer a question in its chat"
	}
	return "still working"
}

// runHandoffTool carries out one tool call of the session scope names.
func (b *acpBridge) runHandoffTool(
	ctx context.Context,
	scope handoffScope,
	request handoffCallRequest,
) handoffCallOutcome {
	state := b.ensureHandoffState()
	config := state.awaitConfig(ctx)
	if ctx.Err() != nil {
		return handoffFailure("cancelled")
	}
	if config == nil {
		return handoffFailure("MonkeySSH has not told this machine how to start other agents yet. " +
			"The user needs to open this chat in the MonkeySSH app once; then try again.")
	}
	if !config.Enabled {
		return handoffFailure("Agent handoff is turned off in MonkeySSH.")
	}
	if scope.sessionID == "" {
		b.mu.Lock()
		scope.sessionID = b.sessionID
		b.mu.Unlock()
	}
	var arguments struct {
		Agent       string  `json:"agent"`
		Task        string  `json:"task"`
		Title       string  `json:"title"`
		TaskID      string  `json:"task_id"`
		Message     string  `json:"message"`
		WaitSeconds float64 `json:"wait_seconds"`
	}
	if len(request.Arguments) > 0 && json.Unmarshal(request.Arguments, &arguments) != nil {
		return handoffFailure("The arguments are not valid.")
	}
	wait := time.Duration(min(max(arguments.WaitSeconds, 0), handoffMaxWaitSeconds) * float64(time.Second))
	switch request.Tool {
	case "list_agents":
		return state.listAgents(config, scope.sessionID)
	case "delegate_task":
		return state.delegate(ctx, b, config, scope, arguments.Agent, arguments.Task, arguments.Title, wait)
	case "task_status":
		return state.status(ctx, scope.sessionID, arguments.TaskID, wait)
	case "task_send":
		return state.send(ctx, b, scope.sessionID, arguments.TaskID, arguments.Message, wait)
	case "task_cancel":
		return state.cancel(scope.sessionID, arguments.TaskID)
	}
	return handoffFailure("Unknown tool.")
}

func (s *handoffBridgeState) listAgents(config *handoffConfig, session string) handoffCallOutcome {
	var lines []string
	if len(config.Agents) == 0 {
		lines = append(lines, "No other agent is installed on this machine.")
	} else {
		lines = append(lines, "Agents on this machine (pass the id to delegate_task):")
		for _, agent := range config.Agents {
			line := fmt.Sprintf("- %s: %s", agent.ID, agent.Label)
			if agent.Problem != "" {
				line += " (cannot start: " + agent.Problem + ")"
			}
			lines = append(lines, line)
		}
	}
	type row struct {
		task    *handoffTask
		running bool
	}
	s.mu.Lock()
	var rows []row
	for _, task := range s.tasksOfLocked(session) {
		rows = append(rows, row{task, task.status == handoffTaskRunning})
	}
	s.mu.Unlock()
	if len(rows) > 0 {
		lines = append(lines, "", "Tasks handed off from this conversation:")
		for _, row := range rows {
			blocked := ""
			if row.running {
				blocked = row.task.child.hostBlockedOn()
			}
			s.mu.Lock()
			lines = append(lines, fmt.Sprintf("- %s (%s, %q): %s", row.task.id,
				row.task.agent.Label, row.task.title, handoffStatusWord(row.task, blocked)))
			s.mu.Unlock()
		}
	}
	return handoffCallOutcome{Text: strings.Join(lines, "\n")}
}

func (s *handoffBridgeState) delegate(
	ctx context.Context,
	b *acpBridge,
	config *handoffConfig,
	scope handoffScope,
	agentName string,
	instructions string,
	title string,
	wait time.Duration,
) handoffCallOutcome {
	if strings.TrimSpace(agentName) == "" {
		return handoffFailure("`agent` is required.")
	}
	if strings.TrimSpace(instructions) == "" {
		return handoffFailure("`task` is required.")
	}
	if utf8.RuneCountInString(instructions) > handoffMaxTaskRunes {
		return handoffFailure("`task` is too long. Put the detail in a file and name the file.")
	}
	agent := matchHandoffAgent(config.Agents, agentName)
	if agent == nil {
		if len(config.Agents) == 0 {
			return handoffFailure("No other agent is installed on this machine.")
		}
		ids := make([]string, 0, len(config.Agents))
		for _, known := range config.Agents {
			ids = append(ids, known.ID)
		}
		return handoffFailure(fmt.Sprintf("There is no agent %q here. Available: %s.",
			handoffClip(strings.TrimSpace(agentName), 40), strings.Join(ids, ", ")))
	}
	if agent.Problem != "" {
		return handoffFailure(agent.Problem)
	}
	cwd := scope.cwd
	if strings.TrimSpace(cwd) == "" {
		cwd = b.cwd
	}
	if expanded, err := expandHomePath(cwd); err == nil {
		cwd = expanded
	}

	// Reserve the slot before the launch, which takes a while.
	s.mu.Lock()
	running := s.launching[scope.sessionID]
	for _, task := range s.tasksOfLocked(scope.sessionID) {
		if task.status == handoffTaskRunning {
			running++
		}
	}
	if running >= handoffMaxRunningTasks {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("This conversation already has %d tasks running. "+
			"Wait for one to finish or cancel one.", handoffMaxRunningTasks))
	}
	s.launching[scope.sessionID]++
	s.mu.Unlock()

	// The launch does not end with the call: an agent that withdraws the
	// call must not leave a window without a task.
	launchCtx, cancel := context.WithTimeout(s.ctx, handoffLaunchTimeout)
	child, err := b.handoffLauncher(launchCtx, b, *agent, cwd, config.AutoApprove)
	cancel()
	s.mu.Lock()
	s.launching[scope.sessionID]--
	if err != nil {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("%s could not start: %s.", agent.Label, err.Error()))
	}
	s.nextTask++
	task := &handoffTask{
		id:      fmt.Sprintf("t%d", s.nextTask),
		session: scope.sessionID,
		agent:   *agent,
		title:   handoffTitle(title, instructions),
		cwd:     cwd,
		child:   child,
		turn:    1,
		settled: make(chan struct{}),
	}
	s.tasks = append(s.tasks, task)
	s.trimTasksLocked()
	s.mu.Unlock()
	b.emitHandoffEvent("started", task)
	go s.runTurn(b, task, 1, handoffFirstPrompt(b.provider, instructions), config.Initialize)

	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Started task %s with %s. It runs in its own chat, "+
		"which the user can open in MonkeySSH. Its final message will arrive in this conversation "+
		"as a new message, so do not poll: carry on with other work, or end your turn if nothing "+
		"is left.", task.id, agent.Label)}
}

// trimTasksLocked forgets the oldest ended tasks over the limit.
func (s *handoffBridgeState) trimTasksLocked() {
	for index := 0; len(s.tasks) > handoffMaxTrackedTasks && index < len(s.tasks); {
		if s.tasks[index].status == handoffTaskRunning {
			index++
			continue
		}
		s.tasks = append(s.tasks[:index], s.tasks[index+1:]...)
	}
}

// The other agent is told who is writing: it would otherwise take the task
// for the user's own words, and address its answer to them.
func handoffFirstPrompt(from string, task string) string {
	return fmt.Sprintf("[MonkeySSH: %s, working in another chat, sent this task; the user did not "+
		"type it. Your final message is sent back to %s, so end with the result it asked for.]\n\n%s",
		from, from, task)
}

func handoffFollowUpPrompt(from string, message string) string {
	return fmt.Sprintf("[MonkeySSH: %s replied to your last message; the user did not type this.]\n\n%s",
		from, message)
}

var handoffUnknownTask = handoffFailure("No such task in this conversation. " +
	"list_agents shows the tasks it has handed off.")

func (s *handoffBridgeState) status(
	ctx context.Context,
	session string,
	taskID string,
	wait time.Duration,
) handoffCallOutcome {
	s.mu.Lock()
	task := s.findLocked(session, taskID)
	s.mu.Unlock()
	if task == nil {
		return handoffUnknownTask
	}
	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	blocked := task.child.hostBlockedOn()
	s.mu.Lock()
	defer s.mu.Unlock()
	return handoffCallOutcome{Text: fmt.Sprintf("Task %s (%s): %s. Its final message will arrive "+
		"in this conversation when it finishes.", task.id, task.agent.Label,
		handoffStatusWord(task, blocked))}
}

func (s *handoffBridgeState) send(
	ctx context.Context,
	b *acpBridge,
	session string,
	taskID string,
	message string,
	wait time.Duration,
) handoffCallOutcome {
	if strings.TrimSpace(message) == "" {
		return handoffFailure("`message` is required.")
	}
	if utf8.RuneCountInString(message) > handoffMaxTaskRunes {
		return handoffFailure("`message` is too long.")
	}
	s.mu.Lock()
	task := s.findLocked(session, taskID)
	if task == nil {
		s.mu.Unlock()
		return handoffUnknownTask
	}
	if task.status == handoffTaskRunning {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("%s is still working on task %s. Wait for its result, "+
			"or stop it with task_cancel first.", task.agent.Label, task.id))
	}
	if task.childSession == "" || !task.child.hostRunning() {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("Task %s's chat is closed. Start a new task instead.", task.id))
	}
	task.turn++
	task.status = handoffTaskRunning
	task.result = ""
	task.delivered = false
	task.quiet = false
	task.stopRequested = false
	task.settled = make(chan struct{})
	turn := task.turn
	s.mu.Unlock()
	go s.runTurn(b, task, turn, handoffFollowUpPrompt(b.provider, message), nil)

	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Sent to %s (task %s). Its reply will arrive in "+
		"this conversation as a new message.", task.agent.Label, task.id)}
}

func (s *handoffBridgeState) cancel(session string, taskID string) handoffCallOutcome {
	s.mu.Lock()
	task := s.findLocked(session, taskID)
	if task == nil {
		s.mu.Unlock()
		return handoffUnknownTask
	}
	if task.status != handoffTaskRunning {
		defer s.mu.Unlock()
		return handoffCallOutcome{Text: fmt.Sprintf("Task %s is not running: %s. It keeps its result.",
			task.id, handoffStatusWord(task, ""))}
	}
	// The caller asked for the stop, so it needs no message about it.
	task.stopRequested = true
	task.quiet = true
	childSession := task.childSession
	s.mu.Unlock()
	if childSession != "" {
		if err := task.child.hostNotify("session/cancel", map[string]string{"sessionId": childSession}); err != nil {
			return handoffFailure(fmt.Sprintf("Task %s could not be stopped; its chat may be closed.", task.id))
		}
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Asked %s to stop task %s. Its chat stays open "+
		"for the user.", task.agent.Label, task.id)}
}

// parentStopped runs when the user stopped the turn of session.
func (s *handoffBridgeState) parentStopped(session string) {
	type stop struct {
		child   *acpBridge
		session string
	}
	var stops []stop
	s.mu.Lock()
	for _, task := range s.tasksOfLocked(session) {
		if task.delivered {
			continue
		}
		task.quiet = true
		if task.status == handoffTaskRunning {
			task.stopRequested = true
			if task.childSession != "" {
				stops = append(stops, stop{task.child, task.childSession})
			}
		}
	}
	s.mu.Unlock()
	for _, stop := range stops {
		_ = stop.child.hostNotify("session/cancel", map[string]string{"sessionId": stop.session})
	}
}

// waitForResult returns the answer carrying the task's result when its
// current turn has ended, waiting up to wait for that. A task that starts
// waiting on the user ends the wait, since nothing the caller does helps.
func (s *handoffBridgeState) waitForResult(
	ctx context.Context,
	task *handoffTask,
	wait time.Duration,
) (handoffCallOutcome, bool) {
	s.mu.Lock()
	settled := task.settled
	task.waiters++
	s.mu.Unlock()
	if wait > 0 {
		deadline := time.NewTimer(wait)
		defer deadline.Stop()
		poll := time.NewTicker(handoffWaitPoll)
		defer poll.Stop()
		blockedPolls := 0
	waiting:
		for {
			select {
			case <-settled:
				break waiting
			case <-deadline.C:
				break waiting
			case <-ctx.Done():
				break waiting
			case <-poll.C:
				// One poll can catch a request the bridge is about to
				// approve on its own; two in a row is a request that waits.
				if task.child.hostBlockedOn() != "" {
					blockedPolls++
				} else {
					blockedPolls = 0
				}
				if blockedPolls >= 2 {
					break waiting
				}
			}
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	task.waiters--
	if task.status == handoffTaskRunning || ctx.Err() != nil {
		if task.status != handoffTaskRunning {
			// The turn ended as the caller left; nothing else will send it.
			defer s.scheduleWakeIfOwedLocked(task)
		}
		return handoffCallOutcome{}, false
	}
	task.delivering++
	outcome := handoffCallOutcome{delivers: task, turn: task.turn}
	switch task.status {
	case handoffTaskFinished:
		outcome.Text = fmt.Sprintf("Task %s: %s finished. Its final message:\n\n%s",
			task.id, task.agent.Label, task.result)
	case handoffTaskCancelled:
		outcome.Text = fmt.Sprintf("Task %s with %s was stopped. %s", task.id, task.agent.Label, task.result)
	default:
		outcome.Text = fmt.Sprintf("Task %s with %s did not finish. %s", task.id, task.agent.Label, task.result)
		outcome.IsError = true
	}
	return outcome, true
}

// finishDelivery records whether an answer carrying a task's result reached
// its caller.
func (s *handoffBridgeState) finishDelivery(task *handoffTask, turn int, delivered bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	task.delivering--
	if task.turn != turn {
		return
	}
	if delivered {
		task.delivered = true
		return
	}
	s.scheduleWakeIfOwedLocked(task)
}

func (t *handoffTask) owedLocked() bool {
	return t.status != handoffTaskRunning && !t.delivered && !t.quiet &&
		t.waiters == 0 && t.delivering == 0 && t.session != ""
}

func (s *handoffBridgeState) scheduleWakeIfOwedLocked(task *handoffTask) {
	if !task.owedLocked() || s.wakers[task.session] || s.wake == nil {
		return
	}
	s.wakers[task.session] = true
	go s.wake(task.session)
}

// runTurn drives one turn of a task's agent: for the first, the agent's
// session setup, then the prompt, then the result.
func (s *handoffBridgeState) runTurn(
	b *acpBridge,
	task *handoffTask,
	turn int,
	text string,
	initialize json.RawMessage,
) {
	status, result := s.driveTurn(task, text, initialize)
	s.mu.Lock()
	if task.turn != turn {
		s.mu.Unlock()
		return
	}
	task.status = status
	task.result = handoffResultText(result)
	close(task.settled)
	s.scheduleWakeIfOwedLocked(task)
	s.mu.Unlock()
	kind := "finished"
	if status == handoffTaskFailed {
		kind = "failed"
	}
	b.emitHandoffEvent(kind, task)
}

func (s *handoffBridgeState) driveTurn(
	task *handoffTask,
	text string,
	initialize json.RawMessage,
) (handoffTaskStatus, string) {
	child := task.child
	label := task.agent.Label
	s.mu.Lock()
	session := task.childSession
	s.mu.Unlock()
	if session == "" {
		ctx, cancel := context.WithTimeout(s.ctx, handoffSetupTimeout)
		defer cancel()
		if _, err := child.hostRequest(ctx, "initialize", initialize); err != nil {
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		raw, err := child.hostRequest(ctx, "session/new", map[string]any{
			"cwd":        task.cwd,
			"mcpServers": []any{},
		})
		if err != nil {
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		session = acpSessionID(raw)
		if !validAcpSessionID(session) {
			return handoffTaskFailed, label + " did not open a session."
		}
		s.mu.Lock()
		task.childSession = session
		stopped := task.stopRequested
		s.mu.Unlock()
		if stopped {
			return handoffTaskCancelled, "It was stopped before it started."
		}
	}
	outcome, err := child.hostPrompt(s.ctx, session, text)
	said := ""
	if outcome.message != "" {
		said = " What it had said:\n\n" + outcome.message
	}
	var rpcError *acpHostRPCError
	switch {
	case errors.As(err, &rpcError):
		return handoffTaskFailed, fmt.Sprintf("%s reported an error: %s.%s", label,
			handoffClip(strings.TrimSpace(rpcError.Message), 300), said)
	case err != nil:
		return handoffTaskFailed, "Its chat was closed or its agent stopped before it answered." + said
	}
	s.mu.Lock()
	stopRequested := task.stopRequested
	s.mu.Unlock()
	if outcome.stopReason == "cancelled" || stopRequested {
		if outcome.message == "" {
			return handoffTaskCancelled, "It was stopped before it answered."
		}
		return handoffTaskCancelled, "It was stopped." + said
	}
	result := outcome.message
	if result == "" {
		result = "It finished without a final message."
	}
	if outcome.stopReason != "" && outcome.stopReason != "end_turn" {
		result = fmt.Sprintf("(Its turn ended early: %s.)\n\n%s", outcome.stopReason, result)
	}
	return handoffTaskFinished, result
}

// acpAuthRequiredCode is the ACP error an agent answers session setup with
// when the user has not signed in to it.
const acpAuthRequiredCode = -32000

func handoffSetupProblem(label string, err error) string {
	var rpcError *acpHostRPCError
	switch {
	case errors.As(err, &rpcError) && rpcError.Code == acpAuthRequiredCode:
		return fmt.Sprintf("%s needs the user to sign in first. They can do that by opening its "+
			"chat in MonkeySSH.", label)
	case errors.As(err, &rpcError):
		return fmt.Sprintf("%s could not start a session: %s.", label,
			handoffClip(strings.TrimSpace(rpcError.Message), 300))
	case errors.Is(err, context.DeadlineExceeded):
		return label + " did not start in time."
	}
	return label + " stopped before it started the task."
}

// hostRunning reports whether the bridge's provider still runs.
func (b *acpBridge) hostRunning() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.state == "running"
}

// wakeSession hands session's agent the results it is owed, as a message
// once it is idle, until none is left. Waiting for idle first lets the agent
// read a result through task_status instead, and lets tasks that end
// meanwhile share one message.
func (s *handoffBridgeState) wakeSession(b *acpBridge, session string) {
	for {
		err := b.waitHostIdle(s.ctx, session)
		s.mu.Lock()
		var due []*handoffTask
		if err == nil {
			for _, task := range s.tasksOfLocked(session) {
				if task.owedLocked() {
					due = append(due, task)
				}
			}
		}
		if len(due) == 0 {
			delete(s.wakers, session)
			s.mu.Unlock()
			return
		}
		text, sent := handoffWakeText(due)
		turns := make([]int, len(sent))
		for index, task := range sent {
			task.delivered = true
			turns[index] = task.turn
		}
		s.mu.Unlock()
		if _, err := b.hostPrompt(s.ctx, session, text); err != nil {
			// The results stay readable through task_status; a later task
			// ending tries the message again.
			s.mu.Lock()
			for index, task := range sent {
				if task.turn == turns[index] {
					task.delivered = false
				}
			}
			delete(s.wakers, session)
			s.mu.Unlock()
			return
		}
	}
}

// handoffWakeText writes the message that hands over the results of due, and
// returns the tasks whose result it carries. A result past the size the
// message may have is named and left for task_status, which then counts as
// handed over too: the agent knows where it is.
func handoffWakeText(due []*handoffTask) (string, []*handoffTask) {
	heading := func(task *handoffTask) string {
		switch task.status {
		case handoffTaskFinished:
			return fmt.Sprintf("%s finished handed-off task %s (%q).", task.agent.Label, task.id, task.title)
		case handoffTaskCancelled:
			return fmt.Sprintf("Handed-off task %s (%q) with %s was stopped.", task.id, task.title, task.agent.Label)
		}
		return fmt.Sprintf("Handed-off task %s (%q) with %s did not finish.", task.id, task.title, task.agent.Label)
	}
	var parts []string
	budget := handoffWakeInlineRunes
	for _, task := range due {
		size := utf8.RuneCountInString(task.result)
		switch {
		case size > budget && len(parts) > 0:
			parts = append(parts, heading(task)+" Read its result with task_status.")
		case task.status == handoffTaskFinished:
			parts = append(parts, heading(task)+" Its final message:\n\n"+task.result)
			budget -= size
		default:
			parts = append(parts, heading(task)+" "+task.result)
			budget -= size
		}
	}
	return "[MonkeySSH: this message is from MonkeySSH, not the user.]\n\n" +
		strings.Join(parts, "\n\n---\n\n") +
		"\n\n(Reply to a task with task_send, or carry on.)", due
}

// emitHandoffEvent tells attached clients that a task started or ended, so
// they can point the user at its chat. Nothing depends on it arriving.
func (b *acpBridge) emitHandoffEvent(kind string, task *handoffTask) {
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  handoffMethodEvent,
		"params": map[string]string{
			"kind":       kind,
			"taskId":     task.id,
			"sessionId":  task.session,
			"title":      task.title,
			"agentId":    task.agent.ID,
			"agentLabel": task.agent.Label,
			"providerId": task.agent.ProviderID,
			"bridgeId":   task.child.id,
			"fromLabel":  b.provider,
		},
	})
	if err == nil {
		b.notifyClients(data)
	}
}
