package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

const testAcpStreamBridgeID = "0123456789abcdef0123456789abcdef"

type acpStreamTestHarness struct {
	t       *testing.T
	server  *muxServer
	client  net.Conn
	decoder *json.Decoder
	done    chan struct{}
	bridges chan net.Conn
}

// connectControlTestHarness serves one control connection to server. The first
// frames, hello and window_list, are left unread.
func connectControlTestHarness(t *testing.T, server *muxServer) *acpStreamTestHarness {
	t.Helper()
	serverConn, clientConn := net.Pipe()
	h := &acpStreamTestHarness{
		t:       t,
		server:  server,
		client:  clientConn,
		decoder: json.NewDecoder(clientConn),
		done:    make(chan struct{}),
	}
	go func() {
		defer close(h.done)
		server.handleControl(serverConn, bufio.NewReader(serverConn))
	}()
	t.Cleanup(func() {
		_ = clientConn.Close()
		select {
		case <-h.done:
		case <-time.After(2 * time.Second):
			t.Error("control handler did not stop")
		}
	})
	return h
}

// newAcpStreamTestHarness serves one control connection and replaces bridge
// dialing with in-memory pipes, delivered to the test through bridges.
func newAcpStreamTestHarness(t *testing.T) *acpStreamTestHarness {
	t.Helper()
	server := newMuxServer("test")
	t.Cleanup(server.close)
	bridges := make(chan net.Conn, 4)
	original := dialAcpControlStreamBridge
	dialAcpControlStreamBridge = func(id string) (net.Conn, error) {
		if id != testAcpStreamBridgeID {
			return nil, errors.New("no bridge")
		}
		bridgeSide, serverSide := net.Pipe()
		bridges <- bridgeSide
		return serverSide, nil
	}
	t.Cleanup(func() { dialAcpControlStreamBridge = original })
	h := connectControlTestHarness(t, server)
	h.bridges = bridges
	if response := h.read(); response.Type != "hello" ||
		!containsString(response.Capabilities, acpControlStreamCapability) {
		t.Fatalf("hello = %#v, want %s capability", response, acpControlStreamCapability)
	}
	if response := h.read(); response.Type != "window_list" {
		t.Fatalf("second response = %q, want window_list", response.Type)
	}
	return h
}

func containsString(values []string, want string) bool {
	for _, value := range values {
		if value == want {
			return true
		}
	}
	return false
}

func (h *acpStreamTestHarness) read() controlResponse {
	h.t.Helper()
	if err := h.client.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		h.t.Fatal(err)
	}
	var response controlResponse
	if err := h.decoder.Decode(&response); err != nil {
		h.t.Fatalf("read control response: %v", err)
	}
	return response
}

// readUntilQuiet returns frames until none arrives within wait.
func (h *acpStreamTestHarness) readUntilQuiet(wait time.Duration) []controlResponse {
	h.t.Helper()
	var responses []controlResponse
	for {
		if err := h.client.SetReadDeadline(time.Now().Add(wait)); err != nil {
			h.t.Fatal(err)
		}
		var response controlResponse
		if err := h.decoder.Decode(&response); err != nil {
			var netErr net.Error
			if errors.As(err, &netErr) && netErr.Timeout() {
				// The decoder keeps a timed-out read's error; start a fresh one
				// over the bytes it had already buffered.
				h.decoder = json.NewDecoder(io.MultiReader(h.decoder.Buffered(), h.client))
				return responses
			}
			h.t.Fatalf("read control response: %v", err)
		}
		responses = append(responses, response)
	}
}

func (h *acpStreamTestHarness) write(request controlMessage) {
	h.t.Helper()
	if err := h.client.SetWriteDeadline(time.Now().Add(2 * time.Second)); err != nil {
		h.t.Fatal(err)
	}
	if err := json.NewEncoder(h.client).Encode(request); err != nil {
		h.t.Fatal(err)
	}
}

func (h *acpStreamTestHarness) open(stream string) net.Conn {
	h.t.Helper()
	h.write(controlMessage{
		ID:       "open-" + stream,
		Type:     "acp_stream_open",
		Stream:   stream,
		BridgeID: testAcpStreamBridgeID,
	})
	var bridge net.Conn
	select {
	case bridge = <-h.bridges:
	case <-time.After(2 * time.Second):
		h.t.Fatal("bridge was not dialed")
	}
	h.t.Cleanup(func() { _ = bridge.Close() })
	if response := h.read(); response.ID != "open-"+stream ||
		response.Type != "acp_stream_opened" || response.Stream != stream {
		h.t.Fatalf("open response = %#v", response)
	}
	return bridge
}

// waitAcpStreamBridgeClosed reports whether the server closed its end of the
// bridge pipe within two seconds.
func waitAcpStreamBridgeClosed(bridge net.Conn) bool {
	// net.Pipe refuses a deadline once either end is closed.
	if err := bridge.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		return errors.Is(err, io.ErrClosedPipe)
	}
	_, err := bridge.Read(make([]byte, 1))
	var netErr net.Error
	return err != nil && !(errors.As(err, &netErr) && netErr.Timeout())
}

func TestAcpControlStreamRelaysBothDirections(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")

	h.write(controlMessage{Type: "acp_stream_write", Stream: "s1", Data: "{\"type\":\"hello\"}\n"})
	line, err := bufio.NewReader(bridge).ReadString('\n')
	if err != nil || line != "{\"type\":\"hello\"}\n" {
		t.Fatalf("bridge read %q, %v", line, err)
	}

	go func() { _, _ = bridge.Write([]byte("{\"type\":\"welcome\"}\n")) }()
	response := h.read()
	if response.Type != "acp_stream_data" || response.Stream != "s1" ||
		response.Data != "{\"type\":\"welcome\"}\n" || response.Bytes != len(response.Data) {
		t.Fatalf("data frame = %#v", response)
	}
}

func TestAcpControlStreamHoldsOutputAtWindowUntilAcked(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")
	payload := bytes.Repeat([]byte("abcdefghijklmnopqrstuvwxyz0123456789\n"), (2*1024*1024)/37+1)
	writeDone := make(chan error, 1)
	go func() {
		_, err := bridge.Write(payload)
		writeDone <- err
	}()

	var received bytes.Buffer
	unacked := 0
	for _, response := range h.readUntilQuiet(300 * time.Millisecond) {
		if response.Type != "acp_stream_data" {
			t.Fatalf("unexpected frame %#v", response)
		}
		received.WriteString(response.Data)
		unacked += response.Bytes
	}
	if limit := acpControlStreamWindowBytes + acpControlStreamChunkBytes; unacked > limit || unacked == 0 {
		t.Fatalf("sent %d unacknowledged bytes, want 1..%d", unacked, limit)
	}

	deadline := time.Now().Add(10 * time.Second)
	for received.Len() < len(payload) && time.Now().Before(deadline) {
		h.write(controlMessage{Type: "acp_stream_ack", Stream: "s1", Bytes: unacked})
		unacked = 0
		for _, response := range h.readUntilQuiet(200 * time.Millisecond) {
			received.WriteString(response.Data)
			unacked += response.Bytes
		}
	}
	if !bytes.Equal(received.Bytes(), payload) {
		t.Fatalf("received %d bytes, want the %d written", received.Len(), len(payload))
	}
	if err := <-writeDone; err != nil {
		t.Fatalf("bridge write: %v", err)
	}
}

func TestAcpControlStreamNeverSplitsARune(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")
	// Offset by one byte so 32 KiB chunk edges fall inside 3- and 4-byte runes.
	payload := "x" + strings.Repeat("日本語🙂", 20000) + "\n"
	go func() { _, _ = bridge.Write([]byte(payload)) }()

	var received strings.Builder
	for received.Len() < len(payload) {
		response := h.read()
		if !utf8.ValidString(response.Data) {
			t.Fatal("a data frame carried a split rune")
		}
		received.WriteString(response.Data)
		h.write(controlMessage{Type: "acp_stream_ack", Stream: "s1", Bytes: response.Bytes})
	}
	if received.String() != payload {
		t.Fatal("relayed text differs from the bridge output")
	}
}

func TestUtf8CompletePrefix(t *testing.T) {
	smile := []byte("🙂")
	for _, test := range []struct {
		data []byte
		want int
	}{
		{nil, 0},
		{[]byte("abc"), 3},
		{append([]byte("ab"), smile[:1]...), 2},
		{append([]byte("ab"), smile[:3]...), 2},
		{append([]byte("ab"), smile...), 6},
		{[]byte{'a', 0xff}, 2},
		{[]byte{0x80, 0x80, 0x80, 0x80, 0x80}, 5},
	} {
		if got := utf8CompletePrefix(test.data); got != test.want {
			t.Errorf("utf8CompletePrefix(% x) = %d, want %d", test.data, got, test.want)
		}
	}
}

func TestAcpControlStreamReportsBridgeClose(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")
	_ = bridge.Close()
	response := h.read()
	if response.Type != "acp_stream_closed" || response.Stream != "s1" {
		t.Fatalf("close frame = %#v", response)
	}
	// The id is free again once the bridge side ends.
	h.open("s1")
}

func TestAcpControlStreamClientCloseClosesBridge(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridge := h.open("s1")
	h.write(controlMessage{Type: "acp_stream_close", Stream: "s1"})
	if !waitAcpStreamBridgeClosed(bridge) {
		t.Fatal("bridge stayed open after the client closed its stream")
	}
	// A client close needs no closed frame back.
	if responses := h.readUntilQuiet(200 * time.Millisecond); len(responses) != 0 {
		t.Fatalf("unexpected frames after client close: %#v", responses)
	}
}

func TestAcpControlStreamEndsWithControlConnection(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	bridges := []net.Conn{h.open("s1"), h.open("s2")}
	_ = h.client.Close()
	var wg sync.WaitGroup
	for _, bridge := range bridges {
		wg.Add(1)
		go func(bridge net.Conn) {
			defer wg.Done()
			if !waitAcpStreamBridgeClosed(bridge) {
				t.Error("bridge stayed open after its control connection closed")
			}
		}(bridge)
	}
	wg.Wait()
}

func TestAcpControlStreamRejectsBadOpens(t *testing.T) {
	h := newAcpStreamTestHarness(t)
	h.write(controlMessage{ID: "bad-id", Type: "acp_stream_open", Stream: "has space", BridgeID: testAcpStreamBridgeID})
	if response := h.read(); response.ID != "bad-id" || response.Status != "error" {
		t.Fatalf("invalid stream id response = %#v", response)
	}
	h.write(controlMessage{ID: "missing", Type: "acp_stream_open", Stream: "s9", BridgeID: strings.Repeat("f", 32)})
	if response := h.read(); response.ID != "missing" || response.Error != errAcpControlStreamBridge.Error() {
		t.Fatalf("missing bridge response = %#v", response)
	}
	h.open("s1")
	h.write(controlMessage{ID: "dup", Type: "acp_stream_open", Stream: "s1", BridgeID: testAcpStreamBridgeID})
	if response := h.read(); response.ID != "dup" || response.Error != errAcpControlStreamDuplicate.Error() {
		t.Fatalf("duplicate stream response = %#v", response)
	}
	// Writes and acks for an unknown stream are ignored, not fatal.
	h.write(controlMessage{Type: "acp_stream_write", Stream: "nope", Data: "x"})
	h.write(controlMessage{Type: "acp_stream_ack", Stream: "nope", Bytes: 5})
	h.write(controlMessage{ID: "ping", Type: "ping"})
	if response := h.read(); response.ID != "ping" || response.Type != "pong" {
		t.Fatalf("ping after unknown stream frames = %#v", response)
	}
}

func TestAcpControlStreamDataSkipsHTMLEscaping(t *testing.T) {
	frame, ok := encodeControlFrame(controlResponse{Type: "acp_stream_data", Stream: "s1", Data: "<a>&</a>", Bytes: 8})
	if !ok || !bytes.Contains(frame.data, []byte(`"data":"<a>&</a>"`)) || !bytes.HasSuffix(frame.data, []byte("\n")) {
		t.Fatalf("encoded frame = %q", frame.data)
	}
}

// Both relay loops fail when a bridge disconnects mid-write. If one loop's
// close lands before the other loop, which removed the stream, closes it,
// the remover must still report the stream closed.
func TestAcpControlStreamReportsCloseWhenTheOtherLoopClosedFirst(t *testing.T) {
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() { _ = serverConn.Close(); _ = clientConn.Close() })
	client := newControlClient(serverConn)
	stream := &acpControlStream{id: "s1", client: client}
	stream.cond = sync.NewCond(&stream.mu)
	client.acpStreams = map[string]*acpControlStream{"s1": stream}

	stream.close()
	stream.fail(errors.New("write failed"))

	if err := clientConn.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var response controlResponse
	if err := json.NewDecoder(clientConn).Decode(&response); err != nil {
		t.Fatalf("no closed frame: %v", err)
	}
	if response.Type != "acp_stream_closed" || response.Stream != "s1" {
		t.Fatalf("frame = %#v", response)
	}
	if client.acpControlStream("s1") != nil {
		t.Fatal("the failed stream stayed registered")
	}
}
