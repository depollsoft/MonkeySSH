//go:build !windows

package main

import (
	"encoding/json"
	"testing"
	"time"
)

func TestTaskStatusTerminal(t *testing.T) {
	server, socket := startOrchestratorTestServer(t, "task-terminal")
	window, err := server.createWindow(createWindowOptions{name: "primary", args: []string{"/bin/sh"}})
	if err != nil {
		t.Fatal(err)
	}
	client := newOrchestratorClient(socket, "task-terminal", window.id, window.envToken)
	for _, arg := range []string{
		`{}`, `{"status":"done"}`, `{"status":"settled"}`,
		`{"status":"settled","complete":true,"merged":true}`,
		`{"status":"settled","complete":true,"no_follow_up":true}`,
		`{"status":"settled","merged":true,"no_follow_up":true}`,
		`{"status":"watching","window":"active"}`, `{"status":"watching","workspace":"task-terminal"}`,
	} {
		if result := client.callTool(t.Context(), "report_task_status", json.RawMessage(arg)); !result.IsError {
			t.Errorf("accepted invalid report %s", arg)
		}
	}
	stale := newOrchestratorClient(socket, "task-terminal", window.id, "expired")
	if result := stale.callTool(t.Context(), "report_task_status", json.RawMessage(`{"status":"in_progress"}`)); !result.IsError {
		t.Fatal("fell back to a window number")
	}
	for _, status := range []string{"in_progress", "watching", "needs_input", "settled"} {
		req := map[string]any{"status": status}
		if status == "settled" {
			req["complete"], req["merged"], req["no_follow_up"] = true, true, true
		}
		callOrchestratorToolJSON(t, client, "report_task_status", req)
		got := server.snapshot(window)
		if got.TaskStatus != status || (got.SettledAt != 0) != (status == "settled") {
			t.Fatalf("bad task state %+v", got)
		}
	}
	listed := callOrchestratorToolJSON(t, client, "list_windows", map[string]any{})["windows"].([]any)[0].(map[string]any)
	if listed["taskStatus"] != "settled" || listed["status"] == "settled" {
		t.Fatalf("lost independent status: %+v", listed)
	}
	server.expireSettledTasks(time.Now().Add(4 * 24 * time.Hour))
	if len(server.snapshots()) != 1 {
		t.Fatal("expired a shell")
	}
	preflight, err := client.controlRoundTrip(t.Context(), "", controlMessage{Type: "orchestrator_status", WindowToken: window.envToken})
	if err != nil {
		t.Fatal(err)
	}
	if err := server.writeWindowInput(window.id, []byte("hello"), false); err != nil {
		t.Fatal(err)
	}
	if got := server.snapshot(window); got.TaskStatus != "" || got.SettledAt != 0 {
		t.Fatalf("typed input did not clear status: %+v", got)
	}
	_, err = client.controlRoundTrip(t.Context(), "", controlMessage{
		Type: "report_task_status", WindowToken: window.envToken, TaskInput: preflight.TaskInput,
		TaskReport: &taskReport{Status: "settled", Complete: true, Merged: true, NoFollowUp: true},
	})
	if err == nil || server.snapshot(window).TaskStatus != "" {
		t.Fatal("late report reinstated settlement after input")
	}
	callOrchestratorToolJSON(t, client, "report_task_status", map[string]any{"status": "in_progress"})
}

func TestTaskWakeDuringExpiryAndAfterNewReport(t *testing.T) {
	s := newMuxServer("wake")
	w := &muxWindow{id: "@1", nativeAcpBridgeID: "chat", closing: true, task: windowTask{Status: "settled"}}
	s.windows = []*muxWindow{w}
	wake := controlMessage{Type: "resume_task", BridgeID: "chat", TaskInput: 1}
	client := &controlClient{}
	s.handleTaskStatus(client, wake)
	if w.task.Status != "" {
		t.Fatal("prompt racing an idle stop was lost")
	}
	w.closing = false
	w.task = windowTask{Status: "watching", Input: 1}
	s.handleTaskStatus(client, wake)
	if w.task.Status != "watching" {
		t.Fatal("late wake undid a newer report")
	}
}

func TestPendingTaskCannotSettle(t *testing.T) {
	b := &acpBridge{}
	if b.taskPendingLocked() {
		t.Fatal("quiet bridge has pending work")
	}
	b.queues = map[string]*acpSessionQueue{"chat": {prompts: []*acpQueuedPrompt{{id: "next"}}}}
	if !b.taskPendingLocked() {
		t.Fatal("queued input didn't prevent settlement")
	}
	b.queues = nil
	b.orchestratorWatches = &orchestratorWatchState{watches: map[string]*orchestratorActiveWatch{"watch": {}}}
	if !b.taskPendingLocked() {
		t.Fatal("pending watch didn't prevent settlement")
	}
}

func TestFirstTaskReportCannotFollowAReplacement(t *testing.T) {
	original := foregroundProcessGroupForWindow
	t.Cleanup(func() { foregroundProcessGroupForWindow = original })
	foregroundProcessGroupForWindow = func(w *muxWindow) int { return w.foregroundPid }
	for _, change := range []string{"session", "process", "agent"} {
		t.Run(change, func(t *testing.T) {
			s := newMuxServer("replacement")
			w := &muxWindow{id: "@1", envToken: "token", command: "codex", agentSessionID: "one", foregroundPid: 9}
			s.windows = []*muxWindow{w}
			token := s.terminalTaskInput(w.envToken)
			if token == 0 {
				t.Fatal("missing input generation")
			}
			req := controlMessage{
				Type: "report_task_status", Orchestrator: true, WindowToken: w.envToken, TaskInput: token,
				TaskReport: &taskReport{Status: "settled", Complete: true, Merged: true, NoFollowUp: true},
			}
			switch change {
			case "session":
				w.agentSessionID = "two"
			case "process":
				w.foregroundPid++
			case "agent":
				w.command = "claude"
			}
			s.handleTaskStatus(&controlClient{}, req)
			if w.task.Status != "" {
				t.Fatalf("replacement inherited %s", w.task.Status)
			}
			req.TaskInput = s.terminalTaskInput(w.envToken)
			if req.TaskInput == token {
				t.Fatal("replacement reused old generation")
			}
			s.handleTaskStatus(&controlClient{}, req)
			if w.task.Status != "settled" {
				t.Fatal("replacement's own report rejected")
			}
		})
	}
}

func TestSettledTerminalExpiry(t *testing.T) {
	original := foregroundProcessGroupForWindow
	t.Cleanup(func() { foregroundProcessGroupForWindow = original })
	foregroundProcessGroupForWindow = func(w *muxWindow) int { return w.foregroundPid }
	s := newMuxServer("expiry")
	now := time.Now()
	task := windowTask{Status: "settled", SessionID: "abc", SettledAt: now.Add(-settledRetention).Unix(), processGroup: 9, agentTool: "codex"}
	w := &muxWindow{id: "@1", command: "codex", agentSessionID: "abc", foregroundPid: 9, task: task}
	s.windows = []*muxWindow{w, {id: "@2", command: "zsh"}}
	w.lastActivity = now
	s.expireSettledTasks(now)
	if w.closed {
		t.Fatal("expired a busy window")
	}
	w.lastActivity = time.Time{}
	w.foregroundPid = 10
	s.expireSettledTasks(now)
	if w.closed {
		t.Fatal("expired a replacement process")
	}
	w.foregroundPid = 9
	w.task = windowTask{Status: "watching"}
	s.closeWindowIfCurrent(w.id, false, &taskExpiry{w, task, now})
	if w.closed {
		t.Fatal("expired a resumed conversation")
	}
	w.task = task
	s.expireSettledTasks(now)
	if !w.closed {
		t.Fatal("settled terminal still open")
	}
}

func TestTaskExecInPlace(t *testing.T) {
	w := &muxWindow{command: "codex", foregroundPid: 9, foregroundCommandPid: 9,
		taskInput: 7, task: windowTask{Status: "settled", processGroup: 9, agentTool: "codex"}}
	w.noteForegroundCommandLocked(9, "codex")
	if w.task.Status != "settled" || w.taskInput != 7 {
		t.Fatal("ordinary refresh dropped task")
	}
	w.noteForegroundCommandLocked(9, "claude")
	if w.task.Status != "" || w.taskInput != 0 {
		t.Fatal("agent replacing Codex in the same process inherited its report")
	}
}

func TestTaskExpiryProgramStatusPrecedence(t *testing.T) {
	original := foregroundProcessGroupForWindow
	t.Cleanup(func() { foregroundProcessGroupForWindow = original })
	foregroundProcessGroupForWindow = func(w *muxWindow) int { return w.foregroundPid }
	s := newMuxServer("expiry")
	task := windowTask{Status: "settled", SessionID: "abc", processGroup: 9, agentTool: "codex"}
	w := &muxWindow{id: "@1", command: "codex", agentSessionID: "abc", foregroundPid: 9, task: task,
		terminalProgress: &terminalProgressSnapshot{}}
	s.windows = []*muxWindow{w, {id: "@2"}}
	e := taskExpiry{w, task, time.Now()}
	if e.matchesLocked(s, w) {
		t.Fatal("ongoing progress must prevent expiry")
	}
	for _, status := range []string{"working", "blocked", "error", "done", "idle"} {
		w.programStatus = map[string]*programStatusRecord{"test": {state: status}}
		if e.matchesLocked(s, w) != (status == "done" || status == "idle") {
			t.Errorf("stale progress took precedence over %s", status)
		}
	}
	w.programStatus = nil
	w.programStatusReporter = &programStatusReporter{}
	if !e.matchesLocked(s, w) {
		t.Fatal("reporter did not supersede stale progress")
	}
}
