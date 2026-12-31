package main

import (
	"io"
	"net"
	"runtime"
	"strings"
	"testing"
	"time"
)

// serveTestChat answers status requests for a chat without an agent, as a
// bridge in this or another process does.
func serveTestChat(t *testing.T) *acpBridge {
	t.Helper()
	// A relative path keeps the socket's name short enough for Windows, whose
	// temporary folder alone takes half of it.
	t.Chdir(shortUnixSocketDir(t))
	t.Setenv("XDG_RUNTIME_DIR", ".")
	bridge := newTestAcpBridge()
	bridge.provider = "Test agent"
	socket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	go func() {
		<-bridge.done // the window stops its chat as it closes
		_ = listener.Close()
	}()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go bridge.handleConnection(conn)
		}
	}()
	return bridge
}

func endTestChat(bridge *acpBridge) {
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	bridge.endLocked("exited")
}

func waitForHeldStatus(t *testing.T, bridge *acpBridge) {
	t.Helper()
	waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.ended != nil
	}, func() { t.Fatal("the window does not wait for the chat") })
}

// createTestChatWindow opens the window that shows bridge, as every path that
// opens one does. No helper can start here, so an attempt to start one fails.
func createTestChatWindow(t *testing.T, s *muxServer, bridgeID string) *muxWindow {
	t.Helper()
	original := helperExecutable
	helperExecutable = func() (string, error) { return "monkeymux-is-not-here", nil }
	defer func() { helperExecutable = original }()
	window, err := s.createWindow(createWindowOptionsForRestore(restoreWindowState{
		Name: "Chat", NativeAcpBridgeID: bridgeID, NativeAcpProviderID: "test:agent",
	}, false))
	if err != nil {
		t.Fatal(err)
	}
	return window
}

func testWindowClosed(s *muxServer, window *muxWindow) func() bool {
	return func() bool {
		s.mu.Lock()
		defer s.mu.Unlock()
		return window.closed
	}
}

func TestNativeChatWindowRunsWithoutAProcess(t *testing.T) {
	bridge := serveTestChat(t)
	s := newMuxServer("work")
	t.Cleanup(s.close)
	window := createTestChatWindow(t, s, bridge.id)
	if pid := window.processID(); pid != 0 {
		t.Fatalf("the window of a chat has process %d", pid)
	}
	waitForHeldStatus(t, bridge)
	s.mu.Lock()
	text := string(window.historyTailLocked())
	s.mu.Unlock()
	if !strings.HasPrefix(text, "Native agent window: Test agent\r\n") ||
		!strings.HasSuffix(text, "when this terminal disconnects.\r\n") {
		t.Fatalf("window text = %q", text)
	}
	if _, err := window.pty.Write([]byte("typed\r")); err != nil {
		t.Fatal(err)
	}
	if testWindowClosed(s, window)() {
		t.Fatal("the window closed while the chat runs")
	}
	endTestChat(bridge)
	waitUntil(t, 5*time.Second, 5*time.Millisecond, testWindowClosed(s, window), func() { t.Fatal("the window outlived its chat") })
}

// Listing the processes starts `ps` on some systems, for every refresh.
func TestNativeChatWindowIsNotLookedUpAmongProcesses(t *testing.T) {
	original := processTableForCommandNames
	t.Cleanup(func() { processTableForCommandNames = original })
	lookups := 0
	processTableForCommandNames = func() map[int]processInfo { lookups++; return nil }
	s := newMuxServer("work")
	wait := newAcpWaitWindow()
	s.windows = []*muxWindow{{
		id: "@1", pty: wait, proc: wait, nativeAcpBridgeID: strings.Repeat("1", 32), foregroundCommand: "monkeymux",
	}}
	s.refreshProcessMetadataWithForce("@1", true)
	if lookups != 0 || s.windows[0].foregroundCommand != "monkeymux" {
		t.Fatalf("%d lookups, command %q", lookups, s.windows[0].foregroundCommand)
	}
}

func TestCtrlCEndsNativeChatWindow(t *testing.T) {
	bridge := serveTestChat(t)
	s := newMuxServer("work")
	t.Cleanup(s.close)
	window := createTestChatWindow(t, s, bridge.id)
	waitForHeldStatus(t, bridge)
	if _, err := window.pty.Write([]byte{0x03}); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS == "windows" {
		if testWindowClosed(s, window)() {
			t.Fatal("Ctrl+C closed the window, which it never did on Windows")
		}
		return
	}
	waitUntil(t, 5*time.Second, 5*time.Millisecond, testWindowClosed(s, window), func() { t.Fatal("Ctrl+C did not close the window") })
}

// An outgoing server closes the window of a chat that goes on elsewhere. The
// request held for that window must not outlive it.
func TestClosedNativeChatWindowStopsWaiting(t *testing.T) {
	bridge := serveTestChat(t)
	wait := newAcpWaitWindow()
	done := make(chan struct{})
	go func() {
		defer close(done)
		wait.run(bridge.id)
	}()
	go func() { _, _ = io.Copy(io.Discard, wait) }()
	waitForHeldStatus(t, bridge)
	wait.Hangup()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the wait went on after its window closed")
	}
	if err := wait.Wait(); err != nil {
		t.Fatal(err)
	}
}

// The end of a stopped chat can commit the close before closeWindow, which
// stops the chat, comes back to it. The next window is selected either way.
func TestClosingNativeChatSelectsTheNextWindowWhoeverCommits(t *testing.T) {
	s := newMuxServer("work")
	for _, id := range []string{"@1", "@2", "@3"} {
		s.windows = append(s.windows, &muxWindow{id: id, nativeAcpBridgeID: strings.Repeat(id[1:], 32)})
	}
	original := beginStopNativeAcpBridgeForWindow
	originalStop := stopNativeAcpBridgeForWindow
	t.Cleanup(func() {
		beginStopNativeAcpBridgeForWindow, stopNativeAcpBridgeForWindow = original, originalStop
	})
	stopNativeAcpBridgeForWindow = func(string) error { return nil }
	nested := false
	beginStopNativeAcpBridgeForWindow = func(string) (string, bool, error) {
		if !nested {
			nested = true
			s.markWindowClosed("@2")
		}
		return "", false, nil
	}
	s.activeID = "@2"
	if _, err := s.closeWindow("@2"); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.activeID != "@3" {
		t.Fatalf("active window = %s, want the next one, @3", s.activeID)
	}
}

// Clients must hear that a window opened before they hear that it closed, also
// when its chat is already over.
func TestWindowOfAnEndedChatIsAnnouncedBeforeItIsRemoved(t *testing.T) {
	bridge := serveTestChat(t)
	endTestChat(bridge)
	s := newMuxServer("work")
	s.windows = []*muxWindow{{id: "@1"}}
	s.nextID = 1
	t.Cleanup(s.close)
	recorder := newControlRecorder(s)
	s.controls[newControlClient(recorder)] = struct{}{}
	for range 20 {
		recorder.Reset()
		window := createTestChatWindow(t, s, bridge.id)
		waitUntil(t, 5*time.Second, time.Millisecond, func() bool {
			return strings.Contains(recorder.String(), `"window_removed"`)
		}, func() { t.Fatalf("window %s was not removed", window.id) })
		text := recorder.String()
		if added := strings.Index(text, `"window_added"`); added < 0 || added > strings.Index(text, `"window_removed"`) {
			t.Fatalf("window %s was removed before it was announced", window.id)
		}
	}
}

// A signal that ends the server stops its chats too, and an agent can end
// before the server has seen the signal. Their windows stay until the server
// has saved them for the next start.
func TestInterruptedServerKeepsItsNativeChatWindows(t *testing.T) {
	t.Cleanup(func() { acpBridgeHostInterrupted.Store(false) })
	bridge := serveTestChat(t)
	wait := newAcpWaitWindow()
	wait.grace = 200 * time.Millisecond
	go wait.run(bridge.id)
	go func() { _, _ = io.Copy(io.Discard, wait) }()
	waitForHeldStatus(t, bridge)
	endTestChat(bridge)
	time.Sleep(20 * time.Millisecond)
	acpBridgeHostInterrupted.Store(true)
	select {
	case <-wait.ctx.Done():
		t.Fatal("the window closed before its server did")
	case <-time.After(400 * time.Millisecond):
	}
	wait.Hangup()
	_ = wait.Wait()
}

// The first restored window can close before the second one opens.
func TestRestoreOutlivesAnEndedChatInTheFirstWindow(t *testing.T) {
	originalGrace, originalArgs := acpWaitInterruptGrace, nativeAcpWindowArguments
	t.Cleanup(func() { acpWaitInterruptGrace, nativeAcpWindowArguments = originalGrace, originalArgs })
	acpWaitInterruptGrace = 0
	bridge := serveTestChat(t)
	ended := strings.Repeat("1", 32)
	s := newMuxServer("work")
	t.Cleanup(s.close)
	nativeAcpWindowArguments = func(id string) ([]string, error) {
		if id == bridge.id {
			waitUntil(t, 5*time.Second, time.Millisecond, func() bool {
				s.mu.Lock()
				defer s.mu.Unlock()
				return len(s.windows) == 0
			}, func() { t.Fatal("the window of the ended chat stays") })
		}
		return []string{"monkeymux", "acp", "wait", id}, nil
	}
	if err := s.restoreOrCreateInitialWindow(&serverRestore{Windows: []restoreWindowState{
		{Name: "Ended", NativeAcpBridgeID: ended, NativeAcpProviderID: "test:agent"},
		{Name: "Chat", NativeAcpBridgeID: bridge.id, NativeAcpProviderID: "test:agent"},
	}}, createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || len(s.windows) != 1 || s.windows[0].nativeAcpBridgeID != bridge.id {
		t.Fatalf("server closed %v, %d windows", s.closed, len(s.windows))
	}
}
