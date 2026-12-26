package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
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

	callStopIfIdle := func(sessionID string) acpWireMessage {
		t.Helper()
		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer serverConn.Close()
			b.handleStopIfIdleCommand(serverConn, sessionID)
		}()
		reply, err := readAcpWireFrame(bufio.NewReader(clientConn))
		if err != nil {
			t.Fatalf("readAcpWireFrame: %v", err)
		}
		<-done
		return reply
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

// A refusal ends the stop at once, and a bridge that lacks the command is left
// running. One that hangs up because it is just stopping counts as stopped.
func TestStopAcpBridgeIfIdleHandlesTheBridgesAnswer(t *testing.T) {
	setupAcpStartTest(t)
	// A slow answer must not look like a hangup on a busy machine.
	previousTimeout := acpRequestTimeout
	acpRequestTimeout = 10 * time.Second
	t.Cleanup(func() { acpRequestTimeout = previousTimeout })
	for _, tc := range []struct{ answer, want string }{
		{answer: "native ACP chat is responding", want: "native ACP chat is responding"},
		{answer: "unknown ACP bridge command", want: "older MonkeyMux bridge"},
		{answer: "", want: ""},
	} {
		id, err := newAcpBridgeID()
		if err != nil {
			t.Fatal(err)
		}
		socket, err := acpSocketPath(id)
		if err != nil {
			t.Fatal(err)
		}
		listener, err := net.Listen("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		asked := make(chan int)
		go func() {
			count := 0
			for {
				conn, err := listener.Accept()
				if err != nil {
					asked <- count
					return
				}
				count++
				_, _ = readAcpWireFrame(bufio.NewReader(conn))
				if tc.answer == "" {
					_ = listener.Close()
				} else {
					_ = writeAcpWireFrame(conn, acpWireMessage{Version: acpBridgeProtocolVersion, Type: "error", Error: tc.answer})
				}
				_ = conn.Close()
			}
		}()
		err = requestAcpBridgeStopIfIdleAndWait(id, "session-parent")
		_ = listener.Close()
		if count := <-asked; count != 1 {
			t.Errorf("answer %q: asked %d times, want once", tc.answer, count)
		}
		if got := fmt.Sprint(err); (err == nil) != (tc.want == "") || !strings.Contains(got, tc.want) {
			t.Errorf("answer %q: stop = %v, want %q", tc.answer, err, tc.want)
		}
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

const (
	promotedBridgeID  = "abcdef0123456789abcdef0123456789"
	promotedSessionID = "11111111-1111-4111-8111-111111111111"
)

// promotedBridgeStart records the bridge that a promotion started.
type promotedBridgeStart struct {
	// requestCtx ends as the bridge starts, as when the caller disconnects.
	requestCtx context.Context

	providerID string
	cwd        string
	bridge     *acpBridge
}

// stubBridgeForPromote makes a promotion start a fake bridge and run
// windowArgs in the promoted window.
func stubBridgeForPromote(t testing.TB, windowArgs ...string) *promotedBridgeStart {
	t.Helper()
	origStart := startAcpBridgeForPromote
	origArgs := nativeAcpWindowArguments
	origStop := stopNativeAcpBridgeForWindow
	t.Cleanup(func() {
		startAcpBridgeForPromote = origStart
		nativeAcpWindowArguments = origArgs
		stopNativeAcpBridgeForWindow = origStop
	})
	requestCtx, cancelRequest := context.WithCancel(context.Background())
	t.Cleanup(cancelRequest)
	start := &promotedBridgeStart{requestCtx: requestCtx}
	startAcpBridgeForPromote = func(
		startCtx context.Context,
		providerID string,
		provider string,
		_ string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		cancelRequest()
		if err := startCtx.Err(); err != nil {
			t.Errorf("startAcpBridgeForPromote context canceled by caller disconnect: %v", err)
		}
		start.providerID = providerID
		start.cwd = cwd
		start.bridge = &acpBridge{
			id:         promotedBridgeID,
			providerID: providerID,
			provider:   provider,
			cwd:        cwd,
			state:      "running",
			servedDone: make(chan struct{}),
		}
		if configure != nil {
			configure(start.bridge)
		}
		return start.bridge, nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) { return windowArgs, nil }
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	return start
}

// promoteClaudeWindow promotes w1, the pinned and active Claude window between
// w0 and w2, and checks that the native window keeps its ID, place, pin,
// session and directory.
func promoteClaudeWindow(
	t testing.TB, server *muxServer, start *promotedBridgeStart, workDir string, w0, w1, w2 *muxWindow,
) {
	t.Helper()
	promoted, bridgeID, tool, sessionID, err := server.promoteWindowToAcp(start.requestCtx, controlMessage{
		ID:         "req-promote",
		Type:       "promote_window_to_acp",
		WindowID:   w1.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        workDir,
	})
	if err != nil {
		t.Fatalf("promoteWindowToAcp failed: %v", err)
	}
	if promoted.id != w1.id {
		t.Fatalf("promoted window ID = %q, want preserved %q", promoted.id, w1.id)
	}
	if bridgeID != promotedBridgeID || tool != "claude" || sessionID != promotedSessionID {
		t.Fatalf("promoted metadata = (%q, %q, %q), want (%q, claude, %q)",
			bridgeID, tool, sessionID, promotedBridgeID, promotedSessionID)
	}
	if start.providerID != "builtin:claude-agent-acp" || start.cwd != workDir {
		t.Fatalf("bridge started with (%q, %q), want (builtin:claude-agent-acp, %q)",
			start.providerID, start.cwd, workDir)
	}
	server.mu.Lock()
	_, trackedInProcess := server.inProcessBridges[promotedBridgeID]
	server.mu.Unlock()
	if !trackedInProcess {
		t.Fatalf("promoted bridge %q was not registered in server.inProcessBridges", promotedBridgeID)
	}
	if start.bridge == nil || start.bridge.resumeSessionID != promotedSessionID {
		t.Fatalf("promoted bridge resumeSessionID = %q, want %q", start.bridge.resumeSessionID, promotedSessionID)
	}

	// Give the old process exit goroutine time to run and confirm it does NOT
	// close the replacement window sharing the same @N ID.
	time.Sleep(150 * time.Millisecond)

	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].ID != w0.id || snaps[1].ID != w1.id || snaps[2].ID != w2.id {
		t.Fatalf("window order = [%s, %s, %s], want [%s, %s, %s]",
			snaps[0].ID, snaps[1].ID, snaps[2].ID, w0.id, w1.id, w2.id)
	}
	if !snaps[1].Pinned || !snaps[1].Active || snaps[1].Index != 1 {
		t.Fatalf("promoted snapshot = %+v, want pinned=true active=true index=1", snaps[1])
	}
	if snaps[1].NativeAcpBridgeID != promotedBridgeID || snaps[1].NativeAcpProviderID != "builtin:claude-agent-acp" {
		t.Fatalf("promoted ACP fields = (%q, %q)", snaps[1].NativeAcpBridgeID, snaps[1].NativeAcpProviderID)
	}
	if snaps[1].NativeAcpSessionID != promotedSessionID {
		t.Fatalf("promoted NativeAcpSessionID = %q, want %q", snaps[1].NativeAcpSessionID, promotedSessionID)
	}
	if normalizedMetadataPath(snaps[1].CurrentPath) != normalizedMetadataPath(workDir) {
		t.Fatalf("promoted cwd = %q, want %q", snaps[1].CurrentPath, workDir)
	}
}
