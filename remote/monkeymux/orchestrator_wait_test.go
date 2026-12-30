package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"net"
	"sync"
	"testing"
	"time"
)

// A request that goes unanswered says nothing about what the agent is doing.
func TestOrchestratorWaitOnlyEndsForAnAgentKnownToHaveEnded(t *testing.T) {
	setupAcpStartTest(t)
	server := newMuxServer("wait")
	socket, err := socketPath("wait")
	if err != nil {
		t.Fatal(err)
	}
	server.socketPath = socket
	serve := func(socket string, handle func(net.Conn)) {
		t.Helper()
		listener, err := net.Listen("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = listener.Close() })
		go func() {
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}
				go handle(conn)
			}
		}()
	}
	serve(socket, server.handleConnection)

	const (
		busyBridgeID = "0123456789abcdef0123456789abcdef"
		goneBridgeID = "fedcba9876543210fedcba9876543210"
	)
	busySocket, err := acpSocketPath(busyBridgeID)
	if err != nil {
		t.Fatal(err)
	}
	serve(busySocket, func(conn net.Conn) {
		defer conn.Close()
		// Take the request, and leave it unanswered until the client gives up.
		_, _ = readAcpWireFrame(bufio.NewReader(conn))
		_, _ = conn.Read(make([]byte, 1))
	})
	server.windows = []*muxWindow{
		{id: "@1", order: 1, name: "Busy", nativeAcpBridgeID: busyBridgeID, lastActivity: time.Now()},
		{id: "@2", index: 1, order: 2, name: "Gone", nativeAcpBridgeID: goneBridgeID, lastActivity: time.Now()},
	}
	server.activeID = "@1"

	client := newOrchestratorClient(socket, "wait", "", "")
	for _, condition := range []string{"idle", "changed"} {
		busy := client.waitForWindowsInternal(t.Context(), "", []string{"@1"}, "any", condition, "", 0.1, 1.5, false, false, nil)
		if !busy.TimedOut || len(busy.Windows) != 1 || busy.Windows[0].Matched {
			t.Fatalf("waiting for %s on a busy agent = %+v", condition, busy)
		}
	}
	gone := client.waitForWindowsInternal(t.Context(), "", []string{"@2"}, "any", "idle", "", 0.1, 10, false, false, nil)
	if gone.TimedOut || len(gone.Windows) != 1 || gone.Windows[0].Reason != "exited" {
		t.Fatalf("waiting on an agent that has ended = %+v", gone)
	}
}

// One request reads what every terminal window has written, however many are
// waited for. An older server does not say, so each window is read there.
func TestOrchestratorWaitReadsItsWindowsInOneRequest(t *testing.T) {
	for _, older := range []bool{false, true} {
		t.Run(fmt.Sprintf("older=%v", older), func(t *testing.T) {
			setupAcpStartTest(t)
			server := newMuxServer("wait")
			socket, err := socketPath("wait")
			if err != nil {
				t.Fatal(err)
			}
			server.socketPath = socket
			targets := []string{"@1", "@2", "@3"}
			for i, id := range targets {
				server.windows = append(server.windows, &muxWindow{
					id: id, index: i, order: uint64(i + 1), pty: &recordingPty{}, lastActivity: time.Now(),
				})
			}
			for _, id := range targets[:2] {
				server.handleWindowOutput(id, []byte("ready"))
			}

			var mu sync.Mutex
			var lists, reads int
			forward := func(client net.Conn) {
				defer client.Close()
				relay, peer := net.Pipe()
				defer relay.Close()
				go server.handleConnection(peer)
				go func() { _, _ = io.Copy(client, relay) }()
				for requests := bufio.NewScanner(client); requests.Scan(); {
					request := requests.Bytes()
					mu.Lock()
					switch {
					case bytes.Contains(request, []byte(`"type":"list_windows"`)):
						if lists++; lists == 3 {
							server.handleWindowOutput("@2", []byte("more"))
						}
					case bytes.Contains(request, []byte(`"type":"read_window"`)):
						reads++
					}
					mu.Unlock()
					if older {
						request = bytes.ReplaceAll(request, []byte(`"writtenBytes":true`), []byte(`"unknown":true`))
					}
					_, _ = relay.Write(append(bytes.Clone(request), '\n'))
				}
			}
			listener, err := net.Listen("unix", socket)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = listener.Close() })
			go func() {
				for {
					conn, err := listener.Accept()
					if err != nil {
						return
					}
					go forward(conn)
				}
			}()

			client := newOrchestratorClient(socket, "wait", "", "")
			result := client.waitForWindowsInternal(t.Context(), "", targets, "any", "changed", "", 1, 30, false, false, nil)
			if result.TimedOut || len(result.Windows) != 3 || result.Windows[0].Matched || !result.Windows[1].Matched || result.Windows[2].Matched {
				t.Fatalf("the wait for new output ended with %+v, want @2 alone", result)
			}
			mu.Lock()
			defer mu.Unlock()
			// The screen of @3, which wrote nothing, is made by the first read.
			want := 1
			if older {
				want = lists * len(targets)
			}
			if lists != 3 || reads != want {
				t.Fatalf("looked %d times with %d reads of a window, want 3 and %d", lists, reads, want)
			}
		})
	}
}
