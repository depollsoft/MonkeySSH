//go:build !windows

package main

import (
	"testing"
	"time"
)

// A pane's interactive shell runs its jobs under job control, so the agent
// sits in its own process group as the terminal's foreground group. An agent
// that ignores SIGHUP (cursor-agent does) then survives both the terminal
// hangup and a kill of the shell's group, its watcher never finishes, close
// runs out its whole bound, and the replacement helper's exit wait times out:
// no helper update can ever replace the server (seen live during a forced
// reload). Shutdown must kill the foreground group too. The window is created
// with the production starter and closed through muxServer.close, which is
// what a helper replacement runs.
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
