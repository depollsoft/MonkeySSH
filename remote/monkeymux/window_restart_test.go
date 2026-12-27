package main

import (
	"context"
	"errors"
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
