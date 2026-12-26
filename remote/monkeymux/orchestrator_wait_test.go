package main

import (
	"bufio"
	"net"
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
