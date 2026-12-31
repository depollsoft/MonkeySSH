package main

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"slices"
	"strings"
	"testing"
	"time"
)

const testAppClientID = monkeySSHClientIDPrefix + "1-0123456789abcdef"

// pictureProgramStream is the screen of an alternate-screen program that has
// placed count images, one on each row.
func pictureProgramStream(count int) string {
	var stream strings.Builder
	stream.WriteString("\x1b[?1049h\x1b[2J\x1b[H")
	for id := 1; id <= count; id++ {
		fmt.Fprintf(&stream, "\x1b[%d;1Hrow %d\x1b[%d;10H\x1b_Ga=T,i=%d,c=2,r=1,C=1,q=2,%s\x1b\\", id, id, id, id, kittyPixelRoot)
	}
	return stream.String()
}

// attachHoldingRedraw attaches a client to window, which has printed stream,
// and keeps the redraw pause that the attach begins until the test resumes it.
func attachHoldingRedraw(t *testing.T, stream, clientID string) (*muxServer, *muxWindow, *recordingConn) {
	t.Helper()
	server := newMuxServerWithSize("test", 80, 40)
	window := &muxWindow{id: "@1", index: 0, lastActivity: time.Now()}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	server.mu.Lock()
	window.recordScreenGeometryLocked(80, 40)
	window.screenWidth, window.screenHeight = 80, 40
	server.mu.Unlock()
	server.handleWindowOutput(window.id, []byte(stream))

	conn := &recordingConn{}
	input, hangUp := io.Pipe()
	detached := make(chan struct{})
	go func() {
		defer close(detached)
		server.handleAttach(conn, bufio.NewReader(input), controlMessage{ClientID: clientID, Width: 80, Height: 40})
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
	// The attach holds attachMu from the start of the pause until it has noted
	// what its replay carried.
	server.attachMu.Lock()
	server.mu.Lock()
	held := window.redrawForwardingPaused
	// The pause's timer resumes only the generation it began.
	window.redrawForwardingGeneration++
	if images := window.redrawForwardingAttachImages; images != nil {
		images.generation++
	}
	server.mu.Unlock()
	server.attachMu.Unlock()
	if !held {
		t.Skip("the attach's redraw pause ended before the test could hold it")
	}
	return server, window, conn
}

func resumeHeldRedraw(t *testing.T, server *muxServer, window *muxWindow) {
	t.Helper()
	server.mu.Lock()
	generation := window.redrawForwardingGeneration
	server.mu.Unlock()
	server.resumePausedAttachForwarding(window.id, generation)
	waitForTestAttachWrites(t, server)
}

func countImageSends(output string, id int) int {
	return strings.Count(output, fmt.Sprintf("\x1b_Ga=t,i=%d,", id))
}

// TestAttachSendsEachImageOnce covers a program that answers the attach's
// resize without clearing the screen: the frame painted in place of its
// redraw places the images that the replay carried, and does not send them a
// second time. The replay carries the newest images and the write behind it the
// others, so there are more here than the replay takes.
func TestAttachSendsEachImageOnce(t *testing.T) {
	const count = maxReplayedKittyImages + 2
	for name, redraw := range map[string]string{
		"no redraw":            "",
		"redraw without clear": "\x1b[?2026h\x1b[30;1Hspinner tick\x1b[?2026l",
	} {
		t.Run(name, func(t *testing.T) {
			server, window, conn := attachHoldingRedraw(t, pictureProgramStream(count), testAppClientID)
			if redraw != "" {
				server.handleWindowOutput(window.id, []byte(redraw))
			}
			waitForTestAttachWrites(t, server)
			before := len(conn.String())
			resumeHeldRedraw(t, server, window)
			got := conn.String()
			for id := 1; id <= count; id++ {
				if sent := countImageSends(got, id); sent != 1 {
					t.Errorf("image %d was sent %d times, want once", id, sent)
				}
				if placed := strings.Count(got[before:], fmt.Sprintf("\x1b_Ga=p,i=%d,", id)); placed != 1 {
					t.Errorf("the frame places image %d %d times, want once", id, placed)
				}
			}
			if !strings.Contains(got[before:], "row 6") || !strings.Contains(got[before:], strings.TrimSuffix(redraw, "\x1b[?2026l")) {
				t.Errorf("the frame or the program's redraw is missing: %q", got[before:])
			}
		})
	}
}

// TestAttachFrameSendsImagesAgainWhenInDoubt covers what can happen between
// the replay of an attach and the frame that follows it.
func TestAttachFrameSendsImagesAgainWhenInDoubt(t *testing.T) {
	const count = 3
	tests := map[string]struct {
		clientID string
		during   func(t *testing.T, server *muxServer, window *muxWindow, conn *recordingConn)
		// again names the images the frame has to carry.
		again []int
	}{
		"a terminal that may drop image data with a clear": {
			clientID: "cli-1-2",
			again:    []int{1, 2, 3},
		},
		"another client attached": {
			during: func(t *testing.T, server *muxServer, _ *muxWindow, conn *recordingConn) {
				registerTestAttachClient(t, server, &recordingConn{}, monkeySSHClientIDPrefix+"2-0", 80, 40)
				server.mu.Lock()
				server.attachConn = conn
				server.mu.Unlock()
			},
			again: []int{1, 2, 3},
		},
		"another client took over": {
			during: func(t *testing.T, server *muxServer, _ *muxWindow, conn *recordingConn) {
				registerTestAttachClient(t, server, &recordingConn{}, monkeySSHClientIDPrefix+"2-0", 80, 40)
				server.mu.Lock()
				delete(server.attachClients, net.Conn(conn))
				server.mu.Unlock()
			},
			again: []int{1, 2, 3},
		},
		"an image replaced under its id": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.handleWindowOutput(window.id, []byte("\x1b[2;10H\x1b_Ga=T,i=2,c=2,r=1,C=1,q=2,f=32,s=1,v=1;AP8A/w==\x1b\\"))
			},
			again: []int{2},
		},
		"an image sent again in another size": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.handleWindowOutput(window.id, []byte("\x1b[2;10H\x1b_Ga=T,i=2,c=3,r=2,C=1,q=2,"+kittyPixelRoot+"\x1b\\"))
			},
			again: []int{2},
		},
		"an image got an animation": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.handleWindowOutput(window.id, []byte("\x1b_Ga=f,i=2,q=2,"+kittyPixelRoot+"\x1b\\"))
			},
			again: []int{2},
		},
		"a delete that may free data": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.handleWindowOutput(window.id, []byte("\x1b_Ga=d,d=I,i=1,p=1,q=2\x1b\\"))
			},
			again: []int{1, 2, 3},
		},
		"a delete of placements": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.handleWindowOutput(window.id, []byte("\x1b_Ga=d,d=i,i=1,p=1,q=2\x1b\\"))
			},
		},
		"the client asked for an image": {
			during: func(t *testing.T, server *muxServer, _ *muxWindow, _ *recordingConn) {
				if served := server.replayRequestedImages(testAppClientID, []string{"1"}); !slices.Equal(served, []string{"1"}) {
					t.Fatalf("served %v, want image 1", served)
				}
			},
			again: []int{1, 2, 3},
		},
		"the redraw started again": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				server.attachMu.Lock()
				server.mu.Lock()
				server.pauseAttachForwardingForRedrawLocked(window, 80, 40)
				window.redrawForwardingGeneration++
				server.mu.Unlock()
				server.attachMu.Unlock()
			},
			again: []int{1, 2, 3},
		},
		"the user looked at another window": {
			during: func(_ *testing.T, server *muxServer, window *muxWindow, _ *recordingConn) {
				other := &muxWindow{id: "@2", index: 1, lastActivity: time.Now()}
				server.mu.Lock()
				server.windows = append(server.windows, other)
				server.switchActiveWindowLocked(other, time.Now())
				server.switchActiveWindowLocked(window, time.Now())
				server.mu.Unlock()
			},
			again: []int{1, 2, 3},
		},
		"the client was resized": {
			during: func(_ *testing.T, server *muxServer, _ *muxWindow, _ *recordingConn) {
				server.mu.Lock()
				server.publishedWidth = 60
				server.mu.Unlock()
			},
			again: []int{1, 2, 3},
		},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			clientID := test.clientID
			if clientID == "" {
				clientID = testAppClientID
			}
			server, window, conn := attachHoldingRedraw(t, pictureProgramStream(count), clientID)
			if test.during != nil {
				test.during(t, server, window, conn)
			}
			server.mu.Lock()
			frame := string(server.foregroundHistoryFallbackReplayForClientLocked(
				window,
				window.screenLocked(),
				server.fallbackClientImagesLocked(window),
			))
			server.mu.Unlock()
			for id := 1; id <= count; id++ {
				want := 0
				if slices.Contains(test.again, id) {
					want = 1
				}
				if got := countImageSends(frame, id); got != want {
					t.Errorf("the frame carries image %d %d times, want %d", id, got, want)
				}
				if !strings.Contains(frame, fmt.Sprintf("\x1b_Ga=p,i=%d,", id)) {
					t.Errorf("the frame does not place image %d", id)
				}
			}
		})
	}
}

// TestAttachReplayImagesLeaveOutWhatTheClientMayLack covers images that travel
// in a replay and still have to be in the frame that follows it.
func TestAttachReplayImagesLeaveOutWhatTheClientMayLack(t *testing.T) {
	// Image 7 is on the main screen behind the program, and image 8 is an
	// animation.
	stream := "\x1b[5;1H\x1b_Ga=T,i=7,C=1,q=2," + kittyPixelRoot + "\x1b\\" + pictureProgramStream(2) +
		"\x1b_Ga=t,i=8,q=2," + kittyPixelRoot + "\x1b\\\x1b_Ga=f,i=8,q=2," + kittyPixelRoot + "\x1b\\"
	server, window, conn := attachHoldingRedraw(t, stream, testAppClientID)
	waitForTestAttachWrites(t, server)
	for _, id := range []int{1, 2, 7, 8} {
		if countImageSends(conn.String(), id) == 0 {
			t.Errorf("the replay does not carry image %d", id)
		}
	}
	server.mu.Lock()
	images := window.redrawForwardingAttachImages
	client := server.attachClients[net.Conn(conn)]
	unsent := server.attachReplayImagesLocked(client, window, nil, nil)
	server.mu.Unlock()
	if images == nil {
		t.Fatal("the attach noted no images")
	}
	var ids []string
	for id := range images.tokens {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	if !slices.Equal(ids, []string{"1", "2"}) {
		t.Errorf("the attach noted images %v, want 1 and 2", ids)
	}

	// A write that the queue refused has carried nothing.
	if unsent != nil {
		t.Errorf("noted %v without a write", unsent.tokens)
	}

	// The number stands for image 42 by now, not for the one that was sent.
	numbered := "\x1b_Ga=t,I=9,q=2," + kittyPixelRoot + "\x1b\\"
	server.handleWindowOutput(window.id, []byte(numbered+"\x1b_Ga=t,i=42,I=9,q=2,"+kittyPixelRoot+"\x1b\\"))
	server.mu.Lock()
	images = server.attachReplayImagesLocked(client, window, []byte(numbered))
	server.mu.Unlock()
	if images != nil {
		t.Errorf("noted %v for an image that only has a number", images.tokens)
	}

	// A delete that comes before the redraw is asked for counts as well.
	server.mu.Lock()
	images = server.attachReplayImagesLocked(client, window, []byte("\x1b_Ga=t,i=1,q=2,"+kittyPixelRoot+"\x1b\\"))
	server.mu.Unlock()
	server.handleWindowOutput(window.id, []byte("\x1b_Ga=d,d=Z,z=5,q=2\x1b\\"))
	server.noteAttachReplayImages(window, images)
	server.mu.Lock()
	held := server.fallbackClientImagesLocked(window)
	server.mu.Unlock()
	if images == nil || held != nil {
		t.Errorf("noted %v, and %v counts as held after the delete", images, held)
	}

	// The program has left the screen that the images were sent for.
	server.handleWindowOutput(window.id, []byte("\x1b[?1049l"))
	server.mu.Lock()
	defer server.mu.Unlock()
	if held := server.fallbackClientImagesLocked(window); held != nil {
		t.Errorf("images %v count as held on the other screen", held)
	}
}

// TestFramePlacesImagesTheClientHolds covers a window selection whose client
// reported holding more images than a replay selects.
func TestFramePlacesImagesTheClientHolds(t *testing.T) {
	const count = maxReplayedKittyImages + 2
	server, window, _ := attachHoldingRedraw(t, pictureProgramStream(count), testAppClientID)
	server.mu.Lock()
	defer server.mu.Unlock()
	held := map[string]uint32{}
	for id, token := range window.kittyImageToken {
		held[id] = token
	}
	frame := string(server.foregroundHistoryFallbackReplayForClientLocked(window, window.screenLocked(), held))
	for id := 1; id <= count; id++ {
		if countImageSends(frame, id) != 0 {
			t.Errorf("the frame carries image %d, which the client holds", id)
		}
		if !strings.Contains(frame, fmt.Sprintf("\x1b_Ga=p,i=%d,", id)) {
			t.Errorf("the frame does not place image %d", id)
		}
	}
}
