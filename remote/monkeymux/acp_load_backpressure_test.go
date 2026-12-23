package main

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"testing"
	"time"
)

func newLoadBackpressureClient(t *testing.T, bridge *acpBridge) (*acpBridgeClient, net.Conn) {
	t.Helper()
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() {
		_ = serverConn.Close()
		_ = clientConn.Close()
	})
	client := &acpBridgeClient{
		id:        "loading-client",
		conn:      serverConn,
		send:      make(chan acpWireMessage, acpClientLiveQueueCapacity),
		done:      make(chan struct{}),
		room:      make(chan struct{}, 1),
		displaced: make(chan struct{}),
	}
	bridge.mu.Lock()
	bridge.clients[client.id] = client
	bridge.loadingSessions = map[string]string{"n:1": "s1"}
	bridge.mu.Unlock()
	go bridge.writeClient(client)
	return client, clientConn
}

func writeLoadReplay(output *io.PipeWriter, count int) {
	for i := range count {
		if _, err := fmt.Fprintf(output, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"%d"}}}}`+"\n", i); err != nil {
			return
		}
	}
	_ = output.Close()
}

// A history load writes far more than the live queue holds, faster than a
// phone reads it. Detaching the phone made it load again without end.
func TestAcpHistoryLoadWaitsForASlowClient(t *testing.T) {
	t.Parallel()
	const count = 5 * acpClientLiveQueueCapacity
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = 10 * time.Second
	client, conn := newLoadBackpressureClient(t, bridge)

	stdout, output := io.Pipe()
	go writeLoadReplay(output, count)
	go bridge.readProviderOutput(stdout)

	_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	reader := bufio.NewReader(conn)
	for want := uint64(1); want <= count; want++ {
		if want == 100 {
			// Long enough for the agent to write everything it has.
			time.Sleep(2 * time.Second)
		}
		frame, err := readAcpWireFrame(reader)
		if err != nil {
			t.Fatalf("client lost its connection at frame %d of %d: %v", want, count, err)
		}
		if frame.Sequence != want {
			t.Fatalf("frame sequence = %d, want %d", frame.Sequence, want)
		}
	}
	select {
	case <-client.done:
		t.Fatal("the client was detached")
	default:
	}
}

// A client that stopped reading must not hold the agent.
func TestAcpHistoryLoadGoesOnWithoutAStalledClient(t *testing.T) {
	t.Parallel()
	const count = 3 * acpClientLiveQueueCapacity
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = 50 * time.Millisecond
	client, _ := newLoadBackpressureClient(t, bridge)

	stdout, output := io.Pipe()
	go writeLoadReplay(output, count)
	read := make(chan struct{})
	go func() {
		defer close(read)
		bridge.readProviderOutput(stdout)
	}()
	select {
	case <-read:
	case <-time.After(20 * time.Second):
		t.Fatal("the stalled client held the provider's output")
	}
	select {
	case <-client.done:
	default:
		t.Fatal("the stalled client is still attached")
	}
	if got := bridge.snapshot().NextSequence; got != count {
		t.Fatalf("published %d frames, want %d", got, count)
	}
}
