//go:build darwin || linux

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func TestPromoteWindowToAcpPreservesWindowIDOrderPinAndCwd(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	workDir := filepath.Join(home, "project")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	claudePath, logPath := installFakeClaude(t, home, "1.0.0")

	start := stubBridgeForPromote(t, "/bin/sh", "-c", "sleep 60")

	server := newMuxServer("promote-inplace")
	t.Cleanup(server.close)

	w0, err := server.createWindow(createWindowOptions{name: "shell-0", cwd: home, command: "sleep 60", pinned: true})
	if err != nil {
		t.Fatalf("create w0: %v", err)
	}
	w1, err := server.createWindow(createWindowOptions{
		name:                      "claude",
		cwd:                       workDir,
		command:                   claudePath,
		pinned:                    true,
		agentTool:                 "claude",
		agentToolConfirmed:        true,
		agentSessionID:            promotedSessionID,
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
	waitForLog(t, logPath, "1.0.0|")

	promoteClaudeWindow(t, server, start, workDir, w0, w1, w2)
}

func TestPromoteWindowToAcpRejectsUnverifiedAndMismatchedProvider(t *testing.T) {
	home := t.TempDir()
	setTestHomeDir(t, home)
	t.Setenv("SHELL", "/bin/sh")

	claudePath, logPath := installFakeClaude(t, home, "1.0.0")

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
	waitForLog(t, logPath, "1.0.0|")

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

	workDir := filepath.Join(home, "repo")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		t.Fatal(err)
	}
	_, logPath := installFakeClaude(t, home, "2.0.0")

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

	waitForLog(t, logPath, "2.0.0|", "--resume "+parentSessionUUID)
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
