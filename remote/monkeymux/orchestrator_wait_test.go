package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// A request that goes unanswered says nothing about what the agent is doing.
func TestOrchestratorWaitOnlyEndsForAnAgentKnownToHaveEnded(t *testing.T) {
	setupAcpStartTest(t)
	t.Setenv("MONKEYMUX_ORCHESTRATOR_MCP", "1")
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

// serveOrchestratorRequests lets seen read and change each request to server.
func serveOrchestratorRequests(t *testing.T, server *muxServer, seen func(request string) string) {
	t.Helper()
	t.Setenv("MONKEYMUX_ORCHESTRATOR_MCP", "1")
	listener, err := net.Listen("unix", server.socketPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	forward := func(client net.Conn) {
		defer client.Close()
		relay, peer := net.Pipe()
		defer relay.Close()
		go server.handleConnection(peer)
		go func() { _, _ = io.Copy(client, relay) }()
		for requests := bufio.NewScanner(client); requests.Scan(); {
			_, _ = io.WriteString(relay, seen(requests.Text())+"\n")
		}
	}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go forward(conn)
		}
	}()
}

// One request reads what every terminal window has written, however many are
// waited for. An older server does not say, so each window is read there.
func TestOrchestratorWaitReadsItsWindowsInOneRequest(t *testing.T) {
	// However busy the machine is, no list grows old and no window that wrote
	// at the start goes from working to idle.
	maxAge, clock, start := orchestratorListMaxAge, orchestratorNow, time.Now()
	orchestratorListMaxAge, orchestratorNow = time.Hour, func() time.Time { return start }
	t.Cleanup(func() { orchestratorListMaxAge, orchestratorNow = maxAge, clock })
	for _, older := range []bool{false, true} {
		t.Run(fmt.Sprintf("older=%v", older), func(t *testing.T) {
			setupAcpStartTest(t)
			server := newMuxServer("wait")
			socket, err := socketPath("wait")
			if err != nil {
				t.Fatal(err)
			}
			server.socketPath = socket
			server.windows = []*muxWindow{{id: "@0", closed: true}}
			targets := []string{"@1", "@2", "@3"}
			for i, id := range targets {
				server.windows = append(server.windows, &muxWindow{
					id: id, index: i, order: uint64(i + 1), pty: &recordingPty{}, lastActivity: start,
				})
			}
			for _, id := range targets[:2] {
				server.handleWindowOutput(id, []byte("ready"))
			}

			var mu sync.Mutex
			var lists, reads, counted int
			serveOrchestratorRequests(t, server, func(request string) string {
				mu.Lock()
				defer mu.Unlock()
				switch {
				case strings.Contains(request, `"type":"list_windows"`):
					if lists++; lists == 3 {
						server.handleWindowOutput("@2", []byte("more"))
					}
					if strings.Contains(request, `"writtenBytes":true`) {
						counted++
					}
				case strings.Contains(request, `"type":"read_window"`):
					reads++
				}
				if older {
					return strings.Replace(request, `"writtenBytes":true`, `"unknown":true`, 1)
				}
				return request
			})

			client := newOrchestratorClient(socket, "wait", "", "")
			result := client.waitForWindowsInternal(t.Context(), "", targets, "any", "changed", "", 1, 30, false, false, nil)
			if result.TimedOut || len(result.Windows) != 3 || result.Windows[0].Matched || !result.Windows[1].Matched || result.Windows[2].Matched {
				t.Fatalf("the wait for new output ended with %+v, want @2 alone", result)
			}
			// The screen of @3, which wrote nothing, is made by the first read.
			want := 1
			if older {
				want = 3 * len(targets)
			}
			mu.Lock()
			if lists != 3 || reads != want {
				t.Fatalf("looked %d times with %d reads of a window, want 3 and %d", lists, reads, want)
			}
			mu.Unlock()

			// Nothing else asks for the number, a wait for text included.
			if _, _, _, err := client.fetchWindows(t.Context(), ""); err != nil {
				t.Fatal(err)
			}
			result = client.waitForWindowsInternal(t.Context(), "", targets, "any", "pattern", "readymore", 1, 30, false, false, nil)
			if result.TimedOut || !result.Windows[1].Matched {
				t.Fatalf("the wait for a text ended with %+v, want @2", result)
			}
			mu.Lock()
			defer mu.Unlock()
			if lists != 5 || counted != 3 {
				t.Fatalf("%d of %d lists asked for the written bytes, want 3 of 5", counted, lists)
			}
		})
	}
}

// A window that starts to write while a chat before it is slow to answer is not
// idle, although the list from before that answer does not show the new output.
func TestOrchestratorWaitReadsAWindowAgainAfterASlowChat(t *testing.T) {
	setupAcpStartTest(t)
	server := newMuxServer("wait")
	socket, err := socketPath("wait")
	if err != nil {
		t.Fatal(err)
	}
	server.socketPath = socket
	bridge, _ := newCancelTestBridge(t)
	bridge.inFlightTurns["turn"] = struct{}{} // until the slow answer
	chatSocket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	server.windows = []*muxWindow{
		{id: "@1", order: 1, nativeAcpBridgeID: bridge.id, lastActivity: time.Now()},
		{id: "@2", index: 1, order: 2, pty: &recordingPty{}, lastActivity: time.Now()},
	}
	server.handleWindowOutput("@2", []byte("ready"))
	// A window that wrote in the last two seconds counts as at work.
	server.windows[1].lastActivity = time.Now().Add(-time.Minute)

	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	const quiet = 2 * time.Second
	requestTimeout := acpRequestTimeout
	acpRequestTimeout = 5 * quiet
	t.Cleanup(func() { acpRequestTimeout = requestTimeout })
	var lists atomic.Int32
	var slow, readAgain atomic.Bool
	serveOrchestratorRequests(t, server, func(request string) string {
		switch {
		case strings.Contains(request, `"type":"list_windows"`):
			if lists.Add(1) == 3 {
				cancel() // the result is that of the second look
				<-t.Context().Done()
			}
		case strings.Contains(request, `"type":"read_window"`) && lists.Load() == 2:
			readAgain.Store(true)
		}
		return request
	})
	chat, err := net.Listen("unix", chatSocket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = chat.Close() })
	go func() {
		for {
			conn, err := chat.Accept()
			if err != nil {
				return
			}
			go func() {
				if lists.Load() == 2 && slow.CompareAndSwap(false, true) {
					time.Sleep(quiet)
					server.handleWindowOutput("@2", []byte("more"))
					bridge.mu.Lock()
					delete(bridge.inFlightTurns, "turn")
					bridge.mu.Unlock()
				}
				bridge.handleConnection(conn)
			}()
		}
	}()

	client := newOrchestratorClient(socket, "wait", "", "")
	result := client.waitForWindowsInternal(ctx, "", []string{"@1", "@2"}, "all", "idle", "", quiet.Seconds(), 30, false, true, nil)
	if lists.Load() != 3 || !readAgain.Load() || len(result.Windows) != 2 ||
		!result.Windows[0].Matched || result.Windows[1].Matched {
		t.Fatalf("after %d looks (chat slow: %v, window read again: %v) = %+v, want only the chat idle",
			lists.Load(), slow.Load(), readAgain.Load(), result)
	}
}

// Once a wait is over, what the list said counts no more than a window that can
// no longer be read, however young the list is.
func TestOrchestratorWaitThatIsOverMatchesNothingMore(t *testing.T) {
	setupAcpStartTest(t)
	maxAge := orchestratorListMaxAge
	orchestratorListMaxAge = time.Hour
	t.Cleanup(func() { orchestratorListMaxAge = maxAge })
	server := newMuxServer("wait")
	socket, err := socketPath("wait")
	if err != nil {
		t.Fatal(err)
	}
	server.socketPath = socket
	bridge, _ := newCancelTestBridge(t)
	chatSocket, err := acpSocketPath(bridge.id)
	if err != nil {
		t.Fatal(err)
	}
	idle := time.Now().Add(-time.Minute)
	server.windows = []*muxWindow{
		{id: "@1", order: 1, nativeAcpBridgeID: bridge.id, lastActivity: idle},
		{id: "@2", index: 1, order: 2, pty: &recordingPty{}, lastActivity: idle},
	}
	server.windows[1].screenLocked()
	serveOrchestratorRequests(t, server, func(request string) string { return request })
	chat, err := net.Listen("unix", chatSocket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = chat.Close() })
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	go func() {
		conn, err := chat.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		cancel() // the wait ends while the chat has not answered
		<-t.Context().Done()
	}()

	client := newOrchestratorClient(socket, "wait", "", "")
	result := client.waitForWindowsInternal(ctx, "", []string{"@1", "@2"}, "any", "idle", "", 1, 30, false, false, nil)
	if !result.TimedOut || len(result.Windows) != 2 || result.Windows[0].Matched || result.Windows[1].Matched {
		t.Fatalf("a wait that ended while it asked a chat = %+v, want no match", result)
	}
}

// read_window reports no number for a native chat, whose own window shows a
// line of text all the same.
func TestListedWrittenBytesAreThoseOfTerminals(t *testing.T) {
	t.Parallel()
	server := newMuxServer("wait")
	server.windows = []*muxWindow{
		{id: "@1", order: 1, nativeAcpBridgeID: "0123456789abcdef0123456789abcdef", pty: &recordingPty{}},
		{id: "@2", index: 1, order: 2, pty: &recordingPty{}},
	}
	for _, window := range server.windows {
		server.handleWindowOutput(window.id, []byte("text"))
	}
	server.mu.Lock()
	defer server.mu.Unlock()
	windows := server.snapshotsLocked()
	server.addWrittenBytesLocked(windows)
	if windows[0].WrittenBytes != nil {
		t.Errorf("the chat has %d written bytes, want no number", *windows[0].WrittenBytes)
	}
	if written := windows[1].WrittenBytes; written == nil || *written != 4 {
		t.Errorf("the terminal's written bytes = %v, want 4", written)
	}
}
