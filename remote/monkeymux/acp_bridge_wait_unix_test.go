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
	status := acpWaitStatus()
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
	status := acpWaitStatus()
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
