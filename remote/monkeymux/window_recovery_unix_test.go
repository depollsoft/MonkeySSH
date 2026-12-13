//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestWindowRecoveryPaneSignalledBeforeServer(t *testing.T) {
	for name, count := range map[string]int{"last pane": 1, "partial shutdown": 2} {
		t.Run(name, func(t *testing.T) {
			isolateTestRuntime(t)
			s := newMuxServer("work")
			if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
				t.Fatal(err)
			}
			defer s.close()
			var active *muxWindow
			for i := 0; i < count; i++ {
				window, err := s.createWindow(createWindowOptions{args: []string{"/bin/sleep", "60"}})
				if err != nil {
					t.Fatal(err)
				}
				active = window
			}
			s.startRecoveryWriter()
			// Force the ordering in which the OS terminates the pane before
			// the server gets SIGTERM. A one-window workspace goes idle first.
			if err := syscall.Kill(active.processID(), syscall.SIGTERM); err != nil {
				t.Fatal(err)
			}
			waitUntil(t, 5*time.Second, 5*time.Millisecond, func() bool {
				s.mu.Lock()
				defer s.mu.Unlock()
				return active.closed
			}, func() { t.Fatal("pane did not exit") })
			s.close()
			r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
			if r == nil || len(r.Windows) != count || !r.Windows[count-1].Active {
				t.Fatalf("signal lost windows or active selection: %+v", r)
			}
		})
	}
}

func TestWindowRecoveryPreservesLiteralDirectory(t *testing.T) {
	isolateTestRuntime(t)
	base := t.TempDir()
	literal := filepath.Join(base, "project ")
	trimmed := filepath.Join(base, "project")
	for _, path := range []string{literal, trimmed} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
	}
	r := windowRecovery{Windows: []recoveryWindow{{ID: "@1", Cwd: literal, Name: "work", Active: true}}}
	s := newMuxServer("work")
	defer s.close()
	if err := s.restoreOrCreateInitialWindow(r.restore(), createWindowOptions{}); err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	windows := s.recoveryWindowsLocked()
	s.mu.Unlock()
	if len(windows) != 1 || windows[0].Cwd != literal {
		t.Fatalf("lost literal directory during recovery: %+v", windows)
	}
	// A missing literal path must not select its trimmed sibling.
	if got := resolveStartupDirectory(trimmed + "  "); got != base {
		t.Fatalf("missing directory fallback = %q, want %q", got, base)
	}
}

func TestWindowRecoveryWrappedAgentTermination(t *testing.T) {
	isolateTestRuntime(t)
	t.Setenv("SHELL", "/bin/sh")
	t.Setenv("ENV", "")
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	defer s.close()
	// Reset the wrapper's start time to exercise the end of the hold period
	// without sleeping. The inner shell receives the foreground signal.
	w, err := s.createWindow(createWindowOptions{
		agentTool: "claude", agentToolConfirmed: true, name: "agent",
		command: `__mm_t0=0; read ready; /bin/sh -c 'kill -TERM $$'`,
	})
	if err != nil {
		t.Fatal(err)
	}
	s.startRecoveryWriter()
	if _, err := w.pty.Write([]byte("ready\n")); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 5*time.Second, 10*time.Millisecond, func() bool {
		return s.isClosed()
	}, func() { t.Fatal("wrapped window did not exit") })
	s.close()
	r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
	if r == nil || len(r.Windows) != 1 || r.Windows[0].Name != "agent" {
		t.Fatalf("lost terminated wrapper: %+v", r)
	}
}

func TestWindowRecoveryRechecksDetachedAgentAfterFinalOutput(t *testing.T) {
	isolateTestRuntime(t)
	s := newMuxServer("work")
	if err := writeSessionPIDFile(s.session, os.Getpid()); err != nil {
		t.Fatal(err)
	}
	defer s.close()
	w, err := s.createWindow(createWindowOptions{args: []string{"/bin/sleep", "60"}})
	if err != nil {
		t.Fatal(err)
	}
	// The foreground process is now quiet. Its last output arrived before
	// the previous metadata probe was due to run again.
	s.mu.Lock()
	w.foregroundCommand = "claude"
	w.lastProcessMetadataRefresh = time.Now().Add(-detachedProcessMetadataInterval)
	w.lastForegroundCommandRefresh = w.lastProcessMetadataRefresh
	s.mu.Unlock()
	s.startRecoveryWriter()
	waitUntil(t, 8*time.Second, 25*time.Millisecond, func() bool {
		r, _ := readWindowRecovery(recoveryDirectory(), recoveryFilename(s.session))
		return r != nil && len(r.Windows) == 1 && r.Windows[0].AgentTool == ""
	}, func() { t.Fatal("quiet window still offered an exited agent") })
}
