//go:build !windows

package main

import (
	"io"
	"net"
	"testing"
	"time"
)

func TestAcpWaitHoldsOneRequestUntilTheChatEnds(t *testing.T) {
	bridge, stop := startTestAcpBridge(t, "read line")
	defer stop()
	requests := 0
	status := acpWaitStatus(t.Context())
	held := make(chan struct{})
	done := make(chan error, 1)
	ticks := make(chan time.Time)
	close(ticks) // no pause between requests, so polling would show at once
	go func() {
		done <- waitForAcpBridge(bridge.id, func(id string) (acpBridgeInfo, error) {
			if requests++; requests == 2 {
				close(held)
			}
			return status(id)
		}, ticks, io.Discard)
	}()
	<-held
	select {
	case err := <-done:
		t.Fatalf("wait returned %v while the chat runs", err)
	case <-time.After(300 * time.Millisecond):
	}
	bridge.closeProviderInput() // the provider exits by itself
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("wait did not notice that the chat ended")
	}
	if requests != 2 {
		t.Fatalf("status requests = %d, want the first and one held", requests)
	}
}

func TestAcpWaitReturnsWhenTheChatIsStopped(t *testing.T) {
	bridge, stop := startTestAcpBridge(t, "trap '' TERM; while :; do sleep 1; done")
	defer stop()
	status := acpWaitStatus(t.Context())
	if _, err := status(bridge.id); err != nil {
		t.Fatal(err)
	}
	done := make(chan acpBridgeInfo, 1)
	go func() {
		info, _ := status(bridge.id)
		done <- info
	}()
	waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
		bridge.mu.Lock()
		defer bridge.mu.Unlock()
		return bridge.ended != nil
	}, func() { t.Fatal("the bridge did not hold the request") })
	bridge.beginStop() // the provider has not exited yet
	select {
	case info := <-done:
		if info.State != "stopped" {
			t.Fatalf("state = %q, want stopped", info.State)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("wait did not notice the stop")
	}
}

func TestAcpStatusHoldEndsWithoutAnEndedChat(t *testing.T) {
	bridge, stop := startTestAcpBridge(t, "sleep 60")
	defer stop()
	for name, hold := range map[string]time.Duration{"hold ends": 20 * time.Millisecond, "helper hangs up": time.Hour} {
		t.Run(name, func(t *testing.T) {
			// A pipe has no deadline of its own that could end the hold.
			helper, server := net.Pipe()
			defer helper.Close()
			defer server.Close()
			done := make(chan struct{})
			go func() {
				defer close(done)
				bridge.waitEnded(server, hold)
			}()
			if hold == time.Hour {
				select {
				case <-done:
					t.Fatal("the hold ended while the helper was connected")
				case <-time.After(50 * time.Millisecond):
				}
				_ = helper.Close()
			}
			select {
			case <-done:
			case <-time.After(5 * time.Second):
				t.Fatal("the hold did not end")
			}
		})
	}
}

// A window watcher stops the bridge as soon as acp wait exits. The attached
// client reads over a synchronous pipe so the final write cannot finish until
// this test reads it.
func TestAcpWaitDrainsFinalOutputBeforeWindowCleanup(t *testing.T) {
	for _, stalled := range []bool{false, true} {
		name := "reading"
		if stalled {
			name = "stalled"
		}
		t.Run(name, func(t *testing.T) {
			bridge, stop := startTestAcpBridge(t, "read line")
			defer stop()
			client, reader := attachTestClient(t, bridge, acpWireMessage{})
			readTestAcpFrame(t, reader, client) // hello

			ticks := make(chan time.Time)
			close(ticks)
			done := make(chan error, 1)
			go func() {
				err := waitForAcpBridge(bridge.id, acpWaitStatus(t.Context()), ticks, io.Discard)
				bridge.beginStop()
				done <- err
			}()
			waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
				bridge.mu.Lock()
				defer bridge.mu.Unlock()
				return bridge.ended != nil
			}, func() { t.Fatal("window watcher did not start waiting") })

			const last = `{"jsonrpc":"2.0","method":"last"}`
			if !bridge.publish("output", []byte(last), "", nil) {
				t.Fatal("failed to publish final output")
			}
			bridge.closeProviderInput()
			waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
				bridge.mu.Lock()
				defer bridge.mu.Unlock()
				return acpStateEnded(bridge.state)
			}, func() { t.Fatal("provider did not exit") })
			select {
			case err := <-done:
				t.Fatalf("watcher stopped before the final write: %v", err)
			case <-time.After(50 * time.Millisecond):
			}
			info, err := acpBridgeStatus(bridge.id)
			if err != nil || info.State != "exited" || !info.DrainingExit {
				t.Fatalf("status during final write: state=%q draining=%t err=%v", info.State, info.DrainingExit, err)
			}
			timeout := 5 * time.Second
			if !stalled {
				frame := readTestAcpFrame(t, reader, client)
				if frame.Type != "output" || string(frame.Data) != last {
					t.Fatalf("unexpected final output: %+v", frame)
				}
				frame = readTestAcpFrame(t, reader, client)
				if frame.Type != "state" || frame.State != "exited" {
					t.Fatalf("missing exit: %+v", frame)
				}
				// A control stream can have read the socket while the app is
				// still waiting for the relayed bytes.
				select {
				case <-done:
					t.Fatal("window closed before the app acknowledged the exit")
				case <-time.After(50 * time.Millisecond):
				}
				late, replay := attachTestClient(t, bridge, acpWireMessage{})
				readTestAcpFrame(t, replay, late) // hello
				ack := acpWireMessage{Version: acpBridgeProtocolVersion, Type: "ack", Ack: frame.Sequence}
				if err := writeAcpWireFrame(client, ack); err != nil {
					t.Fatal(err)
				}
				select {
				case <-done:
					t.Fatal("window closed during a late client's replay")
				case <-time.After(50 * time.Millisecond):
				}
				if got := readTestAcpFrame(t, replay, late); got.Type != "output" || string(got.Data) != last {
					t.Fatalf("missing replayed output: %+v", got)
				}
				if got := readTestAcpFrame(t, replay, late); got.Type != "state" || got.Sequence != ack.Ack {
					t.Fatalf("missing replayed exit: %+v", got)
				}
				if err := writeAcpWireFrame(late, ack); err != nil {
					t.Fatal(err)
				}
				timeout = time.Second // A reader must not wait for the drain deadline.
			}
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(timeout):
				t.Fatal("window cleanup stalled")
			}
		})
	}
}
