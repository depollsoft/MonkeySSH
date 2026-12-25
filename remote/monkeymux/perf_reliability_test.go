package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type blockingWritePty struct {
	mu      sync.Mutex
	writes  [][]byte
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (p *blockingWritePty) Read([]byte) (int, error) { return 0, io.EOF }

func (p *blockingWritePty) Write(b []byte) (int, error) {
	p.once.Do(func() { close(p.entered) })
	<-p.release
	p.mu.Lock()
	p.writes = append(p.writes, append([]byte(nil), b...))
	p.mu.Unlock()
	return len(b), nil
}

func (p *blockingWritePty) Resize(int, int) error { return nil }
func (p *blockingWritePty) Close() error          { return nil }

func (p *blockingWritePty) written() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]string, len(p.writes))
	for i, w := range p.writes {
		out[i] = string(w)
	}
	return out
}

func readControlResponseByID(
	t *testing.T,
	dec *json.Decoder,
	conn net.Conn,
	id string,
	timeout time.Duration,
) controlResponse {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(timeout))
	defer conn.SetReadDeadline(time.Time{})
	for {
		var resp controlResponse
		if err := dec.Decode(&resp); err != nil {
			t.Fatalf("read response %q: %v", id, err)
		}
		if resp.ID == id {
			return resp
		}
	}
}

func TestInjectInputBlockedPtyDoesNotStallControlLoop(t *testing.T) {
	pty := &blockingWritePty{
		entered: make(chan struct{}),
		release: make(chan struct{}),
	}
	window := &muxWindow{id: "@1", pty: pty, lastActivity: time.Now()}
	server := newMuxServer("test")
	server.windows = []*muxWindow{window}
	server.activeID = window.id

	serverConn, clientConn := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.handleControl(serverConn, bufio.NewReader(serverConn))
	}()
	defer func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
		select {
		case <-pty.release:
		default:
			close(pty.release)
		}
		<-done
	}()

	enc := json.NewEncoder(clientConn)
	dec := json.NewDecoder(clientConn)
	// Drain initial hello and window_list.
	_ = clientConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	for i := 0; i < 2; i++ {
		var initial controlResponse
		if err := dec.Decode(&initial); err != nil {
			t.Fatalf("read initial control frame %d: %v", i, err)
		}
	}

	// Enqueue two inject_input requests to the blocked window.
	if err := enc.Encode(controlMessage{ID: "inj-1", Type: "inject_input", WindowID: "@1", Data: "first"}); err != nil {
		t.Fatal(err)
	}
	if err := enc.Encode(controlMessage{ID: "inj-2", Type: "inject_input", WindowID: "@1", Data: "second"}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-pty.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("first inject_input did not reach PTY Write")
	}

	// Control loop must remain responsive while PTY Write is blocked.
	if err := enc.Encode(controlMessage{ID: "ping-1", Type: "ping"}); err != nil {
		t.Fatal(err)
	}
	pong := readControlResponseByID(t, dec, clientConn, "ping-1", time.Second)
	if pong.Type != "pong" || pong.Status != "ok" {
		t.Fatalf("pong = %+v, want pong ok", pong)
	}

	// Unblock PTY writes and verify FIFO ordering + completion replies.
	close(pty.release)
	r1 := readControlResponseByID(t, dec, clientConn, "inj-1", 2*time.Second)
	r2 := readControlResponseByID(t, dec, clientConn, "inj-2", 2*time.Second)
	if r1.Type != "input_injected" || r2.Type != "input_injected" {
		t.Fatalf("inject replies = %+v, %+v; want input_injected", r1, r2)
	}
	got := pty.written()
	if len(got) != 2 || got[0] != "first" || got[1] != "second" {
		t.Fatalf("PTY writes = %#v, want [first second]", got)
	}
}

func TestInjectInputQueueOverflowReturnsError(t *testing.T) {
	origLimit := windowInjectInputQueueLimit
	windowInjectInputQueueLimit = 8
	defer func() { windowInjectInputQueueLimit = origLimit }()

	pty := &blockingWritePty{
		entered: make(chan struct{}),
		release: make(chan struct{}),
	}
	defer close(pty.release)
	window := &muxWindow{id: "@1", pty: pty, lastActivity: time.Now()}
	server := newMuxServer("test")
	server.windows = []*muxWindow{window}
	server.activeID = window.id

	if err := server.enqueueWindowInjectedInputWithSubmit("@1", []byte("123456"), false, false, 0, false, nil); err != nil {
		t.Fatalf("first enqueue failed: %v", err)
	}
	select {
	case <-pty.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("first write did not start")
	}
	// Now queue is empty while first write is in flight; fill the queue to limit.
	if err := server.enqueueWindowInjectedInputWithSubmit("@1", []byte("123456"), false, false, 0, false, nil); err != nil {
		t.Fatalf("second enqueue failed: %v", err)
	}
	if err := server.enqueueWindowInjectedInputWithSubmit("@1", []byte("123456"), false, false, 0, false, nil); err != errWindowInputQueueFull {
		t.Fatalf("overflow enqueue err = %v, want %v", err, errWindowInputQueueFull)
	}
}

func TestFocusAndThemeChangedPreserveFIFOOrderOffControlLoop(t *testing.T) {
	const (
		lightHint = "\x1b[?997;2n"
		darkHint  = "\x1b[?997;1n"
	)
	pty := &blockingWritePty{
		entered: make(chan struct{}),
		release: make(chan struct{}),
	}
	window := &muxWindow{
		id:           "@1",
		pty:          pty,
		lastActivity: time.Now(),
		privateModes: map[string]bool{"2031": true},
	}
	server := newMuxServer("test")
	server.windows = []*muxWindow{window}
	server.activeID = window.id

	serverConn, clientConn := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		server.handleControl(serverConn, bufio.NewReader(serverConn))
	}()
	defer func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
		select {
		case <-pty.release:
		default:
			close(pty.release)
		}
		<-done
	}()

	enc := json.NewEncoder(clientConn)
	dec := json.NewDecoder(clientConn)
	_ = clientConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	for i := 0; i < 2; i++ {
		var initial controlResponse
		if err := dec.Decode(&initial); err != nil {
			t.Fatalf("read initial control frame %d: %v", i, err)
		}
	}

	// Send focus_changed(light) followed immediately by theme_changed(dark).
	if err := enc.Encode(controlMessage{ID: "focus-1", Type: "focus_changed", Data: lightHint}); err != nil {
		t.Fatal(err)
	}
	if err := enc.Encode(controlMessage{ID: "theme-2", Type: "theme_changed", Data: darkHint}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-pty.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("first theme hint write did not reach PTY Write")
	}

	// Control loop must stay responsive while the first theme write is blocked.
	if err := enc.Encode(controlMessage{ID: "ping-1", Type: "ping"}); err != nil {
		t.Fatal(err)
	}
	pong := readControlResponseByID(t, dec, clientConn, "ping-1", time.Second)
	if pong.Type != "pong" || pong.Status != "ok" {
		t.Fatalf("pong = %+v, want pong ok", pong)
	}

	// Release PTY writes and confirm strict FIFO delivery: light then dark.
	close(pty.release)
	r1 := readControlResponseByID(t, dec, clientConn, "focus-1", 2*time.Second)
	r2 := readControlResponseByID(t, dec, clientConn, "theme-2", 2*time.Second)
	if r1.Type != "focus_hint_sent" || r2.Type != "theme_hint_ack" {
		t.Fatalf("responses = %+v, %+v; want focus_hint_sent then theme_hint_ack", r1, r2)
	}
	got := pty.written()
	if len(got) != 2 || got[0] != lightHint || got[1] != darkHint {
		t.Fatalf("PTY writes = %#v, want [%q %q]", got, lightHint, darkHint)
	}
	server.mu.Lock()
	finalHint := string(server.themeHint)
	server.mu.Unlock()
	if finalHint != darkHint {
		t.Fatalf("server.themeHint = %q, want %q", finalHint, darkHint)
	}
}

func TestInPlaceRedrawForegroundProcessGroupRateLimited(t *testing.T) {
	orig := foregroundProcessGroupForWindow
	defer func() { foregroundProcessGroupForWindow = orig }()
	var calls atomic.Int32
	foregroundProcessGroupForWindow = func(*muxWindow) int {
		calls.Add(1)
		return 77
	}
	window := &muxWindow{
		id:                   "@1",
		command:              "zsh",
		interactiveShell:     true,
		foregroundPid:        77,
		foregroundCommand:    "codex",
		foregroundCommandPid: 77,
		lastActivity:         time.Now(),
	}
	frame := []byte("line1\r\n\x1b[A\rredrawn")
	for i := 0; i < 20; i++ {
		window.appendHistoryReportingCursorLocked(frame, nil)
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("foregroundProcessGroupForWindow calls = %d, want 1", got)
	}
	// Exec'ing a new command clears inPlaceRedrawPid and allows an immediate re-query.
	window.noteForegroundCommandLocked(77, "vim")
	window.appendHistoryReportingCursorLocked(frame, nil)
	if got := calls.Load(); got != 2 {
		t.Fatalf("foregroundProcessGroupForWindow calls after exec = %d, want 2", got)
	}
}

func TestRedrawForwardingBuffersBoundedDuringPause(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{
		id:                "@1",
		index:             0,
		foregroundCommand: "codex",
		lastActivity:      time.Now(),
		privateModes:      map[string]bool{"1049": true},
	}
	server.windows = []*muxWindow{window}
	server.activeID = "@1"
	conn := &recordingConn{}
	client := newAttachClient(conn, controlMessage{ClientID: "c1", Width: 80, Height: 24})
	defer client.close()
	server.mu.Lock()
	server.attachClients = map[net.Conn]*attachClient{conn: client}
	server.attachConn = conn
	server.publishedWidth = 80
	server.publishedHeight = 24
	window.redrawForwardingPaused = true
	window.redrawForwardingGeneration = 1
	window.redrawForwardingReplay = []byte("\x1b[2J")
	window.redrawForwardingPrimaryConn = conn
	server.mu.Unlock()

	// Stream 3 MiB of output during the pause.
	chunk := bytes.Repeat([]byte("abcdefghij0123456789\r\n"), 1500) // ~33 KiB
	for i := 0; i < 96; i++ {
		server.handleWindowOutput("@1", chunk)
	}

	server.mu.Lock()
	bufLen := len(window.redrawForwardingBuffer)
	failoverLen := len(window.redrawForwardingFailoverBuffer)
	secLen := len(window.redrawForwardingSecondaryBuffer)
	overflowed := window.redrawForwardingOverflowed
	hasVisible := window.redrawForwardingHasVisible
	server.mu.Unlock()

	if bufLen > foregroundRedrawPauseHardLimitBytes ||
		failoverLen > foregroundRedrawPauseHardLimitBytes ||
		secLen > foregroundRedrawPauseHardLimitBytes {
		t.Fatalf("pause buffers exceeded hard limit %d: primary=%d failover=%d secondary=%d",
			foregroundRedrawPauseHardLimitBytes, bufLen, failoverLen, secLen)
	}
	if !overflowed {
		t.Fatal("redrawForwardingOverflowed = false, want true")
	}
	if !hasVisible {
		t.Fatal("redrawForwardingHasVisible = false, want true")
	}
}

func TestAcpBridgeStalledReplayTimesOutAndReleasesReplayReaders(t *testing.T) {
	t.Parallel()
	bridge := &acpBridge{
		id:                 "0123456789abcdef0123456789abcdef",
		state:              "running",
		clients:            map[string]*acpBridgeClient{},
		pendingRequests:    map[string]struct{}{},
		inFlightTurns:      map[string]struct{}{},
		clientWriteTimeout: 50 * time.Millisecond,
		done:               make(chan struct{}),
	}
	payload := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":"` + strings.Repeat("x", 8192) + `"}}}`)
	for i := 0; i < 12; i++ {
		if !bridge.publish("output", payload, "", nil) {
			t.Fatalf("publish %d failed", i)
		}
	}

	serverConn, clientConn := net.Pipe()
	defer serverConn.Close()
	defer clientConn.Close()
	// Deliberately never read from clientConn so writes stall immediately once
	// bufio.Writer flushes the first 32 KiB.
	bridge.mu.Lock()
	client := &acpBridgeClient{
		id:          "stalled-client",
		conn:        serverConn,
		send:        make(chan acpWireMessage, acpClientLiveQueueCapacity),
		done:        make(chan struct{}),
		displaced:   make(chan struct{}),
		replay:      bridge.replay,
		replayAfter: 0,
	}
	bridge.replayReaders++
	bridge.clients[client.id] = client
	bridge.mu.Unlock()

	done := make(chan struct{})
	go func() {
		defer close(done)
		bridge.writeClient(client)
	}()

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("stalled writeClientReplay did not time out")
	}

	bridge.mu.Lock()
	readers := bridge.replayReaders
	clients := len(bridge.clients)
	bridge.mu.Unlock()
	if readers != 0 {
		t.Fatalf("replayReaders = %d, want 0", readers)
	}
	if clients != 0 {
		t.Fatalf("remaining clients = %d, want 0", clients)
	}
}

func TestAcpBridgeLiveStreamingBufferedDelivery(t *testing.T) {
	t.Parallel()
	bridge := &acpBridge{
		id:                 "abcdef0123456789abcdef0123456789",
		state:              "running",
		clients:            map[string]*acpBridgeClient{},
		pendingRequests:    map[string]struct{}{},
		inFlightTurns:      map[string]struct{}{},
		clientWriteTimeout: time.Second,
		done:               make(chan struct{}),
	}
	serverConn, clientConn := net.Pipe()
	defer serverConn.Close()
	defer clientConn.Close()

	client := &acpBridgeClient{
		id:        "live-client",
		conn:      serverConn,
		send:      make(chan acpWireMessage, acpClientLiveQueueCapacity),
		done:      make(chan struct{}),
		displaced: make(chan struct{}),
	}
	bridge.mu.Lock()
	bridge.clients[client.id] = client
	bridge.mu.Unlock()

	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		bridge.writeClient(client)
	}()

	const count = 25
	readerDone := make(chan []uint64, 1)
	go func() {
		reader := bufio.NewReader(clientConn)
		seqs := make([]uint64, 0, count)
		for len(seqs) < count {
			frame, err := readAcpWireFrame(reader)
			if err != nil {
				break
			}
			seqs = append(seqs, frame.Sequence)
		}
		readerDone <- seqs
	}()

	for i := 0; i < count; i++ {
		if !bridge.publish("output", json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk"}}}`), "", nil) {
			t.Fatalf("publish %d failed", i)
		}
	}

	select {
	case seqs := <-readerDone:
		if len(seqs) != count {
			t.Fatalf("received %d frames, want %d", len(seqs), count)
		}
		for i, seq := range seqs {
			if seq != uint64(i+1) {
				t.Fatalf("frame[%d].Sequence = %d, want %d", i, seq, i+1)
			}
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out reading buffered live ACP frames")
	}

	bridge.detachClient(client.id)
	select {
	case <-writerDone:
	case <-time.After(2 * time.Second):
		t.Fatal("writeClient did not exit after detach")
	}
}

func TestAcpWireFrameDisablesHTMLEscaping(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	msg := acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    "output",
		Data:    json.RawMessage(`{"text":"a < b && c > d"}`),
	}
	if err := writeAcpWireFrame(&buf, msg); err != nil {
		t.Fatalf("writeAcpWireFrame failed: %v", err)
	}
	got := buf.String()
	if strings.Contains(got, `\u003c`) || strings.Contains(got, `\u003e`) || strings.Contains(got, `\u0026`) {
		t.Fatalf("writeAcpWireFrame HTML-escaped payload: %s", got)
	}
	if !strings.Contains(got, `a < b && c > d`) {
		t.Fatalf("writeAcpWireFrame missing literal operators: %s", got)
	}
}

func TestAcpBridgeRecordAckTrimsAcknowledgedReplay(t *testing.T) {
	t.Parallel()
	bridge := &acpBridge{
		id:                   "ack-trim-test",
		state:                "running",
		startedAt:            time.Now(),
		lastActivity:         time.Now(),
		clients:              map[string]*acpBridgeClient{},
		ackedReplayKeepBytes: 512,
	}
	client := &acpBridgeClient{
		id:        "c1",
		send:      make(chan acpWireMessage, 32),
		done:      make(chan struct{}),
		displaced: make(chan struct{}),
	}
	bridge.clients[client.id] = client

	payload := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"pad":"` + strings.Repeat("x", 200) + `"}}`)
	for i := 0; i < 10; i++ {
		if !bridge.publish("output", payload, "", nil) {
			t.Fatalf("publish %d failed", i)
		}
	}
	beforeLen := len(bridge.replay)
	beforeBytes := bridge.replayBytes
	if beforeLen != 10 {
		t.Fatalf("expected 10 replay events before ack, got %d", beforeLen)
	}

	bridge.recordAck(client.id, 8)
	bridge.mu.Lock()
	afterLen := len(bridge.replay)
	afterBytes := bridge.replayBytes
	firstSeq := bridge.replay[0].message.Sequence
	bridge.mu.Unlock()

	if afterLen >= beforeLen || afterBytes >= beforeBytes {
		t.Fatalf("expected ack to trim replay: len %d->%d bytes %d->%d", beforeLen, afterLen, beforeBytes, afterBytes)
	}
	if firstSeq <= 1 || firstSeq > 9 {
		t.Fatalf("unexpected oldest retained sequence after ack(8): %d", firstSeq)
	}
}

func TestAgentSessionWatchPollIntervalBackoff(t *testing.T) {
	t.Parallel()
	watch := &agentSessionWatch{}
	want := []time.Duration{
		2 * time.Second,
		2 * time.Second,
		2 * time.Second,
		2 * time.Second,
		4 * time.Second,
		8 * time.Second,
		16 * time.Second,
		30 * time.Second,
		30 * time.Second,
	}
	for polls, expected := range want {
		watch.unresolvedPolls = polls
		if got := watch.pollInterval(); got != expected {
			t.Fatalf("unresolvedPolls=%d: pollInterval() = %v, want %v", polls, got, expected)
		}
	}
}
