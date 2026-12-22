package main

import (
	"fmt"
	"net"
	"strconv"
	"strings"
	"testing"
	"time"
)

func pacedRowsOf(frames ...string) []pacedRow {
	screen := newTerminalScreen(60, 12)
	for _, frame := range frames {
		screen.Write([]byte(frame))
	}
	return screen.pacedRows()
}

func TestPacedRowsTellAnimationFromNews(t *testing.T) {
	status := func(glyph string, seconds int, tokens string) string {
		return fmt.Sprintf("\x1b[H● Reading main.go\r\n\r\n\x1b[2K%s Cogitating… (%ds · ↓ %s tokens)\r\n> ", glyph, seconds, tokens)
	}
	base := status("✻", 9, "980")
	for name, test := range map[string]struct {
		after string
		want  bool
	}{
		"spinner and counters": {status("✽", 10, "991"), true},
		"colors only":          {"\x1b[H\x1b[38;5;200m● Reading main.go", true},
		"cursor only":          {"\x1b[5;5H", true},
		"another verb":         {strings.Replace(status("✽", 10, "991"), "Cogitating", "Writing", 1), false},
		"new text":             {"\x1b[8;1HDone", false},
		"typed character":      {"x", false},
		"scrolled":             {"\x1b[S", false},
	} {
		if got := pacedRowsAnimate(pacedRowsOf(base), pacedRowsOf(base, test.after)); got != test.want {
			t.Errorf("%s: animation = %v, want %v", name, got, test.want)
		}
	}
	// A table of numbers that all change is what the user is reading.
	table := func(start int) string {
		var out strings.Builder
		out.WriteString("\x1b[H")
		for i := range 10 {
			fmt.Fprintf(&out, "worker %d\r\n", start+i)
		}
		return out.String()
	}
	if pacedRowsAnimate(pacedRowsOf(table(10)), pacedRowsOf(table(20))) {
		t.Error("a refreshed table counted as an animation")
	}
	if pacedRowsAnimate(nil, pacedRowsOf(base)) {
		t.Error("an unknown screen counted as an animation")
	}
}

func TestPacedClientHearsLessOfASpinner(t *testing.T) {
	server := newMuxServer("test")
	t.Cleanup(server.close)
	window := &muxWindow{id: "@1", name: "agent", screenWidth: 60, screenHeight: 12}
	server.windows = []*muxWindow{window}
	server.activeID = window.id
	client, reads := pacedPeer(t, attachPaceAnimationMin)
	server.attachClients = map[net.Conn]*attachClient{client.conn: client}
	server.attachConn = client.conn
	output := func(data string) { server.handleWindowOutput(window.id, []byte(data)) }

	output("\x1b[H✻ Thinking… (1s)")
	readWithin(t, reads, time.Second)
	output("\x1b[H✽ Thinking… (2s)")
	output("\x1b[H✶ Thinking… (3s)")
	expectQuiet(t, reads, attachPaceAnimationMin+200*time.Millisecond)

	// News goes out at the normal pace and takes the held redraws along.
	output("\x1b[2;1HFound it")
	if got := readWithin(t, reads, 300*time.Millisecond); !strings.Contains(got, "(2s)") || !strings.HasSuffix(got, "Found it") {
		t.Fatalf("batch = %q", got)
	}

	output("\x1b[H✻ Thinking… (4s)")
	expectQuiet(t, reads, 250*time.Millisecond)
	output("\a")
	if got := readWithin(t, reads, 100*time.Millisecond); !strings.HasSuffix(got, "\a") {
		t.Fatalf("bell = %q", got)
	}
}

func TestPacingNeverDelaysAnImage(t *testing.T) {
	const image = "\x1b_Ga=t,i=7,f=100;aGVsbG8=\x1b\\"
	for split := range len(image) {
		t.Run(strconv.Itoa(split), func(t *testing.T) {
			t.Parallel()
			server := newMuxServer("test")
			t.Cleanup(server.close)
			window := &muxWindow{id: "@1", name: "agent", screenWidth: 60, screenHeight: 12}
			server.windows = []*muxWindow{window}
			server.activeID = window.id
			client, reads := pacedPeer(t, time.Minute)
			server.attachClients = map[net.Conn]*attachClient{client.conn: client}
			server.attachConn = client.conn
			output := func(data string) { server.handleWindowOutput(window.id, []byte(data)) }

			output("lead")
			readWithin(t, reads, time.Second)
			output("held" + image[:split])
			// The parts can be further apart than what follows a release may be.
			time.Sleep(attachPaceUrgentTail + 50*time.Millisecond)
			output(image[split:])
			for got := ""; got != "held"+image; {
				got += readWithin(t, reads, time.Second)
			}
			output("later")
			time.Sleep(attachPaceUrgentTail + 50*time.Millisecond)
			readAll(reads)
			output("held again")
			expectQuiet(t, reads, 100*time.Millisecond)
		})
	}
}

func readAll(reads chan string) {
	for len(reads) > 0 {
		<-reads
	}
}
