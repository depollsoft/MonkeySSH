//go:build darwin || linux

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPromoteWindowToAcpPreservesWindowIDOrderPinAndCwd(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	workDir := filepath.Join(home, "project")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	origStart := startAcpBridgeForPromote
	origArgs := nativeAcpWindowArguments
	origStop := stopNativeAcpBridgeForWindow
	t.Cleanup(func() {
		startAcpBridgeForPromote = origStart
		nativeAcpWindowArguments = origArgs
		stopNativeAcpBridgeForWindow = origStop
	})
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
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}
	stopNativeAcpBridgeForWindow = func(string) error { return nil }

	server := newMuxServer("promote-inplace")
	t.Cleanup(server.close)

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: "sleep 60", pinned: true})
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
	w2, err := server.createWindow(createWindowOptions{name: "shell-2", cwd: home, command: "sleep 60"})
	if err != nil {
		t.Fatalf("create w2: %v", err)
	}
	if err := server.selectWindow(w1.id); err != nil {
		t.Fatalf("select w1: %v", err)
	}
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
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
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "launch.log")
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "1.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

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
	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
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
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		t.Fatal(err)
	}
	workDir := filepath.Join(home, "repo")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(home, "demote.log")
	claudePath := filepath.Join(binDir, "claude")
	writeFakeClaudeBinary(t, claudePath, "2.0.0", logPath)
	t.Setenv("PATH", binDir+string(os.PathListSeparator)+os.Getenv("PATH"))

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

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: "sleep 60", pinned: true})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                "Claude Code",
		cwd:                 workDir,
		command:             "sleep 60",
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
	w2, err := server.createWindow(createWindowOptions{name: "shell-2", cwd: home, command: "sleep 60"})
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

	waitUntil(t, 5*time.Second, 20*time.Millisecond, func() bool {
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
	t.Setenv("SHELL", "/bin/sh")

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
		command:             "sleep 60",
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
