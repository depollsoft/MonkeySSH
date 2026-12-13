//go:build !windows

package main

import (
	"os"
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
