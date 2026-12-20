package main

import (
	"strings"
	"testing"
	"time"
)

const (
	visibleReport = "\x1b[?999;1n"
	hiddenReport  = "\x1b[?999;2n"
)

// newVisibilityTestServer has two windows, @1 active, and one attached client
// "phone".
func newVisibilityTestServer(t *testing.T) (*muxServer, [2]*recordingPty, *attachClient, *recordingConn) {
	t.Helper()
	server := newMuxServer("visibility-" + strings.ReplaceAll(t.Name(), "/", "-"))
	var ptys [2]*recordingPty
	for i := range ptys {
		ptys[i] = &recordingPty{}
	}
	server.windows = []*muxWindow{
		{id: "@1", index: 0, pty: ptys[0], lastActivity: time.Now()},
		{id: "@2", index: 1, pty: ptys[1], lastActivity: time.Now()},
	}
	server.activeID = "@1"
	attach := &recordingConn{}
	client := registerTestAttachClient(t, server, attach, "phone", server.width, server.height)
	return server, ptys, client, attach
}

func setClientVisibility(server *muxServer, clientID string, hidden bool) {
	server.handleControlRequest(newControlClient(nil), controlMessage{
		Type:     "client_visibility",
		ClientID: clientID,
		Hidden:   hidden,
	})
}

func windowReplies(t *testing.T, server *muxServer, index int, pty *recordingPty) string {
	t.Helper()
	waitForWindowReplies(t, server.windows[index])
	got := pty.String()
	pty.Reset()
	return got
}

func TestChatYieldsTerminalQueriesAndSize(t *testing.T) {
	t.Parallel()
	s, _, _, phone := newVisibilityTestServer(t)
	tablet := &recordingConn{}
	registerTestAttachClient(t, s, tablet, "tablet", 112, 36)
	paused := func(id string, pause bool) {
		s.handleControlRequest(newControlClient(nil), controlMessage{
			Type: "client_visibility", ClientID: id, Hidden: pause, ParsingPaused: pause,
		})
	}
	s.focusAttachClientByID("phone", 50, 18, false)
	paused("phone", true)
	s.mu.Lock()
	primary, width, height := s.attachConn, s.width, s.height
	s.mu.Unlock()
	if primary != tablet || width != 112 || height != 36 {
		t.Fatalf("opening a chat failed to restore tablet grid: %dx%d", width, height)
	}
	s.focusAttachClientByID("phone", 50, 18, false)
	const query = "\x1b[14t"
	s.handleWindowOutput("@1", []byte("a"+query+"b"))
	waitForTestAttachWrites(t, s)
	if strings.Contains(phone.String(), query) || strings.Count(tablet.String(), query) != 1 {
		t.Fatal("terminal query was not routed solely to the visible tablet")
	}
	tablet.Reset()
	paused("tablet", true)
	s.handleWindowOutput("@1", []byte(query))
	waitForTestAttachWrites(t, s)
	if strings.Contains(phone.String(), query) || strings.Contains(tablet.String(), query) {
		t.Fatal("a paused terminal received the query")
	}
	paused("phone", false)
	waitForTestAttachWrites(t, s)
	if strings.Count(phone.String(), query) != 1 || strings.Contains(tablet.String(), query) {
		t.Fatal("the terminal that resumed did not receive the deferred query exactly once")
	}
}

func TestSplitQueryWhileChatYieldsPrimary(t *testing.T) {
	t.Parallel()
	s, _, _, phone := newVisibilityTestServer(t)
	tablet := &recordingConn{}
	registerTestAttachClient(t, s, tablet, "tablet", s.width, s.height)
	s.handleWindowOutput("@1", []byte("\x1b[1"))
	waitForTestAttachWrites(t, s)
	// Visibility has been recorded under mu, but the viewport handoff
	// under resizeMu has not yet published the phone as primary.
	s.mu.Lock()
	s.hiddenClientIDs = map[string]hiddenClientState{"tablet": {paused: true}}
	s.mu.Unlock()
	s.handleWindowOutput("@1", []byte("4t"))
	waitForTestAttachWrites(t, s)
	if got := phone.String(); got != "\x1b[14t" {
		t.Fatalf("visible phone received %q during handoff, want one complete query", got)
	}
	if got := tablet.String(); got != "\x1b[1" {
		t.Fatalf("tablet received %q, want only the prefix it received before pausing", got)
	}
}

func TestChatPausesOriginalQueryParser(t *testing.T) {
	t.Parallel()
	s, _, _, phone := newVisibilityTestServer(t)
	s.handleWindowOutput("@1", []byte("\x1b[1"))
	waitForTestAttachWrites(t, s)
	phone.Reset()
	s.setClientVisibility(controlMessage{ClientID: "phone", Hidden: true, ParsingPaused: true}, nil)
	setClientVisibility(s, "phone", false)
	s.handleWindowOutput("@1", []byte("4t"))
	waitForTestAttachWrites(t, s)
	if got := phone.String(); got != "\x1b[14t" {
		t.Fatalf("reset parser received %q, want one complete query", got)
	}
}

func TestCursorReportWhileChatPausesTerminal(t *testing.T) {
	t.Parallel()
	s, ptys, _, phone := newVisibilityTestServer(t)
	s.setClientVisibility(controlMessage{ClientID: "phone", Hidden: true, ParsingPaused: true}, nil)
	s.handleWindowOutput("@1", []byte("\x1b[5;10H"+cursorPositionQuery+"\x1b[1;1H"))
	if got := windowReplies(t, s, 0, ptys[0]); got != "\x1b[5;10R" {
		t.Fatalf("cursor reply = %q, want the position at the query", got)
	}
	setClientVisibility(s, "phone", false)
	waitForTestAttachWrites(t, s)
	if strings.Contains(phone.String(), cursorPositionQuery) {
		t.Fatal("resuming the terminal forwarded a locally answered cursor query")
	}
}

func TestDeferredCursorQueryFollowsFrameOnChatResume(t *testing.T) {
	t.Parallel()
	s, _, _, phone := newVisibilityTestServer(t)
	s.setClientVisibility(controlMessage{ClientID: "phone", Hidden: true, ParsingPaused: true}, nil)
	s.handleWindowOutput("@1", []byte("updated\x1b[6"))
	s.handleWindowOutput("@1", []byte("n"))
	waitForTestAttachWrites(t, s)
	phone.Reset()
	setClientVisibility(s, "phone", false)
	waitForTestAttachWrites(t, s)
	got := phone.String()
	frame := strings.Index(got, "updated")
	if frame < 0 || strings.Index(got, cursorPositionQuery) < frame || strings.Count(got, cursorPositionQuery) != 1 {
		t.Fatalf("want a current frame before a single deferred query, got %q", got)
	}
}

func TestSplitQueryAcrossChatResume(t *testing.T) {
	t.Parallel()
	for _, clients := range []string{"one", "two"} {
		t.Run(clients, func(t *testing.T) {
			s, _, _, phone := newVisibilityTestServer(t)
			tablet := &recordingConn{}
			ids := []string{"phone"}
			if clients == "two" {
				registerTestAttachClient(t, s, tablet, "tablet", s.width, s.height)
				ids = append(ids, "tablet")
			}
			for _, id := range ids {
				s.handleControlRequest(newControlClient(nil), controlMessage{
					Type: "client_visibility", ClientID: id, Hidden: true, ParsingPaused: true,
				})
			}
			s.handleWindowOutput("@1", []byte("before\x1b[1"))
			setClientVisibility(s, "phone", false)
			s.handleWindowOutput("@1", []byte("4"))
			s.handleWindowOutput("@1", []byte("tafter"))
			waitForTestAttachWrites(t, s)
			if got := phone.String(); got != "before\x1b[14tafter" {
				t.Fatalf("resumed terminal received %q, want one complete query", got)
			}
			if got := tablet.String(); clients == "two" && got != "beforeafter" {
				t.Fatalf("paused client received %q, want ordinary output only", got)
			}
		})
	}
}

func TestVisibilityReportsAreAnsweredByMonkeyMux(t *testing.T) {
	t.Parallel()
	server, ptys, _, attach := newVisibilityTestServer(t)

	server.handleWindowOutput("@1", []byte("a\x1b[?2033$p\x1b[?2033hb\x1b[?2033$p\x1b[?998nc"))
	if got := windowReplies(t, server, 0, ptys[0]); got != "\x1b[?2033;2$y"+visibleReport+"\x1b[?2033;1$y"+visibleReport {
		t.Fatalf("active window replies = %q", got)
	}
	waitForTestAttachWrites(t, server)
	if got := attach.String(); strings.Contains(got, "2033") || strings.Contains(got, "998") ||
		!strings.Contains(got, "abc") {
		t.Fatalf("attach output = %q, want the text without visibility sequences", got)
	}

	// A background window is not visible.
	server.handleWindowOutput("@2", []byte("\x1b[?2033h"))
	if got := windowReplies(t, server, 1, ptys[1]); got != hiddenReport {
		t.Fatalf("background window replies = %q, want %q", got, hiddenReport)
	}

	// Enabling again reports again; the query answers without enabling.
	server.handleWindowOutput("@1", []byte("\x1b[?2033h\x1b[?2033l\x1b[?998n\x1b[?2033$p"))
	if got := windowReplies(t, server, 0, ptys[0]); got != visibleReport+visibleReport+"\x1b[?2033;2$y" {
		t.Fatalf("replies = %q", got)
	}
}

func TestVisibilityReportsFollowTheActiveWindowAndClients(t *testing.T) {
	t.Parallel()
	server, ptys, client, _ := newVisibilityTestServer(t)
	server.handleWindowOutput("@1", []byte("\x1b[?2033h"))
	server.handleWindowOutput("@2", []byte("\x1b[?2033h"))
	_ = windowReplies(t, server, 0, ptys[0])
	_ = windowReplies(t, server, 1, ptys[1])

	if err := server.selectWindowWithoutReplay("@2"); err != nil {
		t.Fatal(err)
	}
	if got := windowReplies(t, server, 0, ptys[0]); got != hiddenReport {
		t.Fatalf("@1 after switching away = %q", got)
	}
	if got := windowReplies(t, server, 1, ptys[1]); got != visibleReport {
		t.Fatalf("@2 after switching to it = %q", got)
	}

	// A hidden client hides the active window, once.
	setClientVisibility(server, "phone", true)
	setClientVisibility(server, "phone", true)
	if got := windowReplies(t, server, 1, ptys[1]); got != hiddenReport {
		t.Fatalf("@2 with its client hidden = %q", got)
	}
	// Another attached client that never reported counts as visible.
	other := registerTestAttachClient(t, server, &recordingConn{}, "laptop", server.width, server.height)
	server.mu.Lock()
	server.refreshWindowVisibilityLocked()
	server.mu.Unlock()
	if got := windowReplies(t, server, 1, ptys[1]); got != visibleReport {
		t.Fatalf("@2 with a second client = %q", got)
	}
	server.removeAttachClient(other)
	if got := windowReplies(t, server, 1, ptys[1]); got != hiddenReport {
		t.Fatalf("@2 after the visible client left = %q", got)
	}
	setClientVisibility(server, "phone", false)
	if got := windowReplies(t, server, 1, ptys[1]); got != visibleReport {
		t.Fatalf("@2 with its client visible again = %q", got)
	}
	if got := windowReplies(t, server, 0, ptys[0]); got != "" {
		t.Fatalf("@1 in the background got %q, want nothing", got)
	}

	// Detaching the last client hides the window and forgets the client.
	setClientVisibility(server, "phone", true)
	_ = windowReplies(t, server, 1, ptys[1])
	server.removeAttachClient(client)
	server.mu.Lock()
	_, remembered := server.hiddenClientIDs["phone"]
	server.mu.Unlock()
	if remembered {
		t.Fatal("hidden flag outlived the client")
	}
	if got := windowReplies(t, server, 1, ptys[1]); got != "" {
		t.Fatalf("@2 got %q after detaching while already hidden", got)
	}
}

// The app sends its visibility once per control connection, so an attach that
// reconnects under the same id while that connection lives keeps it hidden.
func TestHiddenFlagOutlivesAnAttachWhileItsControlConnectionLives(t *testing.T) {
	t.Parallel()
	server, _, client, _ := newVisibilityTestServer(t)
	control := newControlClient(nil)
	server.mu.Lock()
	server.controls[control] = struct{}{}
	server.mu.Unlock()
	server.handleControlRequest(control, controlMessage{
		Type:     "client_visibility",
		ClientID: "phone",
		Hidden:   true,
	})

	server.removeAttachClient(client)
	server.mu.Lock()
	_, remembered := server.hiddenClientIDs["phone"]
	server.mu.Unlock()
	if !remembered {
		t.Fatal("hidden flag dropped while its control connection lives")
	}

	server.removeControl(control)
	server.mu.Lock()
	_, remembered = server.hiddenClientIDs["phone"]
	server.mu.Unlock()
	if remembered {
		t.Fatal("hidden flag outlived its control connection and attach")
	}
}

func TestVisibilityModeIsStrippedFromForwardedOutput(t *testing.T) {
	t.Parallel()
	server, ptys, _, attach := newVisibilityTestServer(t)

	// One sequence that also names another mode keeps that mode, and a
	// sequence split across reads is still recognised.
	server.handleWindowOutput("@1", []byte("x\x1b[?25;2033l\x1b[?20"))
	server.handleWindowOutput("@1", []byte("33hy\x1b[?2033:1;1h\x1b["))
	server.handleWindowOutput("@1", []byte("?99"))
	server.handleWindowOutput("@1", []byte("8nz\x1b[?2026$p"))
	if got := windowReplies(t, server, 0, ptys[0]); got != visibleReport+visibleReport+visibleReport {
		t.Fatalf("replies = %q", got)
	}
	waitForTestAttachWrites(t, server)
	if got := attach.String(); !strings.Contains(got, "x\x1b[?25ly\x1b[?1hz\x1b[?2026$p") {
		t.Fatalf("attach output = %q", got)
	}
}

// The 8-bit CSI the server's parsers accept sets and queries the mode as the
// 7-bit form does, and is stripped the same way, including when it is split
// across reads. A 0x9b that continues a character is text.
func TestC1VisibilitySequencesAreAnsweredAndStripped(t *testing.T) {
	t.Parallel()
	server, ptys, _, attach := newVisibilityTestServer(t)

	server.handleWindowOutput("@1", []byte("a\x9b?2033h\x1b[?2033$p\x9b?2033$pb"))
	if got := windowReplies(t, server, 0, ptys[0]); got != visibleReport+"\x1b[?2033;1$y\x1b[?2033;1$y" {
		t.Fatalf("replies = %q", got)
	}
	setClientVisibility(server, "phone", true)
	if got := windowReplies(t, server, 0, ptys[0]); got != hiddenReport {
		t.Fatalf("replies after hiding = %q, want %q", got, hiddenReport)
	}
	setClientVisibility(server, "phone", false)
	_ = windowReplies(t, server, 0, ptys[0])

	for _, chunk := range []string{"c\x9b", "?25;2033", "ld\x9b?99", "8ne\x9b", "?2033l"} {
		server.handleWindowOutput("@1", []byte(chunk))
	}
	if got := windowReplies(t, server, 0, ptys[0]); got != visibleReport {
		t.Fatalf("split replies = %q, want %q", got, visibleReport)
	}
	server.mu.Lock()
	enabled := server.windows[0].visibility.enabled
	server.mu.Unlock()
	if enabled {
		t.Fatal("a split 8-bit reset left the mode enabled")
	}

	// U+201B ends in 0x9b; split after its lead bytes, that byte starts the
	// next read and is not held back or read as CSI.
	server.handleWindowOutput("@1", []byte("f\xe2\x80"))
	server.handleWindowOutput("@1", []byte("\x9b"))
	server.handleWindowOutput("@1", []byte("g\xe2\x80"))
	server.handleWindowOutput("@1", []byte("\x9b?2033h"))
	if got := windowReplies(t, server, 0, ptys[0]); got != "" {
		t.Fatalf("replies to text = %q, want none", got)
	}
	// A lead byte followed by ASCII ends no character, so a 0x9b in the next
	// read is CSI.
	server.handleWindowOutput("@1", []byte("h\xe2x"))
	server.handleWindowOutput("@1", []byte("\x9b?2033hi"))
	if got := windowReplies(t, server, 0, ptys[0]); got != visibleReport {
		t.Fatalf("replies after an invalid character = %q, want %q", got, visibleReport)
	}
	waitForTestAttachWrites(t, server)
	if got := attach.String(); !strings.Contains(got, "ab") ||
		!strings.Contains(got, "c\x9b?25lde") ||
		!strings.HasSuffix(got, "f\xe2\x80\x9bg\xe2\x80\x9b?2033hh\xe2xi") {
		t.Fatalf("attach output = %q", got)
	}
}

func TestTrailingUtf8ContinuationCount(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		data string
		want int
	}{
		{"", 0},
		{"a", 0},
		{"\xe2", 2},
		{"\xe2\x80", 1},
		{"\xe2\x80\x9b", 0},
		{"a\xf0\x9f", 2},
		{"\xe2x", 0},
		{"\xe2\x80x", 0},
		{"\x80", 0},
	} {
		if got := trailingUtf8ContinuationCount([]byte(tc.data)); got != tc.want {
			t.Errorf("trailingUtf8ContinuationCount(%q) = %d, want %d", tc.data, got, tc.want)
		}
	}
}

// The 8-bit CSI changes the visibility mode, which MonkeyMux owns, and no
// mode of the attached terminal, which does not read it as CSI.
func TestC1CsiChangesOnlyTheVisibilityMode(t *testing.T) {
	t.Parallel()
	window := &muxWindow{id: "@1", lastActivity: time.Now()}
	window.observeTerminalModesLocked([]byte("\x9b?5;20"))
	window.observeTerminalModesLocked([]byte("33h\x9b4h"))
	if !window.visibility.enabled {
		t.Fatal("a split 8-bit set left visibility reports off")
	}
	if window.privateModes["5"] || window.insertModeEnabled {
		t.Fatalf("modes = %v, insert %v; want the terminal's modes untouched",
			window.privateModes, window.insertModeEnabled)
	}
	// A continuation byte is text, even at the start of a read.
	window.terminalOutputUtf8Remaining = 1
	window.observeTerminalModesLocked([]byte("\x9b?2033l"))
	window.terminalOutputUtf8Remaining = 0
	window.observeTerminalModesLocked([]byte("\xe2\x80\x9b?2033l"))
	if !window.visibility.enabled {
		t.Fatal("a 0x9b continuing a character reset visibility reports")
	}
	window.observeTerminalModesLocked([]byte("\x9b?2033l"))
	if window.visibility.enabled {
		t.Fatal("an 8-bit reset left visibility reports on")
	}
}

func TestVisibilityModeIsStrippedFromReplays(t *testing.T) {
	t.Parallel()
	history := []byte("a\x1b[?2033hb\x1b[?1049;2033hc\x9b?998nd\x1b[?2033$pe\x1b[?2031h")
	got := string(stripTerminalQueriesFromReplay(history))
	if want := "ab\x1b[?1049hcde\x1b[?2031h"; got != want {
		t.Fatalf("replay = %q, want %q", got, want)
	}
}

func TestVisibilityModeResetsOnFullReset(t *testing.T) {
	t.Parallel()
	server, ptys, _, _ := newVisibilityTestServer(t)
	server.handleWindowOutput("@1", []byte("\x1b[?2033h\x1bc"))
	_ = windowReplies(t, server, 0, ptys[0])
	setClientVisibility(server, "phone", true)
	if got := windowReplies(t, server, 0, ptys[0]); got != "" {
		t.Fatalf("replies after RIS = %q, want none", got)
	}
}

// A window's display modes are replayed for it and reset for the next one,
// so they do not leak into another window and its DECRQM answers.
func TestReverseVideoAndCursorBlinkAreTrackedPerWindow(t *testing.T) {
	t.Parallel()
	window := &muxWindow{id: "@1", lastActivity: time.Now()}
	window.observeTerminalModesLocked([]byte("\x1b[?5h\x1b[?12h"))
	if got := string(terminalModePostReplaySequence(window)); !strings.Contains(got, "\x1b[?5h") ||
		!strings.Contains(got, "\x1b[?12h") {
		t.Fatalf("post replay = %q, want reverse video and blink restored", got)
	}
	for _, reset := range []string{"\x1b[?5l", "\x1b[?12l"} {
		if !strings.Contains(activeWindowReplayPrefix, reset) {
			t.Fatalf("the replay prefix does not contain %q", reset)
		}
	}
	window.observeTerminalModesLocked([]byte("\x1bc"))
	if window.privateModes["5"] || window.privateModes["12"] {
		t.Fatal("RIS kept reverse video or blink")
	}
}

func TestBackarrowKeyModeIsTrackedAndReplayed(t *testing.T) {
	t.Parallel()
	window := &muxWindow{id: "@1", lastActivity: time.Now()}
	window.observeTerminalModesLocked([]byte("\x1b[?67h"))
	if !window.privateModes["67"] {
		t.Fatal("DECBKM was not tracked")
	}
	if got := string(terminalModePostReplaySequence(window)); !strings.Contains(got, "\x1b[?67h") {
		t.Fatalf("post replay = %q, want DECBKM restored", got)
	}
	if !strings.Contains(activeWindowReplayPrefix, "\x1b[?67l") {
		t.Fatal("the replay prefix does not reset DECBKM")
	}
	if _, kept := privateModesForRestore(window.privateModes)["67"]; kept {
		t.Fatal("a restore kept the old process's DECBKM")
	}
	window.observeTerminalModesLocked([]byte("\x1b[!p"))
	if !window.privateModes["67"] {
		t.Fatal("DECSTR reset DECBKM")
	}
	window.observeTerminalModesLocked([]byte("\x1bc"))
	if window.privateModes["67"] {
		t.Fatal("RIS kept DECBKM")
	}

	var output strings.Builder
	tracker := newAttachModeTracker(&output)
	if _, err := tracker.Write([]byte("\x1b[?67h")); err != nil {
		t.Fatal(err)
	}
	if got := string(tracker.resetSequence()); got != "\x1b[?67l" {
		t.Fatalf("attach end reset = %q, want DECBKM off", got)
	}
}
