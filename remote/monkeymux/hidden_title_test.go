package main

import (
	"encoding/json"
	"fmt"
	"testing"
	"testing/synctest"
	"time"
)

// windowReader collects the updates of one window that a control client gets.
type windowReader struct {
	control *controlClient
	reads   chan string
	got     []windowSnapshot
	// list is the last list of windows that came.
	list []windowSnapshot
}

func newWindowReader(t *testing.T, server *muxServer) *windowReader {
	t.Helper()
	control, reads := refreshReader(t, server)
	return &windowReader{control: control, reads: reads}
}

// take reads what arrived and returns the updates among it.
func (r *windowReader) take(t *testing.T) []windowSnapshot {
	t.Helper()
	synctest.Wait()
	var taken []windowSnapshot
	for {
		select {
		case line := <-r.reads:
			var response controlResponse
			if err := json.Unmarshal([]byte(line), &response); err != nil {
				t.Fatal(err)
			}
			if response.Type == "window_updated" {
				taken = append(taken, *response.Window)
			} else if len(response.Windows) > 0 {
				r.list = response.Windows
			}
			synctest.Wait()
		default:
			r.got = append(r.got, taken...)
			return taken
		}
	}
}

func (r *windowReader) latest(t *testing.T) windowSnapshot {
	t.Helper()
	r.take(t)
	if len(r.got) == 0 {
		t.Fatal("no update arrived")
	}
	return r.got[len(r.got)-1]
}

// reportShown sends client_visibility as the app writes it.
func reportShown(t *testing.T, server *muxServer, r *windowReader, fields string) {
	t.Helper()
	var request controlMessage
	if err := json.Unmarshal([]byte(`{"type":"client_visibility","clientId":"phone"`+fields+`}`), &request); err != nil {
		t.Fatal(err)
	}
	server.handleControlRequest(r.control, request)
}

const hidesTitleOfFirstWindow = `,"titlesHidden":true,"titleHiddenWindowId":"@1"`

func newHiddenTitleServer(t *testing.T) *muxServer {
	t.Helper()
	server, _, _, _ := newVisibilityTestServer(t)
	server.mu.Lock()
	server.windows[0].agentTool = "codex"
	server.windows[0].agentSessionTitle = "Refactor the store"
	server.mu.Unlock()
	return server
}

func animateTitle(server *muxServer, frame int) string {
	title := fmt.Sprintf("%c store %d", []rune("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")[frame%10], frame)
	server.handleWindowOutput("@1", []byte("\x1b]0;"+title+"\x07"))
	return title
}

// The app takes a window for idle, and offers to restart its agent, once its
// activity is 15 seconds old. An agent that works must never get there.
func TestHiddenTitleKeepsActivityCurrent(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server := newHiddenTitleServer(t)
		phone, tablet := newWindowReader(t, server), newWindowReader(t, server)
		reportShown(t, server, phone, hidesTitleOfFirstWindow)
		animateTitle(server, 0)
		phone.take(t)
		tablet.take(t)
		check := func(frame int) {
			t.Helper()
			if age := time.Now().Unix() - phone.latest(t).LastActivityEpochSeconds; age > 5 {
				t.Fatalf("frame %d: the activity the app has is %d s old", frame, age)
			}
		}
		var last string
		for frame := 1; frame < 600; frame++ {
			time.Sleep(100 * time.Millisecond)
			last = animateTitle(server, frame)
			check(frame)
			tablet.take(t)
		}
		if got := len(phone.got); got > 13 {
			t.Errorf("60 s of titles nobody sees took %d updates, want at most 13", got)
		}
		if got := len(tablet.got); got != 600 {
			t.Errorf("a client that shows the title got %d updates, want 600", got)
		}

		// The last title is not lost when the animation ends.
		time.Sleep(windowActivityUpdateInterval)
		if got := phone.latest(t).PaneTitle; got != last {
			t.Errorf("title after the animation = %q, want %q", got, last)
		}

		// Output that changes no title, right after one that did.
		for frame := 600; frame < 800; frame++ {
			time.Sleep(100 * time.Millisecond)
			if frame%37 == 0 {
				animateTitle(server, frame)
			} else {
				server.handleWindowOutput("@1", []byte("."))
			}
			check(frame)
		}
	})
}

// An agent that pauses and goes on, whatever the rhythm. The update that ends
// a wait can tell of activity from its start.
func TestHiddenTitleKeepsActivityCurrentAfterAPause(t *testing.T) {
	for _, onlyTitles := range []bool{true, false} {
		t.Run(fmt.Sprintf("only titles: %v", onlyTitles), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				server := newHiddenTitleServer(t)
				phone, tablet := newWindowReader(t, server), newWindowReader(t, server)
				reportShown(t, server, phone, hidesTitleOfFirstWindow)
				animateTitle(server, 0)
				age := func(r *windowReader) int64 {
					t.Helper()
					known := r.latest(t).LastActivityEpochSeconds
					server.mu.Lock()
					defer server.mu.Unlock()
					if known == server.snapshotLocked(server.windows[0]).LastActivityEpochSeconds {
						return 0
					}
					return time.Now().Unix() - known
				}
				started := time.Now()
				for frame, pause := 1, 100*time.Millisecond; pause < 12*time.Second; pause += 100 * time.Millisecond {
					for range 3 {
						if onlyTitles || frame%4 == 0 {
							animateTitle(server, frame)
						} else {
							server.handleWindowOutput("@1", []byte("."))
						}
						frame++
						for wait := pause; wait > 0; wait -= 100 * time.Millisecond {
							time.Sleep(100 * time.Millisecond)
							// Output without a title can also reach a client that shows
							// titles later than that.
							if got, shown := age(phone), age(tablet); got > 5 && got > shown {
								t.Fatalf("pause of %v: the activity the app has is %d s old and not the latest", pause, got)
							}
						}
					}
				}
				if got, most := len(phone.got), int(time.Since(started)/windowActivityUpdateInterval)*3/2; got > most {
					t.Errorf("%v took %d updates, want at most %d", time.Since(started), got, most)
				}
			})
		})
	}
}

func TestHiddenTitleDelaysNothingElse(t *testing.T) {
	changes := map[string]struct {
		change func(*muxServer)
		shows  func(windowSnapshot) bool
		// atOnce tells that the change is sent without a title after it.
		atOnce bool
	}{
		"session title": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].agentSessionTitle = "Move the lock"
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return w.AgentSessionTitle == "Move the lock" },
			false,
		},
		"session title lost": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].agentSessionTitle = ""
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return w.AgentSessionTitle == "" },
			false,
		},
		"name": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].name = "build"
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return w.Name == "build" },
			false,
		},
		"progress": {
			func(s *muxServer) { s.handleWindowOutput("@1", []byte("\x1b]9;4;1;40\x07")) },
			func(w windowSnapshot) bool { return w.TerminalProgress != nil },
			true,
		},
		"program status": {
			func(s *muxServer) { s.handleWindowOutput("@1", []byte("\x1b]7501;state=blocked:app=codex\x1b\\")) },
			func(w windowSnapshot) bool { return w.ProgramStatus != nil },
			true,
		},
		"directory": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].cwd = "/srv/store"
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return w.CurrentPath == "/srv/store" },
			false,
		},
		"alert": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].alert = true
				s.windows[0].bellSeq++
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return w.Flags == "#" && w.BellSeq == 1 },
			false,
		},
		"notification": {
			func(s *muxServer) {
				s.mu.Lock()
				s.windows[0].notificationOscs = []pendingWindowOscNotification{{Seq: 1, Payload: "9;done"}}
				s.mu.Unlock()
			},
			func(w windowSnapshot) bool { return len(w.Notifications) == 1 },
			false,
		},
		// Scrolling and pasting depend on these.
		"terminal modes": {
			func(s *muxServer) { s.handleWindowOutput("@1", []byte("\x1b[?1000h\x1b[?1006h\x1b[?2004h")) },
			func(w windowSnapshot) bool {
				return w.TerminalReportsMouseWheel && w.TerminalMouseReportSgr && w.TerminalBracketedPaste
			},
			false,
		},
	}
	for name, test := range changes {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				server := newHiddenTitleServer(t)
				phone := newWindowReader(t, server)
				reportShown(t, server, phone, hidesTitleOfFirstWindow)
				animateTitle(server, 0)
				phone.take(t)
				time.Sleep(100 * time.Millisecond)
				animateTitle(server, 1)
				if got := phone.take(t); len(got) != 0 {
					t.Fatalf("a title alone was sent at once: %+v", got)
				}

				// Whatever changed goes out no later than with the next title, as
				// it does for a client that shows the title.
				time.Sleep(100 * time.Millisecond)
				test.change(server)
				if got := phone.take(t); test.atOnce && (len(got) != 1 || !test.shows(got[0])) {
					t.Errorf("the change was not sent at once: %+v", got)
				}
				animateTitle(server, 2)
				if got := phone.latest(t); !test.shows(got) {
					t.Errorf("the change is not in the last update: %+v", got)
				}
			})
		})
	}
}

func TestShowingTheActiveTitleSendsTheLatestAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server := newHiddenTitleServer(t)
		phone := newWindowReader(t, server)
		retitle := func(frame int) string {
			time.Sleep(100 * time.Millisecond)
			return animateTitle(server, frame)
		}
		hold := func(fields string) string {
			t.Helper()
			reportShown(t, server, phone, fields)
			retitle(0)
			phone.take(t)
			title := retitle(1)
			if got := phone.take(t); len(got) != 0 {
				t.Fatalf("a hidden title was sent at once: %+v", got)
			}
			return title
		}

		// The session title is gone, or a list shows.
		for _, shown := range []string{`,"titlesHidden":true`, ""} {
			title := hold(hidesTitleOfFirstWindow)
			reportShown(t, server, phone, shown)
			if got := phone.take(t); len(got) != 1 || got[0].PaneTitle != title {
				t.Fatalf("after showing it: %+v, want one update titled %q", got, title)
			}
			for frame := 2; frame < 5; frame++ {
				title := retitle(frame)
				if got := phone.take(t); len(got) != 1 || got[0].PaneTitle != title {
					t.Fatalf("a shown title: %+v, want %q", got, title)
				}
			}
			// Nothing held comes late.
			time.Sleep(2 * windowActivityUpdateInterval)
			if got := phone.take(t); len(got) != 0 {
				t.Fatalf("sent again: %+v", got)
			}
		}

		// Another window that becomes active is not hidden by the same report.
		hold(hidesTitleOfFirstWindow)
		if err := server.selectWindowWithoutReplay("@2"); err != nil {
			t.Fatal(err)
		}
		phone.take(t)
		for range 2 {
			time.Sleep(100 * time.Millisecond)
			server.handleWindowOutput("@2", fmt.Appendf(nil, "\x1b]0;%v\x07", time.Now()))
			if got := phone.take(t); len(got) != 1 || got[0].ID != "@2" {
				t.Fatalf("the new active window's title: %+v", got)
			}
		}

		// A client that left is not sent anything.
		if err := server.selectWindowWithoutReplay("@1"); err != nil {
			t.Fatal(err)
		}
		hold(hidesTitleOfFirstWindow)
		server.removeControl(phone.control)
		time.Sleep(2 * windowActivityUpdateInterval)
		if got := phone.take(t); len(got) != 0 {
			t.Fatalf("a client that left got %+v", got)
		}
	})
}

// The client can learn something from a list that no update told it. Taking
// that back is a change to it, although the last update said the same.
func TestHiddenTitleWaitsForNothingAfterAList(t *testing.T) {
	lists := map[string]func(*testing.T, *muxServer, *windowReader){
		"asked for": func(t *testing.T, s *muxServer, r *windowReader) {
			// Without the scan that follows, which has updates of its own.
			s.metadataRefreshRunning = true
			s.handleControlRequest(r.control, controlMessage{ID: "l", Type: "list_windows", Cached: true})
		},
		"broadcast": func(t *testing.T, s *muxServer, _ *windowReader) {
			s.broadcastWindowListCached("window_list")
		},
	}
	for name, list := range lists {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				server := newHiddenTitleServer(t)
				phone := newWindowReader(t, server)
				server.handleWindowOutput("@1", []byte("\x1b[?2004h\x1b[?2004l"))
				reportShown(t, server, phone, hidesTitleOfFirstWindow)
				animateTitle(server, 0)
				phone.take(t)
				time.Sleep(100 * time.Millisecond)
				server.handleWindowOutput("@1", []byte("\x1b[?2004h"))
				list(t, server, phone)
				if phone.take(t); len(phone.list) == 0 || !phone.list[0].TerminalBracketedPaste {
					t.Fatalf("the list: %+v", phone.list)
				}
				server.handleWindowOutput("@1", []byte("\x1b[?2004l"))
				animateTitle(server, 1)
				if got := phone.take(t); len(got) != 1 || got[0].TerminalBracketedPaste {
					t.Errorf("bracketed paste off again was not sent at once: %+v", got)
				}
			})
		})
	}
}

// A look at the window's processes sends what changed while it ran, and an
// agent changes its title meanwhile.
func TestHiddenTitleWaitsAfterAProcessScanToo(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server := newHiddenTitleServer(t)
		phone, tablet := newWindowReader(t, server), newWindowReader(t, server)
		reportShown(t, server, phone, hidesTitleOfFirstWindow)
		animateTitle(server, 0)
		phone.take(t)
		tablet.take(t)
		scan := func(change func(*muxWindow)) {
			t.Helper()
			time.Sleep(100 * time.Millisecond)
			server.mu.Lock()
			defer server.mu.Unlock()
			window := server.windows[0]
			before := window.broadcastIdentityLocked()
			change(window)
			server.broadcastChangeSinceLocked(window, before)
		}

		scan(func(*muxWindow) {})
		if got := append(phone.take(t), tablet.take(t)...); len(got) != 0 {
			t.Fatalf("nothing changed, sent %+v", got)
		}
		scan(func(w *muxWindow) { w.paneTitle = "⠙ store" })
		if got := phone.take(t); len(got) != 0 {
			t.Errorf("a title alone was sent at once: %+v", got)
		}
		if got := tablet.take(t); len(got) != 1 || got[0].PaneTitle != "⠙ store" {
			t.Errorf("a client that shows the title got %+v", got)
		}
		scan(func(w *muxWindow) { w.paneTitle, w.agentVersion = "⠹ store", "9.9.9" })
		if got := phone.take(t); len(got) != 1 || got[0].AgentVersion != "9.9.9" || got[0].PaneTitle != "⠹ store" {
			t.Errorf("a new version with a title was not sent at once: %+v", got)
		}
		// The client has a new name from a list. The old one comes back.
		server.mu.Lock()
		name := server.windows[0].name
		server.windows[0].name = "build"
		server.mu.Unlock()
		scan(func(w *muxWindow) { w.name = name })
		if got := phone.take(t); len(got) != 1 || got[0].Name != name {
			t.Errorf("a name that changed back was not sent at once: %+v", got)
		}
		tablet.take(t)
		scan(func(w *muxWindow) { w.paneTitle = "⠸ store" })
		time.Sleep(windowActivityUpdateInterval)
		if got := phone.take(t); len(got) != 1 || got[0].PaneTitle != "⠸ store" {
			t.Errorf("the last title: %+v", got)
		}
	})
}
