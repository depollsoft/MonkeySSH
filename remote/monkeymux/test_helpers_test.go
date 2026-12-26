package main

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

// testHangGuard bounds a wait for something the test itself set off. It is
// generous, because on a loaded CI runner a goroutine can go without the CPU
// for more than a second. Do not use it to show that something is not held
// up: a product timeout such as socketTimeout would end the hold within it.
const testHangGuard = 5 * time.Second

func (s *muxServer) handleWindowOutput(windowID string, chunk []byte) {
	s.handleWindowOutputForWindow(nil, windowID, chunk)
}

func (s *muxServer) snapshots() []windowSnapshot {
	s.refreshAllProcessMetadata()
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotsLocked()
}

type recordingConn struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (c *recordingConn) Read([]byte) (int, error) {
	return 0, io.EOF
}

func (c *recordingConn) Write(data []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.Write(data)
}

func (c *recordingConn) Close() error {
	return nil
}

func (c *recordingConn) LocalAddr() net.Addr {
	return testAddr("local")
}

func (c *recordingConn) RemoteAddr() net.Addr {
	return testAddr("remote")
}

func (c *recordingConn) SetDeadline(time.Time) error {
	return nil
}

func (c *recordingConn) SetReadDeadline(time.Time) error {
	return nil
}

func (c *recordingConn) SetWriteDeadline(time.Time) error {
	return nil
}

func (c *recordingConn) String() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.String()
}

func (c *recordingConn) Reset() {
	c.mu.Lock()
	c.buf.Reset()
	c.mu.Unlock()
}

func registerTestAttachClient(
	t testing.TB,
	server *muxServer,
	conn net.Conn,
	clientID string,
	width int,
	height int,
) *attachClient {
	t.Helper()
	client := newAttachClient(
		conn,
		controlMessage{
			ClientID: clientID,
			Width:    width,
			Height:   height,
		},
	)
	client.focusSequenceSnapshot = server.focusSequenceSnapshot
	client.focusClaim = func(expectedFocusSequence uint64) {
		server.focusAttachClientIfUnchanged(client, expectedFocusSequence)
	}
	server.mu.Lock()
	server.nextAttachSequence++
	client.sequence = server.nextAttachSequence
	server.nextFocusSequence++
	client.focusSequence.Store(server.nextFocusSequence)
	server.attachClients[conn] = client
	server.attachConn = conn
	if width > 0 {
		server.width = width
	}
	if height > 0 {
		server.height = height
	}
	server.mu.Unlock()
	t.Cleanup(client.close)
	return client
}

func waitUntil(
	t testing.TB,
	timeout time.Duration,
	interval time.Duration,
	ready func() bool,
	onTimeout func(),
) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		if ready() {
			return
		}
		if !time.Now().Before(deadline) {
			onTimeout()
			return
		}
		time.Sleep(interval)
	}
}

// awaitSignal waits for ch to deliver or close and fails with message when that
// takes longer than limit.
func awaitSignal[T any](
	t testing.TB,
	ch <-chan T,
	limit time.Duration,
	message string,
) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(limit):
		t.Fatal(message)
	}
}

// useTestWindows gives server an active window "@1" and these windows behind it.
func useTestWindows(server *muxServer, background ...*muxWindow) {
	active := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	server.windows = append([]*muxWindow{active}, background...)
	server.activeID = "@1"
}

// assertAttachLockFree fails with message when something holds the server-wide
// attach lock for 100 ms.
func assertAttachLockFree(t testing.TB, server *muxServer, message string) {
	t.Helper()
	acquired := make(chan struct{})
	go func() {
		server.attachMu.Lock()
		server.attachMu.Unlock()
		close(acquired)
	}()
	awaitSignal(t, acquired, 100*time.Millisecond, message)
}

// writeTestFile writes content to path and creates its missing directories.
func writeTestFile(t testing.TB, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func waitForRecordedOutput(t *testing.T, conn *recordingConn, want string) {
	t.Helper()
	waitUntil(t, time.Second, time.Millisecond, func() bool {
		return conn.String() == want
	}, func() {
		t.Fatalf("recorded output = %q, want %q", conn.String(), want)
	})
}

// waitForRecordedContains returns the recorded output that first had want in it.
func waitForRecordedContains(
	t *testing.T,
	conn *recordingConn,
	want string,
) string {
	t.Helper()
	var got string
	waitUntil(t, 2*time.Second, time.Millisecond, func() bool {
		got = conn.String()
		return strings.Contains(got, want)
	}, func() {
		t.Fatalf("recorded output = %q, want it to contain %q", got, want)
	})
	return got
}

// waitForWindowReplies waits until every reply the output reader queued for
// window has been written to its pty.
func waitForWindowReplies(t *testing.T, window *muxWindow) {
	t.Helper()
	waitUntil(t, time.Second, time.Millisecond, func() bool {
		window.inputMu.Lock()
		window.replies.mu.Lock()
		idle := !window.replies.drainQueued && len(window.replies.pending) == 0
		window.replies.mu.Unlock()
		window.inputMu.Unlock()
		return idle
	}, func() {
		t.Fatal("queued window replies were not written")
	})
}

// controlRecorder records a control client's frames. String waits for the
// client's writer to drain first, so assertions see every frame queued so far.
type controlRecorder struct {
	recordingConn
	server *muxServer
}

func newControlRecorder(server *muxServer) *controlRecorder {
	return &controlRecorder{server: server}
}

func (c *controlRecorder) String() string {
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); {
		idle := true
		c.server.mu.Lock()
		for client := range c.server.controls {
			client.outMu.Lock()
			idle = idle && !client.writing && len(client.out) == 0
			client.outMu.Unlock()
		}
		c.server.mu.Unlock()
		if idle {
			break
		}
		time.Sleep(time.Millisecond)
	}
	return c.recordingConn.String()
}

type testAddr string

func (a testAddr) Network() string {
	return string(a)
}

func (a testAddr) String() string {
	return string(a)
}

func readSessionPID(session string) int {
	path, err := sessionPIDPath(session)
	if err != nil {
		return 0
	}
	pid, _ := readPIDFile(path)
	return pid
}

func newMuxServer(session string) *muxServer {
	return newMuxServerWithSize(session, defaultColumns, defaultRows)
}

func (w *muxWindow) historyTailLocked() []byte {
	history, _ := w.historyTailWithParserLocked()
	return history
}

func trimReplayHistoryForAttach(history []byte) []byte {
	return trimReplayHistoryForAttachWithParser(
		history,
		terminalOutputParserSnapshot{},
	)
}

func waitForTestAttachWrites(t *testing.T, server *muxServer) {
	t.Helper()
	// Polled, so only a stuck queue waits this long; a loaded -race run can
	// take seconds to write a multi-megabyte replay.
	waitUntil(t, 10*time.Second, time.Millisecond, func() bool {
		pending := false
		server.mu.Lock()
		for _, client := range server.attachClients {
			client.queueMu.Lock()
			pending = pending || client.queuedBytes != 0
			client.queueMu.Unlock()
		}
		server.mu.Unlock()
		return !pending
	}, func() {
		t.Fatal("attach writes did not finish")
	})
}

func waitForPendingQueryState(
	t *testing.T,
	server *muxServer,
	window *muxWindow,
	inFlight string,
	pending string,
) {
	t.Helper()
	var gotInFlight, gotPending string
	waitUntil(t, time.Second, time.Millisecond, func() bool {
		server.mu.Lock()
		gotInFlight = string(window.pendingTerminalQueriesInFlight)
		gotPending = string(window.pendingTerminalQueries)
		server.mu.Unlock()
		return gotInFlight == inFlight && gotPending == pending
	}, func() {
		t.Fatalf(
			"query state = in-flight %q, pending %q; want %q and %q",
			gotInFlight,
			gotPending,
			inFlight,
			pending,
		)
	})
}

// recordingPty captures synchronous writes to a window's child.
type recordingPty struct{ recordingConn }

func (p *recordingPty) Resize(int, int) error { return nil }

// attachTestClient attaches a client to bridge with hello and returns its
// connection and a reader positioned at the first primed frame.
func attachTestClient(
	t *testing.T,
	bridge *acpBridge,
	hello acpWireMessage,
) (net.Conn, *bufio.Reader) {
	t.Helper()
	server, peer := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		hello.Version = acpBridgeProtocolVersion
		hello.Type = "hello"
		bridge.handleAttach(server, bufio.NewReader(server), hello)
	}()
	t.Cleanup(func() {
		_ = peer.Close()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("attach did not stop")
		}
	})
	return peer, bufio.NewReader(peer)
}

func newTestAcpBridge() *acpBridge {
	now := time.Now()
	return &acpBridge{
		id:                   "0123456789abcdef0123456789abcdef",
		done:                 make(chan struct{}),
		state:                "running",
		startedAt:            now,
		lastActivity:         now,
		clients:              map[string]*acpBridgeClient{},
		pendingRequests:      map[string]struct{}{},
		inFlightTurns:        map[string]struct{}{},
		sessionSetupRequests: map[string]string{},
	}
}

func shortUnixSocketDir(t *testing.T) string {
	t.Helper()
	// Keep the path well under the AF_UNIX sun_path limit. t.TempDir() on
	// macOS lives under a long /var/folders prefix and bind() fails there.
	root := os.TempDir()
	if runtime.GOOS != "windows" {
		if _, err := os.Stat("/tmp"); err == nil {
			root = "/tmp"
		}
	}
	dir, err := os.MkdirTemp(root, "mmx-")
	if err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	t.Cleanup(func() {
		_ = os.RemoveAll(dir)
	})
	return dir
}

func isolateTestRuntime(t *testing.T) {
	t.Helper()
	setTestHomeDir(t, t.TempDir())
	t.Setenv("XDG_RUNTIME_DIR", "")
}

// deadlineRecordingConn forwards I/O and deadlines to a real pipe while making
// deadline installation and clearing observable without waiting for wall time.
type deadlineRecordingConn struct {
	net.Conn
	readDeadlines, writeDeadlines chan time.Time
}

func newDeadlineTestPipe(t *testing.T) (*deadlineRecordingConn, net.Conn) {
	t.Helper()
	conn, peer := net.Pipe()
	t.Cleanup(func() { _ = conn.Close(); _ = peer.Close() })
	if err := peer.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	return &deadlineRecordingConn{Conn: conn, readDeadlines: make(chan time.Time, 16), writeDeadlines: make(chan time.Time, 16)}, peer
}

func (c *deadlineRecordingConn) SetReadDeadline(deadline time.Time) error {
	err := c.Conn.SetReadDeadline(deadline)
	c.readDeadlines <- deadline
	return err
}

func (c *deadlineRecordingConn) SetWriteDeadline(deadline time.Time) error {
	err := c.Conn.SetWriteDeadline(deadline)
	c.writeDeadlines <- deadline
	return err
}

func assertTestDeadline(t *testing.T, deadlines <-chan time.Time, cleared bool) {
	t.Helper()
	select {
	case deadline := <-deadlines:
		if deadline.IsZero() != cleared || (!cleared && !deadline.After(time.Now())) {
			t.Fatalf("deadline = %v, want cleared=%t or a future deadline", deadline, cleared)
		}
	case <-time.After(time.Second):
		t.Fatalf("deadline was not set, want cleared=%t", cleared)
	}
}

// foregroundHistoryFallbackHistoryLocked renders the frame a redraw pause
// would fall back to: the screen model's picture, or nothing when it has no
// visible content.
func (s *muxServer) foregroundHistoryFallbackHistoryLocked(
	window *muxWindow,
) []byte {
	if window == nil || window.closed || !window.supportsForegroundRedrawLocked() {
		return nil
	}
	screen := window.screenLocked()
	if !screen.HasVisibleContent() {
		return nil
	}
	return screen.RenderFrame()
}

// redrawFallbackHistory renders the frame retained by the window's current
// redraw pause, or nil when the pause kept no screen snapshot.
func redrawFallbackHistory(window *muxWindow) []byte {
	if window.redrawForwardingFallbackScreen == nil {
		return nil
	}
	return window.redrawForwardingFallbackScreen.RenderFrame()
}

// activeReplayLocked is the active window's reattach replay without the
// store-only image follow-up.
func (s *muxServer) activeReplayLocked() []byte {
	replay, _ := s.activeReplayWithImageFollowUpLocked()
	return replay
}

// replayBytesLocked is window's reattach replay without the store-only image
// follow-up.
func (s *muxServer) replayBytesLocked(window *muxWindow) []byte {
	replay, _ := s.replayBytesWithImageFollowUpLocked(window, nil)
	return replay
}

// kittyImageReplayLocked is the retained-image replay without its root set.
func (w *muxWindow) kittyImageReplayLocked(clientHas map[string]uint32) []byte {
	out, _ := w.kittyImageReplaySelectionLocked(clientHas)
	return out
}

func (s *terminalScreen) RenderFrame() []byte {
	return s.RenderFrameReplacing(nil)
}

func (s *terminalScreen) RenderMainScreen() []byte {
	return s.RenderMainScreenReplacing(nil)
}

func (c *attachClient) expectTerminalResponses(windowID string, count int) {
	c.expectTerminalResponsesUntilDelivered(windowID, count, 0)
}

func (w *muxWindow) appendHistoryLocked(chunk []byte) {
	w.appendHistoryReportingCursorLocked(chunk, nil)
}

func (s *muxServer) foregroundHistoryFallbackReplayLocked(
	window *muxWindow,
	screen *terminalScreen,
) []byte {
	return s.foregroundHistoryFallbackReplayForClientLocked(window, screen, nil)
}

// lastPublishedExitCode is the exit code carried by the most recent state
// event in the bridge's retained replay, or nil before the provider exited.
func lastPublishedExitCode(bridge *acpBridge) *int {
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	for index := len(bridge.replay) - 1; index >= 0; index-- {
		if message := bridge.replay[index].message; message.Type == "state" {
			return message.ExitCode
		}
	}
	return nil
}

// holdRedrawPauseLocked keeps window's current redraw pause until the test
// resumes it with the returned generation. The pause's own timer resumes only
// the generation it began, and a loaded -race run can reach it before the test
// has handled the output the pause should hold. Callers hold server.mu and
// call it right after the pause begins.
func holdRedrawPauseLocked(window *muxWindow) int {
	window.redrawForwardingGeneration++
	return window.redrawForwardingGeneration
}

// stubProcessMetadata restores the process lookups that a test replaces.
func stubProcessMetadata(t *testing.T) {
	t.Helper()
	originalTable := processTableForMetadata
	originalOpenFiles := processOpenFilePathsForMetadata
	originalWorkingDirectory := processWorkingDirectoryForMetadata
	originalProcessStart := processStartedAtForMetadata
	t.Cleanup(func() {
		processTableForMetadata = originalTable
		processOpenFilePathsForMetadata = originalOpenFiles
		processWorkingDirectoryForMetadata = originalWorkingDirectory
		processStartedAtForMetadata = originalProcessStart
	})
}
