package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestWindowPromoteDemoteCapabilityAdvertised(t *testing.T) {
	if !slices.Contains(capabilities, windowPromoteDemoteCapability) {
		t.Fatalf("capabilities missing %q: %v", windowPromoteDemoteCapability, capabilities)
	}
}

func TestPromoteTargetAcpSessionID(t *testing.T) {
	const uuid = "11111111-1111-4111-8111-111111111111"
	if got := promoteTargetAcpSessionID("builtin:claude-agent-acp", "claude", uuid); got != uuid {
		t.Fatalf("native provider target = %q, want %q", got, uuid)
	}
}

func TestNormalizeAgentToolForDemote(t *testing.T) {
	cases := map[string]string{
		"claude":       "claude",
		"CLAUDE":       "claude",
		"codex":        "codex",
		"copilot":      "copilot",
		"cursor":       "cursor-agent",
		"cursor-agent": "cursor-agent",
		"opencode":     "opencode",
		"pi":           "pi",
		"muse":         "muse",
		"unknown-tool": "",
		"":             "",
	}
	for input, want := range cases {
		if got := normalizeAgentToolForDemote(input); got != want {
			t.Errorf("normalizeAgentToolForDemote(%q) = %q, want %q", input, got, want)
		}
	}
}

// A chat that cannot start must not cost the user the terminal it was to
// replace.
func TestPromoteWindowToAcpFailureKeepsTheAgentInItsWindow(t *testing.T) {
	setupAcpStartTest(t)
	dir := patientTempDir(t)
	name := "cursor-agent"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	program, err := os.ReadFile(executable)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, name), program, 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONKEYMUX_TEST_STAND_IN", "1")
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	originalStart := startAcpBridgeForPromote
	originalGOOS := acpRuntimeGOOS
	originalProbe := cursorAgentKeychainProbe
	t.Cleanup(func() {
		startAcpBridgeForPromote = originalStart
		acpRuntimeGOOS = originalGOOS
		cursorAgentKeychainProbe = originalProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")

	const sessionID = "11111111-1111-4111-8111-111111111111"
	promote := func(t *testing.T) (*muxServer, *muxWindow, error) {
		t.Helper()
		server := newMuxServer("promote-failure")
		t.Cleanup(server.close)
		agent := &muxWindow{
			id: "@2", index: 1, order: 2, name: "agent", cwd: dir, pinned: true,
			agentTool: "cursor-agent", agentToolConfirmed: true, foregroundCommand: "cursor-agent",
			agentSessionID: sessionID, agentSessionIdentityExact: true, lastActivity: time.Now(),
		}
		server.windows = []*muxWindow{
			{id: "@1", index: 0, order: 1, pinned: true, lastActivity: time.Now()},
			agent,
			{id: "@3", index: 2, order: 3, lastActivity: time.Now()},
		}
		server.nextID, server.nextWindowOrder = 3, 3
		server.activeID = agent.id
		_, _, _, _, err := server.promoteWindowToAcp(t.Context(), controlMessage{
			WindowID:   agent.id,
			ProviderID: cursorAgentAcpProviderID,
			Provider:   "Cursor",
			Command:    "cursor-agent acp",
			Cwd:        dir,
		})
		return server, agent, err
	}

	t.Run("locked keychain", func(t *testing.T) {
		acpRuntimeGOOS = "darwin"
		cursorAgentKeychainProbe = func(context.Context) int { return 36 }
		server, agent, err := promote(t)
		if !errors.Is(err, errCursorAgentKeychainLocked) {
			t.Fatalf("promote error = %v", err)
		}
		server.mu.Lock()
		defer server.mu.Unlock()
		if server.windowByIDLocked(agent.id) != agent || agent.closed || agent.closing || agent.restarting {
			t.Fatalf("the running agent lost its window: %+v", server.snapshotsLocked())
		}
	})

	t.Run("bridge start", func(t *testing.T) {
		acpRuntimeGOOS = "linux"
		startErr := errors.New("unable to start ACP provider")
		startAcpBridgeForPromote = func(
			context.Context, string, string, string, string, func(*acpBridge),
		) (*acpBridge, error) {
			return nil, startErr
		}
		server, agent, err := promote(t)
		if !errors.Is(err, startErr) {
			t.Fatalf("promote error = %v", err)
		}
		windows := server.snapshots()
		if len(windows) != 3 || windows[1].ID != agent.id {
			t.Fatalf("the agent lost its window: %+v", windows)
		}
		if w := windows[1]; w.AgentTool != "cursor-agent" || w.AgentSessionID != sessionID ||
			w.NativeAcpBridgeID != "" || !w.Active || !w.Pinned {
			t.Fatalf("the agent was not resumed in its window: %+v", w)
		}
	})
}

func TestAcpBridgeStopIfIdleRejectsBusyAndBlocksRaces(t *testing.T) {
	now := time.Unix(1700000000, 0)
	providerIn, providerPeer := net.Pipe()
	defer providerPeer.Close()
	defer providerIn.Close()
	b := &acpBridge{
		id:                   "bridge-idle-test",
		state:                "running",
		stdin:                providerIn,
		sessionID:            "session-parent",
		done:                 make(chan struct{}),
		clients:              map[string]*acpBridgeClient{},
		pendingRequests:      map[string]struct{}{},
		claimedRequests:      map[string]bool{},
		inFlightTurns:        map[string]struct{}{},
		inFlightAuthRequests: map[string]struct{}{},
		sessionSetupRequests: map[string]string{},
		sessionTitles:        map[string]string{"session-parent": "Parent", "session-fork": "Fork"},
		now:                  func() time.Time { return now },
	}

	callStop := func(sessionID string, taskInput *uint64) acpWireMessage {
		t.Helper()
		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer serverConn.Close()
			b.handleIdleStop(serverConn, sessionID, taskInput)
		}()
		reply, err := readAcpWireFrame(bufio.NewReader(clientConn))
		if err != nil {
			t.Fatalf("readAcpWireFrame: %v", err)
		}
		<-done
		return reply
	}

	callStopIfIdle := func(sessionID string) acpWireMessage {
		return callStop(sessionID, nil)
	}

	// An automatic stop must spare readers, even in a completely idle chat.
	b.taskTracked = true
	input := b.taskInput
	b.clients["reader"] = &acpBridgeClient{}
	if reply := callStop(b.sessionID, &input); reply.Type != "error" || b.state != "running" {
		t.Fatalf("stopped a chat with an attached reader: %+v", reply)
	}
	delete(b.clients, "reader")
	b.expectClient()
	if reply := callStop(b.sessionID, &input); reply.Type != "error" || b.state != "running" {
		t.Fatalf("stopped a chat awaiting a reader: %+v", reply)
	}

	// Unknown session is rejected without stopping.
	reply := callStopIfIdle("session-other")
	if reply.Type != "error" || !strings.Contains(reply.Error, "does not belong") {
		t.Fatalf("unknown session reply = %+v", reply)
	}

	// In-flight turn rejects idle stop.
	b.inFlightTurns["turn-1"] = struct{}{}
	reply = callStopIfIdle("session-parent")
	if reply.Type != "error" || !strings.Contains(reply.Error, "responding") {
		t.Fatalf("busy turn reply = %+v", reply)
	}
	delete(b.inFlightTurns, "turn-1")

	// Pending request rejects idle stop.
	b.pendingRequests["req-1"] = struct{}{}
	reply = callStopIfIdle("session-fork")
	if reply.Type != "error" || !strings.Contains(reply.Error, "in progress") {
		t.Fatalf("pending request reply = %+v", reply)
	}
	delete(b.pendingRequests, "req-1")

	// Queued shared messages reject idle stop.
	b.queues = map[string]*acpSessionQueue{
		"session-parent": {prompts: []*acpQueuedPrompt{{id: "q-1"}}},
	}
	reply = callStopIfIdle("session-parent")
	if reply.Type != "error" || !strings.Contains(reply.Error, "queued") {
		t.Fatalf("queued prompts reply = %+v", reply)
	}
	b.queues = nil

	// Idle stop succeeds for a known fork session and blocks further provider input.
	reply = callStopIfIdle("session-fork")
	if reply.Type != "stopping" {
		t.Fatalf("idle reply = %+v, want stopping", reply)
	}
	if err := b.queueProviderInput(json.RawMessage(`{"jsonrpc":"2.0"}`), make(chan error, 1)); err != errAcpProviderInputClosed {
		t.Fatalf("queueProviderInput after stop-if-idle = %v, want errAcpProviderInputClosed", err)
	}
}

func TestAttachClientClearOutputReplayForWindow(t *testing.T) {
	client := &attachClient{}
	client.markOutputReplay("@2", 42)
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("expected generation <= 42 to be suppressed before clear")
	}
	client.clearOutputReplayForWindow("@3")
	if !client.suppressesReplayedOutput("@2", 10) {
		t.Fatalf("clearing unrelated window @3 should not clear @2")
	}
	client.clearOutputReplayForWindow("@2")
	if client.suppressesReplayedOutput("@2", 1) {
		t.Fatalf("clearing @2 should allow generation 1 on replacement @2")
	}
}

func TestWriteAttachOutputIfActiveForWindowSkipsReplacedInstance(t *testing.T) {
	server := newMuxServer("stale-output-guard")
	oldWin := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	newWin := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	server.windows = []*muxWindow{newWin}
	server.activeID = "@1"

	attach := &recordingConn{}
	registerTestAttachClient(t, server, attach, "primary", server.width, server.height)

	// Stale output from oldWin must NOT be forwarded onto the replacement @1.
	server.writeAttachOutputIfActiveForWindow(
		oldWin,
		"@1",
		attach,
		[]byte("STALE"),
		[]byte("STALE"),
		[]byte("STALE"),
		nil,
		kittyClipboardDelivery{},
		^uint64(0),
		1,
	)
	// Output from the current newWin MUST be forwarded.
	server.writeAttachOutputIfActiveForWindow(
		newWin,
		"@1",
		attach,
		[]byte("FRESH"),
		[]byte("FRESH"),
		[]byte("FRESH"),
		nil,
		kittyClipboardDelivery{},
		^uint64(0),
		1,
	)

	waitForRecordedOutput(t, attach, "FRESH")
}
