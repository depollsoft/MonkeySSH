//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// Runs a stand-in agent in a real window, once the way MonkeyMux launches one
// and once typed at a shell prompt, and counts the real process scans.
func TestAgentSessionBindingStopsScanningForRunningAgent(t *testing.T) {
	for _, typed := range []bool{false, true} {
		name := "launched"
		if typed {
			name = "typed"
		}
		t.Run(name, func(t *testing.T) {
			isolateTestRuntime(t)
			t.Setenv("SHELL", "/bin/sh")
			t.Setenv("ENV", "")
			dir := t.TempDir()
			agent := filepath.Join(dir, "codex")
			marker := encodeAgentIdentityMarker(agentIdentity{Tool: "codex", ID: bindingTestIDs[0], Source: "hook"})
			script := "#!/bin/sh\nprintf '%s' " + shellQuote(marker) + "\nwhile read -r line; do :; done\n"
			if err := os.WriteFile(agent, []byte(script), 0o700); err != nil {
				t.Fatal(err)
			}
			var scans atomic.Int32
			originalTable := processTableForMetadata
			t.Cleanup(func() { processTableForMetadata = originalTable })
			processTableForMetadata = func() map[int]processInfo { scans.Add(1); return readProcessTable() }

			s := newMuxServer("binding-scans")
			t.Cleanup(s.close)
			options := createWindowOptions{cwd: dir, name: "codex", agentTool: "codex", agentToolConfirmed: true}
			if !typed {
				options.command = "command " + shellQuote(agent) + " --yolo"
			}
			w, err := s.createWindow(options)
			if err != nil {
				t.Fatal(err)
			}
			if typed {
				if _, err := w.pty.Write([]byte(shellQuote(agent) + " --yolo\n")); err != nil {
					t.Fatal(err)
				}
			}
			poll := func() int32 {
				before := scans.Load()
				s.mu.Lock()
				if w.agentSessionWatch != nil {
					w.agentSessionWatch.lastPoll = time.Time{}
				}
				s.mu.Unlock()
				s.refreshProcessMetadataForce(w.id)
				return scans.Load() - before
			}
			state := func() (exact bool, settled, foreground int) {
				s.mu.Lock()
				defer s.mu.Unlock()
				if w.agentSessionWatch != nil {
					settled = w.agentSessionWatch.settled.pid
				}
				return w.agentSessionIdentityExact, settled, w.foregroundPid
			}
			waitUntil(t, 30*time.Second, 50*time.Millisecond, func() bool {
				exact, _, foreground := state()
				return exact && poll() == 0 && slices.Contains(processCommandLine(foreground), agent)
			}, func() {
				exact, settled, foreground := state()
				t.Fatalf("still scanning: exact=%v settled=%d %q foreground=%d %q pane=%d", exact, settled,
					processCommandLine(settled), foreground, processCommandLine(foreground), w.processID())
			})
			for range 5 {
				if got := poll(); got != 0 {
					t.Fatalf("scanned %d times while the agent runs", got)
				}
			}
			_, settled, foreground := state()
			t.Logf("pane=%d settled=%d %q foreground=%d %q", w.processID(), settled,
				processCommandLine(settled), foreground, processCommandLine(foreground))
			if err := syscall.Kill(foreground, syscall.SIGKILL); err != nil {
				t.Fatal(err)
			}
			waitUntil(t, 30*time.Second, 50*time.Millisecond, func() bool { return poll() > 0 }, func() {
				t.Fatal("did not scan after the agent ended")
			})
		})
	}
}
