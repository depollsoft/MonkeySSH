//go:build !windows

package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"slices"
	"testing"
	"time"
)

const (
	foreignTestBridgeID = "0123456789abcdef0123456789abcdef"
	acpTestLateBridgeID = "00112233445566778899aabbccddeeff"
)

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
	s.pushNotifier().setSuperseded(hostedTestBridges(bridgeIDs...)())
	return s
}

func hostedTestBridges(ids ...string) func() map[string]bool {
	hosted := map[string]bool{}
	for _, id := range ids {
		hosted[id] = true
	}
	return func() map[string]bool { return hosted }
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
	s.releaseForeignNativeWindows(hostedTestBridges())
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
	s.releaseForeignNativeWindows(hostedAcpBridgeIDs)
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
	s.releaseForeignNativeWindows(hostedTestBridges())
	s.mu.Lock()
	delete(s.controls, client)
	s.mu.Unlock()
	// A hosted chat without a window here, such as a delegated task.
	s.releaseForeignNativeWindows(hostedTestBridges("fedcba9876543210fedcba9876543210"))
	if got := openTestWindowBridges(s); len(got) != 1 || got[0] != foreignTestBridgeID {
		t.Fatalf("windows = %v, want the placeholder untouched", got)
	}
}

// A client or a chat can arrive while a placeholder is being closed. The rest
// must then stay, and the server with it, until a later check.
func TestSupersededServerStopsReleasingWhenSomeoneArrives(t *testing.T) {
	const second = "fedcba9876543210fedcba9876543210"
	for name, bridges := range map[string][]string{
		"with a placeholder left": {foreignTestBridgeID, second},
		"during the last close":   {foreignTestBridgeID},
	} {
		for _, arrival := range []string{"client", "hosted chat"} {
			t.Run(arrival+" "+name, func(t *testing.T) {
				t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
				s := supersededTestServer(t, bridges...)
				client := &controlClient{}
				looks, arrived := 0, map[string]bool{}
				// Asked with s.mu held, just before each window is chosen.
				s.releaseForeignNativeWindows(func() map[string]bool {
					looks++
					if arrival == "client" {
						s.controls[client] = struct{}{}
					} else if looks == 2 {
						arrived[acpTestLateBridgeID] = true
					}
					return arrived
				})
				if got := openTestWindowBridges(s); len(got) != len(bridges)-1 || s.isClosed() {
					t.Fatalf("windows = %v, closed %t; want %d and a running server", got, s.isClosed(), len(bridges)-1)
				}
				s.mu.Lock()
				delete(s.controls, client)
				s.mu.Unlock()
				s.releaseForeignNativeWindows(hostedTestBridges())
				if !s.isClosed() {
					t.Fatal("server kept running after everyone left")
				}
			})
		}
	}
}

func TestSupersededCheckNeedsTheSameNewerServer(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	s := supersededTestServer(t, foreignTestBridgeID)
	s.pushNotifier().setSuperseded(nil)
	ticks, answers, done := make(chan time.Time), make(chan int), make(chan struct{})
	go func() {
		defer close(done)
		s.runSupersededChecks(ticks, func() int { return <-answers }, func(int) map[string]bool { return map[string]bool{foreignTestBridgeID: true} })
	}()
	ticks <- time.Time{}
	for _, step := range []struct {
		pid        int
		superseded bool
		closed     bool
	}{
		{100, false, false},
		{0, false, false},
		{100, false, false},
		{200, false, false}, // The first newer server failed and was replaced.
		{200, true, false},
		{0, false, false}, // It went away again, so this server takes over.
		{200, false, false},
		{200, true, false},
		{300, true, false}, // A second upgrade must not resume notifications.
		{300, true, false}, // Cleanup needs its own confirmation for the new PID.
		{300, true, true},
	} {
		answers <- step.pid
		// The loop takes the next tick only once it has acted on the answer.
		ticks <- time.Time{}
		if s.pushNotifier().isSuperseded(foreignTestBridgeID) != step.superseded || s.isClosed() != step.closed {
			t.Fatalf("after %+v: superseded %t, closed %t", step, s.pushNotifier().isSuperseded(foreignTestBridgeID), s.isClosed())
		}
	}
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("checks went on after the server closed")
	}
}

// Closing a window tells phones to withdraw its notifications. The chat behind
// a released placeholder is still there, and so must its notifications be. An
// exit also cuts off a push that is being retried, so the release waits for it.
func TestSupersededServerKeepsPhoneNotifications(t *testing.T) {
	const hosted = "fedcba9876543210fedcba9876543210"
	h := newPushTestHarness(t)
	h.registerEvents(t, newPushTestDevice(t, 1), nil)
	h.addPushStatusWindow("@2", "")
	h.addPushStatusWindow("@3", "")
	h.server.mu.Lock()
	h.server.windowByIDLocked("@2").nativeAcpBridgeID = foreignTestBridgeID
	h.server.windowByIDLocked("@3").nativeAcpBridgeID = hosted
	h.server.mu.Unlock()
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
	h.notifier.setSuperseded(map[string]bool{foreignTestBridgeID: true})
	h.server.releaseForeignNativeWindows(hostedTestBridges(hosted))
	open := openTestWindowBridges(h.server)
	close(resume)
	h.notifier.inflight.Wait()
	if !slices.Contains(open, foreignTestBridgeID) {
		t.Fatalf("windows = %v, want the placeholder kept while its push is retried", open)
	}
	waitUntil(t, 5*time.Second, time.Millisecond, func() bool {
		h.server.releaseForeignNativeWindows(hostedTestBridges(hosted))
		return !slices.Contains(openTestWindowBridges(h.server), foreignTestBridgeID)
	}, func() { t.Fatal("the placeholder was never released") })
	h.server.consumePushWindowCloses()
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "finished,finished" {
		t.Fatalf("requests = %q, want the retry and no clear", got)
	}
}

// The newer server watches the same chats and knows whether the user looks at
// one. An older server that notifies as well does so behind the user's back.
func TestSupersededServerLeavesChatNotificationsToTheNewerOne(t *testing.T) {
	h := newPushTestHarness(t)
	phone := newPushTestDevice(t, 1)
	h.register(t, phone)
	h.server.mu.Lock()
	h.server.windows = append(h.server.windows, &muxWindow{id: "@7", nativeAcpBridgeID: foreignTestBridgeID})
	h.server.mu.Unlock()
	status := acpBridgeInfo{ID: foreignTestBridgeID, StartedAt: 100}
	previous := pushBridgeStatus
	pushBridgeStatus = func(string) (acpBridgeInfo, error) { return status, nil }
	t.Cleanup(func() { pushBridgeStatus = previous })
	finishTurn := func() string {
		status.CompletedTurns++
		h.server.pollPushBridges()
		h.notifier.inflight.Wait()
		return h.kinds()
	}
	h.server.pollPushBridges()
	// Held back because the app covers it, and due once the app goes quiet.
	registerTestAttachClient(t, h.server, &recordingConn{}, "phone-client", 80, 24)
	h.presenceReport(t, phone, "phone-client", pushControlRequest{Local: true, Bridges: []string{foreignTestBridgeID}})
	if got := finishTurn(); got != "" {
		t.Fatalf("requests while covered by the app = %q, want none", got)
	}
	h.clock.Advance(pushLocalTTL + time.Second)
	h.server.pushNotifier().setSuperseded(map[string]bool{foreignTestBridgeID: true})
	if got := finishTurn(); got != "" {
		t.Fatalf("requests while superseded = %q, want none", got)
	}
	// The newer server failed. What it already reported stays unreported here.
	h.server.pushNotifier().setSuperseded(nil)
	if got := finishTurn(); got != "" {
		t.Fatalf("requests on the first poll after taking over = %q, want none", got)
	}
	if got := finishTurn(); got != "finished" {
		t.Fatalf("requests after taking over = %q, want finished", got)
	}
}

func TestSupersededServerDropsStatusReadAcrossUpgrade(t *testing.T) {
	h := newPushTestHarness(t)
	h.register(t, newPushTestDevice(t, 1))
	h.server.mu.Lock()
	h.server.windows = append(h.server.windows, &muxWindow{id: "@7", nativeAcpBridgeID: foreignTestBridgeID})
	h.server.mu.Unlock()

	previous := pushBridgeStatus
	t.Cleanup(func() { pushBridgeStatus = previous })
	status := acpBridgeInfo{ID: foreignTestBridgeID, StartedAt: 100}
	pushBridgeStatus = func(string) (acpBridgeInfo, error) { return status, nil }
	h.server.pollPushBridges()
	reading, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	pushBridgeStatus = func(string) (acpBridgeInfo, error) {
		close(reading)
		<-release
		status.CompletedTurns++
		return status, nil
	}
	go func() {
		defer close(done)
		h.server.pollPushBridges()
	}()
	select {
	case <-reading:
	case <-time.After(5 * time.Second):
		close(release)
		<-done
		t.Fatal("no status request")
	}
	h.server.pushNotifier().setSuperseded(map[string]bool{foreignTestBridgeID: true})
	close(release)
	<-done
	h.notifier.inflight.Wait()
	if got := h.kinds(); got != "" {
		t.Fatalf("notifications admitted after replacement: %q", got)
	}
}

func TestSupersededServerKeepsUnrestoredChats(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	s := supersededTestServer(t, foreignTestBridgeID, acpTestLateBridgeID)
	replacement, _ := startOrchestratorTestServer(t, s.session)
	if _, err := replacement.createWindow(createWindowOptions{
		args: []string{"/bin/sleep", "60"}, nativeAcpBridgeID: foreignTestBridgeID, nativeAcpProviderID: "test:agent",
	}); err != nil {
		t.Fatal(err)
	}
	if replacement.readReplacementBridges() != nil {
		t.Fatal("a server mistook its own snapshot for a replacement")
	}
	restored := s.readReplacementBridges()
	if len(restored) != 1 || !restored[foreignTestBridgeID] {
		t.Fatalf("replacement snapshot = %v, want only the restored chat", restored)
	}
	if s.replacementBridges(12345) != nil {
		t.Fatal("accepted a snapshot after losing confirmation of the owner")
	}
	s.pushNotifier().setSuperseded(restored)
	s.releaseForeignNativeWindows(hostedTestBridges())
	if got := openTestWindowBridges(s); !slices.Equal(got, []string{acpTestLateBridgeID}) {
		t.Fatalf("remaining windows = %v, want the unrestored chat", got)
	}

	h := newPushTestHarness(t)
	h.register(t, newPushTestDevice(t, 1))
	h.server.mu.Lock()
	h.server.windows = append(h.server.windows,
		&muxWindow{id: "@7", nativeAcpBridgeID: foreignTestBridgeID},
		&muxWindow{id: "@8", nativeAcpBridgeID: acpTestLateBridgeID})
	h.server.mu.Unlock()
	previous := pushBridgeStatus
	t.Cleanup(func() { pushBridgeStatus = previous })
	status := acpBridgeInfo{StartedAt: 100}
	var polled []string
	pushBridgeStatus = func(id string) (acpBridgeInfo, error) {
		polled = append(polled, id)
		status.ID = id
		return status, nil
	}
	h.server.pollPushBridges()
	h.notifier.setSuperseded(restored)
	polled = nil
	status.CompletedTurns++
	h.server.pollPushBridges()
	h.notifier.inflight.Wait()
	if !slices.Equal(polled, []string{acpTestLateBridgeID}) || h.kinds() != "finished" {
		t.Fatalf("polled %v, notifications %q, want the unrestored chat only", polled, h.kinds())
	}
}

// The server that sent an approval may be gone when its chat closes, so every
// server that saw it pending can withdraw it.
func TestClosingWithdrawsApprovalSentByAnotherServer(t *testing.T) {
	for _, mode := range []string{"enabled", "muted", "finished only"} {
		t.Run(mode, func(t *testing.T) {
			h := newPushTestHarness(t)
			// One phone with this host saved twice. The approval may carry either.
			phone := newPushTestDevice(t, 1)
			first, second := phone, phone
			first.record.HostRef, second.record.HostRef = "hostRefAliasA", "hostRefAliasB"
			for _, alias := range []pushTestDevice{first, second} {
				request := pushTestRegisterRequest(alias)
				switch mode {
				case "muted":
					request.Push.Events = pushTestEvents()
					request.Push.ResumeEvents = &pushEventCategories
					request.Push.MuteForMs = time.Hour.Milliseconds()
					request.Push.MutedUntilMs = h.clock.Now().Add(time.Hour).UnixMilli()
				case "finished only":
					request.Push.Events = pushTestEvents(pushEventFinished)
				}
				if result := h.control(t, request); result.Type != "push_registered" {
					t.Fatalf("register alias: %+v", result)
				}
				h.clock.Advance(time.Second)
			}
			h.addPushStatusWindow("@2", "")
			info := acpBridgeInfo{PushDelivered: map[string]uint64{acpPushDeliveredKey(phone.id, pushKindPermission): 1}}
			h.server.raisePushAttention("@2", pushNativeChat{BridgeID: foreignTestBridgeID}, pushKindPermission, 1, info)
			h.server.notePushWindowClosed("@2", foreignTestBridgeID)
			h.server.consumePushWindowCloses()
			h.notifier.inflight.Wait()
			var cleared []string
			for _, request := range h.endpoint.received() {
				var payload struct {
					HostRef string `json:"hostRef"`
				}
				if err := json.Unmarshal(openPushPayloadForTest(t, phone.private, request.Payload), &payload); err != nil {
					t.Fatal(err)
				}
				cleared = append(cleared, request.Kind+" "+payload.HostRef)
			}
			slices.Sort(cleared)
			if want := []string{"clear hostRefAliasA", "clear hostRefAliasB"}; !slices.Equal(cleared, want) {
				t.Fatalf("requests = %q, want %q", cleared, want)
			}
		})
	}
}

func TestNewerServerMustBeAnotherLiveServer(t *testing.T) {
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
		if pid := s.newerServerPID(); pid != 0 {
			t.Errorf("%s: newer server %d, want none", name, pid)
		}
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if pid := s.newerServerPID(); pid != 0 {
		t.Errorf("missing record: newer server %d, want none", pid)
	}
}
