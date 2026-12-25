package main

import (
	"fmt"
	"maps"
	"strings"
	"testing"
	"time"
)

// foregroundTest refreshes windows over processes that a test controls. Its
// agent is OpenClaw, which has no session files, so that only the command-name
// lookup lists processes.
type foregroundTest struct {
	server      *muxServer
	processes   map[int]processInfo
	started     map[int]time.Time
	names       map[int]string
	images      map[int]string
	lists       int
	inspections int
	// duringList runs while a list is made, before its result is taken.
	duringList func()
}

const (
	foregroundTestShell = 100
	foregroundTestAgent = 101
)

func newForegroundTest(t *testing.T) *foregroundTest {
	t.Helper()
	setTestHomeDir(t, t.TempDir())
	started := time.Now().Add(-time.Hour)
	f := &foregroundTest{
		server: newMuxServer("foreground"),
		processes: map[int]processInfo{
			foregroundTestShell: {pid: 100, ppid: 1, pgid: 100, comm: "zsh", args: "-zsh"},
			foregroundTestAgent: {pid: 101, ppid: 100, pgid: 101, comm: "node", args: "node /opt/openclaw"},
		},
		started: map[int]time.Time{100: started, 101: started},
		names:   map[int]string{100: "zsh", 101: "node"},
		images:  map[int]string{100: "/bin/zsh", 101: "/bin/node"},
	}
	list, commandLine, start, name, image, version, group := processTableForCommandNames, processCommandLineForBinding,
		processStartedAtForMetadata, processNameForMetadata, processImageIdentityForMetadata,
		detectRunningAgentVersionForMetadata, foregroundProcessGroupForWindow
	t.Cleanup(func() {
		processTableForCommandNames, processCommandLineForBinding = list, commandLine
		processStartedAtForMetadata, processNameForMetadata, processImageIdentityForMetadata = start, name, image
		detectRunningAgentVersionForMetadata, foregroundProcessGroupForWindow = version, group
		expireCommandProcessTable()
	})
	processTableForCommandNames = func() map[int]processInfo {
		f.lists++
		if f.duringList != nil {
			f.duringList()
		}
		return maps.Clone(f.processes)
	}
	processCommandLineForBinding = func(pid int) []string {
		f.inspections++
		return strings.Fields(f.processes[pid].args)
	}
	processStartedAtForMetadata = func(pid int) time.Time { return f.started[pid] }
	processNameForMetadata = func(pid int) string { return f.names[pid] }
	processImageIdentityForMetadata = func(pid int) string { return f.images[pid] }
	detectRunningAgentVersionForMetadata = func(string, int, time.Time, string) string { return "" }
	foregroundProcessGroupForWindow = func(w *muxWindow) int { return w.foregroundPid }
	expireCommandProcessTable()
	return f
}

func expireCommandProcessTable() {
	commandProcessTableCache.mu.Lock()
	defer commandProcessTableCache.mu.Unlock()
	commandProcessTableCache.processes, commandProcessTableCache.loadedAt = nil, time.Time{}
}

// window adds a window whose foreground process group is group, at a shell
// prompt as far as the server knows.
func (f *foregroundTest) window(group int) *muxWindow {
	w := &muxWindow{
		id: fmt.Sprintf("@%d", len(f.server.windows)+1), pty: &recordingPty{},
		foregroundPid: group, foregroundCommand: "zsh", foregroundCommandPid: foregroundTestShell,
	}
	f.server.windows = append(f.server.windows, w)
	return w
}

// recheck refreshes w once its command name is due for another look, and
// returns how many process lists that made.
func (f *foregroundTest) recheck(w *muxWindow) int {
	expireCommandProcessTable()
	return f.recheckWithCachedList(w)
}

func (f *foregroundTest) recheckWithCachedList(w *muxWindow) int {
	before := f.lists
	if !w.lastProcessMetadataRefresh.IsZero() {
		w.lastProcessMetadataRefresh = time.Now().Add(-processCommandRecheckInterval)
		w.lastForegroundCommandRefresh = w.lastProcessMetadataRefresh
	}
	f.server.refreshProcessMetadata(w.id)
	return f.lists - before
}

// settledWindow returns a window whose agent no longer needs a process list.
func (f *foregroundTest) settledWindow(t *testing.T) *muxWindow {
	t.Helper()
	w := f.window(foregroundTestAgent)
	for recheck, want := range []int{1, 1, 0, 0, 0, 0, 0} {
		if got := f.recheck(w); got != want || w.foregroundCommand != "openclaw" {
			t.Fatalf("recheck %d: %d process lists, want %d; command %q", recheck, got, want, w.foregroundCommand)
		}
	}
	return w
}

func TestRunningAgentKeepsItsNameWithoutProcessLists(t *testing.T) {
	f := newForegroundTest(t)
	w := f.settledWindow(t)
	if got := w.agentToolLocked(); got != "openclaw" || !w.agentToolConfirmedLocked() {
		t.Fatalf("agent = %q, confirmed = %v", got, w.agentToolConfirmedLocked())
	}

	// A check without a list counts as a check: the next is due in 5 seconds.
	before := f.inspections
	w.lastProcessMetadataRefresh = time.Now().Add(-processMetadataInterval)
	f.server.refreshProcessMetadata(w.id)
	if f.inspections != before {
		t.Fatal("inspected the agent again before a recheck was due")
	}
}

func TestChangedForegroundProcessIsLookedUp(t *testing.T) {
	const pid = foregroundTestAgent
	run := func(f *foregroundTest, pid int, name, args string) {
		f.processes[pid] = processInfo{pid: pid, ppid: 100, pgid: pid, comm: name, args: args}
		f.names[pid] = name
	}
	for _, test := range []struct {
		name   string
		change func(*foregroundTest, *muxWindow)
		want   string
	}{
		{"another program in place", func(f *foregroundTest, _ *muxWindow) {
			run(f, pid, "vim", "vim notes")
			f.images[pid] = "/bin/vim"
		}, "vim"},
		{"another script on the same runtime", func(f *foregroundTest, _ *muxWindow) {
			run(f, pid, "node", "node /opt/server")
		}, "node"},
		{"another program with the same command line", func(f *foregroundTest, _ *muxWindow) {
			f.images[pid] = "/opt/other/node"
		}, "openclaw"},
		{"another process name alone", func(f *foregroundTest, _ *muxWindow) {
			run(f, pid, "codex", f.processes[pid].args)
		}, "codex"},
		{"reused pid", func(f *foregroundTest, _ *muxWindow) {
			f.started[pid] = f.started[pid].Add(time.Second)
		}, "openclaw"},
		{"suspended behind the shell", func(_ *foregroundTest, w *muxWindow) {
			w.foregroundPid = foregroundTestShell
		}, "zsh"},
		{"suspended behind its twin", func(f *foregroundTest, w *muxWindow) {
			run(f, 102, f.names[pid], f.processes[pid].args)
			f.started[102], f.images[102] = f.started[pid], f.images[pid]
			w.foregroundPid = 102
		}, "openclaw"},
		{"exited leader", func(f *foregroundTest, _ *muxWindow) {
			delete(f.processes, pid)
			delete(f.started, pid)
			f.processes[103] = processInfo{pid: 103, ppid: 1, pgid: pid, comm: "vim", args: "vim"}
		}, "vim"},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := newForegroundTest(t)
			w := f.settledWindow(t)
			test.change(f, w)
			if got := f.recheck(w); got != 1 || w.foregroundCommand != test.want {
				t.Fatalf("%d process lists, want 1; command %q, want %q", got, w.foregroundCommand, test.want)
			}
		})
	}
}

func TestForcedRefreshAlwaysListsProcesses(t *testing.T) {
	f := newForegroundTest(t)
	w := f.settledWindow(t)
	before := f.lists
	f.server.refreshProcessMetadataForce(w.id)
	if f.lists != before+1 {
		t.Fatalf("forced refresh made %d process lists, want 1", f.lists-before)
	}
}

func TestForegroundProgramThatCannotSettleIsAlwaysLookedUp(t *testing.T) {
	const pid = foregroundTestAgent
	for _, test := range []struct {
		name, want string
		setUp      func(*foregroundTest)
	}{
		{"shell", "bash", func(f *foregroundTest) {
			f.processes[pid] = processInfo{pid: pid, pgid: pid, comm: "bash", args: "bash"}
		}},
		{"runtime", "node", func(f *foregroundTest) {
			f.processes[pid] = processInfo{pid: pid, pgid: pid, comm: "node", args: "node /opt/server"}
		}},
		// Another agent could start in this group while its leader runs on.
		{"agent below a wrapper", "openclaw", func(f *foregroundTest) {
			f.processes[pid] = processInfo{pid: pid, pgid: pid, comm: "node", args: "node /opt/launcher"}
			f.processes[102] = processInfo{pid: 102, ppid: pid, pgid: pid, comm: "node", args: "node /opt/openclaw"}
		}},
		{"no start time", "openclaw", func(f *foregroundTest) { delete(f.started, pid) }},
		{"no image", "openclaw", func(f *foregroundTest) { delete(f.images, pid) }},
		{"no command line, as on Windows", "openclaw", func(*foregroundTest) {
			processCommandLineForBinding = func(int) []string { return nil }
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := newForegroundTest(t)
			test.setUp(f)
			w := f.window(pid)
			for range 5 {
				if got := f.recheck(w); got != 1 || w.foregroundCommand != test.want {
					t.Fatalf("%d process lists, want 1; command %q, want %q", got, w.foregroundCommand, test.want)
				}
			}
		})
	}
}

// A list made for another window can still show the agent after it became
// another program. What runs now must not settle under the agent's name.
func TestAgentDoesNotSettleOnAnOlderProcessList(t *testing.T) {
	f := newForegroundTest(t)
	w, other := f.window(foregroundTestAgent), f.window(foregroundTestShell)
	f.recheck(w)
	f.recheck(other)
	f.processes[foregroundTestAgent] = processInfo{pid: 101, ppid: 100, pgid: 101, comm: "vim", args: "vim notes"}
	f.names[foregroundTestAgent], f.images[foregroundTestAgent] = "vim", "/bin/vim"
	if got := f.recheckWithCachedList(w); got != 0 || w.foregroundCommand != "openclaw" {
		t.Fatalf("%d process lists, command %q; want the older list to be used", got, w.foregroundCommand)
	}
	if got := f.recheck(w); got != 1 || w.foregroundCommand != "vim" {
		t.Fatalf("%d process lists, command %q; want one that finds vim", got, w.foregroundCommand)
	}
}

// A process can show another title for just the moment of the list.
func TestAgentDoesNotSettleUnderAPassingTitle(t *testing.T) {
	f := newForegroundTest(t)
	w := f.window(foregroundTestAgent)
	f.recheck(w)
	agent := f.processes[foregroundTestAgent]
	f.duringList = func() {
		f.processes[foregroundTestAgent] = processInfo{pid: 101, ppid: 100, pgid: 101, comm: "codex", args: "codex"}
	}
	f.recheck(w)
	f.processes[foregroundTestAgent], f.duringList = agent, nil
	if got := f.recheck(w); got != 1 || w.foregroundCommand != "openclaw" {
		t.Fatalf("%d process lists, want 1; command %q, want openclaw", got, w.foregroundCommand)
	}
}

func TestAgentsThatShareAProcessListSettleTogether(t *testing.T) {
	f := newForegroundTest(t)
	first, second := f.window(foregroundTestAgent), f.window(foregroundTestAgent)
	for round, want := range []int{1, 1, 0, 0} {
		if got := f.recheck(first) + f.recheckWithCachedList(second); got != want {
			t.Fatalf("round %d: %d process lists, want %d", round, got, want)
		}
	}
}
