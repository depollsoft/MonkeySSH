//go:build !windows

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// Same scenario as TestCloseKillsForegroundGroupThatIgnoresHangup, but through
// the real server: a window created with the production starter and closed
// through muxServer.close, which is what a helper replacement runs.
func TestServerCloseKillsForegroundGroupThatIgnoresHangup(t *testing.T) {
	t.Parallel()
	checkHangupIgnoringWindow(t, false)
}

func TestIndividualCloseKillsForegroundGroupThatIgnoresHangup(t *testing.T) {
	t.Parallel()
	checkHangupIgnoringWindow(t, true)
}

func checkHangupIgnoringWindow(t *testing.T, individual bool) {
	server := newMuxServer("shutdown-fg-group")
	t.Cleanup(server.close)
	window, err := server.createWindowWithStarter(
		createWindowOptions{args: []string{"/bin/sh", "-c", `set -m; trap "" HUP; sleep 30`}},
		startWindow,
	)
	if err != nil {
		t.Fatal(err)
	}
	shell := window.proc.Pid()
	var group int
	for start := time.Now(); time.Since(start) < 3*time.Second; time.Sleep(20 * time.Millisecond) {
		server.mu.Lock()
		group = foregroundProcessGroupForWindow(window)
		server.mu.Unlock()
		if group > 0 && group != shell {
			break
		}
	}
	if group <= 0 || group == shell {
		t.Fatalf("job did not become its own foreground group (group %d, shell %d)", group, shell)
	}
	t.Cleanup(func() { killProcessGroup(group) })
	time.Sleep(100 * time.Millisecond)

	start := time.Now()
	if individual {
		if _, err := server.closeWindow(window.id); err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() {
			server.windowWatchers.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("window watchers survived individual close")
		}
	} else {
		server.close()
	}
	elapsed := time.Since(start)
	deadline := time.Now().Add(2 * time.Second)
	for processIDAlive(group) && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if processIDAlive(group) {
		t.Fatalf("foreground job %d survived server close", group)
	}
	if elapsed > 1800*time.Millisecond {
		t.Fatalf("server close took %v, want under the replacement's exit wait", elapsed)
	}
}

func TestSwitchWhileClosedTerminalCleansUp(t *testing.T) {
	t.Parallel()
	t.Run("shutdown", func(t *testing.T) { checkCloseReplyOrder(t, false) })
	t.Run("last-window", func(t *testing.T) { checkCloseReplyOrder(t, true) })
}

func checkCloseReplyOrder(t *testing.T, closeRest bool) {
	s := newMuxServer("closing-terminal")
	t.Cleanup(s.close)
	dir := t.TempDir()
	// This child can finish its cleanup only once the same client has
	// selected another window. Waiting for it in the command loop would
	// force a kill at the end of the grace period.
	child, err := s.createWindow(createWindowOptions{
		cwd: dir,
		args: []string{"/bin/sh", "-c", `
trap 'trap "" HUP; while [ ! -f selected ]; do sleep 0.01; done; echo done > finished; exit' HUP
echo ready > ready
while :; do sleep 0.01; done`},
	})
	if err != nil {
		t.Fatal(err)
	}
	pid := child.proc.Pid()
	waitUntil(t, 3*time.Second, time.Millisecond, func() bool {
		_, err := os.Stat(filepath.Join(dir, "ready"))
		return err == nil
	}, func() { t.Fatal("child did not start") })

	target, err := s.createWindow(createWindowOptions{cwd: dir, args: []string{"/bin/cat"}})
	if err != nil {
		t.Fatal(err)
	}
	other, err := s.createWindow(createWindowOptions{cwd: dir, args: []string{"/bin/cat"}})
	if err != nil {
		t.Fatal(err)
	}
	registerTestAttachClient(t, s, &recordingConn{}, "phone", 80, 24)
	server, phone := net.Pipe()
	defer phone.Close()
	// EOF immediately after the requests simulates a half-closed peer:
	// the phone can still read the replies.
	var commands bytes.Buffer
	enc, dec := json.NewEncoder(&commands), json.NewDecoder(phone)
	requests := []controlMessage{
		{ID: "close", Type: "close_window", ClientID: "phone", WindowID: child.id},
	}
	if closeRest {
		requests = append(requests, controlMessage{ID: "next", Type: "close_window", ClientID: "phone", WindowID: other.id})
	}
	requests = append(requests, controlMessage{ID: "switch", Type: "select_window", ClientID: "phone", WindowID: target.id})
	if closeRest {
		requests = append(requests, controlMessage{ID: "last", Type: "close_window", ClientID: "phone", WindowID: target.id})
	}
	for _, message := range requests {
		if err := enc.Encode(message); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		s.handleControl(server, bufio.NewReader(&commands))
	}()
	readReply := func(id, kind string) {
		t.Helper()
		_ = phone.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			var got controlResponse
			if err := dec.Decode(&got); err != nil {
				t.Fatalf("read %s: %v", id, err)
			}
			if got.Type == "window_list" && len(got.Windows) == 0 && id != "last" {
				t.Fatalf("empty window list before %s", id)
			}
			if got.ID == "" {
				continue
			}
			if got.ID != id || got.Type != kind {
				t.Fatalf("expected %s %s, got %+v", id, kind, got)
			}
			return
		}
	}
	readReply("switch", "window_selected")
	if !closeRest {
		// EOF releases the subscription, but shutdown must still drain
		// this writer while the child finishes its cleanup.
		waitUntil(t, 3*time.Second, time.Millisecond, func() bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			return len(s.controls) == 0 && len(s.drainingControls) == 1
		}, func() { t.Fatal("half-closed writer lost") })
		go s.close()
		waitUntil(t, 3*time.Second, time.Millisecond, s.isClosed, func() { t.Fatal("shutdown did not start") })
	}
	if err := os.WriteFile(filepath.Join(dir, "selected"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	readReply("close", "window_closed")
	if _, err := os.Stat(filepath.Join(dir, "finished")); err != nil {
		t.Fatal("close reply arrived before the child finished cleanup")
	}
	if closeRest {
		readReply("next", "window_closed")
		readReply("last", "window_closed")
	}
	<-done
	s.close()
	if processIDAlive(pid) {
		t.Fatal("closed child survived shutdown")
	}
}

func TestShutdownStopsRequestsWhileAReplyIsPending(t *testing.T) {
	t.Parallel()
	s := newMuxServer("control-shutdown")
	server, phone := net.Pipe()
	defer phone.Close()
	client := newControlClient(server)
	s.controls[client] = struct{}{}
	client.closingTerminals.Add(1)
	s.handleControlRequest(client, controlMessage{ID: "shutdown", Type: "shutdown"})
	s.handleControlRequest(client, controlMessage{ID: "late", Type: "ping"})
	client.closingTerminals.Done()
	dec := json.NewDecoder(phone)
	if got := readControlResponseByID(t, dec, phone, "shutdown", 3*time.Second); got.Type != "shutdown" {
		t.Fatalf("shutdown: %+v", got)
	}
	var extra controlResponse
	if err := dec.Decode(&extra); err != io.EOF {
		t.Fatalf("after shutdown got %+v, %v", extra, err)
	}
	s.close()
}
