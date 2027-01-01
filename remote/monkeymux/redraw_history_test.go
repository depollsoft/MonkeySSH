package main

import (
	"bytes"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestTerminalOutputReplacesScreen(t *testing.T) {
	t.Parallel()
	for _, tt := range []struct {
		name  string
		data  string
		clear bool
	}{
		{"erase display", "\x1b[2J", true},
		{"reset", "\x1bc", true},
		{"home and erase below", "\x1b[H\x1b[J", false},
		{"explicit home", "\x1b[1;1H\x1b[0J", false},
		{"zero home", "\x1b[0;0f\x1b[J", false},
		{"default home", "\x1b[;H\x1b[J", false},
		{"styled home", "\x1b[H\x1b[32m\x1b[J", false},
		{"C1 clear", "\x9b2J", true},
		{"enter alternate screen", "\x1b[?1049h", true},
		{"leave alternate screen", "\x1b[?1049l", true},
		{"enter alternate 1047", "\x1b[?1047h", true},
		{"leave alternate 1047", "\x1b[?1047l", true},
		{"enter alternate 47", "\x1b[?47h", true},
		{"leave alternate 47", "\x1b[?47l", true},
		{"combined private modes", "\x1b[?25;1049;2004h", true},
		{"C1 alternate screen", "\x9b?1047l", true},
		{"save cursor only", "\x1b[?1048h", false},
		{"non-private mode", "\x1b[1049h", false},
		{"alternate mode query", "\x1b[?1049$p", false},
		{"OSC alternate payload", "\x1b]0;\x1b[?1049h\x07", false},
		{"DCS alternate payload", "\x1bP\x1b[?1047l\x1b\\", false},
		{"UTF-8 alternate payload", "\xc2\x9b?1049h", false},
		{"spinner", "\r\x1b[2KWorking 13s", false},
		{"scrollback only", "\x1b[3J", false},
		{"erase below", "\x1b[J", false},
		{"home only", "\x1b[H", false},
		{"moved from home", "\x1b[H\x1b[B\x1b[J", false},
		{"printed from home", "\x1b[Hx\x1b[J", false},
		{"not home", "\x1b[2;1H\x1b[J", false},
		{"truncated", "\x1b[2", false},
		{"cancelled", "\x1b[2\x18J", false},
		{"OSC payload", "\x1b]0;\x1b[2J\x07", false},
		{"DCS payload", "\x1bP\x1bc\x1b\\", false},
		{"APC payload", "\x1b_\x1b[2J\x1b\\", false},
		{"UTF-8 continuation", "\xc2\x9b2J", false},
		{"clear after OSC", "\x1b]0;title\x07\x1b[2J", true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if got := terminalOutputReplacesScreen([]byte(tt.data), terminalOutputParserSnapshot{}); got != tt.clear {
				t.Fatalf("terminalOutputReplacesScreen(%q) = %v, want %v", tt.data, got, tt.clear)
			}
		})
	}
}

func TestRedrawDoesNotReplayPreviousBufferAcrossAlternateScreenSwitch(t *testing.T) {
	t.Parallel()
	for _, mode := range []string{"47", "1047", "1049", "25;1049;2004"} {
		for _, action := range []string{"h", "l"} {
			t.Run(mode+action, func(t *testing.T) {
				server := newMuxServerWithSize("test", 80, 24)
				window := &muxWindow{
					id:                         "@1",
					redrawForwardingPaused:     true,
					redrawForwardingGeneration: 1,
				}
				window.redrawForwardingFallbackScreen = newTerminalScreen(80, 24)
				window.redrawForwardingFallbackScreen.Write([]byte("previous buffer content"))
				if action == "l" {
					window.privateModes = map[string]bool{"1049": true}
				}
				server.windows = []*muxWindow{window}
				server.activeID = window.id
				primary, secondary := &recordingConn{}, &recordingConn{}
				registerTestAttachClient(t, server, secondary, "secondary", 80, 24)
				registerTestAttachClient(t, server, primary, "primary", 80, 24)
				window.redrawForwardingPrimaryConn = primary
				const query = "\x1b[>q"
				frame := "\x1b[?" + mode + action + "\x1b[Hnew buffer prompt"
				server.handleWindowOutput(window.id, []byte(frame+query))
				server.resumePausedAttachForwarding(window.id, 1)
				waitForRecordedOutput(t, primary, terminalSynchronizedOutputBegin+frame+query+terminalSynchronizedOutputEnd)
				waitForRecordedOutput(t, secondary, terminalSynchronizedOutputBegin+frame+terminalSynchronizedOutputEnd)
			})
		}
	}
}

func TestRedrawPreservesParserStateAcrossPause(t *testing.T) {
	t.Parallel()
	for _, tt := range []struct {
		name, prefix, continuation string
		keepsBase                  bool
	}{
		// An ESC inside an OSC ends the string, so the erase is real there.
		{"OSC", "\x1b]0;", "\x1b[2J\x07", false},
		{"DCS", "\x1bPpayload", "\x1b[2J\x1b\\", true},
		{"APC", "\x1b_payload", "\x1b[?1049h\x1b\\", true},
		{"UTF-8", "\xc2", "\x9b2J", true},
	} {
		t.Run(tt.name, func(t *testing.T) {
			parser := terminalOutputParserSnapshot{}
			parser.observe([]byte(tt.prefix))
			if terminalOutputReplacesScreen([]byte(tt.continuation), parser) {
				t.Fatal("continuation was treated as a screen replacement")
			}
			if !terminalOutputReplacesScreen([]byte(tt.continuation+"\x1b[2J"), parser) {
				t.Fatal("real erase after the continuation was missed")
			}
			server := newMuxServerWithSize("test", 80, 24)
			window := &muxWindow{id: "@1", privateModes: map[string]bool{"1049": true}}
			server.windows = []*muxWindow{window}
			server.activeID = window.id
			primary, secondary := &recordingConn{}, &recordingConn{}
			registerTestAttachClient(t, server, secondary, "secondary", 80, 24)
			registerTestAttachClient(t, server, primary, "primary", 80, 24)
			server.handleWindowOutput(window.id, []byte("base frame"+tt.prefix))
			waitForTestAttachWrites(t, server)
			primary.Reset()
			secondary.Reset()
			server.mu.Lock()
			server.pauseAttachForwardingForRedrawLocked(window, 80, 24)
			generation := holdRedrawPauseLocked(window)
			start := window.redrawForwardingStartParser
			server.mu.Unlock()
			if start.isGround() {
				t.Fatal("pause forgot the partial sequence")
			}
			server.handleWindowOutput(window.id, []byte(tt.continuation+"spinner update"))
			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)
			for _, conn := range []*recordingConn{primary, secondary} {
				got := conn.String()
				// The frame is painted from the screen model, whose parser
				// carried the open sequence across the pause: the continuation
				// finishes it instead of leaking as text or a stray command.
				screen := newTerminalScreen(80, 24)
				screen.Write([]byte(got))
				rows := strings.Join(screen.TextRows(), "\n")
				if !strings.Contains(rows, "spinner update") {
					t.Fatalf("lost update across partial sequence: %q", rows)
				}
				if strings.Contains(rows, "base frame") != tt.keepsBase {
					t.Fatalf("base frame retention = %v, want %v: %q", !tt.keepsBase, tt.keepsBase, rows)
				}
				if strings.Contains(rows, "payload") || strings.Contains(rows, "[2J") || strings.Contains(rows, "1049") {
					t.Fatalf("sequence payload leaked into the frame: %q", rows)
				}
			}
		})
	}
}

func differentialComposerHistory() []byte {
	// The editor and footer stay at the bottom while transcript-only updates
	// repaint earlier rows. This is the shape emitted by Pi's real renderer.
	history := []byte("\x1b[2J\x1b[Htranscript\x1b[20;1Hcomposer top border\r\ncomposer input\r\ncomposer bottom border\r\nstatus ready\x1b[21;1H")
	for len(history) <= 2*windowReplayLimitBytes {
		history = append(history, []byte("\x1b[3A\r\x1b[2Klatest transcript update\x1b[3B\r")...)
	}
	return history
}

func TestSwitchFallbackPreservesUnchangedComposerBeyondShellReplayLimit(t *testing.T) {
	t.Parallel()
	for _, tool := range []string{"pi", "copilot", "opencode", ""} {
		name := tool
		if name == "" {
			name = "unrecognized alternate-screen TUI"
		}
		t.Run(name, func(t *testing.T) {
			server := newMuxServerWithSize("test", 80, 24)
			window := &muxWindow{id: "@2", index: 1, foregroundCommand: tool}
			if tool == "" {
				window.privateModes = map[string]bool{"1049": true}
			}
			window.appendHistoryLocked(differentialComposerHistory())
			// Capability probes in retained history must not be answered twice.
			window.appendHistoryLocked([]byte("\x1b[6n"))
			server.windows = []*muxWindow{{id: "@1"}, window}
			server.activeID = "@1"
			primary, secondary := &recordingConn{}, &recordingConn{}
			registerTestAttachClient(t, server, secondary, "secondary", 80, 24)
			registerTestAttachClient(t, server, primary, "primary", 80, 24)
			selectWindowHoldingRedraw(t, server, window)
			// No resize frame arrives (ConPTY/child can coalesce the short nudge).
			server.mu.Lock()
			generation := window.redrawForwardingGeneration
			server.mu.Unlock()
			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)
			for name, conn := range map[string]*recordingConn{"primary": primary, "secondary": secondary} {
				got := conn.String()
				for _, text := range []string{"composer top border", "composer input", "composer bottom border", "status ready", "latest transcript update"} {
					if !strings.Contains(got, text) {
						t.Errorf("%s lost %q from differential frame", name, text)
					}
				}
				if strings.Contains(got, "\x1b[6n") {
					t.Errorf("%s replayed an old cursor query", name)
				}
				if !strings.HasPrefix(got, terminalSynchronizedOutputBegin) || !strings.HasSuffix(got, terminalSynchronizedOutputEnd) {
					t.Errorf("%s fallback was not atomic", name)
				}
			}
		})
	}
}

func TestForegroundHistoryFallbackRendersDifferentialFrame(t *testing.T) {
	t.Parallel()
	server := newMuxServer("test")
	window := &muxWindow{foregroundCommand: "pi"}
	window.appendHistoryLocked(differentialComposerHistory())
	got := server.foregroundHistoryFallbackHistoryLocked(window)
	screen := newTerminalScreen(defaultColumns, defaultRows)
	screen.Write(got)
	rows := screen.TextRows()
	if rows[0] != "transcript" && !strings.Contains(strings.Join(rows, "\n"), "latest transcript update") {
		t.Fatalf("fallback lost the transcript: %q", rows)
	}
	if rows[19] != "composer top border" || rows[20] != "composer input" ||
		rows[21] != "composer bottom border" || rows[22] != "status ready" {
		t.Fatalf("fallback lost the composer rows: %q", rows[19:23])
	}
	if row, col := screen.CursorPosition(); row != 20 || col != 0 {
		t.Fatalf("fallback lost the cursor position: (%d,%d)", row, col)
	}
	// The frame is bounded by the screen, however much output preceded it.
	window.appendHistoryLocked(bytes.Repeat([]byte("x"), 2*windowFullReplayHistoryLimitBytes))
	got = server.foregroundHistoryFallbackHistoryLocked(window)
	if len(got) > windowFullReplayHistoryLimitBytes/2 {
		t.Fatalf("fallback frame is not bounded by the screen: %d bytes", len(got))
	}
}

func TestForegroundHistoryFallbackSkipsEvictedControlSequencePrefix(t *testing.T) {
	t.Parallel()
	server := newMuxServer("test")
	for _, prefix := range []string{"\x1b_Ga=t;", "\x1b]2;", "\x1bP"} {
		window := &muxWindow{foregroundCommand: "pi"}
		payload := []byte(prefix + strings.Repeat("x", windowFullReplayHistoryLimitBytes) + "\x1b\\\x1b[Hcomposer")
		window.appendHistoryLocked(payload)
		got := server.foregroundHistoryFallbackHistoryLocked(window)
		screen := newTerminalScreen(defaultColumns, defaultRows)
		screen.Write(got)
		rows := screen.TextRows()
		if rows[0] != "composer" || strings.Contains(strings.Join(rows, ""), "x") {
			t.Fatalf("fallback retained evicted control payload: %q", rows)
		}
	}
}

// incrementalTUIHistory is the output shape that produced the "blank transcript,
// composer at the bottom" attach bug: one full alternate-screen frame followed
// by more incremental synchronized updates than the byte history retains.
func incrementalTUIHistory(width, height int) []byte {
	var b bytes.Buffer
	b.WriteString("\x1b[?1049h\x1b[2J\x1b[H")
	for row := 1; row <= height-4; row++ {
		fmt.Fprintf(&b, "\x1b[%d;1Htranscript line %d: lorem ipsum dolor sit amet", row, row)
	}
	fmt.Fprintf(&b, "\x1b[%d;1H%s\x1b[%d;1H> \x1b[%d;1H%s", height-2, strings.Repeat("-", width), height-1, height, strings.Repeat("-", width))
	pad := strings.Repeat("\x1b[38;2;1;2;3m·\x1b[0m", 40)
	for tick := 0; b.Len() <= windowFullReplayHistoryLimitBytes+64*1024; tick++ {
		fmt.Fprintf(&b, "\x1b[?2026h\x1b[%d;1H\x1b[2Kspinner %d\x1b[%d;1H\x1b[2Kstatus %s\x1b[%d;3H\x1b[?2026l", height-3, tick, height, pad, height-1)
	}
	return b.Bytes()
}

func renderClientOutput(t *testing.T, conn *recordingConn, width, height int) []string {
	t.Helper()
	screen := newTerminalScreen(width, height)
	screen.Write([]byte(conn.String()))
	return screen.TextRows()
}

// TestRedrawFallbackSurvivesIncrementalHistoryEviction is the regression test
// for the attach that painted only the rows a spinner had touched: the TUI's
// full repaint is long gone from the byte history, the child coalesces the
// synthetic resize, and the client must still receive the whole frame.
func TestRedrawFallbackSurvivesIncrementalHistoryEviction(t *testing.T) {
	t.Parallel()
	for _, answer := range []string{"", "\x1b[?2026h\x1b[21;1H\x1b[2Kspinner tick\x1b[?2026l"} {
		name := "coalesced"
		if answer != "" {
			name = "incremental update"
		}
		t.Run(name, func(t *testing.T) {
			server := newMuxServerWithSize("test", 80, 24)
			window := &muxWindow{id: "@2", index: 1, agentTool: "claude"}
			window.appendHistoryLocked(incrementalTUIHistory(80, 24))
			if len(window.history) >= windowFullReplayHistoryLimitBytes && bytes.Contains(window.history, []byte("transcript line 1:")) {
				t.Fatal("test setup: the full repaint must have left the byte history")
			}
			server.windows = []*muxWindow{{id: "@1"}, window}
			server.activeID = "@1"
			primary := &recordingConn{}
			registerTestAttachClient(t, server, primary, "phone", 80, 24)
			selectWindowHoldingRedraw(t, server, window)
			if answer != "" {
				server.handleWindowOutput(window.id, []byte(answer))
			}
			server.mu.Lock()
			generation := window.redrawForwardingGeneration
			server.mu.Unlock()
			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)
			rows := renderClientOutput(t, primary, 80, 24)
			if rows[0] != "transcript line 1: lorem ipsum dolor sit amet" || rows[19] != "transcript line 20: lorem ipsum dolor sit amet" {
				t.Fatalf("client lost the transcript: %q", rows)
			}
			if rows[21] != strings.Repeat("-", 80) || rows[22] != ">" {
				t.Fatalf("client lost the composer: %q", rows[20:])
			}
			for i, row := range rows {
				if strings.Trim(row, "·") == "" && row != "" {
					t.Fatalf("row %d is a stray padding fragment: %q", i, row)
				}
			}
			if answer != "" && !strings.Contains(rows[20], "spinner tick") {
				t.Fatalf("incremental update was not applied on top of the frame: %q", rows[20])
			}
		})
	}
}

// selectWindowHoldingRedraw selects window and keeps the redraw pause the
// selection begins, with the replay it defers, until the test resumes it. The
// pause otherwise ends on a timer that a loaded run can reach before the
// test's repaint is handled, which then reaches the client as it is.
func selectWindowHoldingRedraw(t *testing.T, server *muxServer, window *muxWindow) {
	t.Helper()
	if err := server.selectWindow(window.id); err != nil {
		t.Fatal(err)
	}
	server.mu.Lock()
	held := window.redrawForwardingPaused && len(window.redrawForwardingReplay) > 0
	// The pause's timer resumes only the generation it began.
	window.redrawForwardingGeneration++
	server.mu.Unlock()
	if !held {
		// Only a machine too loaded to return from selectWindow within the
		// pause gets here.
		t.Skip("the selection's redraw pause ended before the test could hold it")
	}
}

// TestOversizedRedrawPaintsScreenModel covers the other byte cut: a repaint
// longer than the redraw buffer budget used to lose its head, which is where
// the top rows are painted.
func TestOversizedRedrawPaintsScreenModel(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{id: "@2", index: 1, agentTool: "pi"}
	window.appendHistoryLocked([]byte("\x1b[2J\x1b[Hold frame"))
	server.windows = []*muxWindow{{id: "@1"}, window}
	server.activeID = "@1"
	primary := &recordingConn{}
	registerTestAttachClient(t, server, primary, "phone", 80, 24)
	selectWindowHoldingRedraw(t, server, window)
	var repaint bytes.Buffer
	repaint.WriteString("\x1b[2J\x1b[Hfresh row one\x1b[24;1H")
	for repaint.Len() <= foregroundRedrawBufferLimitBytes+4096 {
		repaint.WriteString("\x1b[2Ktail status ·\r")
	}
	server.handleWindowOutput(window.id, repaint.Bytes())
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)
	rows := renderClientOutput(t, primary, 80, 24)
	if rows[0] != "fresh row one" || rows[23] != "tail status ·" {
		t.Fatalf("oversized repaint lost its head: %q", rows)
	}
	if len(primary.String()) > foregroundRedrawBufferLimitBytes {
		t.Fatalf("client received %d bytes for a one-screen frame", len(primary.String()))
	}
}
func TestSwitchRedrawPreservesScreenUnderIncrementalUpdates(t *testing.T) {
	t.Parallel()
	for _, tool := range []string{"muse", "copilot", ""} {
		t.Run("tool="+tool, func(t *testing.T) {
			server := newMuxServerWithSize("test", 80, 24)
			window := &muxWindow{id: "@2", foregroundCommand: tool}
			if tool == "" {
				window.privateModes = map[string]bool{"1049": true}
			}
			window.appendHistoryLocked([]byte("\x1b[2J\x1b[Htranscript retained\x1b[20;1Hcomposer retained\x1b[18;1H"))
			server.windows = []*muxWindow{{id: "@1"}, window}
			server.activeID = "@1"
			primary, secondary := &recordingConn{}, &recordingConn{}
			registerTestAttachClient(t, server, secondary, "secondary", 80, 24)
			registerTestAttachClient(t, server, primary, "primary", 80, 24)
			if err := server.selectWindow(window.id); err != nil {
				t.Fatal(err)
			}
			// A spinner tick is visible output, but it is not a complete redraw.
			const delta = "\r\x1b[2KWorking 13s\x1b[20;1H"
			const query = "\x1b[>q"
			server.handleWindowOutput(window.id, []byte(delta+query))
			server.mu.Lock()
			generation := window.redrawForwardingGeneration
			server.mu.Unlock()
			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)
			for _, conn := range []*recordingConn{primary, secondary} {
				got := conn.String()
				base := strings.Index(got, "composer retained")
				update := strings.Index(got, delta)
				if !strings.Contains(got, "transcript retained") || base < 0 || update <= base {
					t.Fatalf("incremental redraw lost its base frame: %q", got)
				}
				if strings.Count(got, delta) != 1 {
					t.Fatal("incremental update was duplicated")
				}
				wantQueries := 0
				if conn == primary {
					wantQueries = 1
				}
				if strings.Count(got, query) != wantQueries {
					t.Fatal("restoring the base frame changed terminal query routing")
				}
				if !strings.HasPrefix(got, terminalSynchronizedOutputBegin) || !strings.HasSuffix(got, terminalSynchronizedOutputEnd) {
					t.Fatal("base frame and incremental update were not atomic")
				}
			}
		})
	}
}

// TestOversizedRedrawReplaysEveryPlaceholderImage covers the other half of a
// frame painted from the screen model: the model reproduces Kitty unicode
// placeholder cells faithfully, but the parser skips the APC transmissions that
// fill them, so the images have to travel with the frame. The recency-selected
// replay only carries a handful, which left a frame referencing more images
// than that showing blank image areas (Copilot CLI's inline screenshots).
func TestOversizedRedrawReplaysEveryPlaceholderImage(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{id: "@2", index: 1, agentTool: "pi"}
	window.appendHistoryLocked([]byte("\x1b[2J\x1b[Hold frame"))
	server.windows = []*muxWindow{{id: "@1"}, window}
	server.activeID = "@1"
	primary := &recordingConn{}
	registerTestAttachClient(t, server, primary, "phone", 80, 24)
	selectWindowHoldingRedraw(t, server, window)

	// More images than the recency replay carries, each big enough that the
	// replay's byte budget is not what excludes them, and small enough that the
	// whole set fits the repair budget.
	const images = maxReplayedKittyImages + 2
	payload := strings.Repeat("QUJD", 4096)
	ids := make([]int, 0, images)
	var repaint bytes.Buffer
	repaint.WriteString("\x1b[2J\x1b[H")
	for i := 0; i < images; i++ {
		id := 0x010000*(i+1) + 0x0203
		ids = append(ids, id)
		fmt.Fprintf(
			&repaint,
			"\x1b_Ga=T,U=1,f=100,c=2,r=1,q=2,i=%d;%s\x1b\\",
			id,
			payload,
		)
		// The placeholder cells carry the image id in the foreground colour.
		fmt.Fprintf(
			&repaint,
			"\x1b[38;2;%d;%d;%dm\U0010EEEE̅̅\U0010EEEE̅̍\x1b[0m\r\n",
			(id>>16)&0xFF,
			(id>>8)&0xFF,
			id&0xFF,
		)
	}
	// Push the redraw past the buffer budget so it is painted from the screen
	// model instead of forwarded as bytes.
	repaint.WriteString("\x1b[24;1H")
	for repaint.Len() <= foregroundRedrawBufferLimitBytes+4096 {
		repaint.WriteString("\x1b[2Ktail status ·\r")
	}
	server.handleWindowOutput(window.id, repaint.Bytes())
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)

	got := primary.String()
	if len(got) > foregroundRedrawBufferLimitBytes {
		t.Fatalf("client received %d bytes; the redraw was forwarded verbatim", len(got))
	}
	firstPlaceholder := strings.Index(got, "\U0010EEEE")
	if firstPlaceholder < 0 {
		t.Fatal("frame lost its placeholder cells")
	}
	for _, id := range ids {
		marker := fmt.Sprintf("i=%d;", id)
		switch count := strings.Count(got, marker); count {
		case 1:
		case 0:
			t.Fatalf("image %d is referenced by the frame but was not replayed", id)
		default:
			t.Fatalf("image %d was replayed %d times", id, count)
		}
		if strings.Index(got, marker) > firstPlaceholder {
			t.Fatalf("image %d was replayed after the cells that composite it", id)
		}
	}
	if strings.Contains(got, "a=T") {
		t.Fatalf("replayed transmissions were not store-only: %q", got[:256])
	}
}

// seedPlaceholderImageWindow fills a window with count retained Kitty images,
// each larger than 16 KiB and each followed by the unicode placeholder cells
// that reference it, so the screen model tracks every id. It returns the ids in
// transmission order (oldest first).
func seedPlaceholderImageWindow(
	t *testing.T,
	server *muxServer,
	window *muxWindow,
	count int,
) []string {
	t.Helper()
	// 20000 base64 bytes per image: comfortably above 16 KiB, and small enough
	// that the whole set fits both the replay and the repair byte budgets, so
	// only the replay's count cap can exclude one.
	payload := strings.Repeat("QUJD", 5000)
	ids := make([]string, 0, count)
	var out bytes.Buffer
	out.WriteString("\x1b[2J\x1b[H")
	for i := 0; i < count; i++ {
		id := 0x010000*(i+1) + 0x0203
		ids = append(ids, fmt.Sprintf("%d", id))
		fmt.Fprintf(
			&out,
			"\x1b_Ga=T,U=1,f=100,c=2,r=1,q=2,i=%d;%s\x1b\\",
			id,
			payload,
		)
		// The placeholder cells carry the image id in the foreground colour.
		fmt.Fprintf(
			&out,
			"\x1b[38;2;%d;%d;%dm\U0010EEEE̅̅\U0010EEEE̅̍\x1b[0m\r\n",
			(id>>16)&0xFF,
			(id>>8)&0xFF,
			id&0xFF,
		)
	}
	server.handleWindowOutput(window.id, out.Bytes())
	server.mu.Lock()
	tracked := len(window.screenLocked().PlaceholderImageIDs())
	retained := len(window.kittyImages)
	server.mu.Unlock()
	if tracked != count || retained != count {
		t.Fatalf(
			"seeded window tracks %d placeholder ids and %d images, want %d",
			tracked,
			retained,
			count,
		)
	}
	return ids
}

// TestAttachReplayFollowsUpWithPlaceholderImages covers the images a reattach or
// window switch leaves blank. The synchronous replay carries only the newest few
// roots so a phone can parse it before its readiness deadlines; everything else
// the repainting app still references used to stay blank until the client's
// missing-image request round trip. A separate write behind the replay now
// carries exactly those images.
func TestAttachReplayFollowsUpWithPlaceholderImages(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{id: "@1", agentTool: "copilot"}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	ids := seedPlaceholderImageWindow(t, server, window, maxReplayedKittyImages+2)
	replayedIDs := ids[len(ids)-maxReplayedKittyImages:]
	followUpIDs := ids[:len(ids)-maxReplayedKittyImages]

	server.mu.Lock()
	replay, followUp := server.replayBytesWithImageFollowUpLocked(window, nil)
	held := map[string]uint32{
		followUpIDs[0]: window.kittyImageToken[followUpIDs[0]],
	}
	_, heldFollowUp := server.replayBytesWithImageFollowUpLocked(window, held)
	server.mu.Unlock()

	marker := func(id string) string { return "i=" + id + ";" }
	for _, id := range replayedIDs {
		if got := strings.Count(string(replay), marker(id)); got != 1 {
			t.Fatalf("image %s appears %d times in the replay, want 1", id, got)
		}
		if strings.Contains(string(followUp), marker(id)) {
			t.Fatalf("image %s was sent twice: replay and follow-up", id)
		}
	}
	for _, id := range followUpIDs {
		if strings.Contains(string(replay), marker(id)) {
			t.Fatalf("image %s must not grow the synchronous replay", id)
		}
		if got := strings.Count(string(followUp), marker(id)); got != 1 {
			t.Fatalf("image %s appears %d times in the follow-up, want 1", id, got)
		}
	}
	if strings.Contains(string(followUp), "a=T") {
		t.Fatal("follow-up transmissions were not store-only")
	}
	if len(replay)+len(followUp) > maxKittyImageRepairBytes {
		t.Fatalf(
			"replay plus follow-up = %d bytes, over the repair budget",
			len(replay)+len(followUp),
		)
	}
	if strings.Contains(string(heldFollowUp), marker(followUpIDs[0])) {
		t.Fatalf(
			"image %s was re-sent although the client reported holding it",
			followUpIDs[0],
		)
	}
	if !strings.Contains(string(heldFollowUp), marker(followUpIDs[1])) {
		t.Fatalf(
			"image %s is still missing on the client and must be sent",
			followUpIDs[1],
		)
	}

	// The follow-up must actually reach the attach client, behind the replay.
	primary := &recordingConn{}
	client := registerTestAttachClient(t, server, primary, "phone", 80, 24)
	server.replayActiveWindowToClient(client)
	waitForTestAttachWrites(t, server)
	got := primary.String()
	if !strings.HasPrefix(got, string(replay)) {
		t.Fatal("client did not receive the replay first")
	}
	// The replay asks the app to redraw, and the frame that ends that redraw
	// pause carries the images it shows again; a loaded run can reach it
	// before this read. Only the replay and its follow-up are under test.
	if !strings.HasPrefix(got, string(replay)+string(followUp)) {
		t.Fatal("client did not receive the follow-up right behind the replay")
	}
	got = got[:len(replay)+len(followUp)]
	for _, id := range ids {
		if count := strings.Count(got, marker(id)); count != 1 {
			t.Fatalf("client received image %s %d times, want once", id, count)
		}
	}
	for _, id := range followUpIDs {
		if strings.Index(got, marker(id)) < len(replay) {
			t.Fatalf("image %s was folded into the replay write", id)
		}
	}
}

// TestPlaceholderImageFollowUpKeepsReplayBudget pins the synchronous replay to
// exactly the bytes it carried before the follow-up existed: it is what the
// client must parse before SSH and terminal readiness deadlines, so the repair
// may only ever ride behind it.
func TestPlaceholderImageFollowUpKeepsReplayBudget(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{id: "@1", agentTool: "copilot"}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	seedPlaceholderImageWindow(t, server, window, maxReplayedKittyImages+2)

	server.mu.Lock()
	// The pre-change foreground-redraw replay: the recency-selected images and
	// nothing else.
	want := buildWindowReplay(window, nil, window.kittyImageReplayLocked(nil), false)
	replay, followUp := server.replayBytesWithImageFollowUpLocked(window, nil)
	active := server.activeReplayLocked()
	server.mu.Unlock()

	if !bytes.Equal(replay, want) {
		t.Fatalf(
			"replay grew from %d to %d bytes; readiness budget changed",
			len(want),
			len(replay),
		)
	}
	if !bytes.Equal(active, want) {
		t.Fatal("activeReplayLocked no longer matches the attach-safe replay")
	}
	if len(replay) > maxReplayedKittyImageBytes+4096 {
		t.Fatalf("replay is %d bytes, well past the attach-safe budget", len(replay))
	}
	if len(followUp) == 0 {
		t.Fatal("images the frame references were left for the repair round trip")
	}
}

// TestWindowSelectDeliversPlaceholderImageFollowUp covers the switch path a
// foreground-redraw pane actually takes: the replay is withheld until the
// repaint it belongs with, so the image follow-up has to travel with it instead
// of racing ahead of the clear.
func TestWindowSelectDeliversPlaceholderImageFollowUp(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{id: "@2", index: 1, agentTool: "copilot"}
	server.windows = []*muxWindow{{id: "@1"}, window}
	server.activeID = "@1"
	ids := seedPlaceholderImageWindow(t, server, window, maxReplayedKittyImages+2)

	primary := &recordingConn{}
	registerTestAttachClient(t, server, primary, "phone", 80, 24)
	selectWindowHoldingRedraw(t, server, window)
	server.handleWindowOutput(window.id, []byte("\x1b[2J\x1b[Hrepainted"))
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)

	got := primary.String()
	for _, id := range ids {
		if count := strings.Count(got, "i="+id+";"); count != 1 {
			t.Fatalf("image %s was delivered %d times, want once", id, count)
		}
	}
	if !strings.Contains(got, "repainted") {
		t.Fatal("the repaint the replay belongs with was lost")
	}
}

func TestRedrawPausePreservesInProgressChunkedKittyUpload(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 120, 40)
	window := &muxWindow{id: "@2", index: 1, agentTool: "copilot"}
	window.appendHistoryLocked([]byte("\x1b[?1049h\x1b[2J\x1b[Hcopilot"))
	server.windows = []*muxWindow{{id: "@1"}, window}
	server.activeID = "@1"
	primary := &recordingConn{}
	registerTestAttachClient(t, server, primary, "phone", 120, 40)
	selectWindowHoldingRedraw(t, server, window)

	// Send > 512 KiB of complete m=1 Kitty chunks while the redraw pause is
	// active, leaving the transmission in flight across the pause deadline.
	const firstChunkHeader = "\x1b_Ga=t,f=100,i=3875144,q=2,m=1;"
	chunkPayload := strings.Repeat("A", 4096)
	var firstHalf bytes.Buffer
	firstHalf.WriteString("\x1b[2J\x1b[H")
	firstHalf.WriteString(firstChunkHeader + chunkPayload + "\x1b\\")
	for i := 0; i < 135; i++ {
		firstHalf.WriteString("\x1b_Gq=2,m=1;" + chunkPayload + "\x1b\\")
	}
	server.handleWindowOutput(window.id, firstHalf.Bytes())

	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	pendingLen := len(window.kittyGraphicsPending)
	server.mu.Unlock()
	if pendingLen == 0 {
		t.Fatal("setup error: expected in-progress Kitty transmission in kittyGraphicsPending")
	}

	// Resume forwarding between chunks before m=0 and a=p arrive.
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)

	// Now deliver the final chunk and placement after the pause.
	const finalChunk = "\x1b_Gq=2,m=0;AAAA\x1b\\"
	const placement = "\x1b[16;4H\x1b_Ga=p,i=3875144,p=2,c=27,r=24,C=1,q=2\x1b\\"
	server.handleWindowOutput(window.id, []byte(finalChunk+placement))
	waitForTestAttachWrites(t, server)

	got := primary.String()
	if !strings.Contains(got, firstChunkHeader) {
		t.Fatalf("opening chunk of in-progress Kitty upload was dropped across redraw pause (delivered %d bytes)", len(got))
	}
	if !strings.Contains(got, finalChunk) || !strings.Contains(got, placement) {
		t.Fatalf("trailing chunk or placement missing after redraw pause resume")
	}
}

func TestRedrawPauseResumingMidKittyChunkDoesNotInjectSyncEndMarker(t *testing.T) {
	t.Parallel()
	const fullApc = "\x1b_Ga=t,f=100,i=4242,q=2,m=0;AAAABBBB\x1b\\"
	const placement = "\x1b[16;4H\x1b_Ga=p,i=4242,p=1,c=10,r=5,C=1,q=2\x1b\\"
	for _, tc := range []struct {
		name  string
		split int
	}{
		{"after ESC", 1},
		{"after ESC _", 2},
		{"after ESC _ G", 3},
		{"mid payload", len("\x1b_Ga=t,f=100,i=4242,q=2,m=0;AAAA")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := newMuxServerWithSize("test", 120, 40)
			window := &muxWindow{id: "@2", index: 1, agentTool: "copilot"}
			window.appendHistoryLocked([]byte("\x1b[?1049h\x1b[2J\x1b[Hcopilot"))
			server.windows = []*muxWindow{{id: "@1"}, window}
			server.activeID = "@1"
			primary := &recordingConn{}
			registerTestAttachClient(t, server, primary, "phone", 120, 40)
			selectWindowHoldingRedraw(t, server, window)

			head := "\x1b[2J\x1b[H" + fullApc[:tc.split]
			tail := fullApc[tc.split:] + placement
			server.handleWindowOutput(window.id, []byte(head))

			server.mu.Lock()
			generation := window.redrawForwardingGeneration
			server.mu.Unlock()
			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)

			server.handleWindowOutput(window.id, []byte(tail))
			waitForTestAttachWrites(t, server)

			got := primary.String()
			if !strings.Contains(got, fullApc) {
				t.Fatalf("split Kitty APC (%s) was corrupted by resume marker; got tail %q", tc.name, got[max(0, len(got)-160):])
			}
		})
	}

	t.Run("multibyte UTF-8 containing 0x9f G and split trailing rune stays intact", func(t *testing.T) {
		// "ßGit…" encodes ß as 0xc3 0x9f followed by 'G' (0x47). Ending mid-ellipsis
		// leaves the parser off ground: neither ß nor the trailing ellipsis may be
		// split by ESC[?9002l.
		ellipsis := "\u2026"
		head := []byte("\x1b[2J\x1b[HßGit" + ellipsis[:2])
		wrapped := wrapSynchronizedTerminalOutputBeforeIncompleteSequence(nil, head, 0)
		combined := append(wrapped, ellipsis[2:]...)
		want := string(terminalSynchronizedOutputBegin) +
			"\x1b[2J\x1b[HßGit" +
			string(terminalSynchronizedOutputEnd) +
			ellipsis
		if string(combined) != want {
			t.Fatalf("UTF-8 stream corrupted by sync end marker: got %q, want %q", combined, want)
		}
	})
}

func TestRedrawPauseEndMarkerStaysOutOfCutEscapeSequence(t *testing.T) {
	t.Parallel()
	const painted = "\x1b[2J\x1b[Hcafé"
	for _, tc := range []struct {
		name string
		// complete is what must stay whole; cut is where the pause ends in it.
		complete string
		cut      int
	}{
		{"lone ESC", "\x1b[1m", 1},
		{"CSI introducer", "\x1b[1m", 2},
		{"CSI parameters", "\x1b[38;5;125m", 6},
		{"C1 CSI", "\x9b38;5;125m", 4},
		{"character set", "\x1b(0", 2},
		{"DCS", "\x1bP1$r0m\x1b\\", 5},
		{"OSC title", "\x1b]2;build\x07", 6},
		{"OSC inside a character", "\x1b]2;café\x07", 8},
		{"OSC inside its terminator", "\x1b]2;build\x1b\\", 10},
		{"after an aborted APC", "\x1b_Gm=1;AAAA\x1b[38;5;125m", 18},
		{"after a DCS that a bell ended", "\x1bPq\x07\x1b[38;5;125m", 9},
		{"PM through a bell", "\x1b^hidden\x07more\x1b\\", 10},
		{"C1 SOS through a bell", "\x98hidden\x07more\x9c", 9},
	} {
		t.Run(tc.name, func(t *testing.T) {
			head, tail := tc.complete[:tc.cut], tc.complete[tc.cut:]
			got := string(wrapSynchronizedTerminalOutputBeforeIncompleteSequence(
				nil,
				[]byte(painted+head),
				0,
			)) + tail
			complete, before := tc.complete, painted
			if start := strings.LastIndex(head, "\x1b["); start > 0 {
				// The aborted sequence was over before the cut one began.
				before += complete[:start]
				complete = complete[start:]
			}
			want := string(terminalSynchronizedOutputBegin) + before +
				string(terminalSynchronizedOutputEnd) + complete
			if got != want {
				t.Fatalf("got %q, want %q", got, want)
			}
		})
	}

	t.Run("aborted escapes before a privacy string", func(t *testing.T) {
		for _, aborted := range []string{"\x1b[38;", "\x1b", "\x1b("} {
			for _, start := range []string{"\x1b^", "\x1bX"} {
				hidden := start + "hidden\a" + "more"
				head := painted + aborted
				got := wrapSynchronizedTerminalOutputBeforeIncompleteSequence(nil, []byte(head+hidden), 0)
				want := string(terminalSynchronizedOutputBegin) + head + string(terminalSynchronizedOutputEnd) + hidden
				if string(got) != want {
					t.Errorf("after %q, got %q, want %q", aborted, got, want)
				}
			}
		}
	})

	t.Run("resuming a paused window", func(t *testing.T) {
		server := newMuxServerWithSize("test", 120, 40)
		window := &muxWindow{id: "@2", index: 1, agentTool: "copilot"}
		window.appendHistoryLocked([]byte("\x1b[?1049h\x1b[2J\x1b[Hcopilot"))
		server.windows = []*muxWindow{{id: "@1"}, window}
		server.activeID = "@1"
		primary := &recordingConn{}
		registerTestAttachClient(t, server, primary, "phone", 120, 40)
		selectWindowHoldingRedraw(t, server, window)

		server.handleWindowOutput(window.id, []byte("\x1b[2J\x1b[Hplain \x1b[38;5"))
		server.mu.Lock()
		generation := window.redrawForwardingGeneration
		server.mu.Unlock()
		server.resumePausedAttachForwarding(window.id, generation)
		waitForTestAttachWrites(t, server)
		server.handleWindowOutput(window.id, []byte(";125mcolored"))
		waitForTestAttachWrites(t, server)

		got := primary.String()
		if !strings.Contains(got, "\x1b[38;5;125mcolored") {
			t.Fatalf("the end marker cut the color sequence; got tail %q", got[max(0, len(got)-160):])
		}
	})
}

func TestRedrawPausePreservesCompletedOverTwoMiBStoreOnlyImageBeforePlacement(t *testing.T) {
	t.Parallel()
	server := newMuxServerWithSize("test", 120, 40)
	window := &muxWindow{id: "@2", index: 1, agentTool: "copilot"}
	window.appendHistoryLocked([]byte("\x1b[?1049h\x1b[2J\x1b[Hcopilot"))
	server.windows = []*muxWindow{{id: "@1"}, window}
	server.activeID = "@1"
	primary := &recordingConn{}
	registerTestAttachClient(t, server, primary, "phone", 120, 40)
	selectWindowHoldingRedraw(t, server, window)

	// Clear the screen (no visible text painted yet) and upload a > 2 MiB
	// store-only image that completes (m=0) during the pause before its a=p
	// placement arrives after resume.
	chunkPayload := strings.Repeat("A", 4096)
	var upload bytes.Buffer
	upload.WriteString("\x1b[2J\x1b[H")
	upload.WriteString("\x1b_Ga=t,f=100,i=5555,q=2,m=1;" + chunkPayload + "\x1b\\")
	for i := 0; i < 600; i++ { // ~2.45 MiB (> maxReplayedKittyImageBytes)
		upload.WriteString("\x1b_Gq=2,m=1;" + chunkPayload + "\x1b\\")
	}
	upload.WriteString("\x1b_Gq=2,m=0;AAAA\x1b\\")
	server.handleWindowOutput(window.id, upload.Bytes())

	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)

	// Assert the complete >2 MiB transmission reached the client BEFORE a=p.
	beforePlacement := primary.String()
	if !strings.Contains(beforePlacement, "\x1b_Ga=t,f=100,i=5555,") ||
		!strings.Contains(beforePlacement, "\x1b_Gq=2,m=0;AAAA\x1b\\") {
		t.Fatalf(
			"completed >2 MiB store-only upload on blank redraw was dropped before placement arrived (delivered %d bytes)",
			len(beforePlacement),
		)
	}

	const placement = "\x1b[16;4H\x1b_Ga=p,i=5555,p=2,c=27,r=24,C=1,q=2\x1b\\"
	server.handleWindowOutput(window.id, []byte(placement))
	waitForTestAttachWrites(t, server)

	if !strings.Contains(primary.String(), placement) {
		t.Fatal("placement missing after redraw pause resume")
	}
}

func TestRedrawPauseLargeReplayAndPendingKittyKeepsSecondaryViewerConnected(t *testing.T) {
	restore := stubForegroundResize(t)
	t.Cleanup(restore)
	for _, tc := range []struct {
		name     string
		midChunk bool
	}{
		{"mid chunk", true},
		{"between m=1 chunks", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			server := newMuxServerWithSize("test", 120, 40)
			window := &muxWindow{
				id:        "@2",
				index:     1,
				agentTool: "copilot",
			}
			window.appendHistoryLocked([]byte("\x1b[?1049h\x1b[2J\x1b[Hcopilot"))
			server.windows = []*muxWindow{{id: "@1"}, window}
			server.activeID = "@1"
			secondaryConn := &recordingConn{}
			primaryConn := &recordingConn{}
			// registerTestAttachClient makes the most recently registered client
			// primary, so register secondary first and primary second.
			secondaryClient := registerTestAttachClient(t, server, secondaryConn, "desktop", 120, 40)
			primaryClient := registerTestAttachClient(t, server, primaryConn, "phone", 120, 40)
			if server.attachConn != primaryClient.conn {
				t.Fatal("setup error: expected phone to be primary attach client")
			}
			chunkPayload := strings.Repeat("A", 4096)
			const openingChunk = "\x1b_Ga=t,f=100,i=6666,q=2,m=1;"
			var upload bytes.Buffer
			upload.WriteString("\x1b[2J\x1b[H\x1b[14t")
			upload.WriteString(openingChunk + chunkPayload + "\x1b\\")
			for i := 0; i < 750; i++ { // ~3 MiB
				upload.WriteString("\x1b_Gq=2,m=1;" + chunkPayload + "\x1b\\")
			}
			if tc.midChunk {
				upload.WriteString("\x1b_Gq=2,m=0;PARTIAL") // open APC payload across resume
			}
			uploadBytes := upload.Bytes()
			largeReplay := bytes.Repeat([]byte("R"), 6*1024*1024)

			selectWindowHoldingRedraw(t, server, window)

			// Simulate a 6 MiB deferred replay, a forwarded terminal query
			// (CSI 14 t), and a 3 MiB in-progress Kitty upload.
			server.mu.Lock()
			if !window.redrawForwardingPaused {
				server.mu.Unlock()
				t.Fatal("setup error: expected redraw forwarding pause to be active")
			}
			window.redrawForwardingReplay = largeReplay
			window.redrawForwardingGeneration++
			generation := window.redrawForwardingGeneration
			server.mu.Unlock()

			server.handleWindowOutput(window.id, uploadBytes)

			server.resumePausedAttachForwarding(window.id, generation)
			waitForTestAttachWrites(t, server)

			if secondaryClient.isClosed() {
				t.Fatal("secondary viewer was disconnected by mutually exclusive redraw reservation")
			}
			if !strings.Contains(secondaryConn.String(), openingChunk) {
				t.Fatalf("secondary viewer lost opening Kitty chunk (received %d bytes)", len(secondaryConn.String()))
			}
			if len(secondaryConn.String()) < 8*1024*1024 {
				t.Fatalf("secondary viewer received only %d bytes, expected full replay+upload", len(secondaryConn.String()))
			}
			if strings.Contains(secondaryConn.String(), "\x1b[14t") {
				t.Fatal("secondary viewer should not receive the primary-only CSI 14 t query")
			}
			if !tc.midChunk {
				const finish = "\x1b_Gq=2,m=0;AAAA\x1b\\\x1b[16;4H\x1b_Ga=p,i=6666,p=1,c=27,r=24,C=1,q=2\x1b\\"
				server.handleWindowOutput(window.id, []byte(finish))
				waitForTestAttachWrites(t, server)
				if !strings.Contains(secondaryConn.String(), finish) {
					t.Fatal("secondary viewer did not receive final chunk and placement")
				}
			}
		})
	}
}

func TestActiveReplayRestoresMainScreenBehindAlternateScreen(t *testing.T) {
	t.Parallel()
	for _, test := range []struct{ mode, app string }{
		{"1047", "alternate app"},
		{"1049", "alternate app"},
		// DECSTR resets the cursor 1049 saved, so the exit goes home.
		{"1049", "alternate app\x1b[!p"},
	} {
		mode := test.mode
		t.Run(mode, func(t *testing.T) {
			server := newMuxServer("test")
			window := &muxWindow{id: "@1", screenWidth: 20, screenHeight: 4, lastActivity: time.Now()}
			server.windows = []*muxWindow{window}
			server.activeID = "@1"
			var output strings.Builder
			for i := 1; i <= 6; i++ {
				fmt.Fprintf(&output, "shell line %d\r\n", i)
			}
			output.WriteString("\x1b[1m$ \x1b7\x1b[0mless notes\x1b[?" + mode + "h\x1b[H" + test.app)
			window.observeTerminalModesLocked([]byte(output.String()))
			window.appendHistoryLocked([]byte(output.String()))

			client := newTerminalScreen(20, 4)
			client.Write(server.activeReplayLocked())
			// The application exits after the reattach: the client must
			// return to the main screen the model kept, cursor included.
			exit := []byte("\x1b[?" + mode + "l\x1b8X")
			model := window.screenLocked().Clone()
			model.Write(exit)
			client.Write(exit)
			if got, want := client.TextRows(), model.TextRows(); !slices.Equal(got, want) {
				t.Fatalf("main screen after exit = %q, want %q", got, want)
			}
			if got, want := vtScrollbackTexts(client), vtScrollbackTexts(model); !slices.Equal(got, want) {
				t.Fatalf("scrollback after exit = %q, want %q", got, want)
			}
			if got, want := client.attrs, model.attrs; got != want {
				t.Fatalf("rendition after exit = %+v, want %+v", got, want)
			}
		})
	}
}

// Mode 1049 saves origin mode with the cursor. A replay behind the
// alternate screen enters it again, and that entry must save what the
// model saved, so the exit restores the same origin mode in client and
// model, whatever the alternate screen did with it.
func TestActiveReplayKeepsTheOriginModeAlternateScreenEntrySaved(t *testing.T) {
	t.Parallel()
	for _, test := range []struct{ name, main, alt string }{
		{"saved on, now off", "\x1b[?6h\x1b[3;4H", "\x1b[?6l"},
		{"saved on in a region", "\x1b[2;5r\x1b[?6h\x1b[2;3H", "\x1b[r\x1b[?6l"},
		{"saved off, now on", "\x1b[?6l\x1b[3;4H", "\x1b[3;5r\x1b[?6h"},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := newMuxServer("test")
			window := &muxWindow{id: "@1", screenWidth: 20, screenHeight: 6, lastActivity: time.Now()}
			server.windows = []*muxWindow{window}
			server.activeID = "@1"
			output := "shell line\r\n\x1b[1m" + test.main + "\x1b[?1049h\x1b[H" + test.alt + "alternate app"
			window.observeTerminalModesLocked([]byte(output))
			window.appendHistoryLocked([]byte(output))

			client := newTerminalScreen(20, 6)
			client.Write(server.activeReplayLocked())
			exit := []byte("\x1b[?1049lY\x1b[2;5r\x1b[1;1HX")
			model := window.screenLocked().Clone()
			model.Write(exit)
			client.Write(exit)
			if got, want := client.TextRows(), model.TextRows(); !slices.Equal(got, want) {
				t.Fatalf("main screen after exit = %q, want %q", got, want)
			}
			if client.originMode != model.originMode {
				t.Fatalf("origin mode after exit = %v, want %v", client.originMode, model.originMode)
			}
		})
	}
}

// DECRC restores origin mode without a DECSET, so the mode replay reads it
// from the model rather than the tracked flag, which still says off here.
func TestActiveReplayTakesOriginModeFromTheModel(t *testing.T) {
	t.Parallel()
	server := newMuxServer("test")
	window := &muxWindow{id: "@1", screenWidth: 20, screenHeight: 6, lastActivity: time.Now()}
	server.windows = []*muxWindow{window}
	server.activeID = "@1"
	output := "\x1b[?1049h\x1b[3;5r\x1b[?6h\x1b7\x1b[?6l\x1b8full-screen app"
	window.observeTerminalModesLocked([]byte(output))
	window.appendHistoryLocked([]byte(output))
	if window.privateModes["6"] || !window.screenLocked().originMode {
		t.Fatalf("setup: tracked 6 = %v, model origin = %v", window.privateModes["6"], window.screenLocked().originMode)
	}

	client := newTerminalScreen(20, 6)
	client.Write(server.activeReplayLocked())
	if !client.originMode {
		t.Fatal("the replay left origin mode off, but the model has it on")
	}
}

func TestForegroundReplaySkipsUnusedHistory(t *testing.T) {
	server := newMuxServerWithSize("test", 80, 24)
	window := &muxWindow{
		id:                "@1",
		foregroundCommand: "editor",
		foregroundPid:     42,
		inPlaceRedrawPid:  42,
	}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	if !window.usesForegroundRedrawReplayLocked() {
		t.Fatal("expected the foreground app to redraw")
	}

	// Once the byte ring passes its replay limit, finding its tail scans
	// the older part and allocates a copy of each complete OSC title.
	// A redraw needs neither the tail nor that scan.
	titles := bytes.Repeat([]byte("\x1b]2;progress\a"), maxNotificationOscComplete)
	output := append(titles, bytes.Repeat([]byte("x"), windowFullReplayHistoryLimitBytes)...)
	window.history = output[len(titles):]
	want, _ := server.activeReplayWithImageFollowUpLocked()
	replay := func() { server.activeReplayWithImageFollowUpLocked() }
	short := testing.AllocsPerRun(5, replay)
	window.history = output
	long := testing.AllocsPerRun(5, replay)
	if got, _ := server.activeReplayWithImageFollowUpLocked(); !bytes.Equal(got, want) {
		t.Fatal("unused history changed the foreground replay")
	}
	if long >= short+maxNotificationOscComplete {
		t.Fatalf("replay scanned discarded titles: %.0f allocations, up from %.0f", long, short)
	}
}
