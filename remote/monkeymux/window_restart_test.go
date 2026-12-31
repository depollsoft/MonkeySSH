package main

import (
	"context"
	"errors"
	"slices"
	"testing"
	"time"
)

func TestReplaceAcpBridgeWindowKeepsTheChatWindow(t *testing.T) {
	setupAcpStartTest(t)
	originalStop := stopNativeAcpBridgeForWindow
	originalStart := startAcpBridgeForReplace
	originalArgs := nativeAcpWindowArguments
	originalGOOS := acpRuntimeGOOS
	originalProbe := cursorAgentKeychainProbe
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = originalStop
		startAcpBridgeForReplace = originalStart
		nativeAcpWindowArguments = originalArgs
		acpRuntimeGOOS = originalGOOS
		cursorAgentKeychainProbe = originalProbe
	})
	t.Setenv("CURSOR_API_KEY", "")
	t.Setenv("AGENT_CLI_CREDENTIAL_STORE", "")
	// The test binary cannot run "acp wait". Keep a shell in the window.
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, nil }

	const (
		oldBridgeID = "0123456789abcdef0123456789abcdef"
		newBridgeID = "fedcba9876543210fedcba9876543210"
		sessionID   = "session-1"
	)
	replace := func(t *testing.T, ctx context.Context) (*muxServer, *muxWindow, error) {
		t.Helper()
		server := newMuxServer("replace")
		t.Cleanup(server.close)
		chat := &muxWindow{
			id: "@1", order: 1, name: "Chat", lastActivity: time.Now(),
			nativeAcpBridgeID: oldBridgeID, nativeAcpProviderID: cursorAgentAcpProviderID,
		}
		server.windows = []*muxWindow{chat}
		server.nextID, server.nextWindowOrder = 1, 1
		server.activeID = chat.id
		_, err := (&controlClient{}).replaceAcpBridgeWindow(ctx, server, controlMessage{
			ReplaceBridgeID: oldBridgeID,
			ResumeSessionID: sessionID,
			ProviderID:      cursorAgentAcpProviderID,
			Provider:        "Cursor",
			Command:         "cursor-agent acp",
			Cwd:             ".",
		})
		return server, chat, err
	}

	t.Run("client gone", func(t *testing.T) {
		acpRuntimeGOOS = "linux"
		ctx, disconnect := context.WithCancel(t.Context())
		stopNativeAcpBridgeForWindow = func(string) error {
			disconnect()
			return nil
		}
		startAcpBridgeForReplace = func(
			ctx context.Context, _, _, _, _ string, _ func(*acpBridge),
		) (*acpBridge, error) {
			if ctx.Err() != nil {
				return nil, errors.New("ACP bridge did not start")
			}
			return &acpBridge{id: newBridgeID}, nil
		}
		server, _, err := replace(t, ctx)
		if err != nil {
			t.Fatalf("restart failed after its client had gone: %v", err)
		}
		windows := server.snapshots()
		if len(windows) != 1 || windows[0].NativeAcpBridgeID != newBridgeID {
			t.Fatalf("the chat lost its window: %+v", windows)
		}
		if got := windows[0].NativeAcpSessionID; got != sessionID {
			t.Fatalf("window names session %q, want %q", got, sessionID)
		}
	})

	t.Run("locked keychain", func(t *testing.T) {
		acpRuntimeGOOS = "darwin"
		cursorAgentKeychainProbe = func(context.Context) int { return 36 }
		stopped := false
		stopNativeAcpBridgeForWindow = func(string) error {
			stopped = true
			return nil
		}
		server, chat, err := replace(t, t.Context())
		if !errors.Is(err, errCursorAgentKeychainLocked) || stopped {
			t.Fatalf("restart error = %v, running agent stopped = %v", err, stopped)
		}
		server.mu.Lock()
		defer server.mu.Unlock()
		if server.windowByIDLocked(chat.id) != chat || chat.closed || chat.closing || chat.restarting {
			t.Fatalf("the chat lost its window: %+v", server.snapshotsLocked())
		}
	})
}

func TestReplaceAcpBridgeWindowCrossProviderArtifacts(t *testing.T) {
	setupAcpStartTest(t)
	originalStop := stopNativeAcpBridgeForWindow
	originalStart := startAcpBridgeForReplace
	originalArgs := nativeAcpWindowArguments
	t.Cleanup(func() {
		stopNativeAcpBridgeForWindow = originalStop
		startAcpBridgeForReplace = originalStart
		nativeAcpWindowArguments = originalArgs
	})
	const oldBridge = "0123456789abcdef0123456789abcdef"
	const newBridge = "fedcba9876543210fedcba9876543210"
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	nativeAcpWindowArguments = func(string) ([]string, error) { return nil, nil }
	startAcpBridgeForReplace = func(
		context.Context, string, string, string, string, func(*acpBridge),
	) (*acpBridge, error) {
		return &acpBridge{id: newBridge}, nil
	}

	artifacts := func(sessionID string) []windowLinkedArtifact {
		return []windowLinkedArtifact{
			{Kind: "issue", URL: "https://github.com/example/repo/issues/3", Title: "Bug", Pinned: true, Order: 1, SessionID: sessionID},
			{Kind: "pull_request", URL: "https://github.com/example/repo/pull/7", Status: "open", Pinned: true, Order: 2, SessionID: sessionID},
			{Kind: "file", Path: "/project/plan.md", Status: "ready", Order: 3, SessionID: sessionID},
		}
	}
	replace := func(t *testing.T, resumeID string) *muxServer {
		t.Helper()
		server := newMuxServer("handoff-artifacts")
		t.Cleanup(server.close)
		server.windows = []*muxWindow{{
			id: "@1", order: 1, name: "Chat", lastActivity: time.Now(),
			nativeAcpBridgeID: oldBridge, nativeAcpProviderID: "builtin:claude-agent-acp",
			nativeAcpSessionID: "source", linkedArtifacts: artifacts("source"),
		}}
		server.nextID, server.nextWindowOrder = 1, 1
		server.activeID = "@1"
		handled, err := (&controlClient{}).replaceAcpBridgeWindow(t.Context(), server, controlMessage{
			ReplaceBridgeID: oldBridge, ResumeSessionID: resumeID,
			ProviderID: "builtin:codex-acp", Provider: "Codex", Command: "codex-acp", Cwd: ".",
		})
		if !handled || err != nil {
			t.Fatalf("replace: handled=%v err=%v", handled, err)
		}
		if windows := server.snapshots(); len(windows) != 1 || windows[0].NativeAcpBridgeID != newBridge {
			t.Fatal("expected one replacement window on the new bridge")
		}
		return server
	}

	t.Run("fresh handoff", func(t *testing.T) {
		server := replace(t, "")
		window := server.snapshots()[0]
		if !slices.Equal(window.LinkedArtifacts, artifacts("")) {
			t.Fatal("handoff should keep all links in order without the outgoing session ID")
		}
		server.updateNativeAcpSessionID(window.ID, newBridge, "target")
		if !slices.Equal(server.snapshots()[0].LinkedArtifacts, artifacts("target")) {
			t.Fatal("links should belong to the new session after its first bind")
		}
		server.updateNativeAcpSessionID(window.ID, newBridge, "other")
		if len(server.snapshots()[0].LinkedArtifacts) != 0 {
			t.Fatal("handed-off links leaked into a later conversation")
		}
	})
	t.Run("explicit resume", func(t *testing.T) {
		server := replace(t, "existing")
		if len(server.snapshots()[0].LinkedArtifacts) != 0 {
			t.Fatal("resuming another provider's existing chat inherited the outgoing links")
		}
	})
}
