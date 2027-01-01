package main

import (
	"bufio"
	"net"
	"strings"
	"testing"
	"time"
)

// pacedPeer is an attach client whose socket the test reads.
func pacedPeer(t *testing.T, pace time.Duration) (*attachClient, chan string) {
	t.Helper()
	near, far := net.Pipe()
	client := newAttachClient(near, controlMessage{ClientID: "phone"})
	client.setPace(pace)
	reads := make(chan string, 256)
	go func() {
		buffer := make([]byte, 256*1024)
		for {
			n, err := far.Read(buffer)
			if err != nil {
				close(reads)
				return
			}
			reads <- string(buffer[:n])
		}
	}()
	t.Cleanup(func() {
		client.close()
		_ = far.Close()
	})
	return client, reads
}

func readWithin(t *testing.T, reads chan string, limit time.Duration) string {
	t.Helper()
	select {
	case data := <-reads:
		return data
	case <-time.After(limit):
		t.Fatalf("no output within %v", limit)
		return ""
	}
}

func expectQuiet(t *testing.T, reads chan string, period time.Duration) {
	t.Helper()
	select {
	case data := <-reads:
		t.Fatalf("unexpected output %q", data)
	case <-time.After(period):
	}
}

func TestPacedClientReceivesBatches(t *testing.T) {
	const pace = 400 * time.Millisecond
	// Too long to end while the batch is put together, however slow the machine.
	client, reads := pacedPeer(t, time.Hour)
	started := time.Now()
	client.enqueue([]byte("first"), false)
	if got := readWithin(t, reads, 200*time.Millisecond); got != "first" {
		t.Fatalf("leading output = %q", got)
	}
	for range 20 {
		client.enqueue([]byte("."), false)
	}
	client.setPace(pace)
	got := readWithin(t, reads, testHangGuard)
	if waited := time.Since(started); waited < pace {
		t.Fatalf("batch came after %v, want no sooner than %v", waited, pace)
	}
	if got != strings.Repeat(".", 20) {
		t.Fatalf("batch = %q, want every spinner tick in one write", got)
	}
}

func TestPacedClientReleasesALargeBatchWhole(t *testing.T) {
	client, reads := pacedPeer(t, 300*time.Millisecond)
	client.enqueue([]byte("lead"), false)
	readWithin(t, reads, 200*time.Millisecond)
	// More than one write's worth, in chunks that do not merge.
	chunk := strings.Repeat("z", attachWriteChunkBytes*3/4)
	for range 4 {
		client.enqueue([]byte(chunk), false)
	}
	expectQuiet(t, reads, 100*time.Millisecond)
	started, received := time.Now(), len(readWithin(t, reads, time.Second))
	for received < 4*len(chunk) {
		received += len(readWithin(t, reads, 200*time.Millisecond))
	}
	if took := time.Since(started); took > 280*time.Millisecond+200*time.Millisecond {
		t.Fatalf("batch took %v, want its writes sent together", took)
	}
	// What follows waits again.
	client.enqueue([]byte("next"), false)
	expectQuiet(t, reads, 150*time.Millisecond)
}

func TestPacedClientGetsTheRestOfAFrameWithABell(t *testing.T) {
	client, reads := pacedPeer(t, time.Minute)
	client.enqueue([]byte("lead"), false)
	readWithin(t, reads, 200*time.Millisecond)
	client.enqueue([]byte("half "), false)
	client.enqueueWrite([]byte("Q"), true, "w1", 1, nil)
	got := ""
	for got != "half Q" {
		got += readWithin(t, reads, time.Second)
	}
	client.enqueue([]byte("frame"), false)
	if got := readWithin(t, reads, time.Second); got != "frame" {
		t.Fatalf("rest of the frame = %q", got)
	}
	time.Sleep(2 * attachPaceUrgentTail)
	client.enqueue([]byte("later"), false)
	expectQuiet(t, reads, 100*time.Millisecond)
}

func TestSelectReleasesOnlyTheRequestedReplay(t *testing.T) {
	s, _, phone, output := newVisibilityTestServer(t)
	control, _ := refreshReader(t, s)
	other, _ := refreshReader(t, s)
	tablet := registerTestAttachClient(t, s, &recordingConn{}, "tablet", s.width, s.height)
	for _, client := range []*attachClient{phone, tablet} {
		s.handleControlRequest(control, controlMessage{
			Type: "client_visibility", ClientID: client.id, Hidden: true,
			ParsingPaused: true, PaceMs: 120000,
		})
		client.noteWritten(time.Now())
		client.enqueue([]byte("waiting"), false)
	}
	stillWaiting := func(client *attachClient) {
		t.Helper()
		client.queueMu.Lock()
		defer client.queueMu.Unlock()
		if len(client.queue) == 0 || client.pace.waitLocked(client.queuedBytes, time.Now()) == 0 {
			t.Fatalf("%s released hidden output", client.id)
		}
	}
	request := controlMessage{Type: "select_window", ClientID: phone.id, WindowID: "@1"}
	s.handleControlRequest(control, request) // old client
	stillWaiting(phone)
	request.ReplayNow = true
	request.WindowID = "@99"
	s.handleControlRequest(control, request) // failed switch
	stillWaiting(phone)
	request.WindowID = "@1"
	s.handleControlRequest(other, request) // another control connection
	stillWaiting(phone)
	request.SuppressReplay = true
	s.handleControlRequest(control, request)
	stillWaiting(phone)
	request.SuppressReplay = false
	request.WindowID = "@2"
	s.handleControlRequest(control, request)
	waitForAttachOutput(t, output, windowReplayTag(s.windows[1]))
	stillWaiting(tablet)
	phone.enqueue([]byte("later"), false)
	stillWaiting(phone)
}

func TestSelectReplayBoundaryWhileWriterIsBlocked(t *testing.T) {
	s := newMuxServer("blocked")
	s.activeID = "@1"
	conn := &stalledWriteConn{release: make(chan struct{})}
	defer close(conn.release)
	phone := registerTestAttachClient(t, s, conn, "phone", 80, 24)
	phone.enqueue([]byte("first"), false)
	waitForAttachOutput(t, &conn.recordingConn, "first")

	control := &controlClient{}
	s.mu.Lock()
	s.setClientPaceLocked(phone.id, time.Minute, control)
	s.hiddenClientIDs = map[string]hiddenClientState{phone.id: {owner: control, paused: true}}
	s.mu.Unlock()

	phone.enqueue([]byte("re"), false)
	phone.enqueue([]byte("play"), false)
	s.releaseSelectedReplay(control, phone.id, "@1")
	phone.enqueue([]byte("lat"), false)
	phone.enqueue([]byte("er"), false)

	// Output still coalesces on either side of the release, never across it.
	phone.queueMu.Lock()
	defer phone.queueMu.Unlock()
	if phone.pace.releasing != 1 || len(phone.queue) != 2 ||
		string(phone.queue[0].data) != "replay" || string(phone.queue[1].data) != "later" {
		t.Fatalf("releasing %d writes from %+v", phone.pace.releasing, phone.queue)
	}
}

func TestSharedTickAfter(t *testing.T) {
	minute := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for since, want := range map[int]int{0: 12, 5: 12, 6: 24, 11: 24, 12: 24, 55: 72} {
		got := sharedTickAfter(minute.Add(time.Duration(since)*time.Second), 12*time.Second)
		if got.Sub(minute) != time.Duration(want)*time.Second {
			t.Errorf("tick after %d s = %v, want %d s", since, got.Sub(minute), want)
		}
	}
}

func TestPacedClientWaitsForAWholeFrame(t *testing.T) {
	client, reads := pacedPeer(t, 300*time.Millisecond)
	client.enqueue([]byte("erase"), false)
	time.Sleep(4 * time.Millisecond)
	client.enqueue([]byte("+redraw"), false)
	if got := readWithin(t, reads, 200*time.Millisecond); got != "erase+redraw" {
		t.Fatalf("frame = %q, want both halves together", got)
	}
}

func TestPacingNeverDelaysWhatSomeoneWaitsFor(t *testing.T) {
	const pace = time.Minute
	for name, release := range map[string]func(*attachClient){
		"query": func(c *attachClient) {
			c.enqueueWrite([]byte("Q"), true, "w1", 1, nil)
		},
		"awaited write": func(c *attachClient) { c.enqueue([]byte("Q"), true) },
		"user input": func(c *attachClient) {
			c.enqueueInputActions([]attachInputAction{{userInput: true, data: []byte("x")}})
		},
		"live again": func(c *attachClient) { c.setPace(0) },
		"full batch": func(c *attachClient) {
			c.enqueue([]byte(strings.Repeat("z", attachPaceFlushBytes)), false)
		},
	} {
		t.Run(name, func(t *testing.T) {
			client, reads := pacedPeer(t, pace)
			client.enqueue([]byte("lead"), false)
			readWithin(t, reads, time.Second)
			client.enqueue([]byte("held"), false)
			expectQuiet(t, reads, 80*time.Millisecond)
			release(client)
			if got := readWithin(t, reads, time.Second); !strings.HasPrefix(got, "held") {
				t.Fatalf("released %q, want the held output first", got)
			}
		})
	}
}

// refreshReader returns the control updates server sends to an app.
func refreshReader(t *testing.T, server *muxServer) (*controlClient, chan string) {
	t.Helper()
	near, far := net.Pipe()
	control := newControlClient(near)
	t.Cleanup(func() {
		_ = near.Close()
		_ = far.Close()
	})
	reads := make(chan string, 64)
	go func() {
		lines := bufio.NewScanner(far)
		for lines.Scan() {
			reads <- lines.Text()
		}
	}()
	server.mu.Lock()
	server.controls[control] = struct{}{}
	server.mu.Unlock()
	return control, reads
}

func TestWindowRefreshesWaitUntilTheAppShowsTheWindow(t *testing.T) {
	server, _, _, _ := newVisibilityTestServer(t)
	control, reads := refreshReader(t, server)
	report := func(away, titlesHidden bool) {
		server.mu.Lock()
		server.setClientRefreshesLocked(control, away, titlesHidden)
		server.mu.Unlock()
	}
	refresh := func(index int) {
		server.mu.Lock()
		server.broadcastWindowRefreshLocked(server.windows[index])
		server.mu.Unlock()
	}
	expectUpdate := func(id string) {
		t.Helper()
		got := readWithin(t, reads, time.Second)
		if !strings.Contains(got, `"window_updated"`) || !strings.Contains(got, `"`+id+`"`) {
			t.Fatalf("update = %q, want one of %s", got, id)
		}
	}
	server.mu.Lock()
	active, other := server.windows[0].id, server.windows[1].id
	server.activeID = active
	server.mu.Unlock()
	refresh(1)
	expectUpdate(other)

	// Only the active window's title is on screen.
	report(false, true)
	refresh(0)
	expectUpdate(active)
	refresh(1)
	refresh(1)
	expectQuiet(t, reads, 100*time.Millisecond)

	// Off screen, neither is, and coming back shows the active one first.
	report(true, true)
	refresh(0)
	expectQuiet(t, reads, 100*time.Millisecond)
	report(false, true)
	expectUpdate(active)
	expectQuiet(t, reads, 100*time.Millisecond)

	// Opening the list of windows shows the rest.
	report(false, false)
	expectUpdate(other)
	expectQuiet(t, reads, 100*time.Millisecond)
	refresh(1)
	expectUpdate(other)
}

func TestLatestActivityOfABusySpellIsSent(t *testing.T) {
	server, _, _, _ := newVisibilityTestServer(t)
	_, reads := refreshReader(t, server)
	server.mu.Lock()
	window := server.windows[1]
	server.scheduleActivityUpdateLocked(window, 50*time.Millisecond)
	server.scheduleActivityUpdateLocked(window, 50*time.Millisecond)
	server.mu.Unlock()
	readWithin(t, reads, time.Second)
	expectQuiet(t, reads, 150*time.Millisecond)

	// Another update that carries it makes the scheduled one unnecessary.
	server.mu.Lock()
	server.scheduleActivityUpdateLocked(window, 50*time.Millisecond)
	window.activityUnsent = false
	server.mu.Unlock()
	expectQuiet(t, reads, 150*time.Millisecond)
}

// Agents retitle their window many times a second. Each title goes out once,
// and leaves nothing behind that is sent again later.
func TestTitleUpdatesAreNotRepeated(t *testing.T) {
	server, _, _, _ := newVisibilityTestServer(t)
	_, reads := refreshReader(t, server)
	server.mu.Lock()
	window := server.windows[1]
	for range 20 {
		server.scheduleActivityUpdateLocked(window, 20*time.Millisecond)
		window.activityUnsent = false
		window.lastBroadcast = time.Now()
	}
	// The spinner's next frame, before the first of those was due.
	server.scheduleActivityUpdateLocked(window, 20*time.Millisecond)
	server.mu.Unlock()
	expectQuiet(t, reads, 150*time.Millisecond)
}

func TestShortPaceKeepsAnimationsMoving(t *testing.T) {
	now := time.Now()
	for pace, stretched := range map[time.Duration]bool{
		150 * time.Millisecond: false,
		attachPaceAnimationMin: true,
	} {
		p := attachPace{interval: pace, lastWriteAt: now, lastEnqueueAt: now}
		p.screen.animates = true
		if got := p.waitLocked(1, now) > pace; got != stretched {
			t.Errorf("animation at a pace of %v waits longer = %v, want %v", pace, got, stretched)
		}
	}
}
