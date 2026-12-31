package main

import (
	"bufio"
	"bytes"
	"cmp"
	"fmt"
	"io"
	"math/rand"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

// pictureProgramStream is the screen of an alternate-screen program that has
// placed count images, one on each row.
func pictureProgramStream(count int) string {
	var stream strings.Builder
	stream.WriteString("\x1b[?1049h\x1b[2J\x1b[H")
	for id := 1; id <= count; id++ {
		fmt.Fprintf(&stream, "\x1b[%d;1Hrow %d%s", id, id, placedImage(id, id, 10))
	}
	return stream.String()
}

// placedImage transmits an image and places it at a cell.
func placedImage(id, row, col int) string {
	return fmt.Sprintf("\x1b[%d;%dH\x1b_Ga=T,i=%d,c=2,r=1,C=1,q=2,%s\x1b\\", row, col, id, kittyPixelRoot)
}

// attachDuringRedraw attaches a client to a window that has printed stream, an
// agent's unless it is on the alternate screen, and keeps the redraw pause that
// the attach begins until the test resumes it. The client says that it still has
// the image data named held.
func attachDuringRedraw(t *testing.T, stream string, held ...string) (*muxServer, *muxWindow, *recordingConn) {
	t.Helper()
	return attachDuringRedrawFrom(t, 80, 40, stream, held...)
}

// attachDuringRedrawFrom is attachDuringRedraw to a window that has had another
// size until the redraw was asked for, as after a switch to one that was last
// shown at that size.
func attachDuringRedrawFrom(t *testing.T, width, height int, stream string, held ...string) (*muxServer, *muxWindow, *recordingConn) {
	t.Helper()
	server := newMuxServerWithSize("test", width, height)
	window := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	if !strings.HasPrefix(stream, "\x1b[?1049h") {
		window.agentTool = "codex"
	}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	server.mu.Lock()
	window.recordScreenGeometryLocked(width, height)
	window.screenWidth, window.screenHeight = width, height
	server.mu.Unlock()
	server.handleWindowOutput(window.id, []byte(stream))

	conn := &recordingConn{}
	input, hangUp := io.Pipe()
	detached := make(chan struct{})
	go func() {
		defer close(detached)
		server.handleAttach(conn, bufio.NewReader(input), controlMessage{ClientID: "monkeyssh-1-0", Width: 80, Height: 40, HeldImages: held})
	}()
	t.Cleanup(func() {
		_ = hangUp.Close()
		<-detached
	})
	waitUntil(t, 10*time.Second, time.Millisecond, func() bool {
		server.mu.Lock()
		defer server.mu.Unlock()
		return window.redrawForwardingGeneration > 0
	}, func() {
		t.Fatal("the attach did not ask for a redraw")
	})
	holdRedrawPause(t, server, window)
	server.mu.Lock()
	window.screenWidth, window.screenHeight = 80, 40
	server.mu.Unlock()
	return server, window, conn
}

// holdRedrawPause keeps the redraw pause of window until resumeHeldRedraw.
func holdRedrawPause(t *testing.T, server *muxServer, window *muxWindow) {
	t.Helper()
	// An attach has attachMu from the start of the pause until it has left
	// the images that the client still lacks.
	server.attachMu.Lock()
	server.mu.Lock()
	held := window.redrawForwardingPaused
	// The pause's timer resumes only the generation it began.
	window.redrawForwardingGeneration++
	server.mu.Unlock()
	server.attachMu.Unlock()
	if !held {
		t.Skip("the redraw pause ended before the test could hold it")
	}
}

func resumeHeldRedraw(t *testing.T, server *muxServer, window *muxWindow) {
	t.Helper()
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)
}

func imageSends(output string, id int) int {
	return strings.Count(output, fmt.Sprintf("\x1b_Ga=t,i=%d,", id))
}

// assertClientShows compares what output left on a client with the screen of
// window: the text, the placements, whatever order they were made in, the
// cursor and what is saved.
func assertClientShows(t *testing.T, window *muxWindow, output string) {
	t.Helper()
	client := newTerminalScreen(80, 40)
	client.Write([]byte(output))
	render := func(screen *terminalScreen) string {
		slices.SortStableFunc(screen.kittyDirect, func(a, b vtKittyPlacement) int {
			return cmp.Or(strings.Compare(string(a.command), string(b.command)), a.row-b.row, a.col-b.col)
		})
		return string(screen.RenderFrame())
	}
	got, want := render(client), render(window.screenLocked().Clone())
	if got == want {
		return
	}
	at := 0
	for at < min(len(got), len(want)) && got[at] == want[at] {
		at++
	}
	part := func(s string) string { return s[max(0, at-60):min(len(s), at+200)] }
	t.Errorf("the client shows\n...%q\nwant\n...%q", part(got), part(want))
}

// assertTextFirst checks that output shows text, with the synchronized update
// it is in ended, before any image.
func assertTextFirst(t *testing.T, output, text string) {
	t.Helper()
	image := strings.Index(output, "\x1b_Ga=t,")
	if image < 0 {
		t.Fatal("no image was sent")
	}
	if at := strings.LastIndex(output[:image], text); at < 0 ||
		!strings.Contains(output[at:image], terminalSynchronizedOutputEnd) {
		t.Errorf("an image is in the way of the text: %q", output[:image])
	}
}

// TestAttachShowsTextBeforeImages covers a program that answers the attach's
// resize without clearing the screen: the frame painted in place of its
// redraw shows its text at once, and then every image, sent one time.
func TestAttachShowsTextBeforeImages(t *testing.T) {
	const count = maxReplayedKittyImages + 2
	for name, redraw := range map[string]string{
		"no redraw":            "",
		"redraw without clear": "\x1b[?2026h\x1b[30;1Hspinner tick\x1b[?2026l",
		"redraw of an image":   "\x1b[?2026h" + placedImage(2, 2, 10) + "\x1b[30;1Hspinner tick\x1b_Ga=p,i=3,p=7,C=1,q=2\x1b\\\x1b[?2026l",
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedraw(t, pictureProgramStream(count)+"\x1b[33;7H")
			if redraw != "" {
				server.handleWindowOutput(window.id, []byte(redraw))
			}
			waitForTestAttachWrites(t, server)
			if got := conn.String(); strings.Contains(got, "\x1b_G") {
				t.Errorf("an image went before the redraw: %q", got)
			}
			resumeHeldRedraw(t, server, window)
			got := conn.String()
			assertTextFirst(t, got, "row 6")
			if redraw != "" {
				assertTextFirst(t, got, "spinner tick")
			}
			for id := 1; id <= count; id++ {
				if sent := imageSends(got, id); sent != 1 {
					t.Errorf("image %d was sent %d times, want once", id, sent)
				}
			}
			// Each image shows as soon as it is there.
			if first, second := strings.Index(got, "\x1b_Ga=p,i=1,"), strings.Index(got, "\x1b_Ga=t,i=2,"); first < 0 || first > second {
				t.Errorf("image 1 is placed at %d, after image 2 was sent at %d", first, second)
			}
			assertClientShows(t, window, got)

			// Output that follows is behind the images and moves them.
			server.handleWindowOutput(window.id, []byte("\x1b[40;1H\r\n\r\nafter"))
			waitForTestAttachWrites(t, server)
			assertClientShows(t, window, conn.String())
		})
	}
}

// clearScreen begins the redraw of a program that paints its screen anew.
const clearScreen = "\x1b[?2026h\x1b_Ga=d,d=a,q=2\x1b\\\x1b[H\x1b[2J"

// TestAttachKeepsRedrawThatNeedsItsImages covers redraws that do not clear the
// screen and whose text cannot go before the images.
func TestAttachKeepsRedrawThatNeedsItsImages(t *testing.T) {
	const cells = "\x1b[2;1H\x1b[38;5;1m\U0010EEEE\u0305\u0305\x1b[m"
	for name, redraw := range map[string]string{
		"placing moves the cursor":    "\x1b[5;5H\x1b_Ga=p,i=1,q=2\x1b\\next to it",
		"the program wants an answer": "\x1b[5;5H\x1b_Ga=p,i=1,C=1\x1b\\next to it",
		"an animation":                "\x1b_Ga=f,i=1,q=2," + kittyPixelRoot + "\x1b\\next to it",
		"more data is to come":        "next to it\x1b_Ga=T,i=1,C=1,q=2,f=32,s=1,v=1,m=1;AP8A\x1b\\",
		"an iTerm2 picture":           "\x1b]1337;File=inline=1;width=2;height=1:iVBORw0KGgo=\x07next to it",
		"cells show an image":         "\x1b_Ga=p,U=1,i=1,c=1,r=1,q=2\x1b\\" + cells + "next to it",
		"an image scrolls away":       "\x1b[40;1H\nnext to it",
		"a region scrolls one away":   "\x1b[2;9r\x1b[9;1H\nnext to it\x1b[r",
	} {
		for screen, stream := range map[string]string{
			"alternate": pictureProgramStream(2),
			// A replay saves the main screen's cursor.
			"main": "\x1b7" + strings.TrimPrefix(pictureProgramStream(2), "\x1b[?1049h"),
		} {
			t.Run(name+"/"+screen, func(t *testing.T) {
				server, window, conn := attachDuringRedraw(t, stream)
				server.handleWindowOutput(window.id, []byte(redraw))
				resumeHeldRedraw(t, server, window)
				got := conn.String()
				if at := strings.Index(got, redraw); at < 0 || imageSends(got[:at], 1) != 1 || imageSends(got[:at], 2) != 1 ||
					!strings.Contains(got[:at], "\x1b_Ga=p,i=1,") || !strings.Contains(got[:at], "\x1b_Ga=p,i=2,") {
					t.Errorf("the redraw is at %d, want it as it was and behind the images: %q", at, got)
				}
				assertClientShows(t, window, got)
			})
		}
	}
}

// TestImagesOfAResizedWindowStayByTheirText covers a window that has just lost
// rows, which moves the others up. The frame has the rows as they were, and only
// a redraw of them all puts everything where the window has it now.
func TestImagesOfAResizedWindowStayByTheirText(t *testing.T) {
	const update = "\x1b[40;1H\x1b[2Kspinner tick"
	var rows strings.Builder
	for row := 1; row <= 40; row++ {
		fmt.Fprintf(&rows, "\x1b[%d;1H\x1b[2Krow %d", row, row)
	}
	const placed = "\x1b[%d;10H\x1b_Ga=p,i=1,"
	for name, test := range map[string]struct {
		redraw    string
		row       int
		textFirst bool
	}{
		"an update":      {update, 20, false},
		"every row anew": {"\x1b_Ga=d,d=a,q=2\x1b\\" + rows.String() + "\x1b[5;10H\x1b_Ga=p,i=1,c=2,r=1,C=1,q=2\x1b\\" + update, 5, true},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedrawFrom(t, 100, 50, "\x1b[?1049h\x1b[2J\x1b[20;1Hbeside it"+placedImage(1, 20, 10)+"\x1b[50;1Hready")
			server.handleWindowOutput(window.id, []byte(test.redraw))
			resumeHeldRedraw(t, server, window)
			got := conn.String()
			at, tick := strings.Index(got, fmt.Sprintf(placed, test.row)), strings.Index(got, update)
			if at < 0 || tick < 0 || (tick < at) != test.textFirst || strings.Count(got, "\x1b_Ga=p,i=1,") != 1 {
				t.Errorf("the image is placed on row %d at %d, the redraw is at %d: %q", test.row, at, tick, got)
			}
		})
	}
}

// TestAttachKeepsImagesAFrameHasNoRoomFor covers a redraw whose images do not
// all fit into a frame, since one that has long been on the screen is large.
func TestAttachKeepsImagesAFrameHasNoRoomFor(t *testing.T) {
	const size, count = 96 << 10, maxReplayedKittyImages + 1
	placed := func(id, bytes int) string {
		return fmt.Sprintf("\x1b[%d;1H\x1b_Ga=T,i=%d,c=2,r=1,C=1,q=2,f=32,s=1,v=1;%s\x1b\\", id, id, strings.Repeat("A", bytes))
	}
	server, window, conn := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J\x1b[Hready"+
		placed(1, maxKittyImageRepairBytes-count*size))
	for id := 2; id < 2+count; id++ {
		server.handleWindowOutput(window.id, []byte(placed(id, size)))
	}
	resumeHeldRedraw(t, server, window)
	for id := 2; id < 2+count; id++ {
		if !strings.Contains(conn.String(), fmt.Sprintf(",i=%d,", id)) {
			t.Errorf("image %d is missing", id)
		}
	}
}

// TestAttachKeepsImagesTheRedrawPushesOutOfTheFrame covers images that were on
// the screen as the client came. The redraw takes image 1 off, but keeps its
// data to place it again later, and adds or replaces one, which leaves a frame
// no room for all of them.
func TestAttachKeepsImagesTheRedrawPushesOutOfTheFrame(t *testing.T) {
	const size = 64 << 10
	placed := func(id, bytes int) string {
		return fmt.Sprintf("\x1b[%d;1H\x1b_Ga=T,i=%d,c=2,r=1,C=1,q=2,f=32,s=1,v=1;%s\x1b\\", id, id, strings.Repeat("A", bytes))
	}
	stream := "\x1b[?1049h\x1b[2J\x1b[Hready" + placed(1, size) + placed(2, maxKittyImageRepairBytes-size*3/2)
	const last = 2 + maxReplayedKittyImages
	for id := 3; id <= last; id++ {
		stream += placed(id, 8)
	}
	first := strings.Repeat("A", size)
	second := strings.Repeat("B", 2*size)
	replaced := "\x1b_Ga=t,i=1,q=2,f=32,s=1,v=1;" + second + "\x1b\\"
	for id := 3; id <= last+1; id++ {
		replaced += placed(id, 8)
	}
	for name, test := range map[string]struct {
		redraw string
		// data is that of image 1 in the end, "" when it has none.
		data string
	}{
		"an update":         {"\x1b_Ga=d,d=i,i=1,q=2\x1b\\" + placed(last+1, size), first},
		"a large redraw":    {"\x1b_Ga=d,d=i,i=1,q=2\x1b\\" + placed(last+1, 2*foregroundRedrawBufferLimitBytes), first},
		"its data is freed": {"\x1b_Ga=d,d=I,i=1,q=2\x1b\\" + placed(last+1, size), ""},
		"it is replaced": {
			"\x1b_Ga=d,d=i,i=1,q=2\x1b\\" + replaced + strings.Repeat("\x1b[Hready", foregroundRedrawPauseHardLimitBytes/8),
			second,
		},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedraw(t, stream)
			server.handleWindowOutput(window.id, []byte(test.redraw))
			resumeHeldRedraw(t, server, window)
			for id := 1; id <= last+1; id++ {
				want := 1
				if id == 1 && test.data == "" {
					want = 0
				}
				if sent := imageSends(conn.String(), id); sent != want {
					t.Errorf("image %d was sent %d times, want %d", id, sent, want)
				}
			}
			if test.data != "" && !strings.Contains(conn.String(), ";"+test.data+"\x1b\\") {
				t.Error("image 1 was not sent as it is now")
			}
		})
	}
}

// TestAttachSendsAnImageOnceThatTheFrameNeedsFirst covers a program that uses
// origin mode, where the image has to go before the text, and leaves it with
// its redraw.
func TestAttachSendsAnImageOnceThatTheFrameNeedsFirst(t *testing.T) {
	server, window, conn := attachDuringRedraw(t, pictureProgramStream(1)+"\x1b[?6h")
	server.handleWindowOutput(window.id, []byte("\x1b[?6l\x1b[5;1Hmore"))
	resumeHeldRedraw(t, server, window)
	if sent := imageSends(conn.String(), 1); sent != 1 {
		t.Errorf("the image was sent %d times, want once", sent)
	}
	assertClientShows(t, window, conn.String())
}

func TestRedrawWithoutImages(t *testing.T) {
	const (
		remove = "\x1b_Ga=d,d=a,q=2\x1b\\"
		place  = "\x1b_Ga=p,i=1,C=1,q=2\x1b\\"
		sent   = "\x1b_Ga=T,i=1,C=1,q=2,m=1;AP8A\x1b\\"
	)
	for _, test := range []struct {
		redraw, text string
		ok           bool
	}{
		{"one" + remove + "two" + place + "three", "one" + remove + "twothree", true},
		{"one" + sent + "\x1b_Gm=0;/w==\x1b\\two", "onetwo", true},
		{"one" + sent + "\x1b_Gm=0,q=02;/w==\x1b\\two", "onetwo", true},
		{redraw: "one" + sent},
		{redraw: "one" + sent + place},
		{redraw: "\x1b_Gm=0;/w==\x1b\\one"},
		{redraw: "one\x1b_Ga=p,i=1"},
		{redraw: "one\x1b_Ga=T,C=1,q=2;/w==\x1b\\"},
		{redraw: "one\x1b_Ga=p,i=1,C=1,q=00\x1b\\"},
		{redraw: "one" + sent + "\x1b_Gm=0,q=00;/w==\x1b\\"},
		{redraw: "one\x1b_Ga=p,I=7,C=1,q=2\x1b\\"},
		{redraw: "one\x1b_Ga=p,i=1,p=2,P=1,Q=1,C=1,q=2\x1b\\"},
		{redraw: "one\x1b_Ga=p,i=2,C=1,q=2\x1b\\"},
		{redraw: "one\x1b_Ga=c,i=1,C=1,q=2\x1b\\"},
	} {
		text, ok := redrawWithoutImages([]byte(test.redraw), []string{"1"})
		if ok != test.ok || ok && string(text) != test.text {
			t.Errorf("redraw %q left %q, %v, want %q, %v", test.redraw, text, ok, test.text, test.ok)
		}
	}
}

// TestAttachSendsImagesBeforeRedrawThatPlacesThem covers a program that
// clears the screen and paints it again: it may place an image it sent before
// the client came. One it sends again is not sent twice.
func TestAttachSendsImagesBeforeRedrawThatPlacesThem(t *testing.T) {
	picture := "\x1b]1337;File=inline=1;width=2;height=1:" + "iVBORw0KGgo=" + "\x07"
	for name, test := range map[string]struct {
		redraw string
		sent   [2]int
	}{
		"places both":          {"\x1b[2;2H\x1b_Ga=p,i=1,C=1,q=2\x1b\\\x1b[4;2H\x1b_Ga=p,i=2,C=1,q=2\x1b\\", [2]int{1, 1}},
		"sends one again":      {placedImage(1, 2, 2) + "\x1b[4;2H\x1b_Ga=p,i=2,C=1,q=2\x1b\\", [2]int{0, 1}},
		"shows it, then sends": {"\x1b[4;2H\x1b_Ga=p,i=01,c=2,r=1,q=2\x1b\\behind it" + placedImage(1, 2, 2), [2]int{1, 1}},
		"iTerm2 picture":       {picture, [2]int{1, 1}},
		"on the other screen":  {"\x1b[?1049l" + placedImage(1, 2, 2) + "\x1b[?1049h\x1b[2;2H\x1b_Ga=p,i=1,C=1,q=2\x1b\\", [2]int{1, 1}},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedraw(t, pictureProgramStream(2))
			redraw := clearScreen + "painted again" + test.redraw + "\x1b[?2026l"
			server.handleWindowOutput(window.id, []byte(redraw))
			resumeHeldRedraw(t, server, window)
			got := conn.String()
			at := strings.Index(got, redraw)
			if at < 0 {
				t.Fatalf("the program's redraw is missing: %q", got)
			}
			for index, want := range test.sent {
				if sent := imageSends(got[:at], index+1); sent != want {
					t.Errorf("image %d was sent %d times before the redraw, want %d", index+1, sent, want)
				}
			}
			assertClientShows(t, window, got)
		})
	}
}

// TestAttachSendsImagesBeforeRedrawThatUsesANumber covers a redraw that places
// image 2 by the number the program gave it, and then sends it again. By then
// the number may stand for another image.
func TestAttachSendsImagesBeforeRedrawThatUsesANumber(t *testing.T) {
	const stored = "\x1b_Ga=t,i=1,q=2," + kittyPixelRoot + "\x1b\\\x1b_Ga=t,i=2,I=7,q=2," + kittyPixelRoot + "\x1b\\"
	for name, sends := range map[string]string{
		"the same number": placedImage(2, 4, 2),
		"a number that stands for another image now": strings.Replace(placedImage(1, 3, 2), "i=1,", "i=1,I=7,", 1) + placedImage(2, 4, 2),
	} {
		for _, number := range []string{"7", "007"} {
			t.Run(name+"/"+number, func(t *testing.T) {
				server, window, conn := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J\x1b[Hready"+stored)
				redraw := clearScreen + "painted again\x1b[2;2H\x1b_Ga=p,I=" + number + ",C=1,q=2\x1b\\" + sends + "\x1b[?2026l"
				server.handleWindowOutput(window.id, []byte(redraw))
				resumeHeldRedraw(t, server, window)
				before, _, found := strings.Cut(conn.String(), redraw)
				if sent := imageSends(before, 2); !found || sent != 1 {
					t.Errorf("image 2 was sent %d times before the redraw, want once: %q", sent, conn.String())
				}
			})
		}
	}
}

// TestAttachSendsKeptPlacementsBeforeRedraw covers a program that made a
// virtual placement before the client came and only prints its cells again.
func TestAttachSendsKeptPlacementsBeforeRedraw(t *testing.T) {
	const cells = "\x1b[2;1H\x1b[38;5;9m\U0010EEEE\u0305\u0305\x1b[m"
	server, window, conn := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J\x1b_Ga=t,i=9,q=2,"+kittyPixelRoot+
		"\x1b\\\x1b_Ga=p,U=1,i=9,c=1,r=1,q=2\x1b\\"+cells)
	redraw := "\x1b[H\x1b[2Jpainted again" + cells
	server.handleWindowOutput(window.id, []byte(redraw))
	resumeHeldRedraw(t, server, window)
	before, _, found := strings.Cut(conn.String(), redraw)
	if sent, placed := strings.Index(before, "\x1b_Ga=t,i=9,"), strings.Index(before, "\x1b_Ga=p,U=1,i=9,"); !found || sent < 0 || placed < sent {
		t.Errorf("the image is at %d and its placement at %d before the redraw: %q", sent, placed, before)
	}
}

// TestAttachFrameBringsImagesTheRedrawPushesOut covers images that nothing
// shows yet, sent before the client came, and a redraw that brings as many
// newer ones as a replay carries.
func TestAttachFrameBringsImagesTheRedrawPushesOut(t *testing.T) {
	var stored, newer strings.Builder
	for id := 1; id <= maxReplayedKittyImages; id++ {
		fmt.Fprintf(&stored, "\x1b_Ga=t,i=%d,q=2,%s\x1b\\", id, kittyPixelRoot)
		newer.WriteString(placedImage(maxReplayedKittyImages+id, 10+id, 1))
	}
	server, window, conn := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J\x1b[Hready"+stored.String())
	server.handleWindowOutput(window.id, []byte(newer.String()))
	resumeHeldRedraw(t, server, window)
	for id := 1; id <= maxReplayedKittyImages; id++ {
		if sent := imageSends(conn.String(), id); sent != 1 {
			t.Errorf("image %d was sent %d times, want once", id, sent)
		}
	}
	assertClientShows(t, window, conn.String())
}

// TestTakingOverShowsTextBeforeImages covers a device that takes over a
// window from another one, which paints it anew for both.
func TestTakingOverShowsTextBeforeImages(t *testing.T) {
	for name, redraw := range map[string]string{
		"no redraw": "",
		"redraw":    clearScreen + "painted again\x1b[4;2H\x1b_Ga=p,i=1,C=1,q=2\x1b\\\x1b[5;2H\x1b_Ga=p,i=2,C=1,q=2\x1b\\\x1b[?2026l",
	} {
		t.Run(name, func(t *testing.T) {
			server, window, first := attachDuringRedraw(t, pictureProgramStream(2))
			resumeHeldRedraw(t, server, window)
			conn := &recordingConn{}
			client := registerTestAttachClient(t, server, conn, "monkeyssh-2-0", 80, 40)
			server.mu.Lock()
			server.attachConn = conn
			server.mu.Unlock()
			if !server.replayFocusedWindowToClient(client, 80, 40) {
				t.Fatal("the window was not replayed")
			}
			if redraw != "" {
				server.handleWindowOutput(window.id, []byte(redraw))
			}
			// The pause ends by itself, whether the program draws or not.
			waitUntil(t, 10*time.Second, time.Millisecond, func() bool {
				return imageSends(conn.String(), 2) > 0
			}, func() {
				t.Fatal("the images were held back for good")
			})
			waitForTestAttachWrites(t, server)
			for id := 1; id <= 2; id++ {
				if sent := imageSends(conn.String(), id); sent != 1 {
					t.Errorf("image %d was sent %d times, want once", id, sent)
				}
			}
			if redraw == "" {
				assertTextFirst(t, conn.String(), "row 2")
			}
			assertClientShows(t, window, conn.String())
			assertClientShows(t, window, first.String())
		})
	}
}

// TestClientsOfAWindowWithoutImages spells out what the clients of a window
// without images get, which has nothing to do with the order of images: a
// replay as one attaches or takes over, then the redraw as the program wrote
// it, or the screen as it was and what the program printed since.
func TestClientsOfAWindowWithoutImages(t *testing.T) {
	for name, test := range map[string]struct {
		output  string
		redraws bool
	}{
		"no output": {"", false},
		"an update": {"\x1b[2;1Hspinner tick", false},
		"a redraw":  {clearScreen + "painted again\x1b[?2026l", true},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, first := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J\x1b[Hready\x1b[4;2H")
			replay := func(frame []byte) string {
				server.mu.Lock()
				defer server.mu.Unlock()
				mainScreen, _ := window.mainScreenReplayLocked(0)
				return string(buildWindowReplay(window, mainScreen, frame, false))
			}
			wantFirst := replay(nil)
			// redraw prints the output in the pause that the attach began, ends
			// it and returns what every client gets.
			redraw := func() string {
				screen := window.screenLocked().Clone()
				server.handleWindowOutput(window.id, []byte(test.output))
				want := test.output
				if !test.redraws {
					want = replay(screen.RenderFrame()) + want
				}
				resumeHeldRedraw(t, server, window)
				return terminalSynchronizedOutputBegin + want + terminalSynchronizedOutputEnd
			}
			wantFirst += redraw()

			second := &recordingConn{}
			client := registerTestAttachClient(t, server, second, "monkeyssh-2-0", 80, 40)
			server.mu.Lock()
			server.attachConn = second
			server.mu.Unlock()
			wantSecond := replay(nil)
			if !server.replayFocusedWindowToClient(client, 80, 40) {
				t.Fatal("the window was not replayed")
			}
			holdRedrawPause(t, server, window)
			both := redraw()
			if got := first.String(); got != wantFirst+both {
				t.Errorf("the client that attached got\n%q, want\n%q", got, wantFirst+both)
			}
			if got := second.String(); got != wantSecond+both {
				t.Errorf("the client that took over got\n%q, want\n%q", got, wantSecond+both)
			}
		})
	}
}

// TestAttachImagesReachTheClient covers what can happen between the attach
// and the end of the redraw it asked for.
func TestAttachImagesReachTheClient(t *testing.T) {
	const count = 3
	tests := map[string]struct {
		during func(t *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn
	}{
		// The two attaches meet between the first one's replay and its redraw.
		"another client attaches": {func(t *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			second := &recordingConn{}
			client := registerTestAttachClient(t, server, second, "monkeyssh-2-0", 80, 40)
			server.mu.Lock()
			replay, _, _ := server.attachReplayLocked(window)
			client.enqueue(replay, false)
			server.mu.Unlock()
			server.holdAttachImages(client, window)
			return []*recordingConn{conn, second}
		}},
		"a smaller client is there": {func(t *testing.T, server *muxServer, _ *muxWindow, conn *recordingConn) []*recordingConn {
			registerTestAttachClient(t, server, &recordingConn{}, "monkeyssh-2-0", 60, 20)
			return []*recordingConn{conn}
		}},
		"an image is replaced": {func(_ *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			server.handleWindowOutput(window.id, []byte("\x1b[2;10H\x1b_Ga=T,i=2,c=2,r=1,C=1,q=2,f=32,s=1,v=1;AP8A/w==\x1b\\"))
			return []*recordingConn{conn}
		}},
		"an image is deleted": {func(_ *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			server.handleWindowOutput(window.id, []byte("\x1b_Ga=d,d=I,i=2,q=2\x1b\\"))
			return []*recordingConn{conn}
		}},
		"an image gets an animation": {func(_ *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			server.handleWindowOutput(window.id, []byte("\x1b_Ga=f,i=3,q=2,"+kittyPixelRoot+"\x1b\\"))
			return []*recordingConn{conn}
		}},
		"the client asks for an image": {func(t *testing.T, server *muxServer, _ *muxWindow, conn *recordingConn) []*recordingConn {
			if served := server.replayRequestedImages("monkeyssh-1-0", []string{"1"}); !slices.Equal(served, []string{"1"}) {
				t.Fatalf("served %v, want image 1", served)
			}
			return []*recordingConn{conn}
		}},
		"the program exits": {func(_ *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			server.handleWindowOutput(window.id, []byte("\x1b_Ga=d,d=a,q=2\x1b\\\x1b[?1049l$ "+placedImage(2, 5, 5)))
			return []*recordingConn{conn}
		}},
		"the redraw starts again": {func(_ *testing.T, server *muxServer, window *muxWindow, conn *recordingConn) []*recordingConn {
			server.attachMu.Lock()
			server.mu.Lock()
			server.pauseAttachForwardingForRedrawLocked(window, 80, 40)
			window.redrawForwardingGeneration++
			server.mu.Unlock()
			server.attachMu.Unlock()
			return []*recordingConn{conn}
		}},
	}
	for name, test := range tests {
		for redrawName, redraw := range map[string]string{
			"no redraw": "",
			"redraw":    "\x1b_Ga=d,d=a,q=2\x1b\\\x1b[H\x1b[2Jpainted again\x1b[2;2H\x1b_Ga=p,i=1,C=1,q=2\x1b\\\x1b[4;2H\x1b_Ga=p,i=3,C=1,q=2\x1b\\",
		} {
			t.Run(name+", "+redrawName, func(t *testing.T) {
				server, window, conn := attachDuringRedraw(t, pictureProgramStream(count))
				conns := test.during(t, server, window, conn)
				if redraw != "" {
					server.handleWindowOutput(window.id, []byte(redraw))
				}
				resumeHeldRedraw(t, server, window)
				for _, conn := range conns {
					assertClientShows(t, window, conn.String())
				}
			})
		}
	}
}

// TestAttachImagesOfAWindowThatIsLeft covers a client whose window is left for
// another one before the redraw it asked for has ended.
func TestAttachImagesOfAWindowThatIsLeft(t *testing.T) {
	for name, leave := range map[string]func(server *muxServer, window, other *muxWindow) error{
		"switched": func(server *muxServer, _, other *muxWindow) error {
			return server.selectWindowWithSkip(other.id, nil)
		},
		"closed": func(server *muxServer, window, _ *muxWindow) error {
			server.markWindowClosed(window.id)
			return nil
		},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedraw(t, pictureProgramStream(2))
			other := &muxWindow{id: "@2", index: 1, lastActivity: time.Now()}
			server.mu.Lock()
			server.windows = append(server.windows, other)
			other.recordScreenGeometryLocked(80, 40)
			other.screenWidth, other.screenHeight = 80, 40
			server.mu.Unlock()
			server.handleWindowOutput(other.id, []byte("\x1b[?1049h\x1b[2J\x1b[Hother window"+placedImage(1, 3, 3)))
			server.handleWindowOutput(window.id, []byte(clearScreen+"painted again"))
			if err := leave(server, window, other); err != nil {
				t.Fatal(err)
			}
			resumeHeldRedraw(t, server, window)
			resumeHeldRedraw(t, server, other)
			assertClientShows(t, other, conn.String())
			if sent := imageSends(conn.String(), 2); sent != 0 {
				t.Errorf("an image of the window that was left was sent %d times", sent)
			}
		})
	}
}

// TestAttachImagesOfAClientThatHasGone covers a client that detaches before
// the redraw it asked for has ended.
func TestAttachImagesOfAClientThatHasGone(t *testing.T) {
	server, window, conn := attachDuringRedraw(t, pictureProgramStream(2))
	server.mu.Lock()
	client := server.attachClients[net.Conn(conn)]
	server.mu.Unlock()
	server.removeAttachClient(client)
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	server.mu.Lock()
	defer server.mu.Unlock()
	if window.redrawForwardingAttachImages != nil {
		t.Error("the window keeps the images of a client that has gone")
	}
}

// TestAttachSendsImagesWithoutARedraw covers a window whose redraw pause does
// not start, which nothing would ever end.
func TestAttachSendsImagesWithoutARedraw(t *testing.T) {
	server := newMuxServerWithSize("test", 80, 40)
	window := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	server.handleWindowOutput(window.id, []byte(pictureProgramStream(maxReplayedKittyImages+1)))
	conn := &recordingConn{}
	client := registerTestAttachClient(t, server, conn, "monkeyssh-1-0", 80, 40)
	server.mu.Lock()
	replay, followUp, hold := server.attachReplayLocked(window)
	server.mu.Unlock()
	if len(replay) == 0 || len(followUp) != 0 || !hold {
		t.Fatalf("replay of %d bytes, %d behind it, images held: %v", len(replay), len(followUp), hold)
	}
	// What the program sends until the pause would have begun is in it.
	server.handleWindowOutput(window.id, []byte("\x1b_Ga=f,i=3,q=2,"+kittyPixelRoot+"\x1b\\"))
	waitForTestAttachWrites(t, server)
	before := len(conn.String())
	server.holdAttachImages(client, window)
	waitForTestAttachWrites(t, server)
	if frames := strings.Count(conn.String()[before:], "\x1b_Ga=f,i=3,"); frames != 1 {
		t.Errorf("image 3 came with %d more frames, want one", frames)
	}
	for id := 1; id <= maxReplayedKittyImages+1; id++ {
		if sent := imageSends(conn.String(), id); sent != 1 {
			t.Errorf("image %d was sent %d times, want once", id, sent)
		}
	}
}

// TestAttachImagesPassAFullQueue covers a client that takes over a window
// while its link still has output queued, and a redraw as large as the queue
// takes. Images that arrive faster than the link takes them do not pile up.
func TestAttachImagesPassAFullQueue(t *testing.T) {
	image := bytes.Repeat([]byte("1"), 2<<20)
	for name, test := range map[string]struct{ queued, output int }{
		"output is queued": {attachWriteQueueLimitBytes - 1<<20, 1 << 10},
		"a large redraw":   {0, attachWriteQueueLimitBytes - 1<<20},
		"both":             {1 << 20, attachWriteQueueLimitBytes - 1<<20},
	} {
		t.Run(name, func(t *testing.T) {
			// No writer, so what is queued stays there.
			client := &attachClient{done: make(chan struct{}), queueReady: make(chan struct{}, 1), conn: &recordingConn{}}
			if _, queued := client.enqueue(make([]byte, test.queued), false); !queued {
				t.Fatal("the output before the images was refused")
			}
			client.enqueueAttachImages(image, test.output)
			if _, queued := client.enqueue(make([]byte, test.output), false); !queued {
				t.Error("the output behind the images was refused")
			}
			at := slices.IndexFunc(client.queue, func(write attachWrite) bool {
				return bytes.Equal(write.data, image)
			})
			if at < 0 || at == len(client.queue)-1 {
				t.Errorf("the image is write %d of %d", at, len(client.queue))
			}
			client.enqueueAttachImages(image, 0)
			if !client.queueClosed {
				t.Error("images piled up in a full queue")
			}
			for _, write := range client.queue {
				client.releaseWriteLocked(write)
			}
			if client.queuedBytes != 0 || client.uncountedBytes != 0 {
				t.Errorf("an empty queue counts %d bytes, and %d over its limit", client.queuedBytes, client.uncountedBytes)
			}
		})
	}
}

// TestFrameKeepsImagesTheTextNeedsFirst covers images that cannot follow the
// text of a frame.
func TestFrameKeepsImagesTheTextNeedsFirst(t *testing.T) {
	placeholder := "\x1b_Ga=t,i=9,q=2," + kittyPixelRoot + "\x1b\\\x1b_Ga=p,U=1,i=9,c=1,r=1,q=2\x1b\\" +
		"\x1b[20;1H\x1b[38;5;9m\U0010EEEE\u0305\u0305\x1b[m"
	for name, test := range map[string]struct {
		output string
		// first and late name the images before the text and after it.
		first, late []int
	}{
		"placed at cells":           {"\x1b[30;4H", nil, []int{1, 2}},
		"shown by its cells":        {placeholder, []int{9}, []int{1, 2}},
		"cells without a placement": {strings.Replace(placeholder, "\x1b_Ga=p,U=1,i=9,c=1,r=1,q=2\x1b\\", "", 1), []int{9}, []int{1, 2}},
		"cells with part of its id": {strings.NewReplacer("i=9,q", "i=777,q", "\x1b_Ga=p,U=1,i=9,c=1,r=1,q=2\x1b\\", "").Replace(placeholder), []int{7}, []int{1, 2}},
		"not on the screen":         {"\x1b_Ga=d,d=i,i=1,q=2\x1b\\", nil, []int{2, 1}},
		"a deferred wrap":           {"\x1b[30;1H" + strings.Repeat("x", 80), []int{1, 2}, nil},
		"in origin mode":            {"\x1b[5;30r\x1b[?6h", []int{1, 2}, nil},
		"a relative placement":      {placeholder + "\x1b_Ga=p,i=2,p=2,P=9,H=1,q=2\x1b\\", []int{2, 9}, []int{1}},
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachDuringRedraw(t, pictureProgramStream(2)+test.output)
			resumeHeldRedraw(t, server, window)
			got := conn.String()
			text := strings.LastIndex(got, "row 2")
			var first, late []int
			for _, part := range strings.Split(got[:text], "\x1b_Ga=t,i=")[1:] {
				first = append(first, int(part[0]-'0'))
			}
			for _, part := range strings.Split(got[text:], "\x1b_Ga=t,i=")[1:] {
				late = append(late, int(part[0]-'0'))
			}
			if !slices.Equal(first, test.first) || !slices.Equal(late, test.late) {
				t.Errorf("images %v before the text and %v after it, want %v and %v", first, late, test.first, test.late)
			}
			assertClientShows(t, window, got)
		})
	}
}

// TestFramePlacesImagesTheClientHolds covers a window selection whose client
// reported holding more images than a replay selects.
func TestFramePlacesImagesTheClientHolds(t *testing.T) {
	const count = maxReplayedKittyImages + 2
	server, window, _ := attachDuringRedraw(t, pictureProgramStream(count))
	server.mu.Lock()
	defer server.mu.Unlock()
	held := map[string]uint32{}
	for id, token := range window.kittyImageToken {
		held[id] = token
	}
	frame := server.foregroundHistoryFallbackReplayForClientLocked(window, window.screenLocked(), held)
	if len(frame.images) != 0 {
		t.Errorf("the frame carries images the client holds: %q", frame.images)
	}
	for id := 1; id <= count; id++ {
		if !strings.Contains(string(frame.text), fmt.Sprintf("\x1b_Ga=p,i=%d,", id)) {
			t.Errorf("the frame does not place image %d", id)
		}
	}
}

// TestAttachShowsWhatTheProgramDrew attaches to programs that draw at random,
// while they go on drawing. They use no more images than a replay carries
// besides those on the screen, so that the client has whatever they place, and
// leave text on the screen: an empty one is not painted, and a redraw that
// draws nothing is dropped.
func TestAttachShowsWhatTheProgramDrew(t *testing.T) {
	seeds := 150
	if testing.Short() {
		seeds = 30
	}
	for seed := range seeds {
		random := rand.New(rand.NewSource(int64(seed)))
		sent := []int{}
		draw := func(count int) string {
			var out strings.Builder
			for range count {
				row, col, id := 1+random.Intn(40), 1+random.Intn(70), 1+random.Intn(maxReplayedKittyImages)
				switch kind := random.Intn(16); {
				case kind < 5:
					fmt.Fprintf(&out, "\x1b[%d;%dH\x1b[3%dmtext %d\x1b[m", row, col, 1+random.Intn(6), random.Intn(100))
				case kind < 8:
					sent = append(sent, id)
					fmt.Fprintf(&out, "\x1b[%d;%dH\x1b_Ga=T,i=%d,c=%d,r=%d,C=1,q=2,%s\x1b\\", row, col, id, 1+random.Intn(5), 1+random.Intn(4), kittyPixelRoot)
				case kind < 10 && len(sent) > 0:
					fmt.Fprintf(&out, "\x1b[%d;%dH\x1b_Ga=p,i=%d,p=%d,c=2,r=1,C=1,q=2\x1b\\", row, col, sent[random.Intn(len(sent))], 1+random.Intn(2))
				case kind < 11 && len(sent) > 0:
					shown := sent[random.Intn(len(sent))]
					fmt.Fprintf(&out, "\x1b_Ga=p,U=1,i=%d,c=1,r=1,q=2\x1b\\\x1b[%d;%dH\x1b[38;5;%dm\U0010EEEE\u0305\u0305\x1b[m", shown, row, col, shown)
				case kind < 12:
					fmt.Fprintf(&out, "\x1b_Ga=d,d=%s,i=%d,q=2\x1b\\", []string{"a", "i"}[random.Intn(2)], id)
				case kind < 13:
					out.WriteString("\x1b[40;1H" + strings.Repeat("\r\n", 1+random.Intn(5)))
				case kind < 14:
					fmt.Fprintf(&out, "\x1b[%d;1H\x1b[%d%c", row, 1+random.Intn(3), "LMST"[random.Intn(4)])
				case kind < 15:
					out.WriteString("\x1b_Ga=d,d=a,q=2\x1b\\\x1b[H\x1b[2J")
				default:
					fmt.Fprintf(&out, "\x1b[%d;1H%s", row, strings.Repeat("w", 80))
				}
			}
			return out.String()
		}
		server, window, conn := attachDuringRedraw(t, "\x1b[?1049h\x1b[2J"+draw(4+random.Intn(20))+"\x1b[7;7Hready")
		if random.Intn(2) == 0 {
			server.handleWindowOutput(window.id, []byte(draw(1+random.Intn(6))+"\x1b[7;7Htick"))
		}
		resumeHeldRedraw(t, server, window)
		assertClientShows(t, window, conn.String())
		server.handleWindowOutput(window.id, []byte(draw(1+random.Intn(6))))
		waitForTestAttachWrites(t, server)
		assertClientShows(t, window, conn.String())
		if t.Failed() {
			t.Fatalf("seed %d", seed)
		}
	}
}
