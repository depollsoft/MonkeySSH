package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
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
	id, err := newAcpBridgeID()
	if err != nil {
		t.Fatal(err)
	}
	client := &acpBridgeClient{
		id:        id,
		conn:      serverConn,
		send:      make(chan acpWireMessage, acpClientLiveQueueCapacity),
		done:      make(chan struct{}),
		room:      make(chan struct{}, 1),
		displaced: make(chan struct{}),
		// Such a writer flushes every frame, so without a reader it blocks on
		// the first one instead of taking more.
		leaseAware: true,
	}
	bridge.mu.Lock()
	bridge.clients[client.id] = client
	bridge.loadingSessions = map[string]string{"n:1": "s1"}
	bridge.mu.Unlock()
	go bridge.writeClient(client)
	return client, clientConn
}

// fillLoadQueues leaves every client, none of which reads, at the high-water
// mark. Each writer first takes a frame and blocks on it: one that took its
// first frame later would bring its queue back below the mark.
func fillLoadQueues(t *testing.T, bridge *acpBridge, update json.RawMessage, clients ...*acpBridgeClient) {
	t.Helper()
	publish := func() {
		if !bridge.publish("output", update, "", nil) {
			t.Fatal("publish failed")
		}
	}
	publish()
	deadline := time.Now().Add(10 * time.Second)
	for _, client := range clients {
		for client.lastTaken.Load() == 0 {
			if time.Now().After(deadline) {
				t.Fatal("a client's writer never took a frame")
			}
			time.Sleep(time.Millisecond)
		}
	}
	for _, client := range clients {
		for len(client.send) < acpLoadQueueHighWater {
			publish()
		}
	}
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

	expectLoadFrames(t, client, conn, count)
}

// The conversation of an agent the chat handed work to is replayed from the
// bridge's transcript, in one go, when the load reaches it.
func TestAcpHostChildReplayWaitsForASlowClient(t *testing.T) {
	t.Parallel()
	const count = 5 * acpClientLiveQueueCapacity
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = 10 * time.Second
	bridge.hostChildren = map[string]bool{"child": true}
	for i := range count {
		bridge.transcript.entries = append(bridge.transcript.entries, &acpTranscriptEntry{
			sessionID: "child",
			kind:      "agent_message_chunk",
			data: json.RawMessage(fmt.Sprintf(
				`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"child","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"%d"}}}}`, i)),
		})
	}
	client, conn := newLoadBackpressureClient(t, bridge)

	go bridge.replayHostChild("n:1", "child")

	expectLoadFrames(t, client, conn, count)
}

// expectLoadFrames reads count frames, pausing long enough on the way for
// everything there is to be written, and expects the client to stay attached.
func expectLoadFrames(t *testing.T, client *acpBridgeClient, conn net.Conn, count uint64) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	reader := bufio.NewReader(conn)
	for want := uint64(1); want <= count; want++ {
		if want == 100 {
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

// A client that stopped reading must not hold the agent, whether its writer's
// deadline notices or not.
func TestAcpHistoryLoadGoesOnWithoutAStalledClient(t *testing.T) {
	t.Parallel()
	for name, limits := range map[string]struct{ write, stall time.Duration }{
		"write deadline": {50 * time.Millisecond, time.Minute},
		"full queue":     {time.Minute, 50 * time.Millisecond},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			const count = 3 * acpClientLiveQueueCapacity
			bridge := newTestAcpBridge()
			bridge.clientWriteTimeout = limits.write
			bridge.loadClientStall = limits.stall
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
		})
	}
}

// Several stalled clients hold the agent no longer than one does.
func TestAcpHistoryLoadExpiresStalledClientsTogether(t *testing.T) {
	t.Parallel()
	const stall = time.Second
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = time.Minute
	bridge.loadClientStall = stall
	var clients []*acpBridgeClient
	for range 4 {
		client, _ := newLoadBackpressureClient(t, bridge)
		clients = append(clients, client)
	}
	update := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"x"}}}}`)
	fillLoadQueues(t, bridge, update, clients...)

	started := time.Now()
	bridge.waitForLoadClients(update)
	if waited := time.Since(started); waited >= 3*stall {
		t.Fatalf("four stalled clients held the agent for %v, want about %v", waited, stall)
	}
	for _, client := range clients {
		select {
		case <-client.done:
		default:
			t.Fatal("a stalled client is still attached")
		}
	}
}

// Other devices wait for requests and responses, which need not wait for a
// client that is behind on the history.
func TestAcpHistoryLoadDoesNotHoldBackRequests(t *testing.T) {
	t.Parallel()
	bridge := newTestAcpBridge()
	bridge.clientWriteTimeout = time.Minute
	bridge.loadClientStall = time.Minute
	client, _ := newLoadBackpressureClient(t, bridge)
	update := json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"x"}}}}`)
	fillLoadQueues(t, bridge, update, client)

	stdout, output := io.Pipe()
	defer output.Close()
	go bridge.readProviderOutput(stdout)
	if _, err := io.WriteString(output, `{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"s1"}}`+"\n"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(10 * time.Second)
	for bridge.snapshot().PendingRequest == 0 {
		if time.Now().After(deadline) {
			t.Fatal("the permission request waited for the client that is behind")
		}
		time.Sleep(5 * time.Millisecond)
	}
	select {
	case <-client.done:
		t.Fatal("the client was detached")
	default:
	}
}

// A device that already shows the conversation gets only the number of what
// is replayed for another, so a large update is nothing it has to make room for.
func TestAcpHistoryLoadChargesADeviceOnlyWhatItIsSent(t *testing.T) {
	t.Parallel()
	for name, test := range map[string]struct {
		update   json.RawMessage
		behind   int
		detached int
	}{
		"the other device is behind": {stallTestUpdate(acpLoadQueueHighWaterBytes), 1, -1},
		"the loading one is behind":  {stallTestUpdate(acpLoadQueueHighWaterBytes), 0, 0},
		"an update both are sent": {
			json.RawMessage(`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"state_update","state":"idle","text":"` +
				strings.Repeat("x", acpLoadQueueHighWaterBytes) + `"}}}`), 1, 1,
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			bridge := newTestAcpBridge()
			bridge.clientWriteTimeout = time.Minute
			bridge.loadClientStall = 50 * time.Millisecond
			loading, _ := newLoadBackpressureClient(t, bridge)
			other, _ := newLoadBackpressureClient(t, bridge)
			clients := []*acpBridgeClient{loading, other}
			bridge.mu.Lock()
			for _, client := range clients {
				client.shared = true
				client.queuedBytes.Store(0)
			}
			bridge.loadClients = map[string]string{"n:1": loading.identity()}
			// A little of it waits, which the client is not reading.
			clients[test.behind].queuedBytes.Store(1000)
			bridge.mu.Unlock()

			bridge.waitForLoadClients(test.update)
			for i, client := range clients {
				detached := false
				select {
				case <-client.done:
					detached = true
				default:
				}
				if detached != (i == test.detached) {
					t.Errorf("client %d detached = %t, want %t", i, detached, i == test.detached)
				}
			}
		})
	}
}
