//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"
)

// Runs a stand-in agent in a real window, once the way MonkeyMux launches one
// and once typed at a shell prompt, and counts the real process lists that its
// command name takes.
func TestRunningAgentInWindowNeedsNoProcessLists(t *testing.T) {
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
			agent, notes := filepath.Join(dir, "openclaw"), filepath.Join(dir, "notes")
			// The other program runs in the same process, on the same image.
			for path, script := range map[string]string{
				agent: "#!/bin/sh\nwhile read -r line; do\n[ \"$line\" = notes ] && exec /bin/sh " + shellQuote(notes) + "\ndone\n",
				notes: "#!/bin/sh\nwhile read -r line; do :; done\n",
			} {
				if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			var lists atomic.Int32
			original := processTableForCommandNames
			t.Cleanup(func() { processTableForCommandNames = original })
			processTableForCommandNames = func() map[int]processInfo { lists.Add(1); return readProcessTable() }

			s := newMuxServer("command-names")
			t.Cleanup(s.close)
			options := createWindowOptions{cwd: dir, name: "agent"}
			if !typed {
				options.command = "command " + shellQuote(agent) + " --yolo"
			}
			w, err := s.createWindow(options)
			if err != nil {
				t.Fatal(err)
			}
			write := func(input string) {
				t.Helper()
				if _, err := w.pty.Write([]byte(input)); err != nil {
					t.Fatal(err)
				}
			}
			state := func() (command string, foreground int) {
				s.mu.Lock()
				defer s.mu.Unlock()
				return w.foregroundCommand, w.foregroundPid
			}
			// recheck looks at the window as if the last look was long ago, and
			// returns how many process lists that made.
			recheck := func() int32 {
				expireCommandProcessTable()
				s.mu.Lock()
				w.lastProcessMetadataRefresh = time.Now().Add(-processCommandRecheckInterval)
				w.lastForegroundCommandRefresh = w.lastProcessMetadataRefresh
				s.mu.Unlock()
				before := lists.Load()
				s.refreshProcessMetadata(w.id)
				return lists.Load() - before
			}
			waitFor := func(what string, ready func(made int32, command string, foreground int) bool) {
				t.Helper()
				waitUntil(t, 30*time.Second, 50*time.Millisecond, func() bool {
					made := recheck()
					command, foreground := state()
					return ready(made, command, foreground)
				}, func() {
					command, foreground := state()
					t.Fatalf("%s: command=%q foreground=%d %q pane=%d", what, command, foreground,
						processCommandLine(foreground), w.processID())
				})
			}
			agentSettled := func(made int32, command string, foreground int) bool {
				return made == 0 && command == "openclaw" && slices.Contains(processCommandLine(foreground), agent)
			}

			if typed {
				write(shellQuote(agent) + " --yolo\n")
			}
			waitFor("still listing processes", agentSettled)
			for range 5 {
				if got := recheck(); got != 0 {
					t.Fatalf("%d process lists while the agent runs", got)
				}
			}
			if typed {
				write("\x1a")
				waitFor("suspended agent still names the window", func(made int32, command string, _ int) bool {
					return made > 0 && isShellCommandName(command)
				})
				write("fg\n")
				waitFor("still listing processes after fg", agentSettled)
			}
			_, before := state()
			write("notes\n")
			waitFor("replaced agent still names the window", func(made int32, command string, _ int) bool {
				return made > 0 && isShellCommandName(command)
			})
			if _, after := state(); after != before || !slices.Contains(processCommandLine(after), notes) {
				t.Fatalf("the agent was not replaced in place: foreground=%d, was %d, %q", after, before, processCommandLine(after))
			}
		})
	}
}
