//go:build !windows

package main

import (
	"fmt"
	"os"
	"testing"
	"time"
)

const foreignTestBridgeID = "0123456789abcdef0123456789abcdef"

func supersededTestServer(t *testing.T, bridgeIDs ...string) *muxServer {
	t.Helper()
	originalArguments := nativeAcpWindowArguments
	nativeAcpWindowArguments = func(string) ([]string, error) { return []string{"/bin/sleep", "60"}, nil }
	t.Cleanup(func() { nativeAcpWindowArguments = originalArguments })
	s := newMuxServer("work")
	t.Cleanup(s.close)
	for _, id := range bridgeIDs {
		if _, err := s.createWindow(createWindowOptions{
			args: []string{"/bin/sleep", "60"}, nativeAcpBridgeID: id, nativeAcpProviderID: "test:agent",
		}); err != nil {
			t.Fatal(err)
		}
	}
	return s
}

func openTestWindowBridges(s *muxServer) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var ids []string
	for _, window := range s.windows {
		if !window.closed {
			ids = append(ids, window.nativeAcpBridgeID)
		}
	}
	return ids
}

// A chat that runs in another process must go on when the placeholder closes,
// and the server that only held placeholders must exit.
func TestSupersededServerExitsWithoutStoppingForeignChat(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	bridge, _ := startSlowClaimBridge(t, nil)
	if !hostedAcpBridgeIDs()[bridge.id] {
		t.Fatal("a running bridge is not registered as hosted")
	}
	s := supersededTestServer(t, bridge.id)
	// The bridge stands in for one in an older process: nothing is hosted here.
	s.releaseForeignNativeWindows(map[string]bool{})
	waitUntil(t, 5*time.Second, 10*time.Millisecond, s.isClosed, func() { t.Fatal("server kept running") })
	s.close()
	if info, err := acpBridgeStatus(bridge.id); err != nil || info.State != "running" {
		t.Fatalf("foreign chat after release = %+v, %v; want running", info, err)
	}
	select {
	case <-bridge.done:
		t.Fatal("releasing the placeholder stopped the chat")
	default:
	}
}

func TestSupersededServerKeepsWindowsOfHostedChats(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	bridge, _ := startSlowClaimBridge(t, nil)
	s := supersededTestServer(t, foreignTestBridgeID, bridge.id)
	s.releaseForeignNativeWindows(hostedAcpBridgeIDs())
	if got := openTestWindowBridges(s); len(got) != 1 || got[0] != bridge.id {
		t.Fatalf("windows = %v, want only the hosted chat %s", got, bridge.id)
	}
	if s.isClosed() {
		t.Fatal("server hosting a chat closed")
	}
}

func TestSupersededServerWaitsForConnectionsAndHostedChats(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	s := supersededTestServer(t, foreignTestBridgeID)
	client := &controlClient{}
	s.mu.Lock()
	s.controls[client] = struct{}{}
	s.mu.Unlock()
	s.releaseForeignNativeWindows(map[string]bool{})
	s.mu.Lock()
	delete(s.controls, client)
	s.mu.Unlock()
	// A hosted chat without a window here, such as a delegated task.
	s.releaseForeignNativeWindows(map[string]bool{"fedcba9876543210fedcba9876543210": true})
	if got := openTestWindowBridges(s); len(got) != 1 || got[0] != foreignTestBridgeID {
		t.Fatalf("windows = %v, want the placeholder untouched", got)
	}
}

// Closing a window tells phones to withdraw its notifications. The chat behind
// a released placeholder is still there, and so must its notifications be.
func TestSupersededServerKeepsPhoneNotifications(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	const hosted = "fedcba9876543210fedcba9876543210"
	// The hosted chat keeps the server up, so queued withdrawals stay queued.
	s := supersededTestServer(t, foreignTestBridgeID, hosted)
	notifier := s.pushNotifier()
	s.mu.Lock()
	windowID := s.windows[0].id
	s.mu.Unlock()
	notifier.mu.Lock()
	notifier.pushedWindows[pushDeviceWindowHost{windowID: windowID, deviceID: "device"}] = time.Now()
	notifier.mu.Unlock()
	s.releaseForeignNativeWindows(map[string]bool{hosted: true})
	if got := openTestWindowBridges(s); len(got) != 1 || got[0] != hosted {
		t.Fatalf("windows = %v, want only the hosted chat", got)
	}
	notifier.mu.Lock()
	defer notifier.mu.Unlock()
	if len(notifier.pendingCloses) != 0 {
		t.Fatalf("queued withdrawals = %v, want none", notifier.pendingCloses)
	}
}

func TestSupersededByLiveServerNeedsAnotherLiveServer(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	s := newMuxServer("work")
	path, err := sessionPIDPath(s.session)
	if err != nil {
		t.Fatal(err)
	}
	for name, contents := range map[string]string{
		"own process":     fmt.Sprintf("%d\n", os.Getpid()),
		"exited process":  "99999999\n",
		"another program": fmt.Sprintf("%d\n", startForeignProcess(t)),
		"unreadable":      "?\n",
	} {
		if err := os.WriteFile(path, []byte(contents), 0o600); err != nil {
			t.Fatal(err)
		}
		if s.supersededByLiveServer() {
			t.Errorf("%s: superseded, want not", name)
		}
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if s.supersededByLiveServer() {
		t.Error("missing record: superseded, want not")
	}
}
