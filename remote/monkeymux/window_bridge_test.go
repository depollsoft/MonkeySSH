package main

import (
	"bufio"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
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

func setupWindowBridgeFakeClaudeEnv(t *testing.T, version string, logName string, workDirName string) (home, workDir, claudePath, logPath string) {
	t.Helper()
	home = t.TempDir()
	setTestHomeDir(t, home)
	configureWindowBridgeTestShell(t)

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if workDirName != "" {
		workDir = filepath.Join(home, workDirName)
		if err := os.MkdirAll(workDir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	logPath = filepath.Join(home, logName)
	claudePath = writeFakeClaudeForBridgeTest(t, binDir, version, logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))
	return home, workDir, claudePath, logPath
}

func TestPromoteWindowToAcpPreservesWindowIDOrderPinAndCwd(t *testing.T) {
	home, workDir, claudePath, logPath := setupWindowBridgeFakeClaudeEnv(t, "1.0.0", "launch.log", "project")

	origStart := startAcpBridgeForPromote
	origArgs := nativeAcpWindowArguments
	origStop := stopNativeAcpBridgeForWindow
	t.Cleanup(func() {
		startAcpBridgeForPromote = origStart
		nativeAcpWindowArguments = origArgs
		stopNativeAcpBridgeForWindow = origStop
	})
	stubBridgePromotePlatformHooks(t)

	const promotedBridgeID = "abcdef0123456789abcdef0123456789"
	reqCtx, cancelReq := context.WithCancel(context.Background())
	defer cancelReq()
	var startedProviderID, startedCwd string
	var startedBridge *acpBridge
	startAcpBridgeForPromote = func(
		startCtx context.Context,
		providerID string,
		provider string,
		_ string,
		cwd string,
		configure func(*acpBridge),
	) (*acpBridge, error) {
		cancelReq()
		if err := startCtx.Err(); err != nil {
			t.Errorf("startAcpBridgeForPromote context canceled by caller disconnect: %v", err)
		}
		startedProviderID = providerID
		startedCwd = cwd
		bridge := &acpBridge{
			id:         promotedBridgeID,
			providerID: providerID,
			provider:   provider,
			cwd:        cwd,
			state:      "running",
			servedDone: make(chan struct{}),
		}
		if configure != nil {
			configure(bridge)
		}
		startedBridge = bridge
		return bridge, nil
	}
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return bridgeTestNativeAcpArgs(), nil
	}
	stopNativeAcpBridgeForWindow = func(string) error { return nil }

	server := newMuxServer("promote-inplace")
	t.Cleanup(server.close)

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: bridgeTestSleepCommand(), pinned: true})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	const sessionUUID = "11111111-1111-4111-8111-111111111111"
	w1, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       workDir,
		command:                   claudePath,
		pinned:                    true,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            sessionUUID,
		agentSessionIdentityExact: true,
	})
	if err != nil {
		t.Fatalf("create w1: %v", err)
	}
	w2, err := server.createWindow(createWindowOptions{name: "shell-2", cwd: home, command: bridgeTestSleepCommand()})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}
	waitUntil(t, bridgeTestWaitTimeout(), 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		t.Fatalf("timed out waiting for fake claude to start")
	})

	promoted, bridgeID, tool, sessionID, err := server.promoteWindowToAcp(reqCtx, controlMessage{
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
	if bridgeID != promotedBridgeID || tool != "claude" || sessionID != sessionUUID {
		t.Fatalf("promoted metadata = (%q, %q, %q), want (%q, claude, %q)",
			bridgeID, tool, sessionID, promotedBridgeID, sessionUUID)
	}
	if startedProviderID != "builtin:claude-agent-acp" || startedCwd != workDir {
		t.Fatalf("bridge started with (%q, %q), want (builtin:claude-agent-acp, %q)",
			startedProviderID, startedCwd, workDir)
	}
	server.mu.Lock()
	_, trackedInProcess := server.inProcessBridges[promotedBridgeID]
	server.mu.Unlock()
	if !trackedInProcess {
		t.Fatalf("promoted bridge %q was not registered in server.inProcessBridges", promotedBridgeID)
	}
	if startedBridge == nil || startedBridge.resumeSessionID != sessionUUID {
		t.Fatalf("promoted bridge resumeSessionID = %q, want %q", startedBridge.resumeSessionID, sessionUUID)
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
	if snaps[1].NativeAcpSessionID != sessionUUID {
		t.Fatalf("promoted NativeAcpSessionID = %q, want %q", snaps[1].NativeAcpSessionID, sessionUUID)
	}
	if normalizedMetadataPath(snaps[1].CurrentPath) != normalizedMetadataPath(workDir) {
		t.Fatalf("promoted cwd = %q, want %q", snaps[1].CurrentPath, workDir)
	}
}

func TestPromoteWindowToAcpRejectsUnverifiedAndMismatchedProvider(t *testing.T) {
	home, _, claudePath, logPath := setupWindowBridgeFakeClaudeEnv(t, "1.0.0", "launch.log", "")

	server := newMuxServer("promote-guards")
	t.Cleanup(server.close)

	unverified, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       home,
		command:                   claudePath,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            "11111111-1111-4111-8111-111111111111",
		agentSessionIdentityExact: false,
	})
	if err != nil {
		t.Fatalf("create unverified window: %v", err)
	}
	waitUntil(t, bridgeTestWaitTimeout(), 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		return strings.Contains(string(data), "1.0.0|")
	}, func() {
		t.Fatalf("timed out waiting for fake claude")
	})

	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-unverified",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "exact") {
		t.Fatalf("expected unverified session identity error, got %v", err)
	}

	server.mu.Lock()
	unverified.agentSessionIdentityExact = true
	server.mu.Unlock()

	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-mismatch",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:codex-acp",
		Provider:   "Codex",
		Command:    "codex-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "does not match") {
		t.Fatalf("expected mismatched provider error, got %v", err)
	}

	// An already-claimed native ACP session must reject promotion and roll back
	// window flags without retiring the live terminal window.
	origClaim := claimAcpSessionStartForPromote
	t.Cleanup(func() { claimAcpSessionStartForPromote = origClaim })
	claimAcpSessionStartForPromote = func(_ context.Context, _ string, _ string, _ string) (*acpBridgeInfo, func(), error) {
		return &acpBridgeInfo{ID: "existing-bridge"}, func() {}, nil
	}
	if _, _, _, _, err := server.promoteWindowToAcp(context.Background(), controlMessage{
		ID:         "req-already-open",
		Type:       "promote_window_to_acp",
		WindowID:   unverified.id,
		ProviderID: "builtin:claude-agent-acp",
		Provider:   "Claude Code",
		Command:    "claude-agent-acp",
		Cwd:        home,
	}); err == nil || !strings.Contains(err.Error(), "already open") {
		t.Fatalf("expected already-open session error, got %v", err)
	}

	// Window must remain alive and intact after rejected promotions.
	server.mu.Lock()
	stillRestarting := unverified.restarting
	stillClosing := unverified.closing
	server.mu.Unlock()
	if stillRestarting || stillClosing {
		t.Fatalf("window flags not rolled back after claim conflict: restarting=%v closing=%v", stillRestarting, stillClosing)
	}
	if snaps := server.snapshots(); len(snaps) != 1 || snaps[0].ID != unverified.id || snaps[0].NativeAcpBridgeID != "" {
		t.Fatalf("window should remain intact terminal after rejected promote: %+v", snaps)
	}
}

func TestDemoteAcpWindowToTerminalPreservesWindowIDOrderPinAndCwd(t *testing.T) {
	home, workDir, _, logPath := setupWindowBridgeFakeClaudeEnv(t, "2.0.0", "demote.log", "repo")

	origStop := stopNativeAcpBridgeIfIdleForDemote
	t.Cleanup(func() { stopNativeAcpBridgeIfIdleForDemote = origStop })
	var stoppedBridge atomic.Value
	var stoppedSession atomic.Value
	stopNativeAcpBridgeIfIdleForDemote = func(id string, sessionID string) error {
		stoppedBridge.Store(id)
		stoppedSession.Store(sessionID)
		return nil
	}

	server := newMuxServer("demote-inplace")
	t.Cleanup(server.close)

	const bridgeID = "0123456789abcdef0123456789abcdef"
	const parentSessionUUID = "22222222-2222-4222-8222-222222222222"
	const forkSessionUUID = "33333333-3333-4333-8333-333333333333"

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: bridgeTestSleepCommand(), pinned: true})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 workDir,
		command:             bridgeTestSleepCommand(),
		pinned:              true,
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:claude-agent-acp",
	})
	if err != nil {
		t.Fatalf("create native window w1: %v", err)
	}
	// Simulate a forked bridge where the window's latest session is the fork,
	// while the user explicitly selects the parent session to demote.
	server.seedNativeAcpSessionID(w1.id, bridgeID, forkSessionUUID)
	w2, err := server.createWindow(createWindowOptions{name: "shell-2", cwd: home, command: bridgeTestSleepCommand()})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}

	demoted, err := server.demoteAcpWindowToTerminal(controlMessage{
		ID:             "req-demote",
		Type:           "demote_acp_window_to_terminal",
		WindowID:       w1.id,
		AgentSessionID: parentSessionUUID,
	})
	if err != nil {
		t.Fatalf("demoteAcpWindowToTerminal failed: %v", err)
	}
	if got, _ := stoppedBridge.Load().(string); got != bridgeID {
		t.Fatalf("stopped bridge = %q, want %q", got, bridgeID)
	}
	if got, _ := stoppedSession.Load().(string); got != parentSessionUUID {
		t.Fatalf("stopped session = %q, want %q", got, parentSessionUUID)
	}
	if demoted.id != w1.id {
		t.Fatalf("demoted window ID = %q, want preserved %q", demoted.id, w1.id)
	}

	snaps := server.snapshots()
	if len(snaps) != 3 {
		t.Fatalf("window count = %d, want 3", len(snaps))
	}
	if snaps[0].ID != w0.id || snaps[1].ID != w1.id || snaps[2].ID != w2.id {
		t.Fatalf("window order = [%s, %s, %s], want [%s, %s, %s]",
			snaps[0].ID, snaps[1].ID, snaps[2].ID, w0.id, w1.id, w2.id)
	}
	if !snaps[1].Pinned || !snaps[1].Active || snaps[1].Index != 1 {
		t.Fatalf("demoted snapshot = %+v, want pinned=true active=true index=1", snaps[1])
	}
	if snaps[1].NativeAcpBridgeID != "" || snaps[1].AgentTool != "claude" || snaps[1].AgentSessionID != parentSessionUUID || !snaps[1].AgentSessionIdentityExact {
		t.Fatalf("demoted agent snapshot = %+v", snaps[1])
	}

	waitUntil(t, bridgeTestWaitTimeout(), 20*time.Millisecond, func() bool {
		data, _ := os.ReadFile(logPath)
		text := string(data)
		return strings.Contains(text, "2.0.0|") && strings.Contains(text, "--resume "+parentSessionUUID)
	}, func() {
		data, _ := os.ReadFile(logPath)
		t.Fatalf("timed out waiting for demoted claude --resume; log=%q", string(data))
	})
}

func TestDemoteAcpWindowRejectsNonResumableAgentWithoutStoppingBridge(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	configureWindowBridgeTestShell(t)

	origStop := stopNativeAcpBridgeIfIdleForDemote
	t.Cleanup(func() { stopNativeAcpBridgeIfIdleForDemote = origStop })
	var stopCalls atomic.Int32
	stopNativeAcpBridgeIfIdleForDemote = func(string, string) error {
		stopCalls.Add(1)
		return nil
	}

	server := newMuxServer("demote-non-resumable")
	t.Cleanup(server.close)

	const bridgeID = "fedcba9876543210fedcba9876543210"
	win, err := server.createWindow(createWindowOptions{
		name:                "Hermes",
		cwd:                 home,
		command:             bridgeTestSleepCommand(),
		nativeAcpBridgeID:   bridgeID,
		nativeAcpProviderID: "builtin:hermes-acp",
	})
	if err != nil {
		t.Fatalf("create hermes native window: %v", err)
	}
	server.seedNativeAcpSessionID(win.id, bridgeID, "session-1")

	if _, err := server.demoteAcpWindowToTerminal(controlMessage{
		ID:       "req-demote-hermes",
		Type:     "demote_acp_window_to_terminal",
		WindowID: win.id,
	}); err == nil || !strings.Contains(err.Error(), "does not support resuming") {
		t.Fatalf("expected non-resumable error, got %v", err)
	}
	if stopCalls.Load() != 0 {
		t.Fatalf("bridge stop should not be called for non-resumable agent")
	}
	if snaps := server.snapshots(); len(snaps) != 1 || snaps[0].NativeAcpBridgeID != bridgeID {
		t.Fatalf("native ACP window should remain intact: %+v", snaps)
	}
}
