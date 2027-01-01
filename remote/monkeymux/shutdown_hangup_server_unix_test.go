//go:build !windows

package main

import (
	"bufio"
	"bytes"
	"encoding/json"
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
	t.Run("half-close", func(t *testing.T) { checkSwitchDuringClose(t, false) })
	t.Run("ping", func(t *testing.T) { checkSwitchDuringClose(t, true) })
}

func checkSwitchDuringClose(t *testing.T, ping bool) {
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
	if _, err := s.createWindow(createWindowOptions{cwd: dir, args: []string{"/bin/cat"}}); err != nil {
		t.Fatal(err)
	}
	registerTestAttachClient(t, s, &recordingConn{}, "phone", 80, 24)
	server, phone := net.Pipe()
	defer phone.Close()
	// Without a ping the server sees EOF immediately after the selection.
	// With a ping, the ping must wait behind the close.
	var commands bytes.Buffer
	enc, dec := json.NewEncoder(&commands), json.NewDecoder(phone)
	for _, message := range []controlMessage{
		{ID: "close", Type: "close_window", ClientID: "phone", WindowID: child.id},
		{ID: "switch", Type: "select_window", ClientID: "phone", WindowID: target.id},
	} {
		if err := enc.Encode(message); err != nil {
			t.Fatal(err)
		}
	}
	if ping {
		if err := enc.Encode(controlMessage{ID: "ping", Type: "ping"}); err != nil {
			t.Fatal(err)
		}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		s.handleControl(server, bufio.NewReader(&commands))
	}()
	if got := readControlResponseByID(t, dec, phone, "switch", 3*time.Second); got.Type != "window_selected" {
		t.Fatalf("select: %+v", got)
	}
	if !ping {
		// The reader must unsubscribe on EOF even while the child is still
		// waiting. The half-closed peer can still read the close reply.
		waitUntil(t, 2*time.Second, time.Millisecond, func() bool {
			s.mu.Lock()
			defer s.mu.Unlock()
			return len(s.controls) == 0
		}, func() { t.Fatal("control client still subscribed after EOF") })
	}
	if err := os.WriteFile(filepath.Join(dir, "selected"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if got := readControlResponseByID(t, dec, phone, "close", 3*time.Second); got.Type != "window_closed" {
		t.Fatalf("close: %+v", got)
	}
	if _, err := os.Stat(filepath.Join(dir, "finished")); err != nil {
		t.Fatal("close reply arrived before the child finished cleanup")
	}
	if ping {
		if got := readControlResponseByID(t, dec, phone, "ping", 3*time.Second); got.Type != "pong" {
			t.Fatalf("ping: %+v", got)
		}
	}
	<-done
	s.close()
	if processIDAlive(pid) {
		t.Fatal("closed child survived shutdown")
	}
}
