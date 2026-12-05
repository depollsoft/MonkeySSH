package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// A handed-off task runs in a second bridge the calling chat's bridge
// started, with no window: clients see its agent as a subagent of the calling
// session (acp_handoff_relay.go). The calling bridge keeps the task here,
// drives the other agent's turns and hands each result back: as the answer
// of a tool call that is waiting for it, and otherwise as a new message to
// the calling agent once that agent is idle.
//
// Tasks live as long as the calling chat's bridge, and their agents stop
// with it. They need no client: the rules a client would apply are fixed
// when it configures the bridge.
//
//   - Permissions: a handed-off agent approves on its own exactly when the
//     calling chat does, never more. Anything left to ask is answered by the
//     user in the calling chat; the calling agent is only told the task is
//     waiting.
//   - Results: one result is handed over once. Reading it through a tool
//     call cancels the message that would have carried it, and results that
//     end while the agent is busy arrive together.
//   - Stop: the user stopping the calling agent stops its running tasks and
//     drops the results it was owed, which stay readable through task_status.
//     Stopping one task's agent ends that task, and the calling agent is
//     told.
const (
	handoffMaxRunningTasks = 4
	// handoffMaxLiveAgents bounds the handed-off agents one bridge keeps
	// running, working or kept for a follow-up.
	handoffMaxLiveAgents   = 4
	handoffMaxTrackedTasks = 64
	handoffMaxTaskRunes    = 100_000
	handoffMaxTitleRunes   = 80
	handoffMaxModelRunes   = 256
	handoffMaxResultRunes  = 30_000
	// handoffWakeInlineRunes bounds the results one message carries. A
	// result that does not fit is left for task_status.
	handoffWakeInlineRunes    = 48_000
	handoffMaxWaitSeconds     = 40
	handoffMaxListedModels    = 20
	handoffMaxAgentListModels = 12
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
	id                  string
	session             string
	agent               handoffAgent
	title               string
	model               string
	cwd                 string
	child               *acpBridge
	launchedAutoApprove bool

	// shown is the session clients see the agent under.
	shown string

	// The rest is guarded by the bridge state's mu.
	// childSession is the session the agent opened, once it has.
	childSession string
	// setupCancel cancels in-flight setup requests (initialize, session/new,
	// model switch) when the task is stopped before prompting begins.
	setupCancel context.CancelFunc
	// modelOptionID is the config option id used to switch this task's model.
	modelOptionID string
	// observedModel records the latest model id reported via session/update
	// (current_model_update or config_option_update); observedModelSeq bumps
	// on each update and closes observedModelCh so applyHandoffModel can wait
	// briefly for a post-reply notification.
	observedModel    string
	observedModelSeq uint64
	observedModelCh  chan struct{}
	// closed is set once the agent was stopped; the task keeps its result.
	closed bool
	// relayed holds the agent's requests that wait for a client's answer,
	// by the id this bridge published them under.
	relayed map[string]handoffRelayedRequest
	status  handoffTaskStatus
	result  string
	turn    int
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

	// announcing orders the task's announcements; announced is the last.
	announcing sync.Mutex
	announced  string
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
		"\n\n[Cut here: the message was longer.]"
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

// awaitConfig returns the client's configuration for session (falling back
// to the bridge default), waiting a little for the first one.
func (s *handoffBridgeState) awaitConfig(ctx context.Context, session string) *handoffConfig {
	timer := time.NewTimer(handoffConfigTimeout)
	defer timer.Stop()
	select {
	case <-s.configured:
	case <-timer.C:
	case <-ctx.Done():
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if session != "" {
		if cfg := s.sessionConfigs[session]; cfg != nil {
			return cfg
		}
	}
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
		return "waiting for the user to approve a request"
	case "input":
		return "waiting for the user to answer a question"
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
	if scope.sessionID == "" {
		b.mu.Lock()
		scope.sessionID = b.sessionID
		b.mu.Unlock()
	}
	config := state.awaitConfig(ctx, scope.sessionID)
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
	var arguments struct {
		Agent       string  `json:"agent"`
		Task        string  `json:"task"`
		Summary     string  `json:"summary"`
		Title       string  `json:"title"`
		Model       string  `json:"model"`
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
		// `title` is what the argument was called before.
		return state.delegate(ctx, b, config, scope, arguments.Agent, arguments.Task,
			cmp.Or(arguments.Summary, arguments.Title), arguments.Model, wait)
	case "task_status":
		return state.status(ctx, scope.sessionID, arguments.TaskID, wait)
	case "task_send":
		return state.send(ctx, b, scope.sessionID, arguments.TaskID, arguments.Message, wait)
	case "task_cancel":
		return state.cancel(b, scope.sessionID, arguments.TaskID)
	}
	return handoffFailure("Unknown tool.")
}

func (s *handoffBridgeState) listAgents(config *handoffConfig, session string) handoffCallOutcome {
	var lines []string
	s.mu.Lock()
	knownModels := make(map[string][]handoffModelOption, len(s.knownModels))
	for id, models := range s.knownModels {
		if len(models) > 0 {
			knownModels[id] = models
		}
	}
	s.mu.Unlock()
	if len(config.Agents) == 0 {
		lines = append(lines, "No other agent is installed on this machine.")
	} else {
		lines = append(lines, "Agents on this machine (pass the id to delegate_task):")
		for _, agent := range config.Agents {
			line := fmt.Sprintf("- %s: %s", agent.ID, agent.Label)
			if agent.Problem != "" {
				line += " (cannot start: " + agent.Problem + ")"
			} else if models := knownModels[agent.ID]; len(models) > 0 {
				line += " (models: " + formatHandoffModelList(models, handoffMaxAgentListModels) + ")"
			}
			lines = append(lines, line)
		}
	}
	type row struct{ task *handoffTask }
	s.mu.Lock()
	var rows []row
	for _, task := range s.tasksOfLocked(session) {
		rows = append(rows, row{task})
	}
	s.mu.Unlock()
	if len(rows) > 0 {
		lines = append(lines, "", "Tasks handed off from this conversation:")
		s.mu.Lock()
		for _, row := range rows {
			lines = append(lines, fmt.Sprintf("- %s (%s, %q): %s", row.task.id,
				row.task.agent.Label, row.task.title, handoffStatusWord(row.task, row.task.blockedOnLocked())))
		}
		s.mu.Unlock()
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
	modelName string,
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
	model := strings.TrimSpace(modelName)
	if utf8.RuneCountInString(model) > handoffMaxModelRunes {
		return handoffFailure("`model` is too long.")
	}
	if strings.ContainsAny(model, "\x00\r\n") {
		return handoffFailure("`model` is not valid.")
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
	if s.closed {
		s.mu.Unlock()
		return handoffFailure("The calling chat has ended.")
	}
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
	// An agent kept for a follow-up makes room for a new one, oldest first,
	// only when eviction can actually bring the live total within the limit.
	live := 1
	for _, launching := range s.launching {
		live += launching
	}
	var evictable []*handoffTask
	for _, task := range s.tasks {
		if !task.closed {
			live++
			if task.status != handoffTaskRunning {
				evictable = append(evictable, task)
			}
		}
	}
	need := max(0, live-handoffMaxLiveAgents)
	if need > len(evictable) {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("Too many handed-off agents (%d) are running right now. "+
			"Wait for one to finish or cancel one.", handoffMaxLiveAgents))
	}
	evicted := evictable[:need]
	for _, task := range evicted {
		task.closed = true
	}
	s.launching[scope.sessionID]++
	stopGen := s.stopGen[scope.sessionID]
	s.mu.Unlock()
	s.syncBusy(b, scope.sessionID)
	for _, task := range evicted {
		task.child.stop()
	}

	// The launch does not end with the call: an agent that withdraws the
	// call must not leave a process without a task.
	launchCtx, cancel := context.WithTimeout(s.ctx, handoffLaunchTimeout)
	child, err := b.handoffLauncher(launchCtx, b, *agent, cwd, config.AutoApprove)
	cancel()
	s.mu.Lock()
	s.launching[scope.sessionID]--
	if err != nil {
		s.mu.Unlock()
		s.syncBusy(b, scope.sessionID)
		return handoffFailure(fmt.Sprintf("%s could not start: %s.", agent.Label, err.Error()))
	}
	if s.closed || s.stopGen[scope.sessionID] != stopGen {
		s.mu.Unlock()
		child.stop()
		s.syncBusy(b, scope.sessionID)
		return handoffFailure("Stopped before the task started.")
	}
	if config.AutoApprove {
		current := s.sessionConfigs[scope.sessionID]
		if current == nil {
			current = s.config
		}
		if current == nil || !current.Enabled || !current.AutoApprove {
			s.mu.Unlock()
			child.stop()
			s.syncBusy(b, scope.sessionID)
			return handoffFailure("Permission settings changed while the agent was starting.")
		}
	}
	s.nextTask++
	taskID := fmt.Sprintf("t%d", s.nextTask)
	task := &handoffTask{
		id:                  taskID,
		shown:               handoffShownSession(b.id, taskID),
		session:             scope.sessionID,
		agent:               *agent,
		title:               handoffTitle(title, instructions),
		model:               model,
		cwd:                 cwd,
		child:               child,
		launchedAutoApprove: config.AutoApprove,
		turn:                1,
		relayed:             map[string]handoffRelayedRequest{},
		settled:             make(chan struct{}),
	}
	s.tasks = append(s.tasks, task)
	forgotten := s.trimTasksLocked()
	s.mu.Unlock()
	for _, old := range forgotten {
		s.closeTask(old)
	}
	child.mu.Lock()
	child.hostRelay = func(frame acpHostRelayFrame) { s.relay(b, task, frame) }
	child.mu.Unlock()
	s.syncBusy(b, scope.sessionID)
	go s.runTurn(b, task, 1, handoffFirstPrompt(b.provider, instructions), instructions, config.Initialize)

	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	agentSummary := agent.Label
	if model != "" {
		agentSummary = fmt.Sprintf("%s (model %s)", agent.Label, model)
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Started task %s with %s. The user sees it working "+
		"in this conversation. Its final message will arrive here as a new message, so do not "+
		"poll: carry on with other work, or end your turn if nothing is left.", task.id, agentSummary)}
}

// trimTasksLocked forgets the oldest ended tasks over the limit and returns
// them, for their agents to be stopped.
func (s *handoffBridgeState) trimTasksLocked() []*handoffTask {
	var forgotten []*handoffTask
	for index := 0; len(s.tasks) > handoffMaxTrackedTasks && index < len(s.tasks); {
		if s.tasks[index].status == handoffTaskRunning {
			index++
			continue
		}
		forgotten = append(forgotten, s.tasks[index])
		s.tasks = append(s.tasks[:index], s.tasks[index+1:]...)
	}
	return forgotten
}

// blockedOnLocked reports what a running task waits on the user for:
// "permission", "input" or nothing.
func (t *handoffTask) blockedOnLocked() string {
	blocked := ""
	if t.status != handoffTaskRunning {
		return blocked
	}
	for _, request := range t.relayed {
		if request.permission {
			return "permission"
		}
		blocked = "input"
	}
	return blocked
}

func (s *handoffBridgeState) blockedOn(task *handoffTask) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return task.blockedOnLocked()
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
	s.mu.Lock()
	defer s.mu.Unlock()
	return handoffCallOutcome{Text: fmt.Sprintf("Task %s (%s): %s. Its final message will arrive "+
		"in this conversation when it finishes.", task.id, task.agent.Label,
		handoffStatusWord(task, task.blockedOnLocked()))}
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
	if task.childSession == "" || task.closed || !task.child.hostRunning() {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("Task %s has ended and takes no more messages. "+
			"Start a new task with what it needs to know.", task.id))
	}
	running := s.launching[session]
	for _, other := range s.tasksOfLocked(session) {
		if other.status == handoffTaskRunning {
			running++
		}
	}
	if running >= handoffMaxRunningTasks {
		s.mu.Unlock()
		return handoffFailure(fmt.Sprintf("This conversation already has %d tasks running. "+
			"Wait for one to finish or cancel one.", handoffMaxRunningTasks))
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
	s.syncBusy(b, session)
	go s.runTurn(b, task, turn, handoffFollowUpPrompt(b.provider, message), message, nil)

	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Sent to %s (task %s). Its reply will arrive in "+
		"this conversation as a new message.", task.agent.Label, task.id)}
}

func (s *handoffBridgeState) cancel(b *acpBridge, session string, taskID string) handoffCallOutcome {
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
	s.mu.Unlock()
	// The caller asked for the stop, so it needs no message about it.
	if !s.stopTask(b, task, true) {
		return handoffFailure(fmt.Sprintf("Task %s could not be stopped; its agent may have ended.", task.id))
	}
	return handoffCallOutcome{Text: fmt.Sprintf("Asked %s to stop task %s.", task.agent.Label, task.id)}
}

// stopTask ends a running task's turn as stopped and takes back what it was
// asking the user. With quiet the calling agent gets no message about it.
func (s *handoffBridgeState) stopTask(b *acpBridge, task *handoffTask, quiet bool) bool {
	s.mu.Lock()
	if task.status != handoffTaskRunning {
		s.mu.Unlock()
		return true
	}
	task.stopRequested = true
	if quiet {
		task.quiet = true
	}
	childSession := task.childSession
	setupCancel := task.setupCancel
	s.mu.Unlock()
	s.syncBusy(b, task.session)
	if setupCancel != nil {
		setupCancel()
	}
	var err error
	if childSession != "" {
		err = task.child.hostNotify("session/cancel", map[string]string{"sessionId": childSession})
	}
	s.withdrawRequests(b, task, "", true)
	return err == nil
}

// parentStopped runs when the user stopped the turn of session.
func (s *handoffBridgeState) parentStopped(b *acpBridge, session string) {
	var running []*handoffTask
	s.mu.Lock()
	if s.stopGen == nil {
		s.stopGen = map[string]uint64{}
	}
	s.stopGen[session]++
	for _, task := range s.tasksOfLocked(session) {
		if task.delivered {
			continue
		}
		task.quiet = true
		if task.status == handoffTaskRunning {
			running = append(running, task)
		}
	}
	s.mu.Unlock()
	for _, task := range running {
		s.stopTask(b, task, true)
	}
	s.syncBusy(b, session)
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
				if s.blockedOn(task) != "" {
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
func (s *handoffBridgeState) finishDelivery(b *acpBridge, task *handoffTask, turn int, delivered bool) {
	s.mu.Lock()
	task.delivering--
	switch {
	case task.turn != turn:
	case delivered:
		task.delivered = true
	default:
		s.scheduleWakeIfOwedLocked(task)
	}
	s.mu.Unlock()
	s.syncBusy(b, task.session)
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
// session setup, then the prompt, then the result. text is what the agent
// is sent, and shown the part of it the calling agent wrote.
func (s *handoffBridgeState) runTurn(
	b *acpBridge,
	task *handoffTask,
	turn int,
	text string,
	shown string,
	initialize json.RawMessage,
) {
	// Clients are told before anything else happens, so the user sees the
	// agent from the moment it was given the task, and everything it then
	// streams has a subagent to belong to.
	s.announce(b, task, false)
	s.showPrompt(b, task, shown)
	status, result := s.driveTurn(task, text, initialize)
	// Whatever it still asked the user has no one left to answer to.
	s.withdrawRequests(b, task, "", true)
	s.mu.Lock()
	if task.turn != turn {
		s.mu.Unlock()
		return
	}
	task.status = status
	task.result = handoffResultText(result)
	close(task.settled)
	s.scheduleWakeIfOwedLocked(task)
	started := task.childSession != ""
	s.mu.Unlock()
	s.announce(b, task, false)
	s.syncBusy(b, task.session)
	if !started || !task.child.hostRunning() {
		// An agent that never opened a session, or ended, has no follow-up.
		s.closeTask(task)
		return
	}
	go s.closeWhenIdle(task, turn)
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
		s.mu.Lock()
		stopped := task.stopRequested
		if !stopped {
			task.setupCancel = cancel
		}
		s.mu.Unlock()
		defer func() {
			s.mu.Lock()
			task.setupCancel = nil
			s.mu.Unlock()
			cancel()
		}()
		if stopped {
			return handoffTaskCancelled, "It was stopped before it started."
		}
		isStopped := func() bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			return task.stopRequested
		}
		initRaw, err := child.hostRequest(ctx, "initialize", initialize)
		if err != nil {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		isV2 := isAcpV2InitializeResult(initRaw)
		raw, err := child.hostRequest(ctx, "session/new", map[string]any{
			"cwd":        task.cwd,
			"mcpServers": []any{},
		})
		if err != nil {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		session = acpSessionID(raw)
		if !validAcpSessionID(session) {
			return handoffTaskFailed, label + " did not open a session."
		}
		spec := parseHandoffSessionModels(raw)
		if len(spec.models) > 0 {
			s.mu.Lock()
			if s.knownModels == nil {
				s.knownModels = map[string][]handoffModelOption{}
			}
			s.knownModels[task.agent.ID] = spec.models
			s.mu.Unlock()
		}
		if task.model != "" {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if problem := s.applyHandoffModel(ctx, task, child, label, session, isV2, spec, task.model); problem != "" {
				if isStopped() {
					return handoffTaskCancelled, "It was stopped before it started."
				}
				return handoffTaskFailed, problem
			}
		}
		s.mu.Lock()
		stopped = task.stopRequested
		if !stopped {
			task.childSession = session
		}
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
		return handoffTaskFailed, "Its agent stopped before it answered." + said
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
		return fmt.Sprintf("%s needs the user to sign in first. They can do that by starting a "+
			"chat with it in MonkeySSH.", label)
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
			s.syncBusy(b, session)
			return
		}
		text, sent := handoffWakeText(due)
		turns := make([]int, len(sent))
		for index, task := range sent {
			task.delivered = true
			turns[index] = task.turn
		}
		stopGen := s.stopGen[session]
		s.mu.Unlock()
		_, err = b.hostPromptWhen(s.ctx, session, text, func() bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			return !s.closed && s.stopGen[session] == stopGen
		})
		if err != nil {
			// The agent did not take the message, or the user stopped the
			// parent before it was sent. The results stay readable through
			// task_status, and nothing waits on them.
			s.mu.Lock()
			for index, task := range sent {
				if task.turn == turns[index] {
					task.delivered = false
					task.quiet = true
				}
			}
			delete(s.wakers, session)
			s.mu.Unlock()
			s.syncBusy(b, session)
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
