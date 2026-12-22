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
	client, reads := pacedPeer(t, 400*time.Millisecond)
	client.enqueue([]byte("first"), false)
	if got := readWithin(t, reads, 200*time.Millisecond); got != "first" {
		t.Fatalf("leading output = %q", got)
	}
	for range 20 {
		client.enqueue([]byte("."), false)
		time.Sleep(5 * time.Millisecond)
	}
	expectQuiet(t, reads, 150*time.Millisecond)
	if got := readWithin(t, reads, time.Second); got != strings.Repeat(".", 20) {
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

func TestSteadyTitleIgnoresSpinnerFrames(t *testing.T) {
	for _, pair := range [][2]string{
		{"⠋ Run tests", "⠙ Run tests"}, {"◐ Sleep 30", "◑ Sleep 30"},
	} {
		if steadyTitle(pair[0]) != steadyTitle(pair[1]) {
			t.Errorf("%q and %q should match", pair[0], pair[1])
		}
	}
	for _, pair := range [][2]string{
		{"◐ Sleep 30", "✳ Sleep 30"}, {"⠋ one", "⠋ two"}, {"plain", "⠋ plain"},
	} {
		if steadyTitle(pair[0]) == steadyTitle(pair[1]) {
			t.Errorf("%q and %q should differ", pair[0], pair[1])
		}
	}
}

func TestRefreshesOfAWindowWaitForAClientNobodyTouches(t *testing.T) {
	server, _, _, _ := newVisibilityTestServer(t)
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
	pace := func(interval time.Duration) {
		server.mu.Lock()
		server.setClientPaceLocked("phone", interval, control)
		server.mu.Unlock()
	}
	refresh := func(activityOnly bool) {
		server.mu.Lock()
		server.broadcastWindowRefreshLocked(server.windows[1], activityOnly)
		server.mu.Unlock()
	}
	refresh(true)
	readWithin(t, reads, time.Second)

	// Left alone: titles still arrive, activity waits for the next tick.
	pace(controlActivitySlowPace)
	refresh(false)
	readWithin(t, reads, time.Second)
	refresh(true)
	server.mu.Lock()
	scheduled := control.activityScheduled
	server.mu.Unlock()
	if !scheduled {
		t.Fatal("held activity was not scheduled")
	}

	// In the background nothing arrives, not even what was due.
	pace(controlActivityQuietPace)
	refresh(true)
	refresh(false)
	expectQuiet(t, reads, 100*time.Millisecond)
	pace(0)
	if got := readWithin(t, reads, time.Second); !strings.Contains(got, `"window_updated"`) || !strings.Contains(got, `"@2"`) {
		t.Fatalf("update on return = %q", got)
	}
	expectQuiet(t, reads, 100*time.Millisecond)
}
