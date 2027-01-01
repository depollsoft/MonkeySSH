package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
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
	handoffMaxCwdRunes     = 4096
	handoffMaxResultRunes  = 30_000
	// handoffWakeInlineRunes bounds the results one message carries. A
	// result that does not fit is left for task_status.
	handoffWakeInlineRunes    = 48_000
	handoffMaxWaitSeconds     = 40
	handoffMaxListedModels    = 20
	handoffMaxAgentListModels = 12
	handoffMaxProbeConcurrent = 4
)

var (
	// handoffConfigTimeout is how long a call waits for the client's first
	// configure, which follows the session setup that offered the tools.
	handoffConfigTimeout = 10 * time.Second
	handoffLaunchTimeout = 20 * time.Second
	handoffSetupTimeout  = 2 * time.Minute
	handoffProbeTimeout  = 30 * time.Second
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
	id                      string
	session                 string
	agent                   handoffAgent
	title                   string
	cwd                     string
	cwdOverride             bool
	child                   *acpBridge
	launchedAutoApprove     bool
	launchedPolicy          string
	permissionPolicy        string
	maxAppliedPolicy        string
	appliedProviderPolicy   string
	requireApprovalOverride bool
	readOnlyOverride        bool

	// shown is the session clients see the agent under.
	shown string

	// The rest is guarded by the bridge state's mu.
	// setupSession is the session id returned by session/new while initial
	// option switches are still in flight (before childSession is published).
	setupSession string
	// childSession is the session the agent opened, once it has.
	childSession string
	// isV2 records whether the child agent negotiated ACP v2.
	isV2 bool
	// sessionOpts tracks the child session's live configOptions and legacy
	// models/modes across turns.
	sessionOpts handoffSessionOptions
	// requestedModel holds an explicit model passed to delegate_task or
	// task_send until session setup or option switching confirms the live one.
	requestedModel string
	// setupCancel cancels in-flight setup or option-switch requests when the
	// task is stopped before prompting begins.
	setupCancel context.CancelFunc
	// observed* record the latest model, mode, and config option notifications
	// from session/update; observedUpdateCh wakes waiters when any arrives.
	observedModel     string
	observedModelSeq  uint64
	observedMode      string
	observedModeSeq   uint64
	observedConfigRaw []json.RawMessage
	observedConfigSeq uint64
	observedUpdateCh  chan struct{}
	// closed is set once the agent was stopped; the task keeps its result.
	closed bool
	// forgotten is set once a rewind removed the call that handed the task
	// off. Nothing about it is shown any more.
	forgotten bool
	// relayed holds the agent's requests that wait for a client's answer,
	// by the id this bridge published them under.
	relayed map[string]*handoffRelayedRequest
	status  handoffTaskStatus
	result  string
	turn    int
	// delivered is set once the calling agent was given the current result.
	delivered bool
	// quiet drops the message that would carry the current result.
	quiet bool
	// stopRequested ends the current turn as stopped.
	stopRequested bool
	// stopCause tells the calling agent why a task it did not stop was.
	stopCause string
	// timedOut records that the turn hit its timeout_seconds deadline.
	timedOut bool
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
		Agent          string                     `json:"agent"`
		Probe          bool                       `json:"probe"`
		Task           string                     `json:"task"`
		Summary        string                     `json:"summary"`
		Title          string                     `json:"title"`
		Model          string                     `json:"model"`
		ThoughtLevel   string                     `json:"thought_level"`
		Mode           string                     `json:"mode"`
		Cwd            string                     `json:"cwd"`
		AutoApprove    *bool                      `json:"auto_approve"`
		ReadOnly       *bool                      `json:"read_only"`
		ConfigOptions  map[string]json.RawMessage `json:"config_options"`
		TimeoutSeconds *float64                   `json:"timeout_seconds"`
		TaskID         string                     `json:"task_id"`
		Message        string                     `json:"message"`
		WaitSeconds    float64                    `json:"wait_seconds"`
	}
	if len(request.Arguments) > 0 && json.Unmarshal(request.Arguments, &arguments) != nil {
		return handoffFailure("The arguments are not valid.")
	}
	wait := time.Duration(min(max(arguments.WaitSeconds, 0), handoffMaxWaitSeconds) * float64(time.Second))
	switch request.Tool {
	case "list_agents":
		return state.listAgents(ctx, b, config, scope, arguments.Agent, arguments.Probe)
	case "delegate_task":
		opts, problem := parseHandoffTurnOptions(arguments.Model, arguments.ThoughtLevel,
			arguments.Mode, arguments.ConfigOptions, arguments.TimeoutSeconds)
		if problem != "" {
			return handoffFailure(problem)
		}
		// `title` is what the argument was called before.
		return state.delegate(ctx, b, config, scope, arguments.Agent, arguments.Task,
			cmp.Or(arguments.Summary, arguments.Title), opts, arguments.Cwd, arguments.AutoApprove, arguments.ReadOnly, wait)
	case "task_status":
		return state.status(ctx, scope.sessionID, arguments.TaskID, wait)
	case "task_send":
		opts, problem := parseHandoffTurnOptions(arguments.Model, arguments.ThoughtLevel,
			arguments.Mode, arguments.ConfigOptions, arguments.TimeoutSeconds)
		if problem != "" {
			return handoffFailure(problem)
		}
		return state.send(ctx, b, scope.sessionID, arguments.TaskID, arguments.Message, opts, wait)
	case "task_cancel":
		return state.cancel(b, scope.sessionID, arguments.TaskID)
	}
	return handoffFailure("Unknown tool.")
}

func (s *handoffBridgeState) listAgents(
	ctx context.Context,
	b *acpBridge,
	config *handoffConfig,
	scope handoffScope,
	agentName string,
	probe bool,
) handoffCallOutcome {
	snapshotKnown := func() map[string]handoffSessionOptions {
		s.mu.Lock()
		defer s.mu.Unlock()
		known := make(map[string]handoffSessionOptions, len(s.knownOptions))
		for id, opts := range s.knownOptions {
			known[id] = opts.clone()
		}
		return known
	}

	if strings.TrimSpace(agentName) != "" {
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
		known := snapshotKnown()
		live, hasLive := known[agent.ID]
		var probeErr string
		if probe && agent.Problem == "" && !hasLive {
			var errMsg string
			live, errMsg = s.probeAgentOptions(ctx, b, config, scope, *agent)
			if errMsg != "" {
				probeErr = errMsg
			} else {
				hasLive = true
			}
		}
		lines := formatHandoffAgentDetails(*agent, live, hasLive, probeErr)
		return handoffCallOutcome{Text: strings.Join(lines, "\n")}
	}

	known := snapshotKnown()
	probeErrors := map[string]string{}
	if probe && len(config.Agents) > 0 {
		var toProbe []handoffAgent
		for _, agent := range config.Agents {
			if agent.Problem != "" {
				continue
			}
			if _, ok := known[agent.ID]; ok {
				continue
			}
			toProbe = append(toProbe, agent)
		}
		if len(toProbe) > 0 {
			sem := make(chan struct{}, handoffMaxProbeConcurrent)
			var wg sync.WaitGroup
			var resMu sync.Mutex
			for _, agent := range toProbe {
				wg.Add(1)
				go func(a handoffAgent) {
					defer wg.Done()
					select {
					case sem <- struct{}{}:
					case <-ctx.Done():
						return
					}
					defer func() { <-sem }()
					opts, errMsg := s.probeAgentOptions(ctx, b, config, scope, a)
					resMu.Lock()
					if errMsg != "" {
						probeErrors[a.ID] = errMsg
					} else {
						known[a.ID] = opts
					}
					resMu.Unlock()
				}(agent)
			}
			wg.Wait()
		}
	}

	var lines []string
	if len(config.Agents) == 0 {
		lines = append(lines, "No other agent is installed on this machine.")
	} else {
		lines = append(lines, "Agents on this machine (pass the id to delegate_task):")
		for _, agent := range config.Agents {
			if probe {
				live, hasLive := known[agent.ID]
				lines = append(lines, formatHandoffAgentDetails(agent, live, hasLive, probeErrors[agent.ID])...)
				continue
			}
			line := fmt.Sprintf("- %s: %s", agent.ID, agent.Label)
			if agent.Problem != "" {
				line += " (cannot start: " + agent.Problem + ")"
			} else if live, ok := known[agent.ID]; ok {
				models := live.modelSpec().options
				if len(models) > 0 {
					line += " (models: " + formatHandoffModelList(models, handoffMaxAgentListModels) + ")"
				}
			}
			lines = append(lines, line)
		}
	}
	type row struct{ task *handoffTask }
	s.mu.Lock()
	var rows []row
	for _, task := range s.tasksOfLocked(scope.sessionID) {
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

// probeAgentOptions starts agent briefly without auto-approval, runs initialize
// and session/new, records its advertised options on the bridge, and stops the
// child immediately.
func (s *handoffBridgeState) probeAgentOptions(
	ctx context.Context,
	b *acpBridge,
	config *handoffConfig,
	scope handoffScope,
	agent handoffAgent,
) (handoffSessionOptions, string) {
	if b == nil || b.handoffLauncher == nil {
		return handoffSessionOptions{}, "cannot inspect on this bridge"
	}
	probeCtx, cancel := context.WithTimeout(ctx, handoffProbeTimeout)
	defer cancel()
	stopBridge := context.AfterFunc(s.ctx, cancel)
	defer stopBridge()

	cwd := scope.cwd
	if strings.TrimSpace(cwd) == "" {
		cwd = b.cwd
	}
	if expanded, err := expandHomePath(cwd); err == nil {
		cwd = expanded
	}
	launchAgent := agent
	if launchAgent.SafeCommand != "" {
		launchAgent.Command = launchAgent.SafeCommand
	}
	child, err := b.handoffLauncher(probeCtx, b, launchAgent, cwd, false)
	if err != nil {
		return handoffSessionOptions{}, fmt.Sprintf("%s could not start: %s.", agent.Label, err.Error())
	}
	defer child.stop()

	if _, err := child.hostRequest(probeCtx, "initialize", config.Initialize); err != nil {
		return handoffSessionOptions{}, handoffSetupProblem(agent.Label, err)
	}
	raw, err := child.hostRequest(probeCtx, "session/new", map[string]any{
		"cwd":        cwd,
		"mcpServers": []any{},
	})
	if err != nil {
		return handoffSessionOptions{}, handoffSetupProblem(agent.Label, err)
	}
	if !validAcpSessionID(acpSessionID(raw)) {
		return handoffSessionOptions{}, agent.Label + " did not open a session."
	}
	opts := parseHandoffSessionOptions(raw)
	s.mu.Lock()
	if s.knownOptions == nil {
		s.knownOptions = map[string]handoffSessionOptions{}
	}
	s.knownOptions[agent.ID] = opts.clone()
	s.mu.Unlock()
	return opts, ""
}

func resolveHandoffCwd(parentCwd string, requested string) (string, string) {
	req := strings.TrimSpace(requested)
	if req == "" {
		return parentCwd, ""
	}
	if utf8.RuneCountInString(req) > handoffMaxCwdRunes {
		return "", "`cwd` is too long."
	}
	if strings.ContainsAny(req, "\x00\r\n") {
		return "", "`cwd` is not valid."
	}
	expanded, err := expandHomePath(req)
	if err != nil {
		return "", fmt.Sprintf("Working directory %q could not be resolved.", handoffClip(req, 120))
	}
	resolved := expanded
	if !filepath.IsAbs(resolved) {
		if strings.TrimSpace(parentCwd) != "" {
			resolved = filepath.Join(parentCwd, resolved)
		}
		if abs, absErr := filepath.Abs(resolved); absErr == nil {
			resolved = abs
		}
	}
	resolved = filepath.Clean(resolved)
	info, statErr := os.Stat(resolved)
	if statErr != nil {
		return "", fmt.Sprintf("Working directory %q does not exist or cannot be accessed.", handoffClip(req, 120))
	}
	if !info.IsDir() {
		return "", fmt.Sprintf("Working directory %q is not a directory.", handoffClip(req, 120))
	}
	return resolved, ""
}

func (s *handoffBridgeState) delegate(
	ctx context.Context,
	b *acpBridge,
	config *handoffConfig,
	scope handoffScope,
	agentName string,
	instructions string,
	title string,
	opts handoffTurnOptions,
	requestedCwd string,
	requestedAutoApprove *bool,
	requestedReadOnly *bool,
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
	parentPolicy := config.effectivePermissionPolicy()
	if requestedReadOnly != nil && *requestedReadOnly && requestedAutoApprove != nil && *requestedAutoApprove {
		return handoffFailure("Cannot combine `read_only: true` with `auto_approve: true`.")
	}
	if requestedReadOnly != nil && !*requestedReadOnly && parentPolicy == acpPermissionPolicyReadOnly {
		return handoffFailure("Cannot disable `read_only` when the calling chat is restricted to read-only permissions.")
	}
	effectivePolicy := parentPolicy
	if requestedAutoApprove != nil {
		if *requestedAutoApprove && parentPolicy != acpPermissionPolicyYolo {
			return handoffFailure("Cannot enable `auto_approve` when the calling chat requires user approval.")
		}
		if !*requestedAutoApprove && acpPermissionPolicyRank(effectivePolicy) > acpPermissionPolicyRank(acpPermissionPolicyAsk) {
			effectivePolicy = acpPermissionPolicyAsk
		}
	}
	readOnlyOverride := requestedReadOnly != nil && *requestedReadOnly
	if readOnlyOverride {
		effectivePolicy = acpPermissionPolicyReadOnly
	}
	effectiveAutoApprove := effectivePolicy == acpPermissionPolicyYolo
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
	var cwdProblem string
	cwd, cwdProblem = resolveHandoffCwd(cwd, requestedCwd)
	if cwdProblem != "" {
		return handoffFailure(cwdProblem)
	}
	cwdOverride := strings.TrimSpace(requestedCwd) != "" && cwd != ""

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
	// Count launch time against the per-turn timeout_seconds deadline so a slow
	// launch cannot exceed the caller's hard turn cap.
	launchAgent := *agent
	if !effectiveAutoApprove && launchAgent.SafeCommand != "" {
		launchAgent.Command = launchAgent.SafeCommand
	}
	launchDeadline := time.Now().Add(handoffLaunchTimeout)
	if opts.timeout > 0 {
		opts.deadline = time.Now().Add(opts.timeout)
		if opts.deadline.Before(launchDeadline) {
			launchDeadline = opts.deadline
		}
	}
	launchCtx, cancel := context.WithDeadline(s.ctx, launchDeadline)
	child, err := b.handoffLauncher(launchCtx, b, launchAgent, cwd, effectiveAutoApprove)
	cancel()
	// Serialize task publication and initial child policy configuration with
	// parent policy synchronization so a concurrent YOLO->Ask downgrade cannot
	// be overwritten by stale captured readOnlyAutoApproveReads.
	s.policySyncMu.Lock()
	s.mu.Lock()
	s.launching[scope.sessionID]--
	if err != nil {
		s.mu.Unlock()
		s.policySyncMu.Unlock()
		s.syncBusy(b, scope.sessionID)
		if !opts.deadline.IsZero() && errors.Is(err, context.DeadlineExceeded) && !time.Now().Before(opts.deadline) {
			return handoffFailure(fmt.Sprintf("%s timed out after %ds while starting.", agent.Label, opts.timeoutSeconds))
		}
		return handoffFailure(fmt.Sprintf("%s could not start: %s.", agent.Label, err.Error()))
	}
	if !opts.deadline.IsZero() && !time.Now().Before(opts.deadline) {
		s.mu.Unlock()
		s.policySyncMu.Unlock()
		child.stop()
		s.syncBusy(b, scope.sessionID)
		return handoffFailure(fmt.Sprintf("%s timed out after %ds while starting.", agent.Label, opts.timeoutSeconds))
	}
	if s.closed || s.stopGen[scope.sessionID] != stopGen {
		s.mu.Unlock()
		s.policySyncMu.Unlock()
		child.stop()
		s.syncBusy(b, scope.sessionID)
		return handoffFailure("Stopped before the task started.")
	}
	if effectiveRank := acpPermissionPolicyRank(effectivePolicy); effectiveRank > acpPermissionPolicyRank(acpPermissionPolicyReadOnly) {
		current := s.sessionConfigs[scope.sessionID]
		if current == nil {
			current = s.config
		}
		if current == nil || !current.Enabled || acpPermissionPolicyRank(current.effectivePermissionPolicy()) < effectiveRank {
			s.mu.Unlock()
			s.policySyncMu.Unlock()
			child.stop()
			s.syncBusy(b, scope.sessionID)
			return handoffFailure("Permission settings changed while the agent was starting.")
		}
	}
	requireApprovalOverride := requestedAutoApprove != nil && !*requestedAutoApprove
	currentParentPolicy := parentPolicy
	if current := s.sessionConfigs[scope.sessionID]; current != nil {
		currentParentPolicy = current.effectivePermissionPolicy()
	} else if s.config != nil {
		currentParentPolicy = s.config.effectivePermissionPolicy()
	}
	readOnlyAutoApproveReads := effectivePolicy == acpPermissionPolicyReadOnly &&
		currentParentPolicy == acpPermissionPolicyYolo &&
		!requireApprovalOverride
	s.nextTask++
	taskID := fmt.Sprintf("t%d", s.nextTask)
	task := &handoffTask{
		id:                      taskID,
		shown:                   handoffShownSession(b.id, taskID),
		session:                 scope.sessionID,
		agent:                   *agent,
		title:                   handoffTitle(title, instructions),
		cwd:                     cwd,
		cwdOverride:             cwdOverride,
		child:                   child,
		launchedAutoApprove:     effectiveAutoApprove,
		launchedPolicy:          effectivePolicy,
		permissionPolicy:        effectivePolicy,
		maxAppliedPolicy:        effectivePolicy,
		requireApprovalOverride: requireApprovalOverride,
		readOnlyOverride:        readOnlyOverride,
		requestedModel:          opts.model,
		turn:                    1,
		relayed:                 map[string]*handoffRelayedRequest{},
		settled:                 make(chan struct{}),
		waiters:                 1, // this call, from before the agent can finish
	}
	s.tasks = append(s.tasks, task)
	forgotten := s.trimTasksLocked()
	s.mu.Unlock()
	if readOnlyOverride || requireApprovalOverride {
		b.mu.Lock()
		if b.hostAutoApproveBySession == nil {
			b.hostAutoApproveBySession = map[string]bool{}
		}
		if b.hostPermissionPolicyBySession == nil {
			b.hostPermissionPolicyBySession = map[string]string{}
		}
		b.hostAutoApproveBySession[task.shown] = false
		if readOnlyOverride {
			b.hostPermissionPolicyBySession[task.shown] = acpPermissionPolicyReadOnly
		} else {
			b.hostPermissionPolicyBySession[task.shown] = acpPermissionPolicyAsk
		}
		b.mu.Unlock()
	}
	child.mu.Lock()
	child.hostPermissionPolicy = effectivePolicy
	child.hostAutoApprove = effectiveAutoApprove
	child.hostReadOnlyAutoApproveReads = readOnlyAutoApproveReads
	child.hostRelay = func(frame acpHostRelayFrame) { s.relay(b, task, frame) }
	child.mu.Unlock()
	s.policySyncMu.Unlock()
	for _, old := range forgotten {
		s.closeTask(old)
		b.mu.Lock()
		delete(b.hostAutoApproveBySession, old.shown)
		delete(b.hostPermissionPolicyBySession, old.shown)
		b.mu.Unlock()
	}
	s.syncBusy(b, scope.sessionID)
	go s.runTurn(b, task, 1, handoffFirstPromptWithPolicy(b.provider, instructions, effectivePolicy), instructions, config.Initialize, opts)

	if outcome, ok := s.waitForResult(ctx, task, wait); ok {
		return outcome
	}
	agentSummary := agent.Label
	var tags []string
	if opts.model != "" {
		tags = append(tags, "model "+opts.model)
	}
	if opts.thoughtLevel != "" {
		tags = append(tags, "thought_level "+opts.thoughtLevel)
	}
	if opts.mode != "" {
		tags = append(tags, "mode "+opts.mode)
	}
	if effectivePolicy == acpPermissionPolicyReadOnly {
		tags = append(tags, "read-only")
	} else if requestedAutoApprove != nil && !*requestedAutoApprove && parentPolicy != acpPermissionPolicyAsk {
		tags = append(tags, "approval required")
	}
	if opts.timeoutSeconds > 0 {
		tags = append(tags, fmt.Sprintf("timeout %ds", opts.timeoutSeconds))
	}
	if len(tags) > 0 {
		agentSummary = fmt.Sprintf("%s (%s)", agent.Label, strings.Join(tags, ", "))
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

// forgetRewound stops and forgets the tasks shown as the given sessions, once
// a rewind removed the calls that handed them off. The calling agent does not
// know them any more, so it is told nothing.
func (s *handoffBridgeState) forgetRewound(b *acpBridge, shown map[string]bool) {
	sessions := map[string]bool{}
	var forgotten []*handoffTask
	s.mu.Lock()
	s.tasks = slices.DeleteFunc(s.tasks, func(task *handoffTask) bool {
		if !shown[task.shown] {
			return false
		}
		task.forgotten, task.quiet = true, true
		sessions[task.session] = true
		forgotten = append(forgotten, task)
		return true
	})
	s.mu.Unlock()
	for _, task := range forgotten {
		s.stopTask(b, task, true)
		s.closeTask(task)
	}
	for session := range sessions {
		s.syncBusy(b, session)
	}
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
	return handoffFirstPromptWithPolicy(from, task, "")
}

func handoffFirstPromptWithPolicy(from string, task string, policy string) string {
	readOnlyNote := ""
	if normalizeAcpPermissionPolicy(policy) == acpPermissionPolicyReadOnly {
		readOnlyNote = " This task is restricted to read-only access: do not modify files or run mutating commands."
	}
	return fmt.Sprintf("[MonkeySSH: %s, working in another chat, sent this task; the user did not "+
		"type it. Your final message is sent back to %s, so end with the result it asked for.%s]\n\n%s",
		from, from, readOnlyNote, task)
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
	if task != nil {
		task.waiters++
	}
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
	opts handoffTurnOptions,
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
	task.timedOut = false
	if opts.model != "" {
		task.requestedModel = opts.model
	}
	task.settled = make(chan struct{})
	task.waiters++ // this call, from before the agent can finish
	turn := task.turn
	s.mu.Unlock()
	if opts.timeout > 0 {
		opts.deadline = time.Now().Add(opts.timeout)
	}
	s.syncBusy(b, session)
	go s.runTurn(b, task, turn, handoffFollowUpPrompt(b.provider, message), message, nil, opts)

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
	if setupCancel == nil && childSession != "" {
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
//
// The caller has already added itself to task.waiters. A call that starts a
// turn does so before the turn starts: an agent that finished in between
// would find nobody waiting, and its result would arrive twice, as the answer
// and as a new message.
func (s *handoffBridgeState) waitForResult(
	ctx context.Context,
	task *handoffTask,
	wait time.Duration,
) (handoffCallOutcome, bool) {
	s.mu.Lock()
	settled := task.settled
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
	opts handoffTurnOptions,
) {
	status, result := s.driveTurn(b, task, turn, text, shown, initialize, opts)
	// Whatever it still asked the user has no one left to answer to.
	s.withdrawRequests(b, task, "", true)
	s.mu.Lock()
	if task.turn != turn {
		s.mu.Unlock()
		return
	}
	if status == handoffTaskCancelled && task.stopCause != "" {
		result = task.stopCause + " " + result
	}
	task.status = status
	task.result = handoffResultText(result)
	close(task.settled)
	s.scheduleWakeIfOwedLocked(task)
	started := task.childSession != ""
	s.mu.Unlock()
	if !started || !task.child.hostRunning() {
		// An agent that never opened a session, or ended, has no follow-up;
		// stop it immediately before announce so an active parent history load
		// cannot delay process cleanup.
		s.closeTask(task)
		s.announce(b, task, false)
		s.syncBusy(b, task.session)
		return
	}
	s.announce(b, task, false)
	s.syncBusy(b, task.session)
	go s.closeWhenIdle(task, turn)
}

func (s *handoffBridgeState) driveTurn(
	b *acpBridge,
	task *handoffTask,
	turn int,
	text string,
	shown string,
	initialize json.RawMessage,
	opts handoffTurnOptions,
) (handoffTaskStatus, string) {
	child := task.child
	label := task.agent.Label
	s.mu.Lock()
	session := task.childSession
	isV2 := task.isV2
	s.mu.Unlock()
	isStopped := func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return task.stopRequested
	}
	turnCtx := s.ctx
	promptCtx, cancelPrompt := context.WithCancel(s.ctx)
	defer cancelPrompt()
	isTimedOut := func() bool {
		if errors.Is(turnCtx.Err(), context.DeadlineExceeded) {
			return true
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		return task.timedOut
	}
	timeoutMessage := func(said string) string {
		return fmt.Sprintf("It timed out after %ds.%s", opts.timeoutSeconds, said)
	}
	if opts.timeout > 0 {
		deadline := opts.deadline
		if deadline.IsZero() {
			deadline = time.Now().Add(opts.timeout)
		}
		var cancelTurn context.CancelFunc
		turnCtx, cancelTurn = context.WithDeadline(s.ctx, deadline)
		defer cancelTurn()
		var graceMu sync.Mutex
		var graceTimer *time.Timer
		graceDone := false
		defer func() {
			graceMu.Lock()
			graceDone = true
			if graceTimer != nil {
				graceTimer.Stop()
			}
			graceMu.Unlock()
		}()
		watchDone := make(chan struct{})
		stopWatch := context.AfterFunc(turnCtx, func() {
			defer close(watchDone)
			if !errors.Is(turnCtx.Err(), context.DeadlineExceeded) {
				return
			}
			s.mu.Lock()
			if task.turn != turn || task.status != handoffTaskRunning {
				s.mu.Unlock()
				return
			}
			manuallyStopped := task.stopRequested
			if !manuallyStopped {
				task.timedOut = true
			}
			childSession := task.childSession
			setupCancel := task.setupCancel
			s.mu.Unlock()

			// Arm the independent hard-stop watchdog BEFORE any potentially
			// blocking stdin write (hostNotify) or withdrawal, and keep it
			// armed even after manual task_cancel in case the child ignores
			// session/cancel.
			graceMu.Lock()
			if !graceDone {
				graceTimer = time.AfterFunc(handoffTimeoutGrace, func() {
					// Hold graceMu through the hard stop so driveTurn's cleanup
					// waits for any in-progress callback before settling the
					// turn and allowing a follow-up turn to start.
					graceMu.Lock()
					defer graceMu.Unlock()
					if graceDone {
						return
					}
					cancelPrompt()
					child.stop()
				})
			}
			graceMu.Unlock()

			if setupCancel != nil {
				setupCancel()
			}
			if !manuallyStopped && setupCancel == nil && childSession != "" {
				_ = child.hostNotify("session/cancel", map[string]string{"sessionId": childSession})
			}
			if !manuallyStopped {
				s.withdrawRequests(b, task, "", true)
			}
		})
		defer func() {
			if !stopWatch() {
				// Join an already-running timeout callback before returning so
				// it cannot cancel or withdraw requests belonging to a retry.
				<-watchDone
			}
		}()
	}

	// Clients are told before setup or prompting starts, so the user sees the
	// agent from the moment it was given the task, and everything it then
	// streams has a subagent to belong to. Bound any history-load wait by
	// turnCtx so timeout_seconds cannot be stretched by a parent history load.
	s.announceContext(turnCtx, b, task, false)
	s.showPromptContext(turnCtx, b, task, shown)

	if session == "" {
		ctx, cancel := context.WithTimeout(turnCtx, handoffSetupTimeout)
		s.mu.Lock()
		stopped := task.stopRequested
		timedOut := task.timedOut
		if !stopped && !timedOut {
			task.setupCancel = cancel
		}
		s.mu.Unlock()
		defer func() {
			s.mu.Lock()
			task.setupCancel = nil
			task.setupSession = ""
			s.mu.Unlock()
			cancel()
		}()
		if stopped {
			return handoffTaskCancelled, "It was stopped before it started."
		}
		if timedOut || isTimedOut() {
			return handoffTaskFailed, timeoutMessage("")
		}
		initRaw, err := child.hostRequest(ctx, "initialize", initialize)
		if err != nil {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if isTimedOut() {
				return handoffTaskFailed, timeoutMessage("")
			}
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		isV2 = isAcpV2InitializeResult(initRaw)
		raw, err := child.hostRequest(ctx, "session/new", map[string]any{
			"cwd":        task.cwd,
			"mcpServers": []any{},
		})
		if err != nil {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if isTimedOut() {
				return handoffTaskFailed, timeoutMessage("")
			}
			return handoffTaskFailed, handoffSetupProblem(label, err)
		}
		session = acpSessionID(raw)
		if !validAcpSessionID(session) {
			return handoffTaskFailed, label + " did not open a session."
		}
		sessionOpts := parseHandoffSessionOptions(raw)
		s.mu.Lock()
		task.setupSession = session
		task.isV2 = isV2
		task.sessionOpts = sessionOpts.clone()
		if sessionOpts.hasAny() {
			s.recordKnownOptionsLocked(task.agent.ID, sessionOpts)
		}
		s.mu.Unlock()
		if opts.hasOptionSwitches() {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if isTimedOut() {
				return handoffTaskFailed, timeoutMessage("")
			}
			if problem := s.applyHandoffTurnOptions(ctx, task, child, label, session, isV2, opts); problem != "" {
				if isStopped() {
					return handoffTaskCancelled, "It was stopped before it started."
				}
				if isTimedOut() {
					return handoffTaskFailed, timeoutMessage("")
				}
				return handoffTaskFailed, problem
			}
		}
		if isStopped() {
			return handoffTaskCancelled, "It was stopped before it started."
		}
		if isTimedOut() {
			return handoffTaskFailed, timeoutMessage("")
		}
		if problem := s.applyHandoffInheritedPermissions(ctx, task, child, label, session, isV2, opts); problem != "" {
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if isTimedOut() {
				return handoffTaskFailed, timeoutMessage("")
			}
			return handoffTaskFailed, problem
		}
		s.mu.Lock()
		stopped = task.stopRequested
		timedOut = task.timedOut
		if !stopped && !timedOut {
			task.childSession = session
		}
		task.requestedModel = ""
		task.setupCancel = nil
		task.setupSession = ""
		s.mu.Unlock()
		cancel()
		if stopped {
			return handoffTaskCancelled, "It was stopped before it started."
		}
		if timedOut || isTimedOut() {
			return handoffTaskFailed, timeoutMessage("")
		}
		// Re-announce now that session/new and any option switches revealed
		// the child's active model.
		s.announceContext(turnCtx, b, task, false)
	} else {
		s.mu.Lock()
		needsPermissionSync := !task.requireApprovalOverride && !task.readOnlyOverride &&
			acpPermissionPolicyRank(task.effectivePermissionPolicyLocked()) > acpPermissionPolicyRank(task.appliedProviderPolicy)
		s.mu.Unlock()
		if opts.hasOptionSwitches() || needsPermissionSync {
			ctx, cancel := context.WithTimeout(turnCtx, handoffSetupTimeout)
			s.mu.Lock()
			stopped := task.stopRequested
			timedOut := task.timedOut
			if !stopped && !timedOut {
				task.setupCancel = cancel
			}
			s.mu.Unlock()
			cleanup := func() {
				s.mu.Lock()
				task.setupCancel = nil
				s.mu.Unlock()
				cancel()
			}
			if stopped {
				cleanup()
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if timedOut || isTimedOut() {
				cleanup()
				child.stop()
				return handoffTaskFailed, timeoutMessage("")
			}
			var problem string
			var reconcileProblem string
			reconcileFailed := false
			if opts.hasOptionSwitches() {
				problem = s.applyHandoffTurnOptions(ctx, task, child, label, session, isV2, opts)
			}
			// Reconcile inherited permissions after any attempted option switch,
			// even on partial failure (e.g. a model change that reset permissions
			// before a later option failed), preserving the original error.
			if (problem == "" && needsPermissionSync) || opts.hasOptionSwitches() {
				if reconcileProblem = s.applyHandoffInheritedPermissions(ctx, task, child, label, session, isV2, opts); reconcileProblem != "" {
					reconcileFailed = true
				}
			}
			if problem == "" {
				problem = reconcileProblem
			}
			setupErr := ctx.Err()
			cleanup()
			if problem != "" {
				if isStopped() {
					if setupErr != nil || reconcileFailed {
						// A cancelled option switch or failed permission
						// reconciliation may leave the provider in an unsafe
						// state; stop the child so retries cannot reuse it.
						child.stop()
					}
					return handoffTaskCancelled, "It was stopped before it started."
				}
				if isTimedOut() {
					// Stop the child on an indeterminate option-switch timeout so a
					// follow-up task_send cannot overlap unfinished switch work.
					child.stop()
					return handoffTaskFailed, timeoutMessage("")
				}
				if setupErr != nil || reconcileFailed {
					// Stop the child when setup timed out, bridge shut down, or
					// post-switch permission reconciliation failed so a later
					// task_send cannot reuse an unreconciled provider.
					child.stop()
				}
				return handoffTaskFailed, problem
			}
			if isStopped() {
				return handoffTaskCancelled, "It was stopped before it started."
			}
			if isTimedOut() {
				child.stop()
				return handoffTaskFailed, timeoutMessage("")
			}
			s.mu.Lock()
			task.requestedModel = ""
			s.mu.Unlock()
			s.announceContext(turnCtx, b, task, false)
		}
	}
	if isStopped() {
		return handoffTaskCancelled, "It was stopped before it started."
	}
	if isTimedOut() {
		return handoffTaskFailed, timeoutMessage("")
	}
	// Revalidate that no concurrent permission downgrade left this child with
	// broader launched or applied provider permissions than currently allowed.
	s.mu.Lock()
	allowedRank := acpPermissionPolicyRank(task.effectivePermissionPolicyLocked())
	appliedRank := max(acpPermissionPolicyRank(task.launchedPolicy), acpPermissionPolicyRank(task.maxAppliedPolicy))
	if task.launchedAutoApprove && appliedRank < acpPermissionPolicyRank(acpPermissionPolicyYolo) {
		appliedRank = acpPermissionPolicyRank(acpPermissionPolicyYolo)
	}
	policyExceeded := allowedRank < appliedRank
	s.mu.Unlock()
	if policyExceeded {
		child.stop()
		return handoffTaskCancelled, "Permission settings changed before the prompt was sent."
	}
	outcome, err := child.hostPrompt(promptCtx, session, text)
	said := ""
	if outcome.message != "" {
		said = " What it had said:\n\n" + outcome.message
	}
	if isTimedOut() && !isStopped() {
		if err != nil {
			// The child ignored session/cancel past handoffTimeoutGrace; stop it
			// so it does not keep running in the background.
			child.stop()
		}
		return handoffTaskFailed, timeoutMessage(said)
	}
	if err != nil && isStopped() {
		if outcome.message == "" {
			return handoffTaskCancelled, "It was stopped before it answered."
		}
		return handoffTaskCancelled, "It was stopped." + said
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
