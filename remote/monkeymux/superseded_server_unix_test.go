//go:build !windows

package main

import (
	"fmt"
	"net/http"
	"os"
	"slices"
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
// a released placeholder is still there, and so must its notifications be,
// whether they arrived before, during or after the release.
func TestSupersededServerKeepsPhoneNotifications(t *testing.T) {
	const hosted = "fedcba9876543210fedcba9876543210"
	setup := func(t *testing.T) *pushTestHarness {
		h := newPushTestHarness(t)
		h.registerEvents(t, newPushTestDevice(t, 1), nil)
		h.addPushStatusWindow("@2", "")
		h.addPushStatusWindow("@3", "")
		h.server.mu.Lock()
		h.server.windowByIDLocked("@2").nativeAcpBridgeID = foreignTestBridgeID
		h.server.windowByIDLocked("@3").nativeAcpBridgeID = hosted
		h.server.mu.Unlock()
		return h
	}
	release := func(t *testing.T, h *pushTestHarness) {
		h.server.releaseForeignNativeWindows(map[string]bool{hosted: true})
		if got := openTestWindowBridges(h.server); slices.Contains(got, foreignTestBridgeID) {
			t.Fatalf("windows = %v, want the placeholder closed", got)
		}
		h.server.consumePushWindowCloses()
	}
	t.Run("delivered before", func(t *testing.T) {
		h := setup(t)
		h.server.raisePush("@2", pushKindFinished, pushNativeChat{}, 0)
		h.notifier.inflight.Wait()
		release(t, h)
		h.notifier.inflight.Wait()
		if got := h.kinds(); got != "finished" {
			t.Fatalf("requests = %q, want no clear", got)
		}
	})
	t.Run("delivered between release and close", func(t *testing.T) {
		h := setup(t)
		h.server.keepPushedWindow("@2")
		h.server.raisePush("@2", pushKindFinished, pushNativeChat{}, 0)
		h.notifier.inflight.Wait()
		release(t, h)
		h.notifier.inflight.Wait()
		if got := h.kinds(); got != "finished" {
			t.Fatalf("requests = %q, want no clear", got)
		}
	})
	t.Run("retry lands after", func(t *testing.T) {
		h := setup(t)
		h.endpoint.mu.Lock()
		h.endpoint.statuses = []int{http.StatusInternalServerError}
		h.endpoint.mu.Unlock()
		retrying, resume := make(chan struct{}), make(chan struct{})
		h.notifier.sleep = func(time.Duration) {
			close(retrying)
			<-resume
		}
		h.server.raisePush("@2", pushKindFinished, pushNativeChat{}, 0)
		<-retrying
		release(t, h)
		close(resume)
		h.notifier.inflight.Wait()
		if got := h.kinds(); got != "finished,finished" {
			t.Fatalf("requests = %q, want the retry and no clear", got)
		}
	})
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
