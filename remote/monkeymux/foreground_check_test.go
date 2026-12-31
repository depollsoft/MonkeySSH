package main

import (
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// foregroundCheckTest feeds a window output on the bubble's clock and counts
// what noticing its foreground program costs.
type foregroundCheckTest struct {
	*foregroundTest
	t       *testing.T
	window  *muxWindow
	client  *controlClient
	control *controlRecorder
	// group is the terminal's foreground process group, and groupReads counts
	// how often the terminal was asked for it.
	group, groupReads int
}

// foregroundCheckBubble runs test in a bubble with one window, at the prompt
// of its shell, and one app that shows it.
func foregroundCheckBubble(t *testing.T, test func(*foregroundCheckTest)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		f := &foregroundCheckTest{foregroundTest: newForegroundTest(t), t: t}
		f.window = f.foregroundTest.window(foregroundTestShell)
		f.server.activeID = f.window.id
		f.client, f.control = f.app()
		f.group = foregroundTestShell
		// Also after a failure: the bubble panics if the server still runs.
		defer f.server.close()
		foregroundProcessGroupForWindow = func(*muxWindow) int {
			f.groupReads++
			return f.group
		}
		// The first refresh of a window settles what it shows.
		f.output()
		f.wait(time.Minute)
		f.reset()
		test(f)
	})
}

// app connects another app.
func (f *foregroundCheckTest) app() (*controlClient, *controlRecorder) {
	control := newControlRecorder(f.server)
	client := newControlClient(control)
	f.server.mu.Lock()
	defer f.server.mu.Unlock()
	f.server.controls[client] = struct{}{}
	return client, control
}

// output is a read of the window's pty.
func (f *foregroundCheckTest) output() {
	f.server.scheduleProcessMetadataRefresh(f.window)
	f.server.mu.Lock()
	f.window.lastActivity = time.Now()
	f.server.mu.Unlock()
	synctest.Wait()
}

// run gives the terminal to the process group.
func (f *foregroundCheckTest) run(group int) {
	f.server.mu.Lock()
	defer f.server.mu.Unlock()
	f.group = group
}

func (f *foregroundCheckTest) wait(d time.Duration) {
	time.Sleep(d)
	synctest.Wait()
}

func (f *foregroundCheckTest) reset() {
	_ = f.control.String()
	f.control.Reset()
	f.server.mu.Lock()
	f.groupReads = 0
	f.server.mu.Unlock()
	f.withProcesses(func() { f.lists = 0 })
}

// withProcesses changes what the next process list shows or counts.
func (f *foregroundCheckTest) withProcesses(change func()) {
	commandProcessTableCache.mu.Lock()
	defer commandProcessTableCache.mu.Unlock()
	change()
}

func (f *foregroundCheckTest) command() string {
	f.server.mu.Lock()
	defer f.server.mu.Unlock()
	return f.window.foregroundCommand
}

func (f *foregroundCheckTest) pending() bool {
	f.server.mu.Lock()
	defer f.server.mu.Unlock()
	return f.window.foregroundCheck != nil
}

func (f *foregroundCheckTest) lastRefresh() time.Time {
	f.server.mu.Lock()
	defer f.server.mu.Unlock()
	return f.window.lastProcessMetadataRefresh
}

func (f *foregroundCheckTest) updates() int { return windowUpdates(f.control) }

func windowUpdates(control *controlRecorder) int {
	return strings.Count(control.String(), `"type":"window_updated"`)
}

// expectQuiet fails if the window still costs anything without new output,
// apart from one last comparison of its process group.
func (f *foregroundCheckTest) expectQuiet() {
	f.t.Helper()
	for _, allowed := range []int{1, 0} {
		f.reset()
		f.wait(time.Minute)
		if f.groupReads > allowed || f.lists != 0 || f.updates() != 0 {
			f.t.Fatalf("a quiet window cost %d group reads, %d process lists and %d updates",
				f.groupReads, f.lists, f.updates())
		}
	}
}

func TestProgramThatEndsOrStartsBetweenRefreshesIsNoticed(t *testing.T) {
	for _, test := range []struct {
		name     string
		from, to int
		want     string
	}{
		{"end", foregroundTestAgent, foregroundTestShell, "zsh"},
		{"start", foregroundTestShell, foregroundTestAgent, "openclaw"},
	} {
		t.Run(test.name, func(t *testing.T) {
			foregroundCheckBubble(t, func(f *foregroundCheckTest) {
				f.run(test.from)
				f.output()
				f.wait(time.Minute)
				before := f.command()
				f.reset()

				// A key's echo refreshes. The program changes right after it,
				// and its last output comes in several reads.
				f.output()
				f.wait(100 * time.Millisecond)
				f.run(test.to)
				for range 3 {
					f.output()
					f.wait(10 * time.Millisecond)
				}
				if got := f.command(); got != before {
					t.Fatalf("command = %q before the interval ended, want %q", got, before)
				}
				f.reset()
				f.wait(processMetadataInterval)
				if got := f.command(); got != test.want {
					t.Fatalf("command = %q after the interval, want %q", got, test.want)
				}
				if got := f.updates(); got != 1 || !strings.Contains(f.control.String(), `"currentCommand":"`+test.want+`"`) {
					t.Fatalf("sent %d updates, want one that names %s: %s", got, test.want, f.control.String())
				}
				if f.lists > 1 {
					t.Fatalf("several reads in one interval made %d process lists, want at most 1", f.lists)
				}
				f.expectQuiet()
			})
		})
	}
}

// The shell prints a line break and only then starts the program, so the
// refresh for that output is too early, and a quiet program prints nothing.
func TestQuietProgramStartedByTheLastOutputIsNoticed(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		f.output()
		f.run(foregroundTestAgent)
		f.wait(processMetadataInterval + 10*time.Millisecond)
		if got := f.command(); got != "openclaw" {
			t.Fatalf("command = %q, want openclaw", got)
		}
		f.expectQuiet()
	})
}

// Wherever the last output falls between refreshes and checks, the program
// that takes the terminal a moment later is noticed within one interval.
func TestProgramAfterTheLastOutputIsNoticedWithinOneInterval(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		for last := time.Duration(0); last <= 2*processMetadataInterval; last += 10 * time.Millisecond {
			for range 3 {
				f.output()
				f.wait(last / 3)
			}
			f.output()
			f.wait(15 * time.Millisecond)
			f.run(foregroundTestAgent)
			f.wait(processMetadataInterval + time.Millisecond)
			if got := f.command(); got != "openclaw" {
				t.Fatalf("last output after %v: command = %q, want openclaw", last, got)
			}
			// This end is found by a refresh for output.
			f.wait(time.Minute)
			f.run(foregroundTestShell)
			f.output()
			if got := f.command(); got != "zsh" {
				t.Fatalf("command = %q after output from the shell, want zsh", got)
			}
			f.wait(time.Minute)
		}
	})
}

// A shell started in a shell has the same name, but the app is told its pid.
func TestProgramWithTheSameNameIsNoticed(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		f.withProcesses(func() {
			f.processes[102] = processInfo{pid: 102, ppid: 100, pgid: 102, comm: "zsh", args: "zsh"}
		})
		f.output()
		f.run(102)
		f.wait(processMetadataInterval + 10*time.Millisecond)
		if got := f.updates(); got != 1 || !strings.Contains(f.control.String(), `"panePid":102`) {
			t.Fatalf("sent %d updates, want one with the new pid: %s", got, f.control.String())
		}
		f.expectQuiet()
	})
}

// A refresh drops what it found when the window's directory changed meanwhile.
func TestForegroundCheckRepeatsADroppedRefresh(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		f.output()
		f.run(foregroundTestAgent)
		f.withProcesses(func() {
			f.duringList = func() {
				f.duringList = nil
				f.server.mu.Lock()
				defer f.server.mu.Unlock()
				f.window.cwd = "/elsewhere"
			}
		})
		f.wait(processMetadataInterval + 10*time.Millisecond)
		if got := f.command(); got != "zsh" {
			t.Fatalf("command = %q, want the refresh dropped", got)
		}
		f.wait(processMetadataInterval)
		if got := f.command(); got != "openclaw" {
			t.Fatalf("command = %q one interval after a dropped refresh, want openclaw", got)
		}
		f.expectQuiet()
	})
}

func TestForegroundCheckAddsNoRefreshWhileTheProgramStays(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		// Output keeps coming: only output refreshes, at most every interval.
		const step = 40 * time.Millisecond
		refreshes, due := 0, 0
		last := f.lastRefresh()
		expected := time.Time{}
		for range 500 {
			if time.Since(expected) >= processMetadataInterval {
				due++
				expected = time.Now()
			}
			f.output()
			if now := f.lastRefresh(); !now.Equal(last) {
				refreshes, last = refreshes+1, now
			}
			f.wait(step)
			if !f.lastRefresh().Equal(last) {
				t.Fatal("refreshed without output")
			}
		}
		if refreshes != due {
			t.Fatalf("%d refreshes, want %d", refreshes, due)
		}
		if got := f.updates(); got != 0 {
			t.Fatalf("sent %d updates though nothing changed", got)
		}

		// The last output is followed by one comparison of the group.
		f.wait(time.Minute)
		if !f.lastRefresh().Equal(last) {
			t.Fatal("refreshed after the output though the program stayed")
		}
		f.expectQuiet()
	})
}

// Windows share one process list. Another window's may be from just before the
// program started.
func TestProgramStartedAfterAnotherWindowListedProcessesIsNoticed(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		started := f.processes[foregroundTestAgent]
		f.withProcesses(func() { delete(f.processes, foregroundTestAgent) })
		f.output()
		f.wait(processMetadataInterval - 10*time.Millisecond)
		refreshCachedProcessTable(time.Now())
		f.withProcesses(func() { f.processes[foregroundTestAgent] = started })
		f.run(foregroundTestAgent)
		f.reset()
		f.wait(100 * time.Millisecond)
		if got := f.command(); got != "openclaw" || f.lists != 1 {
			t.Fatalf("command = %q after %d process lists, want openclaw after 1", got, f.lists)
		}
		f.expectQuiet()
	})
}

func TestFailedProcessListIsNotRepeatedAtOnce(t *testing.T) {
	f := newForegroundTest(t)
	f.processes = nil
	for range 3 {
		if got := commandNameForProcessGroup(foregroundTestAgent); got != "" {
			t.Fatalf("command = %q without a process list", got)
		}
	}
	if f.lists != 1 {
		t.Fatalf("asked for %d process lists, want 1", f.lists)
	}
}

func TestForegroundCheckGivesUpOnAProgramItCannotName(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		f.output()
		f.run(999) // no process list shows this group
		f.output()
		f.wait(time.Minute)
		if f.lists > 2 || f.command() != "zsh" {
			t.Fatalf("%d process lists, command %q", f.lists, f.command())
		}
		f.expectQuiet()
	})
}

// Listing the processes can fail just when a program starts. The recheck asks
// again, but not for ever about a group that no list shows.
func TestProgramIsNamedOnceProcessesCanBeListedAgain(t *testing.T) {
	hiddenAppBubble(t, func(h *hiddenAppTest) {
		h.server.mu.Lock()
		delete(h.server.controls, h.hidden)
		h.server.mu.Unlock()
		processes := h.processes
		h.withProcesses(func() { h.processes = nil })
		h.changeQuietly(foregroundTestEditor)
		h.wait(time.Second)
		if got := h.command(); got != "zsh" {
			t.Fatalf("command = %q without a process list", got)
		}
		h.withProcesses(func() { h.processes = processes })
		h.wait(detachedProcessMetadataInterval + time.Second)
		if got := h.command(); got != "vim" || knownProgram(h.control) != "vim" {
			t.Fatalf("command = %q, the app knows %q, want vim", got, knownProgram(h.control))
		}

		h.changeQuietly(999) // no process list shows this group
		h.wait(2 * time.Minute)
		h.expectQuiet()
	})
}

func TestForegroundCheckEndsWithItsWindowAndServer(t *testing.T) {
	for _, test := range []struct {
		name string
		stop func(*foregroundCheckTest)
	}{
		{"window", func(f *foregroundCheckTest) {
			f.server.mu.Lock()
			defer f.server.mu.Unlock()
			f.server.retireWindowLocked(f.window)
		}},
		{"server", func(f *foregroundCheckTest) { f.server.close() }},
	} {
		t.Run(test.name, func(t *testing.T) {
			foregroundCheckBubble(t, func(f *foregroundCheckTest) {
				f.output()
				f.run(foregroundTestAgent)
				f.output()
				if !f.pending() {
					t.Fatal("no check is pending")
				}
				test.stop(f)
				if f.pending() {
					t.Fatal("the check outlived its window")
				}
				// A check that was already on its way finds the window closed.
				f.server.checkForeground(f.window)
				if f.pending() {
					t.Fatal("a late check scheduled another")
				}
				f.reset()
				f.wait(time.Minute)
				if f.groupReads != 0 || f.lists != 0 || f.updates() != 0 {
					t.Fatal("looked at a closed window")
				}
			})
		})
	}
}

// A phone in the background hears of the change from window recovery's recheck,
// as before, and so does an app for a window it neither shows nor lists.
func TestForegroundCheckNeedsAnAppThatShowsTheWindow(t *testing.T) {
	for _, test := range []struct {
		name string
		hide func(*foregroundCheckTest)
	}{
		{"app in the background", func(f *foregroundCheckTest) {
			f.server.setClientRefreshesLocked(f.client, true, false)
		}},
		{"another window on screen, no list", func(f *foregroundCheckTest) {
			f.server.setClientRefreshesLocked(f.client, false, true)
			f.server.activeID = "@other"
		}},
		{"no app", func(f *foregroundCheckTest) { delete(f.server.controls, f.client) }},
	} {
		for _, late := range []bool{false, true} {
			name := test.name
			if late {
				name += ", hidden while a check is pending"
			}
			t.Run(name, func(t *testing.T) {
				foregroundCheckBubble(t, func(f *foregroundCheckTest) {
					hide := func() {
						f.server.mu.Lock()
						defer f.server.mu.Unlock()
						test.hide(f)
					}
					if !late {
						hide()
					}
					f.output()
					if f.pending() != late {
						t.Fatalf("check pending = %v, want %v", !late, late)
					}
					if late {
						hide()
					}
					f.run(foregroundTestAgent)
					f.expectQuiet()
				})
			})
		}
	}
}

// While one app shows the window, the check does not wake another in the
// background. That one hears of a program that stays when it did before.
func TestForegroundCheckTellsAHiddenAppLater(t *testing.T) {
	hiddenAppBubble(t, func(h *hiddenAppTest) {
		h.changeQuietly(foregroundTestEditor)
		h.expect("editor started", 1, 0, "vim", "")
		h.changeQuietly(foregroundTestShell)
		h.expect("editor ended", 2, 0, "zsh", "")
		h.wait(time.Minute)
		h.expect("nothing new after all", 2, 0, "zsh", "")

		h.changeQuietly(foregroundTestEditor)
		h.expect("editor started again", 3, 0, "vim", "")
		h.wait(detachedProcessMetadataInterval + time.Second)
		h.expect("after the recheck", 4, 1, "vim", "vim")
		h.wait(time.Minute)
		h.expect("editor stays", 4, 1, "vim", "vim")

		h.changeQuietly(foregroundTestShell)
		h.expect("editor ended again", 5, 1, "zsh", "vim")
		h.setAway(h.hidden, false)
		synctest.Wait()
		h.expect("app back on screen", 5, 2, "zsh", "zsh")
	})
}

// hiddenAppTest has a second app in the background, and an editor that is no
// agent, because the recheck looks at agents anyway.
type hiddenAppTest struct {
	*foregroundCheckTest
	hidden        *controlClient
	hiddenControl *controlRecorder
}

const foregroundTestEditor = 102

func hiddenAppBubble(t *testing.T, test func(*hiddenAppTest)) {
	t.Helper()
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		h := &hiddenAppTest{foregroundCheckTest: f}
		h.hidden, h.hiddenControl = f.app()
		f.withProcesses(func() {
			f.processes[foregroundTestEditor] = processInfo{
				pid: foregroundTestEditor, ppid: 100, pgid: foregroundTestEditor, comm: "vim", args: "vim notes",
			}
		})
		h.setAway(h.hidden, true)
		f.server.startRecoveryWriter()
		f.wait(time.Minute)
		f.reset()
		test(h)
	})
}

func (h *hiddenAppTest) setAway(client *controlClient, away bool) {
	h.server.mu.Lock()
	defer h.server.mu.Unlock()
	h.server.setClientRefreshesLocked(client, away, false)
}

// changeQuietly gives the terminal to group after the last output, so that only
// the check finds out.
func (h *hiddenAppTest) changeQuietly(group int) {
	h.output()
	h.run(group)
	h.wait(processMetadataInterval + 10*time.Millisecond)
}

// changeWithOutput lets a refresh for output find out.
func (h *hiddenAppTest) changeWithOutput(group int) {
	h.wait(processMetadataInterval)
	h.run(group)
	h.output()
}

// expect compares the updates both apps got, and the program the last one of
// each named.
func (h *hiddenAppTest) expect(when string, shown, hidden int, shownKnows, hiddenKnows string) {
	h.t.Helper()
	for _, app := range []struct {
		name    string
		control *controlRecorder
		want    int
		knows   string
	}{
		{"on screen", h.control, shown, shownKnows},
		{"in the background", h.hiddenControl, hidden, hiddenKnows},
	} {
		if got := windowUpdates(app.control); got != app.want {
			h.t.Fatalf("%s: sent %d updates to the app %s, want %d", when, got, app.name, app.want)
		}
		if got := knownProgram(app.control); got != app.knows {
			h.t.Fatalf("%s: the app %s knows %q, want %q", when, app.name, got, app.knows)
		}
	}
}

// knownProgram is the program that the last update an app got names.
func knownProgram(control *controlRecorder) string {
	parts := strings.Split(control.String(), `"currentCommand":"`)
	if len(parts) == 1 {
		return ""
	}
	name, _, _ := strings.Cut(parts[len(parts)-1], `"`)
	return name
}

// The check finds the start and a refresh for output finds the end: the app on
// screen has to hear of both, the other one of neither.
func TestEndFoundByOutputReachesTheAppThatHeardOfTheStart(t *testing.T) {
	hiddenAppBubble(t, func(h *hiddenAppTest) {
		h.changeQuietly(foregroundTestEditor)
		h.expect("editor started", 1, 0, "vim", "")
		h.changeWithOutput(foregroundTestShell)
		h.expect("editor ended", 2, 0, "zsh", "")
		h.wait(time.Minute)
		h.expect("later", 2, 0, "zsh", "")
	})
}

// An app that heard of the program and then went to the background has to hear
// of its end, whichever way it heard and whatever finds the end.
func TestEndReachesAnAppThatHeardOfTheProgramAndThenHid(t *testing.T) {
	for _, hear := range []struct {
		name  string
		hear  func(*hiddenAppTest)
		shown bool
	}{
		{"it came back for a moment", func(h *hiddenAppTest) {
			h.setAway(h.hidden, false)
			h.setAway(h.hidden, true)
		}, false},
		{"it asked for the windows", func(h *hiddenAppTest) {
			h.server.mu.Lock()
			defer h.server.mu.Unlock()
			h.hidden.send(h.server.windowUpdatedLocked(h.window))
		}, false},
		{"it was the one on screen", func(h *hiddenAppTest) { h.setAway(h.client, true) }, true},
	} {
		for _, end := range []struct {
			name string
			end  func(*hiddenAppTest)
		}{
			{"found by output", func(h *hiddenAppTest) { h.changeWithOutput(foregroundTestShell) }},
			{"found without output", func(h *hiddenAppTest) {
				h.changeQuietly(foregroundTestShell)
				h.wait(detachedProcessMetadataInterval + time.Second)
			}},
		} {
			t.Run(hear.name+", "+end.name, func(t *testing.T) {
				hiddenAppBubble(t, func(h *hiddenAppTest) {
					h.changeQuietly(foregroundTestEditor)
					hear.hear(h)
					synctest.Wait()
					if hear.shown {
						h.expect("editor started", 1, 0, "vim", "")
					} else {
						h.expect("editor started", 1, 1, "vim", "vim")
					}
					end.end(h)
					for _, control := range []*controlRecorder{h.control, h.hiddenControl} {
						if got := knownProgram(control); got != "zsh" {
							t.Fatalf("an app knows %q after the end, want zsh", got)
						}
					}
					h.reset()
					h.wait(time.Minute)
					if got := h.updates(); got != 0 {
						t.Fatalf("sent %d updates later though nothing changed", got)
					}
				})
			})
		}
	}
}

// Agents animate their titles. An app in the background is not told of them,
// and the next refresh for output is no reason to do so.
func TestTitlesReachNoHiddenAppWithTheNextOutput(t *testing.T) {
	hiddenAppBubble(t, func(h *hiddenAppTest) {
		h.changeQuietly(foregroundTestEditor)
		h.wait(detachedProcessMetadataInterval + time.Second)
		h.expect("editor started", 2, 1, "vim", "vim")
		for i := range 10 {
			h.server.mu.Lock()
			h.window.paneTitle = strings.Repeat("*", i+1)
			h.server.broadcastWindowRefreshLocked(h.window)
			h.server.mu.Unlock()
			h.wait(processMetadataInterval)
			h.output()
		}
		h.expect("ten titles later", 12, 1, "vim", "vim")
	})
}

func TestForegroundCheckCoversListedWindows(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		f.server.mu.Lock()
		f.server.setClientRefreshesLocked(f.client, false, false)
		f.server.activeID = "@other"
		f.server.mu.Unlock()
		f.output()
		f.run(foregroundTestAgent)
		f.wait(processMetadataInterval + 10*time.Millisecond)
		if got := f.command(); got != "openclaw" || f.updates() != 1 {
			t.Fatalf("command = %q after %d updates, want openclaw after 1", got, f.updates())
		}
	})
}

func TestCommandShorterThanTheCheckIntervalSendsNothing(t *testing.T) {
	foregroundCheckBubble(t, func(f *foregroundCheckTest) {
		for range 20 {
			f.output()
			f.run(foregroundTestAgent)
			f.wait(processMetadataInterval - 10*time.Millisecond)
			f.run(foregroundTestShell)
			f.output()
			f.wait(2 * time.Second)
		}
		if got := f.updates(); got != 0 {
			t.Fatalf("sent %d updates for short commands", got)
		}
	})
}
