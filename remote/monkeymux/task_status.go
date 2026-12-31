package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"time"
)

const settledRetention = 72 * time.Hour

// This is the agent's assessment of the whole assignment. An idle process,
// completed turn or program status of "done" never implies settlement.
type taskReport struct {
	Status     string `json:"status"`
	Complete   bool   `json:"complete,omitempty"`
	Merged     bool   `json:"merged,omitempty"`
	NoFollowUp bool   `json:"no_follow_up,omitempty"`
}

func (r taskReport) validate() error {
	switch r.Status {
	case "in_progress", "watching", "needs_input":
		return nil
	case "settled":
		if r.Complete && r.Merged && r.NoFollowUp {
			return nil
		}
		return errors.New("settled requires complete, merged and no_follow_up all true")
	default:
		return errors.New("status must be in_progress, watching, needs_input or settled")
	}
}

type windowTask struct {
	Status    string `json:"status"`
	SettledAt int64  `json:"settledAt,omitempty"`
	SessionID string `json:"sessionId,omitempty"`
	Input     uint64 `json:"input,omitempty"`
	// A terminal can return to its shell or start a different agent.
	processGroup int
	agentTool    string
	// Bounded by mouseReportPrefixLen. Kept only until the next input.
	inputPrefix string
	// The wheel timer for this prefix, even if the mouse mode changes.
	inputFlushGen int
}

func (c *orchestratorClient) toolReportTaskStatus(ctx context.Context, raw json.RawMessage, taskInput uint64) orchestratorToolOutcome {
	var report taskReport
	if json.Unmarshal(raw, &report) != nil {
		return orchestratorErrorOutcome("invalid task status")
	}
	if err := report.validate(); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	// Never fall back to an active window or a reusable window number.
	req := controlMessage{Type: "report_task_status", TaskReport: &report}
	if c.bridgeID != "" {
		data, err := acpBridgeOrchestratorCall(ctx, c.bridgeID, "task-context",
			taskContextRequest{Scope: c.sessionScope, Settling: report.Status == "settled"}, 5*time.Second)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		var current taskContext
		if json.Unmarshal(data, &current) != nil || current.SessionID == "" {
			return orchestratorErrorOutcome("missing ACP task context")
		}
		req.BridgeID, req.AgentSessionID, req.TaskInput = c.bridgeID, current.SessionID, current.Input
	} else if c.windowToken != "" {
		req.WindowToken, req.TaskInput = c.windowToken, taskInput
	} else {
		return orchestratorErrorOutcome("report_task_status requires a MonkeyMux agent window")
	}
	resp, err := c.controlRoundTrip(ctx, "", req)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if resp.Window == nil || resp.Window.TaskStatus != report.Status {
		return orchestratorErrorOutcome("task status was not applied")
	}
	return orchestratorJSONOutcome(map[string]any{"window": resp.Window.ID, "taskStatus": report.Status})
}

// A window token identifies a terminal, which can outlive its agent.
// Remember the owner from the start of the first report, before there is
// any visible status. A replacement must obtain its own generation.
func (s *muxServer) terminalTaskInput(token string) uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, w := range s.windows {
		if w.closed || w.closing || w.nativeAcpBridgeID != "" || w.envToken != token {
			continue
		}
		group := w.foregroundProcessGroupLocked()
		if w.taskInput != 0 && !w.task.belongsToTerminalLocked(w, group) {
			s.resumeTaskLocked(w)
		}
		if w.taskInput == 0 {
			s.nextTerminalTaskInput++
			w.taskInput = s.nextTerminalTaskInput
			w.task = windowTask{SessionID: w.agentSessionID, processGroup: group, agentTool: w.liveAgentToolForRestartLocked()}
		}
		return w.taskInput
	}
	return 0
}

func (task windowTask) belongsToTerminalLocked(w *muxWindow, group int) bool {
	return task.SessionID == w.agentSessionID && task.processGroup == group &&
		task.agentTool == w.liveAgentToolForRestartLocked()
}

func (s *muxServer) handleTaskStatus(client *controlClient, request controlMessage) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, w := range s.windows {
		// While an idle stop is pending, a prompt can still win the
		// bridge lock. Its wake must survive the rejected stop.
		if w.closed || s.closed || (w.closing && request.Type != "resume_task") {
			continue
		}
		if request.BridgeID != "" {
			if w.nativeAcpBridgeID != request.BridgeID {
				continue
			}
		} else if w.nativeAcpBridgeID != "" || request.WindowToken == "" || w.envToken != request.WindowToken {
			continue
		}
		if request.Type == "resume_task" {
			if request.BridgeID != "" && request.TaskInput > w.taskInput {
				w.taskInput = request.TaskInput
				s.resumeTaskLocked(w)
			}
			client.send(controlResponse{ID: request.ID, Type: "task_resumed", Status: "ok"})
			return
		}
		if !request.Orchestrator || w.orchestratorMcpDisabled || request.TaskReport == nil {
			client.sendError(request, errOrchestratorSessionOff)
			return
		}
		if err := request.TaskReport.validate(); err != nil {
			client.sendError(request, err)
			return
		}
		task := windowTask{Status: request.TaskReport.Status}
		if request.BridgeID != "" {
			if request.AgentSessionID == "" || (w.nativeAcpSessionID != "" && w.nativeAcpSessionID != request.AgentSessionID) ||
				request.TaskInput < w.taskInput {
				client.sendError(request, errors.New("the conversation has changed"))
				return
			}
			w.taskInput = request.TaskInput
			task.SessionID, task.Input = request.AgentSessionID, request.TaskInput
		} else {
			if request.TaskInput == 0 || request.TaskInput != w.taskInput {
				client.sendError(request, errors.New("terminal input superseded the report"))
				return
			}
			if !w.task.belongsToTerminalLocked(w, w.foregroundProcessGroupLocked()) {
				s.resumeTaskLocked(w)
				client.sendError(request, errors.New("the terminal agent has changed"))
				return
			}
			// Keep the verified owner and any still ambiguous Escape.
			task = w.task
			task.Status, task.SettledAt = request.TaskReport.Status, 0
		}
		if task.Status == "settled" {
			task.SettledAt = time.Now().Unix()
			if w.task.Status == "settled" && w.task.Input == task.Input {
				task.SettledAt = w.task.SettledAt
			}
		}
		if w.task != task {
			w.task = task
			s.broadcastLocked(s.windowUpdatedLocked(w))
		}
		client.send(controlResponse{ID: request.ID, Type: "task_status_reported", Status: "ok", Window: ptrWindowSnapshot(s.snapshotLocked(w))})
		return
	}
	client.sendError(request, errors.New("calling conversation no longer open"))
}

func (s *muxServer) resumeTaskLocked(w *muxWindow) {
	if w.nativeAcpBridgeID == "" {
		w.taskInput = 0
	}
	reported := w.task.Status != ""
	w.task = windowTask{}
	if reported {
		s.broadcastLocked(s.windowUpdatedLocked(w))
	}
}

// Looking at a terminal, including a focus nudge or mouse scroll, isn't work.
// The input stream may split a focus or mouse report across writes, even
// when wheel acceleration is off. Classify it without delaying delivery.
func (t *windowTask) inputResumes(data []byte, utf8Mouse bool) bool {
	if t.inputPrefix != "" {
		data = append([]byte(t.inputPrefix), data...)
		t.inputPrefix = ""
		t.inputFlushGen = 0
	}
	for len(data) > 0 {
		if len(data) >= 3 && data[0] == '\x1b' && data[1] == '[' && (data[2] == 'I' || data[2] == 'O') {
			data = data[3:]
			continue
		}
		if mouseReportPrefixLen(data, true, utf8Mouse) > 0 {
			t.inputPrefix = string(data)
			return false
		}
		// Scrolling in any direction is passive, with or without modifiers.
		n, _, button := mouseReport(data, true, utf8Mouse)
		base := button &^ (4 | 8 | 16)
		if n == 0 || base < 64 || base > 67 {
			return true
		}
		data = data[n:]
	}
	return false
}

type taskContextRequest struct {
	Scope    string `json:"scope"`
	Settling bool   `json:"settling"`
}

type taskContext struct {
	SessionID string `json:"sessionId"`
	Input     uint64 `json:"input"`
}

func (b *acpBridge) handleTaskContext(conn net.Conn, message acpWireMessage) {
	reply := acpWireMessage{Version: acpBridgeProtocolVersion, Type: "error"}
	defer func() { _ = writeAcpWireFrame(conn, reply) }()
	if err := b.orchestratorAccess(); err != nil {
		reply.Error = err.Error()
		return
	}
	var req taskContextRequest
	if json.Unmarshal(message.Data, &req) != nil {
		reply.Error = "invalid task context"
		return
	}
	session, ok := b.orchestratorScopeSessionID(req.Scope)
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.sessionID == "" || b.state != "running" || (req.Scope != "" && (!ok || session != b.sessionID)) || len(b.openSessions) > 1 {
		reply.Error = "task status requires one current ACP conversation"
		return
	}
	if req.Settling && b.taskPendingLocked() {
		reply.Error = "the conversation still has pending work or requests"
		return
	}
	b.taskTracked = true
	reply.Type = "task-context"
	reply.Data, _ = json.Marshal(taskContext{b.sessionID, b.taskInput})
}

// The reporting turn itself may still be finishing. Expiry additionally
// requires the bridge's atomic idle check, including turns and provider I/O.
func (b *acpBridge) taskPendingLocked() bool {
	b.background.pruneExpired(b.clock())
	if len(b.background.commands) != 0 || len(b.background.watches) != 0 {
		return true
	}
	pending := b.push.pendingAttentionLocked(b.pendingRequests)
	if pending.permission > 0 || pending.input > 0 || b.activeSubagentCountLocked(b.clock()) > 0 {
		return true
	}
	for _, queue := range b.queues {
		if queue != nil && len(queue.prompts) != 0 {
			return true
		}
	}
	if watches := b.orchestratorWatches; watches != nil {
		watches.mu.Lock()
		defer watches.mu.Unlock()
		return len(watches.watches) > 0
	}
	return false
}

// A native bridge can outlive its original mux server. Notify the current
// owner over the workspace socket only on the first input after a report.
// The input counter orders a delayed wake against a later report, and keeps
// even a lost wake from letting the server retire a resumed conversation.
func (b *acpBridge) resumeTaskLocked() {
	if !b.taskTracked {
		return
	}
	b.taskTracked = false
	b.taskInput++
	session, socket := b.muxSession, b.muxSocket
	req := controlMessage{Type: "resume_task", BridgeID: b.id, TaskInput: b.taskInput}
	go func() {
		// During a helper upgrade the bridge survives a brief gap between
		// workspace listeners. A retry cannot undo a newer report.
		for _, delay := range []time.Duration{0, 250 * time.Millisecond, time.Second, 3 * time.Second} {
			time.Sleep(delay)
			if notifyTaskResumed(socket, session, req) == nil {
				return
			}
		}
	}()
}

func notifyTaskResumed(socket, session string, req controlMessage) error {
	conn, err := net.DialTimeout("unix", socket, socketTimeout)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(socketTimeout))
	enc, dec, _, err := handshakeControlClient(conn, session)
	if err != nil {
		return err
	}
	_, err = sendControlRequest(enc, dec, req, "resume task")
	return err
}

// The new server owns the socket before restoring windows. A prompt
// between snapshot and takeover could have woken only the outgoing server.
// Check the surviving bridge within the shared restoration budget, and
// prefer a visible conversation if the bridge cannot confirm the snapshot.
func (state restoreWindowState) restoredNativeTask(ctx context.Context) windowTask {
	task := state.NativeTask
	if !isNativeAcpRestoreWindow(state) {
		return windowTask{}
	}
	info, err := acpBridgeStatusContext(ctx, state.NativeAcpBridgeID)
	if err != nil || info.ID != state.NativeAcpBridgeID || info.State != "running" {
		return windowTask{Input: task.Input}
	}
	// Even an empty snapshot can predate the first report and its wake.
	if task.Status == "" || info.SessionID != task.SessionID || !info.TaskTracked || info.TaskInput != task.Input {
		return windowTask{Input: max(task.Input, info.TaskInput)}
	}
	return task
}

type taskExpiry struct {
	window *muxWindow
	task   windowTask
	now    time.Time
}

func (e taskExpiry) matchesLocked(s *muxServer, w *muxWindow) bool {
	if s.closed || w != e.window || w.task != e.task || s.windowPotentiallyVisibleLocked(w) {
		return false
	}
	if w.nativeAcpBridgeID != "" {
		return w.nativeAcpSessionID == e.task.SessionID
	}
	// Never retire a replacement process, an interactive shell or a busy
	// terminal merely because the previous agent said it was done.
	if w.interactiveShell || !w.agentResumableLocked() || e.task.processGroup <= 0 ||
		!e.task.belongsToTerminalLocked(w, w.foregroundProcessGroupLocked()) ||
		e.now.Sub(w.lastActivity) < 5*time.Minute {
		return false
	}
	status := w.programStatusSummaryLocked().state
	if status != "" {
		return status == "idle" || status == "done"
	}
	// A program reporting OSC 7501 owns status even between records.
	return w.programStatusReporter != nil || w.terminalProgress == nil
}

func (s *muxServer) expireSettledTasks(now time.Time) {
	var due []taskExpiry
	s.mu.Lock()
	for _, w := range s.windows {
		if !w.closed && !w.closing && w.task.Status == "settled" && w.task.SettledAt > 0 &&
			now.Unix()-w.task.SettledAt >= int64(settledRetention/time.Second) {
			due = append(due, taskExpiry{w, w.task, now})
		}
	}
	s.mu.Unlock()
	// An outgoing server may still host the native bridges. Only the
	// current owner receives reports and knows which ones remain settled.
	if len(due) > 0 && s.newerServerPID() != 0 {
		return
	}
	for _, expiry := range due {
		if shutdown, err := s.closeWindowIfCurrent(expiry.window.id, false, &expiry); err == nil && shutdown {
			s.closeIfIdle()
		}
	}
}

func stopSettledChat(id string, task windowTask) (string, bool, error) {
	socket, err := acpSocketPath(id)
	if err != nil {
		return "", false, err
	}
	err = requestIdleStop(id, task.SessionID, &task.Input)
	return socket, err == nil, err
}
