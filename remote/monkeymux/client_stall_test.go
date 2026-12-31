package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// phoneLink is a connection on which every write runs into its deadline after
// the peer took up to take bytes of it.
type phoneLink struct {
	net.Conn
	mu       sync.Mutex
	take     int
	taken    bytes.Buffer
	expired  int
	deadline time.Time
}

func (l *phoneLink) SetWriteDeadline(deadline time.Time) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.deadline = deadline
	return nil
}

func (l *phoneLink) Write(data []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.deadline.After(time.Now()) {
		return 0, errors.New("write without a deadline ahead")
	}
	if len(data) <= l.take {
		l.taken.Write(data)
		return len(data), nil
	}
	l.expired++
	l.taken.Write(data[:l.take])
	return l.take, os.ErrDeadlineExceeded
}

func (l *phoneLink) Close() error { return nil }

// The whole takes longer than the limit, but none of its pieces does.
func TestWriteWhileTakenKeepsASlowPeer(t *testing.T) {
	t.Parallel()
	const stall, pieces = time.Second, 8
	conn, peer := net.Pipe()
	defer conn.Close()
	defer peer.Close()
	data := bytes.Repeat([]byte("01234567"), pieces*attachWriteChunkBytes/8)
	received := make(chan []byte, 1)
	go func() {
		taken := make([]byte, len(data))
		for piece := range pieces {
			time.Sleep(stall / 4)
			if _, err := io.ReadFull(peer, taken[piece*attachWriteChunkBytes:][:attachWriteChunkBytes]); err != nil {
				break
			}
		}
		received <- taken
	}()
	started := time.Now()
	written, err := writeWhileTaken(conn, data, stall)
	if err != nil || written != len(data) {
		t.Fatalf("wrote %d of %d bytes, %v", written, len(data), err)
	}
	if took := time.Since(started); took <= stall {
		t.Fatalf("took %v, within the limit of %v, the test shows nothing", took, stall)
	}
	if !bytes.Equal(<-received, data) {
		t.Fatal("the peer received something else")
	}
}

// Nor does the part that a peer took before it stopped start the time again.
func TestWriteWhileTakenGivesUpOnAPeerThatStopped(t *testing.T) {
	t.Parallel()
	for _, take := range []int{0, 7_000} {
		link := &phoneLink{take: take}
		written, err := writeWhileTaken(link, make([]byte, 100_000), time.Minute)
		if written != take || !errors.Is(err, os.ErrDeadlineExceeded) || link.expired != 1 {
			t.Fatalf("wrote %d bytes in %d tries, %v; want %d in one try and its deadline",
				written, link.expired, err, take)
		}
	}
}

// The limit has to outlast what a blocked writer cannot see on Linux, about
// 160 KB on their way to the phone, on a link of 64 kbit/s.
func TestClientStallTimeoutLetsASlowLinkThrough(t *testing.T) {
	t.Parallel()
	const unseen, bytesPerSecond = 160 * 1024, 64_000 / 8
	for name, limit := range map[string]time.Duration{
		"chat":               newTestAcpBridge().clientWriteTimeoutDuration(),
		"control connection": clientStallTimeout,
	} {
		if needed := time.Duration(unseen/bytesPerSecond) * time.Second; limit <= needed {
			t.Errorf("%s: limit %v, but such a link needs %v", name, limit, needed)
		}
	}
}

// A phone that stands still for longer than two seconds while its chat opens
// used to lose the chat, and the control connection with every chat on it.
func TestPausedPhoneKeepsItsChatAndControlConnection(t *testing.T) {
	t.Parallel()
	const pause = socketTimeout + socketTimeout/4
	t.Run("chat", func(t *testing.T) {
		t.Parallel()
		bridge := newTestAcpBridge()
		client, conn := newLoadBackpressureClient(t, bridge)
		bridge.publish("output", stallTestUpdate(1000), "", nil)
		time.Sleep(pause)
		bridge.publish("output", stallTestUpdate(1000), "", nil)
		expectStallFrames(t, conn, 1, 2)
		select {
		case <-client.done:
			t.Fatal("the chat was cut off")
		default:
		}
	})
	t.Run("control connection", func(t *testing.T) {
		t.Parallel()
		conn, peer := net.Pipe()
		t.Cleanup(func() { _ = conn.Close(); _ = peer.Close() })
		client := newControlClient(conn)
		client.send(controlResponse{Type: "pong", ID: "1"})
		client.send(controlResponse{Type: "pong", ID: "2"})
		time.Sleep(pause)
		_ = peer.SetReadDeadline(time.Now().Add(10 * time.Second))
		decoder := json.NewDecoder(peer)
		for _, want := range []string{"1", "2"} {
			var response controlResponse
			if err := decoder.Decode(&response); err != nil || response.ID != want {
				t.Fatalf("response = %q, %v; want %q", response.ID, err, want)
			}
		}
	})
}

func TestControlClientThatTakesNothingIsDisconnected(t *testing.T) {
	t.Parallel()
	client := newControlClient(&phoneLink{})
	client.send(controlResponse{Type: "pong"})
	select {
	case <-client.finished:
	case <-time.After(10 * time.Second):
		t.Fatal("the client is still connected")
	}
}

func stallTestUpdate(size int) json.RawMessage {
	return json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"` + strings.Repeat("x", size) + `"}}}}`)
}

func expectStallFrames(t *testing.T, conn net.Conn, from, to uint64) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	reader := bufio.NewReaderSize(conn, attachWriteChunkBytes)
	for want := from; want <= to; want++ {
		frame, err := readAcpWireFrame(reader)
		if err != nil || frame.Sequence != want {
			t.Fatalf("frame = %d, %v; want %d", frame.Sequence, err, want)
		}
	}
}

func stallTestQueue(capacity int) *acpBridgeClient {
	return &acpBridgeClient{
		send: make(chan acpWireMessage, capacity),
		done: make(chan struct{}),
		room: make(chan struct{}, 1),
	}
}

func TestAcpClientQueueIsLimitedInBytes(t *testing.T) {
	t.Parallel()
	client := stallTestQueue(acpClientLiveQueueCapacity)
	frame := acpWireMessage{Data: make(json.RawMessage, 1<<20)}
	expect := func(queued bool, frames int, size int64) {
		t.Helper()
		if got := tryEnqueueAcpClient(client, frame); got != queued {
			t.Fatalf("queued = %t, want %t", got, queued)
		}
		if len(client.send) != frames || client.queuedBytes.Load() != size {
			t.Fatalf("%d frames of %d bytes wait, want %d of %d",
				len(client.send), client.queuedBytes.Load(), frames, size)
		}
	}
	for i := 1; i <= 16; i++ {
		expect(true, i, int64(i)<<20)
	}
	// Refused, and not left in the queue either.
	expect(false, 16, 16<<20)
	client.noteTaken(<-client.send)
	expect(true, 16, 16<<20)
	for len(client.send) > 0 {
		client.noteTaken(<-client.send)
	}
	// A picture larger than the whole limit reaches a client that keeps up.
	frame.Data = make(json.RawMessage, 20<<20)
	expect(true, 1, 20<<20)
	expect(false, 1, 20<<20)
	client.noteTaken(<-client.send)
	expect(true, 1, 20<<20)
}

func TestAcpClientQueueCountsRefusedFramesOnce(t *testing.T) {
	t.Parallel()
	client := stallTestQueue(1)
	frame := acpWireMessage{Data: json.RawMessage(`"0123456789"`)}
	for i, want := range []bool{true, false, false} {
		if got := tryEnqueueAcpClient(client, frame); got != want {
			t.Fatalf("frame %d queued = %t, want %t", i, got, want)
		}
	}
	if got := client.queuedBytes.Load(); got != int64(len(frame.Data)) {
		t.Fatalf("%d bytes counted for one frame of %d", got, len(frame.Data))
	}
	client.noteTaken(<-client.send)
	close(client.done)
	if tryEnqueueAcpClient(client, frame) || client.queuedBytes.Load() != 0 {
		t.Fatalf("a client that is gone has %d bytes queued", client.queuedBytes.Load())
	}
}

// The writer takes frames while others are being queued.
func TestAcpClientQueueCountDoesNotDrift(t *testing.T) {
	t.Parallel()
	client := stallTestQueue(4)
	var senders sync.WaitGroup
	for sender := range 4 {
		senders.Go(func() {
			for i := range 5_000 {
				tryEnqueueAcpClient(client, acpWireMessage{Data: make(json.RawMessage, 1+(sender+i)%50)})
			}
		})
	}
	sent := make(chan struct{})
	go func() { senders.Wait(); close(sent) }()
	for {
		select {
		case message := <-client.send:
			client.noteTaken(message)
			if queued := client.queuedBytes.Load(); queued < 0 {
				t.Fatalf("%d bytes queued", queued)
			}
			continue
		case <-sent:
		}
		break
	}
	for len(client.send) > 0 {
		client.noteTaken(<-client.send)
	}
	if queued := client.queuedBytes.Load(); queued != 0 {
		t.Fatalf("%d bytes left in an empty queue", queued)
	}
}

// The frames of a history load can be large. The agent waits before they
// reach the limit, or the phone would lose the load and start it again.
func TestAcpHistoryLoadWaitsForAClientBehindByBytes(t *testing.T) {
	t.Parallel()
	const count, size = 30, 1 << 20
	bridge := newTestAcpBridge()
	client, conn := newLoadBackpressureClient(t, bridge)
	stdout, output := io.Pipe()
	go func() {
		for range count {
			if _, err := fmt.Fprintf(output, "%s\n", stallTestUpdate(size)); err != nil {
				return
			}
		}
		_ = output.Close()
	}()
	go bridge.readProviderOutput(stdout)
	deadline := time.Now().Add(30 * time.Second)
	for client.queuedBytes.Load() < acpLoadQueueHighWaterBytes-2*size && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	// Long enough for an agent that does not wait to write everything.
	time.Sleep(300 * time.Millisecond)
	if queued := client.queuedBytes.Load(); queued < acpLoadQueueHighWaterBytes-2*size ||
		queued > acpLoadQueueHighWaterBytes {
		t.Fatalf("%d bytes wait for the client, want almost %d", queued, acpLoadQueueHighWaterBytes)
	}
	expectStallFrames(t, conn, 1, count)
	select {
	case <-client.done:
		t.Fatal("the client was detached")
	default:
	}
}

// One frame can take longer than a client may take nothing, a picture on a
// phone's link for example. As long as parts of it arrive, the load waits.
func TestAcpHistoryLoadWaitsWhileALargeFrameArrives(t *testing.T) {
	t.Parallel()
	const count, size = 4, 4 << 20
	bridge := newTestAcpBridge()
	bridge.loadClientStall = 500 * time.Millisecond
	client, conn := newLoadBackpressureClient(t, bridge)
	stdout, output := io.Pipe()
	go func() {
		for range count {
			if _, err := fmt.Fprintf(output, "%s\n", stallTestUpdate(size)); err != nil {
				return
			}
		}
		_ = output.Close()
	}()
	go bridge.readProviderOutput(stdout)
	// At least a second for each frame.
	expectStallFrames(t, slowReadConn{conn, 8 * time.Millisecond}, 1, count)
	select {
	case <-client.done:
		t.Fatal("the client was detached")
	default:
	}
}

// The load's answer does not wait, so there must be room for it after the
// largest update.
func TestAcpHistoryLoadLeavesRoomForItsAnswer(t *testing.T) {
	t.Parallel()
	const small = 8
	bridge := newTestAcpBridge()
	client, conn := newLoadBackpressureClient(t, bridge)
	stdout, output := io.Pipe()
	go func() {
		// The writer takes the first and blocks on it, the others wait.
		for range small {
			if _, err := fmt.Fprintf(output, "%s\n", stallTestUpdate(1000*1000)); err != nil {
				return
			}
		}
		if _, err := fmt.Fprintf(output, "%s\n", stallTestUpdate(10*1000*1000)); err != nil {
			return
		}
		_, _ = fmt.Fprintln(output, `{"jsonrpc":"2.0","id":1,"result":{}}`)
		_ = output.Close()
	}()
	go bridge.readProviderOutput(stdout)
	deadline := time.Now().Add(30 * time.Second)
	for client.queuedBytes.Load() < (small-1)*1000*1000 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	// Long enough for the large update and the answer, if nothing waits.
	time.Sleep(300 * time.Millisecond)
	expectStallFrames(t, conn, 1, small+2)
	select {
	case <-client.done:
		t.Fatal("the client was detached")
	default:
	}
}

// A single update can be larger than the entire live queue. Even when
// the writer is busy with the previous frame, the load must still finish.
func TestAcpHistoryLoadAnswerBehindOversizedUpdate(t *testing.T) {
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = time.Minute
	client, conn := newLoadBackpressureClient(t, bridge)
	if !bridge.publish("output", stallTestUpdate(100), "", nil) {
		t.Fatal("first update failed")
	}
	deadline := time.Now().Add(10 * time.Second)
	for client.lastTaken.Load() == 0 {
		if time.Now().After(deadline) {
			t.Fatal("writer never took the first frame")
		}
		time.Sleep(time.Millisecond)
	}

	// The pipe has no reader yet, so all three frames must fit behind it.
	for _, frame := range []json.RawMessage{
		stallTestUpdate(18 << 20),
		json.RawMessage(`{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s1"}}`),
		json.RawMessage(`{"jsonrpc":"2.0","id":1,"result":{}}`),
	} {
		bridge.waitForLoadClients(frame)
		if !bridge.publish("output", frame, "", nil) {
			t.Fatal("publish failed")
		}
	}
	select {
	case <-client.done:
		t.Fatal("detached before the load response could be read")
	default:
	}
	expectStallFrames(t, conn, 1, 4)
	if got := client.queuedBytes.Load(); got != 0 {
		t.Fatalf("drained queue still accounts for %d bytes", got)
	}
}

// slowReadConn pauses before every read.
type slowReadConn struct {
	net.Conn
	pause time.Duration
}

func (c slowReadConn) Read(data []byte) (int, error) {
	time.Sleep(c.pause)
	return c.Conn.Read(data)
}

// Outside a load the agent does not wait. A client that is detached for being
// 16 MB behind has to get the rest from the replay, not start over.
func TestAcpClientDetachedByBytesResumes(t *testing.T) {
	t.Parallel()
	const count, size = 24, 1 << 20
	bridge := newTestAcpBridge()
	first, primed := attachTestClient(t, bridge, acpWireMessage{})
	if hello := readTestAcpFrame(t, primed, first); hello.Type != "hello" {
		t.Fatalf("first frame = %q, want hello", hello.Type)
	}
	for range count {
		if !bridge.publish("output", stallTestUpdate(size), "", nil) {
			t.Fatal("publish failed")
		}
	}
	if clients := bridge.snapshot().ClientCount; clients != 0 {
		t.Fatalf("%d clients attached, want the one that is behind detached", clients)
	}
	_ = first.Close()
	const acked = 3
	second, reader := attachTestClient(t, bridge, acpWireMessage{LastAck: acked})
	_ = second.SetReadDeadline(time.Now().Add(30 * time.Second))
	for want := uint64(acked + 1); want <= count; {
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("read before frame %d: %v", want, err)
		}
		if frame.Type == "overflow" {
			t.Fatal("the replay no longer had what the client missed")
		}
		if frame.Type != "output" {
			continue
		}
		if frame.Sequence != want {
			t.Fatalf("frame = %d, want %d", frame.Sequence, want)
		}
		want++
	}
}
