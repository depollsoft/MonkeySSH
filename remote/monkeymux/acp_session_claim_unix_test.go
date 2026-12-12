//go:build !windows

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"slices"
	"sync"
	"testing"
	"time"
)

// Two devices share a chat. One restarts its agent, and the other, seeing the
// agent stop, starts one for the session itself. Through a real server and
// real bridges, both end up on the one new agent.
func TestStartAcpBridgeForASessionThatIsRunningReturnsItsBridge(t *testing.T) {
	dir := shortUnixSocketDir(t)
	t.Setenv("XDG_RUNTIME_DIR", dir)
	t.Setenv("SHELL", "/bin/sh")
	originalWindowArguments := nativeAcpWindowArguments
	nativeAcpWindowArguments = func(string) ([]string, error) {
		return []string{"/bin/sh", "-c", "sleep 60"}, nil
	}
	t.Cleanup(func() { nativeAcpWindowArguments = originalWindowArguments })

	server := newMuxServer("test")
	server.windows = []*muxWindow{{id: "@1"}}
	server.nextID = 1
	server.activeID = "@1"
	t.Cleanup(server.close)
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() { _ = clientConn.Close(); _ = serverConn.Close() })
	go server.handleControl(serverConn, bufio.NewReader(serverConn))

	// Answers arrive in any order, among the server's own announcements.
	answers := make(chan controlResponse, 64)
	go func() {
		decoder := json.NewDecoder(clientConn)
		for {
			var response controlResponse
			if decoder.Decode(&response) != nil {
				close(answers)
				return
			}
			if response.ID != "" {
				answers <- response
			}
		}
	}()
	early := map[string]controlResponse{}
	answer := func(id string, wait time.Duration) (acpWireMessage, bool) {
		t.Helper()
		deadline := time.After(wait)
		for {
			if response, ok := early[id]; ok {
				delete(early, id)
				var started acpWireMessage
				if response.Status != "ok" || json.Unmarshal([]byte(response.Data), &started) != nil {
					t.Fatalf("answer to %s = %#v", id, response)
				}
				return started, true
			}
			select {
			case response, open := <-answers:
				if !open {
					t.Fatal("the control connection closed")
				}
				early[response.ID] = response
			case <-deadline:
				return acpWireMessage{}, false
			}
		}
	}
	var bridgeIDs []string
	t.Cleanup(func() {
		for _, id := range bridgeIDs {
			_ = requestAcpBridgeStopAndWait(id)
		}
	})
	send := func(id string, sessionID string, replace string) {
		t.Helper()
		data, err := json.Marshal(controlMessage{
			ID:              id,
			Type:            "start_acp_bridge",
			Background:      true,
			ProviderID:      "test:agent",
			Provider:        "Test Agent",
			Command:         "exec sleep 60",
			Cwd:             dir,
			ResumeSessionID: sessionID,
			ReplaceBridgeID: replace,
		})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := clientConn.Write(append(data, '\n')); err != nil {
			t.Fatal(err)
		}
	}
	start := func(id string, sessionID string) acpWireMessage {
		t.Helper()
		send(id, sessionID, "")
		started, ok := answer(id, 10*time.Second)
		if !ok {
			t.Fatalf("no answer to %s", id)
		}
		if !started.Existing {
			bridgeIDs = append(bridgeIDs, started.BridgeID)
		}
		return started
	}

	first := start("first", "session-1")
	if first.Existing || first.WindowID == "" {
		t.Fatalf("first start = %#v, want a new bridge in a window", first)
	}
	if info, err := acpBridgeStatus(first.BridgeID); err != nil || !slices.Equal(info.OpenSessionIDs, []string{"session-1"}) {
		t.Fatalf("status = %#v, %v, want the session it was started to load", info, err)
	}

	// A second device opens the same session, and joins that agent.
	if second := start("second", "session-1"); !second.Existing ||
		second.BridgeID != first.BridgeID || second.WindowID != first.WindowID {
		t.Fatalf("second start = %#v, want the first one's bridge and window", second)
	}
	// That device has yet to attach. The first, giving the bridge up as one
	// nobody uses, does not stop it meanwhile.
	previousWait := acpStopUnattachedWait
	acpStopUnattachedWait = 50 * time.Millisecond
	stopped, err := stopAcpBridgeIfUnattached(first.BridgeID)
	acpStopUnattachedWait = previousWait
	if err != nil || stopped {
		t.Fatalf("stop of a bridge a start was answered with = %v, %v, want it spared", stopped, err)
	}
	if info, err := acpBridgeStatus(first.BridgeID); err != nil || info.State != "running" {
		t.Fatalf("status = %#v, %v, want the bridge running", info, err)
	}
	// Another session, and a new chat, get agents of their own.
	other := start("other", "session-2")
	fresh := start("fresh", "")
	if other.Existing || fresh.Existing || other.BridgeID == first.BridgeID ||
		fresh.BridgeID == first.BridgeID || fresh.BridgeID == other.BridgeID {
		t.Fatalf("other starts = %#v and %#v, want two new bridges", other, fresh)
	}

	if got := server.activeWindowID(); got != "@1" {
		t.Fatalf("opening chats moved the shared terminal to %s", got)
	}

	// One device restarts the agent. The restart is held where the old
	// agent is being stopped.
	originalStop := stopNativeAcpBridgeForWindow
	stopping := make(chan struct{})
	release := make(chan struct{})
	var stoppingOnce, releaseOnce sync.Once
	letRestartGoOn := func() { releaseOnce.Do(func() { close(release) }) }
	stopNativeAcpBridgeForWindow = func(id string) error {
		if id == first.BridgeID {
			stoppingOnce.Do(func() { close(stopping) })
			<-release
		}
		return originalStop(id)
	}
	// Registered last, so a failed test lets the restart finish before
	// the server closes.
	t.Cleanup(func() {
		letRestartGoOn()
		stopNativeAcpBridgeForWindow = originalStop
	})
	send("restart", "session-1", first.BridgeID)
	select {
	case <-stopping:
	case <-time.After(10 * time.Second):
		t.Fatal("the restart never stopped the old agent")
	}

	// The other device sees its agent stop and starts one for the session.
	// It is made to wait for the restart.
	send("recreate", "session-1", "")
	if started, answered := answer("recreate", 200*time.Millisecond); answered {
		t.Fatalf("recreate = %#v, want it to wait for the restart", started)
	}
	letRestartGoOn()

	restarted, ok := answer("restart", 15*time.Second)
	if !ok || restarted.Existing || restarted.BridgeID == first.BridgeID || restarted.WindowID == "" {
		t.Fatalf("restart = %#v, want a new bridge in a window", restarted)
	}
	bridgeIDs = append(bridgeIDs, restarted.BridgeID)
	recreated, ok := answer("recreate", 15*time.Second)
	if !ok || !recreated.Existing || recreated.BridgeID != restarted.BridgeID ||
		recreated.WindowID != restarted.WindowID {
		t.Fatalf("recreate = %#v, want the restart's bridge %s", recreated, restarted.BridgeID)
	}

	if got := server.activeWindowID(); got != "@1" {
		t.Fatalf("restarting the chat moved the shared terminal to %s", got)
	}

	// One agent runs the session, in one window.
	windows := 0
	for _, window := range server.snapshots() {
		if window.NativeAcpBridgeID == restarted.BridgeID {
			windows++
		}
		if window.NativeAcpBridgeID == first.BridgeID {
			t.Fatalf("the old agent still has window %s", window.ID)
		}
	}
	if windows != 1 {
		t.Fatalf("windows on the new agent = %d, want 1", windows)
	}
	if info, found := findAcpBridgeForSession("test:agent", "session-1", first.BridgeID); !found || info.ID != restarted.BridgeID {
		t.Fatalf("bridge for the session = %#v, %v, want %s", info, found, restarted.BridgeID)
	}

	// An app that does not name its session can still start a second agent
	// for one. Restarting that agent restarts it: the device is not moved to
	// the other agent with this one left running.
	send("restart-fresh", "session-1", fresh.BridgeID)
	again, ok := answer("restart-fresh", 15*time.Second)
	if !ok || again.Existing || again.BridgeID == fresh.BridgeID || again.BridgeID == restarted.BridgeID {
		t.Fatalf("restart of the second agent = %#v, want a new bridge", again)
	}
	bridgeIDs = append(bridgeIDs, again.BridgeID)
	if _, err := acpBridgeStatus(fresh.BridgeID); err == nil {
		t.Fatal("the second agent still runs after its restart")
	}
}

func TestCloseNativeWindowReturnsBeforeSlowProviderExits(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	dir := t.TempDir()

	// Start an in-process native ACP bridge whose provider ignores SIGTERM so
	// stopAcpProvider hits its 2-second grace period before SIGKILL.
	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent",
		"trap '' TERM; sleep 30",
		dir,
		acpBridgeForChat("session-slow"),
	)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}

	// Attach a client so we can also verify it is disconnected immediately on
	// close rather than hanging open for the provider's SIGTERM grace period.
	clientConn, err := dialAcpBridge(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	defer clientConn.Close()
	if err := writeAcpWireFrame(clientConn, acpWireMessage{
		Version:      acpBridgeProtocolVersion,
		Type:         "hello",
		BridgeID:     bridge.id,
		ClientToken:  "11111111111111111111111111111111",
		Capabilities: []string{acpWriterLeaseCapability, acpSharedAttachCapability},
		Sessions:     []string{"session-client-only"},
	}); err != nil {
		t.Fatal(err)
	}
	clientReader := bufio.NewReader(clientConn)
	helloReply, err := readAcpWireFrame(clientReader)
	if err != nil || helloReply.Type != "hello" {
		t.Fatalf("hello reply = %#v, %v", helloReply, err)
	}
	clientDisconnected := make(chan struct{})
	go func() {
		defer close(clientDisconnected)
		for {
			if _, err := readAcpWireFrame(clientReader); err != nil {
				return
			}
		}
	}()

	server := newMuxServer("fast-close")
	server.trackInProcessAcpBridge(bridge)
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridge.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
	}
	server.activeID = "@1"

	started := time.Now()
	shouldShutdown, err := server.closeWindow("@1")
	elapsed := time.Since(started)
	if err != nil {
		t.Fatalf("closeWindow = %v, want nil", err)
	}
	if !shouldShutdown {
		t.Fatal("closing the last window did not request shutdown")
	}
	if len(server.snapshots()) != 0 {
		t.Fatalf("snapshots after close = %d, want 0", len(server.snapshots()))
	}
	if elapsed >= 750*time.Millisecond {
		t.Fatalf("closeWindow took %v; expected it to return before the 2s provider SIGTERM grace", elapsed)
	}

	// Attached clients are cancelled immediately instead of waiting for SIGKILL.
	select {
	case <-clientDisconnected:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("attached client stayed open during provider shutdown")
	}

	// The bridge is already marked stopped and preserves both resumeSessionID
	// and client-reported open sessions while its provider exits.
	if info, err := acpBridgeStatus(bridge.id); err == nil {
		if info.State != "stopped" {
			t.Fatalf("bridge state immediately after close = %q, want stopped", info.State)
		}
		if !acpBridgeMatchesSession(info, "test:agent", "session-slow") {
			t.Fatalf("stopping bridge lost resume session identity: %#v", info)
		}
		if !acpBridgeMatchesSession(info, "test:agent", "session-client-only") {
			t.Fatalf("stopping bridge lost client open session identity: %#v", info)
		}
	}

	// Starting an unrelated session does not wait for the stopping provider.
	otherStart := time.Now()
	existing, unlockOther, err := claimAcpSessionStart(context.Background(), "test:agent", "session-unrelated", "")
	if err != nil || existing != nil {
		t.Fatalf("unrelated session claim = %#v, %v", existing, err)
	}
	unlockOther()
	if time.Since(otherStart) >= 500*time.Millisecond {
		t.Fatalf("unrelated session claim waited %v on a stopping bridge", time.Since(otherStart))
	}

	// Reopening the SAME session waits until the stopping provider finishes
	// exiting so two processes never touch the same session files concurrently.
	reopenExisting, unlockReopen, err := claimAcpSessionStart(context.Background(), "test:agent", "session-client-only", "")
	if err != nil || reopenExisting != nil {
		t.Fatalf("same-session claim after close = %#v, %v", reopenExisting, err)
	}
	unlockReopen()
	if _, statErr := os.Lstat(socket); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("old bridge socket still exists after same-session claim returned: %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("old bridge lifetime after same-session claim = %v, want absent", got)
	}

	// Verify server.close() also waits for any background bridge teardown.
	bridge2, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent 2",
		"trap '' TERM; sleep 30",
		dir,
		nil,
	)
	if err != nil {
		t.Fatal(err)
	}
	socket2, err := acpSocketPath(bridge2.id)
	if err != nil {
		t.Fatal(err)
	}
	server.trackInProcessAcpBridge(bridge2)
	server.windows = []*muxWindow{
		{
			id:                  "@2",
			index:               0,
			nativeAcpBridgeID:   bridge2.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
	}
	server.activeID = "@2"
	close2Start := time.Now()
	if _, err := server.closeWindow("@2"); err != nil {
		t.Fatalf("closeWindow(@2) = %v", err)
	}
	if time.Since(close2Start) >= 750*time.Millisecond {
		t.Fatalf("closeWindow(@2) took %v, expected immediate return", time.Since(close2Start))
	}
	server.close()
	if _, statErr := os.Lstat(socket2); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("bridge2 socket still exists after server.close(): %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket2); got != acpBridgeLifetimeAbsent {
		t.Fatalf("bridge2 lifetime after server.close() = %v, want absent", got)
	}
}

func TestStoppingBridgePreservesPrimarySessionAcrossLateSetupResponse(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	dir := t.TempDir()

	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent",
		"trap '' TERM; sleep 30",
		dir,
		nil,
	)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}

	// Simulate a bridge with an active primary session and a second setup
	// request already in flight when shutdown begins.
	bridge.mu.Lock()
	bridge.sessionID = "session-original"
	bridge.sessionSetupRequests[acpRequestKey(json.RawMessage(`"late-setup-1"`))] = ""
	bridge.mu.Unlock()

	server := newMuxServer("late-setup-close")
	t.Cleanup(server.close)
	server.trackInProcessAcpBridge(bridge)
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridge.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
	}
	server.activeID = "@1"

	if _, err := server.closeWindow("@1"); err != nil {
		t.Fatalf("closeWindow = %v, want nil", err)
	}

	// Deliver a late setup response while the slow provider is still exiting.
	lateFrame := json.RawMessage(`{"jsonrpc":"2.0","id":"late-setup-1","result":{"sessionId":"session-late"}}`)
	bridge.publish("output", lateFrame, "", nil)

	info, err := acpBridgeStatus(bridge.id)
	if err != nil {
		t.Fatalf("acpBridgeStatus during teardown = %v, want stopping status", err)
	}
	if info.State != "stopped" {
		t.Fatalf("bridge state = %q, want stopped", info.State)
	}
	if info.SessionID != "session-late" {
		t.Fatalf("bridge sessionId = %q, want session-late", info.SessionID)
	}
	if !acpBridgeMatchesSession(info, "test:agent", "session-original") {
		t.Fatalf("stopping bridge lost original primary session after late setup response: %#v", info)
	}
	if !acpBridgeMatchesSession(info, "test:agent", "session-late") {
		t.Fatalf("stopping bridge did not match late session: %#v", info)
	}

	// Reopening the original session must still wait until the stopping bridge
	// finishes tearing down its provider process and removes its socket/lock.
	existing, unlock, err := claimAcpSessionStart(context.Background(), "test:agent", "session-original", "")
	if err != nil || existing != nil {
		t.Fatalf("claimAcpSessionStart(session-original) = %#v, %v", existing, err)
	}
	unlock()
	if _, statErr := os.Lstat(socket); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("old bridge socket still exists after reopening original session: %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("old bridge lifetime = %v, want absent", got)
	}
}

func TestMarkWindowClosedMarksBridgeStoppedBeforeBroadcastingRemoval(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	dir := t.TempDir()

	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent",
		"trap '' TERM; sleep 30",
		dir,
		acpBridgeForChat("session-wait-exit"),
	)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}

	server := newMuxServer("wait-exit")
	t.Cleanup(server.close)
	server.trackInProcessAcpBridge(bridge)
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridge.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
		{
			id:           "@2",
			index:        1,
			lastActivity: time.Now(),
		},
	}
	server.activeID = "@1"

	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
	})
	go server.handleControl(serverConn, bufio.NewReader(serverConn))

	removed := make(chan struct{})
	go func() {
		scanner := bufio.NewScanner(clientConn)
		for scanner.Scan() {
			var response controlResponse
			if json.Unmarshal(scanner.Bytes(), &response) == nil &&
				response.Type == "window_removed" &&
				response.Window != nil &&
				response.Window.ID == "@1" {
				close(removed)
				return
			}
		}
	}()

	// Wait until handleControl registers the control client (initial hello +
	// window_list are sent under s.mu before handleControl reads).
	waitUntil(t, 2*time.Second, 10*time.Millisecond, func() bool {
		server.mu.Lock()
		defer server.mu.Unlock()
		return len(server.controls) == 1
	}, func() {
		t.Fatal("control client did not register")
	})

	markDone := make(chan struct{})
	started := time.Now()
	go func() {
		defer close(markDone)
		server.markWindowClosed("@1")
	}()

	select {
	case <-removed:
	case <-time.After(750 * time.Millisecond):
		t.Fatal("window_removed was not broadcast before the 2s provider SIGTERM grace")
	}
	if elapsed := time.Since(started); elapsed >= 750*time.Millisecond {
		t.Fatalf("window_removed took %v, expected immediate broadcast after begin-stop", elapsed)
	}

	// Reopening the session right after window_removed must never receive the
	// retiring bridge; it must wait for the provider to finish exiting.
	existing, unlock, err := claimAcpSessionStart(context.Background(), "test:agent", "session-wait-exit", "")
	if err != nil || existing != nil {
		t.Fatalf("claimAcpSessionStart after window_removed = %#v, %v, want nil existing bridge", existing, err)
	}
	unlock()
	if _, statErr := os.Lstat(socket); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("retiring bridge socket still exists after reopening session: %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("retiring bridge lifetime = %v, want absent", got)
	}
	<-markDone
}

func TestStoppingBridgePreservesPendingSetupTargetBeforeResponse(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	dir := t.TempDir()

	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent",
		"trap '' TERM; sleep 30",
		dir,
		nil,
	)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}

	// Simulate an in-flight session/load (such as orchestrator_init_session)
	// with no attached clients, no resumeSessionID, and no primary sessionID yet.
	bridge.mu.Lock()
	bridge.sessionSetupRequests[acpRequestKey(json.RawMessage(`"pending-load-1"`))] = "session-pending-target"
	bridge.mu.Unlock()

	server := newMuxServer("pending-setup-close")
	t.Cleanup(server.close)
	server.trackInProcessAcpBridge(bridge)
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridge.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
	}
	server.activeID = "@1"

	if _, err := server.closeWindow("@1"); err != nil {
		t.Fatalf("closeWindow = %v, want nil", err)
	}

	// Before any setup response ever arrives, status must already report the
	// pending target session so reopening it waits for provider exit.
	info, err := acpBridgeStatus(bridge.id)
	if err != nil {
		t.Fatalf("acpBridgeStatus during teardown = %v, want stopping status", err)
	}
	if info.State != "stopped" {
		t.Fatalf("bridge state = %q, want stopped", info.State)
	}
	if !acpBridgeMatchesSession(info, "test:agent", "session-pending-target") {
		t.Fatalf("stopping bridge omitted pending setup target: %#v", info)
	}

	existing, unlock, err := claimAcpSessionStart(context.Background(), "test:agent", "session-pending-target", "")
	if err != nil || existing != nil {
		t.Fatalf("claimAcpSessionStart(session-pending-target) = %#v, %v", existing, err)
	}
	unlock()
	if _, statErr := os.Lstat(socket); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("old bridge socket still exists after reopening pending setup target: %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("old bridge lifetime = %v, want absent", got)
	}
}

func TestStoppingBridgeCapturesSetupRegisteredAfterStopStartedBeforeInputClose(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", shortUnixSocketDir(t))
	dir := t.TempDir()

	bridge, err := startAcpBridgeInProcess(
		context.Background(),
		"test:agent",
		"Slow Agent",
		"trap '' TERM; sleep 30",
		dir,
		nil,
	)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}

	// Simulate an interleaving where state transitioned to "stopped" (e.g.
	// claimUnattachedStop or the first phase of beginStop) and an
	// already-admitted session/load registered before stdin closed.
	if !bridge.claimUnattachedStop() {
		t.Fatal("claimUnattachedStop = false, want true")
	}
	loadReq := json.RawMessage(`{"jsonrpc":"2.0","id":"raced-load-1","method":"session/load","params":{"sessionId":"session-raced-load","cwd":"/tmp"}}`)
	if err := bridge.forwardInputFromClient("", loadReq, parseAcpEnvelope(loadReq)); err != nil {
		t.Fatalf("forwardInputFromClient(session/load) = %v, want nil while stdin is still open", err)
	}

	server := newMuxServer("raced-load-close")
	t.Cleanup(server.close)
	server.trackInProcessAcpBridge(bridge)
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridge.id,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
	}
	server.activeID = "@1"

	if _, err := server.closeWindow("@1"); err != nil {
		t.Fatalf("closeWindow = %v, want nil", err)
	}

	info, err := acpBridgeStatus(bridge.id)
	if err != nil {
		t.Fatalf("acpBridgeStatus during teardown = %v, want stopping status", err)
	}
	if !acpBridgeMatchesSession(info, "test:agent", "session-raced-load") {
		t.Fatalf("stopping bridge missed raced session/load target: %#v", info)
	}

	existing, unlock, err := claimAcpSessionStart(context.Background(), "test:agent", "session-raced-load", "")
	if err != nil || existing != nil {
		t.Fatalf("claimAcpSessionStart(session-raced-load) = %#v, %v", existing, err)
	}
	unlock()
	if _, statErr := os.Lstat(socket); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("old bridge socket still exists after reopening raced session/load target: %v", statErr)
	}
	if got := probeAcpBridgeLifetime(socket); got != acpBridgeLifetimeAbsent {
		t.Fatalf("old bridge lifetime = %v, want absent", got)
	}
}

func TestServerCloseWaitsForMarkWindowClosedBridgeTeardown(t *testing.T) {
	originalBegin := beginStopNativeAcpBridgeForWindow
	originalStop := stopNativeAcpBridgeForWindow
	t.Cleanup(func() {
		beginStopNativeAcpBridgeForWindow = originalBegin
		stopNativeAcpBridgeForWindow = originalStop
	})

	const bridgeID = "fedcba9876543210fedcba9876543210"
	beginStopNativeAcpBridgeForWindow = func(id string) (string, bool, error) {
		return "", true, nil
	}
	stopEntered := make(chan struct{})
	releaseStop := make(chan struct{})
	stopNativeAcpBridgeForWindow = func(id string) error {
		if id == bridgeID {
			close(stopEntered)
			<-releaseStop
		}
		return nil
	}

	servedDone := make(chan struct{})
	server := newMuxServer("shutdown-after-mark-closed")
	server.trackInProcessAcpBridge(&acpBridge{
		id:         bridgeID,
		servedDone: servedDone,
	})
	server.windows = []*muxWindow{
		{
			id:                  "@1",
			index:               0,
			nativeAcpBridgeID:   bridgeID,
			nativeAcpProviderID: "test:agent",
			lastActivity:        time.Now(),
		},
		{
			id:           "@2",
			index:        1,
			lastActivity: time.Now(),
		},
	}
	server.activeID = "@1"

	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
	})
	go server.handleControl(serverConn, bufio.NewReader(serverConn))

	removed := make(chan struct{})
	go func() {
		scanner := bufio.NewScanner(clientConn)
		for scanner.Scan() {
			var response controlResponse
			if json.Unmarshal(scanner.Bytes(), &response) == nil &&
				response.Type == "window_removed" &&
				response.Window != nil &&
				response.Window.ID == "@1" {
				close(removed)
				return
			}
		}
	}()

	waitUntil(t, 2*time.Second, 10*time.Millisecond, func() bool {
		server.mu.Lock()
		defer server.mu.Unlock()
		return len(server.controls) == 1
	}, func() {
		t.Fatal("control client did not register")
	})

	markDone := make(chan struct{})
	go func() {
		defer close(markDone)
		server.markWindowClosed("@1")
	}()

	select {
	case <-removed:
	case <-time.After(2 * time.Second):
		t.Fatal("window_removed was not broadcast")
	}
	select {
	case <-stopEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("stopNativeAcpBridgeForWindow was not called")
	}

	closeDone := make(chan struct{})
	go func() {
		defer close(closeDone)
		server.close()
	}()

	// server.close() must not return while provider teardown is still blocked.
	select {
	case <-closeDone:
		t.Fatal("server.close() returned before stopNativeAcpBridgeForWindow completed")
	case <-time.After(150 * time.Millisecond):
	}

	close(releaseStop)

	// server.close() must still wait until the bridge's servedDone closes.
	select {
	case <-closeDone:
		t.Fatal("server.close() returned before in-process bridge servedDone closed")
	case <-time.After(150 * time.Millisecond):
	}

	close(servedDone)

	select {
	case <-closeDone:
	case <-time.After(2 * time.Second):
		t.Fatal("server.close() did not finish after bridge teardown completed")
	}
	<-markDone
}
