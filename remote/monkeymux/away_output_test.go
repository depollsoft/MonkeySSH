package main

import (
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"
)

const awayTestPace = 2 * time.Minute

// awayLab is a server whose window two apps show: one on a desk that gets
// every byte at once, and a phone whose app is in the background.
type awayLab struct {
	t             *testing.T
	server        *muxServer
	window        *muxWindow
	desk, phone   *recordingConn
	phoneClient   *attachClient
	width, height int
}

func newAwayLab(t *testing.T, width, height int) *awayLab {
	t.Helper()
	lab := &awayLab{t: t, server: newMuxServerWithSize("test", width, height), desk: &recordingConn{}, phone: &recordingConn{}, width: width, height: height}
	t.Cleanup(lab.server.close)
	lab.window = &muxWindow{id: "@1", name: "agent", pty: &recordingPty{}, screenWidth: width, screenHeight: height, lastActivity: time.Now()}
	lab.server.windows = []*muxWindow{lab.window}
	lab.server.activeID = lab.window.id
	lab.phoneClient = registerTestAttachClient(t, lab.server, lab.phone, "phone", width, height)
	desk := registerTestAttachClient(t, lab.server, lab.desk, "desk", width, height)
	lab.server.mu.Lock()
	lab.phoneClient.clipViewport, desk.clipViewport = true, true
	lab.server.mu.Unlock()
	lab.phoneClient.setPace(awayTestPace)
	return lab
}

// output is one read of what the window's program wrote.
func (l *awayLab) output(data string) {
	l.server.handleWindowOutput(l.window.id, []byte(data))
}

func (l *awayLab) queued() int {
	l.phoneClient.queueMu.Lock()
	defer l.phoneClient.queueMu.Unlock()
	return l.phoneClient.queuedBytes
}

// settle waits until both apps have what was released to them.
func (l *awayLab) settle() {
	l.t.Helper()
	clients := l.server.attachClientsSnapshotLocked()
	deadline := time.Now().Add(testHangGuard)
	for _, client := range clients {
		for {
			client.queueMu.Lock()
			left := client.queuedBytes
			client.queueMu.Unlock()
			if left == 0 {
				break
			}
			if time.Now().After(deadline) {
				l.t.Fatalf("%d bytes left in the queue of %s", left, client.id)
			}
			time.Sleep(time.Millisecond)
		}
	}
}

func (l *awayLab) resize(width, height int) {
	l.server.mu.Lock()
	defer l.server.mu.Unlock()
	l.server.enqueueAttachViewportResizeLocked(width, height)
	l.window.screenWidth, l.window.screenHeight = width, height
}

// comeBack shows the phone's terminal again and compares it with the desk's.
// It returns how much each received.
func (l *awayLab) comeBack() (phone, desk int) {
	l.t.Helper()
	l.phoneClient.setPace(0)
	l.settle()
	got, want := l.phone.String(), l.desk.String()
	if difference := screenDifference(appScreen(got, l.width, l.height), appScreen(want, l.width, l.height)); difference != "" {
		l.t.Fatalf("the phone's terminal differs: %s", difference)
	}
	if a, b := lastTitles(got), lastTitles(want); a != b {
		l.t.Fatalf("the phone's titles are %q, want %q", a, b)
	}
	return len(got), len(want)
}

var titleSequence = regexp.MustCompile("\x1b\\]([012]);([^\x07\x1b]*)(?:\x07|\x1b\\\\)")

// lastTitles reads the title and the icon name from the output itself, for the
// screen model is what puts them into a catch-up.
func lastTitles(output string) (names [2]string) {
	for _, m := range titleSequence.FindAllStringSubmatch(output, -1) {
		if m[1] != "1" {
			names[0] = m[2]
		}
		if m[1] != "2" {
			names[1] = m[2]
		}
	}
	return names
}

var viewportResize = regexp.MustCompile("\x1b\\[\\?8;([0-9]+);([0-9]+)t")

// appScreen is an app's terminal after output, with the whole scrollback.
func appScreen(output string, width, height int) *terminalScreen {
	screen := newTerminalScreen(width, height)
	screen.scrollback.lineLimit, screen.scrollback.byteLimit = 1<<30, 1<<40
	for output != "" {
		at := viewportResize.FindStringSubmatchIndex(output)
		if at == nil {
			screen.Write([]byte(output))
			break
		}
		screen.Write([]byte(output[:at[0]]))
		rows, _ := strconv.Atoi(output[at[2]:at[3]])
		columns, _ := strconv.Atoi(output[at[4]:at[5]])
		screen.Resize(columns, rows)
		output = output[at[1]:]
	}
	return screen
}

// inlineFrame is one redraw of an agent that lives on the main screen: it goes
// up over its status and input box, prints news above them and draws them again.
func inlineFrame(tick int, news string) string {
	var b strings.Builder
	b.WriteString("\x1b[?2026h\x1b[?25l")
	if tick > 0 {
		b.WriteString("\r\x1b[5A")
	}
	b.WriteString(news)
	glyph := []string{"✻", "✽", "✶", "✳", "✢"}[tick%5]
	fmt.Fprintf(&b, "\x1b[38;2;215;119;87m%s Cogitating… \x1b[2m(%ds · ↓ %d tokens)\x1b[0m\x1b[K\r\n", glyph, tick/10, tick*7)
	b.WriteString("\x1b[2m" + strings.Repeat("─", 60) + "\x1b[0m\r\n> \x1b[K\r\n\x1b[2m" + strings.Repeat("─", 60) + "\x1b[0m\r\n")
	fmt.Fprintf(&b, "  \x1b[36m? for shortcuts\x1b[0m   %d%% left\x1b[K\r\n", 100-tick%50)
	fmt.Fprintf(&b, "\x1b]0;%s Session store\x07\x1b[?25h\x1b[?2026l", glyph)
	return b.String()
}

func TestAwayOutputEndsOnTheSameScreen(t *testing.T) {
	inline := func(frames, every int, news func(line int) string) func(*awayLab) {
		return func(l *awayLab) {
			for tick := range frames {
				text := ""
				if tick%every == 0 {
					text = news(tick/every) + "\x1b[K\r\n"
				}
				l.output(inlineFrame(tick, text))
			}
		}
	}
	plain := func(line int) string { return fmt.Sprintf("● step %d reads store/shard_%d.go", line, line%7) }
	for name, test := range map[string]struct {
		run func(*awayLab)
		// gain is how many times less the phone has to receive.
		gain int
	}{
		"full-screen agent": {gain: 10, run: func(l *awayLab) {
			l.output("\x1b[?1049h\x1b[H\x1b[2J")
			for tick := range 12000 {
				l.output(fmt.Sprintf("\x1b[?2026h\x1b[%d;3H\x1b[3%dmtool %d\x1b[0m\x1b[K\x1b[20;1H\x1b[1mWorking %ds\x1b[0m%s\x1b[?2026l",
					2+tick%15, tick%8, tick, tick/10, strings.Repeat("·", tick%30)+"\x1b[K"))
			}
		}},
		"inline agent": {gain: 15, run: inline(3000, 40, plain)},
		"reads that end inside a sequence": {gain: 15, run: func(l *awayLab) {
			for tick := range 3000 {
				frame := inlineFrame(tick, "")
				cut := strings.Index(frame, "\x1b[38;2;") + len("\x1b[38;2;")
				l.output(frame[:cut])
				l.output(frame[cut:])
			}
		}},
		// Far more than the model keeps, and all of it can be scrolled back to.
		"5,000 lines during a long absence": {gain: 17, run: inline(10000, 2, plain)},
		"agent with wide characters": {gain: 10, run: inline(2000, 30, func(line int) string {
			return strings.Repeat("設定 👩\u200d👩\u200d👧 e\u0301 🇫🇷 ", 1+line%9)
		})},
		"agent that starts over": {gain: 10, run: inline(2000, 30, func(line int) string {
			if line%10 == 9 {
				return "\x1b[2J\x1b[3J\x1b[H"
			}
			return plain(line)
		})},
		"agent with links": {gain: 4, run: inline(3000, 100, func(line int) string {
			return fmt.Sprintf("see \x1b]8;;https://example.com/%d\x07note %d\x1b]8;;\x07", line, line)
		})},
		"agent that shows an image": {gain: 1, run: inline(2000, 200, func(line int) string {
			return fmt.Sprintf("\x1b_Ga=T,i=%d,f=100,c=4,r=2;aGVsbG8=\x1b\\", line+1)
		})},
		"resized meanwhile": {gain: 8, run: func(l *awayLab) {
			inline(1000, 20, plain)(l)
			l.resize(61, 30)
			inline(1000, 20, func(line int) string { return strings.Repeat(plain(line)+" ", 3) })(l)
			l.resize(100, 40)
			inline(1000, 20, plain)(l)
		}},
		"seq": {gain: 1, run: func(l *awayLab) {
			for start := 0; start < 20000; start += 500 {
				var b strings.Builder
				for i := range 500 {
					fmt.Fprintf(&b, "%d\r\n", start+i)
				}
				l.output(b.String())
			}
		}},
		"build log": {gain: 1, run: func(l *awayLab) {
			for i := range 4000 {
				l.output(fmt.Sprintf("\x1b[32m[%d/4000]\x1b[0m compiling \x1b[1mpackage/%d\x1b[0m%s\r\n", i, i%97, strings.Repeat(" -flag", i%20)))
			}
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			lab := newAwayLab(t, 100, 40)
			test.run(lab)
			phone, desk := lab.comeBack()
			t.Logf("%d bytes instead of %d", phone, desk)
			if phone*test.gain > desk {
				t.Fatalf("the phone received %d of %d bytes, want %d times less", phone, desk, test.gain)
			}
		})
	}
}

func TestAwayOutputOfAnyProgram(t *testing.T) {
	saved := 0
	for seed := range uint64(catchUpStreams(t, 60)) {
		stream := &terminalStream{Rand: rand.New(rand.NewPCG(seed, 2)), width: 60, height: 20, unsafe: []int{0, 2, 20}[seed%3]}
		lab := newAwayLab(t, stream.width, stream.height)
		// Not over the first 32 KB, so the shortest streams count too.
		for piece := range 1200 {
			output := stream.piece()
			for strings.Contains(output, "\x1b[6n") || strings.Contains(output, "\x1b[c") {
				output = stream.piece()
			}
			for output != "" {
				n := min(len(output), 1+stream.IntN(1500))
				lab.output(output[:n])
				output = output[n:]
			}
			switch {
			case piece%200 == 199:
				// The first key after a return, or one typed on another device.
				lab.phoneClient.noteUserInput()
			case piece%333 == 332:
				stream.width = 40 + stream.IntN(50)
				lab.resize(stream.width, stream.height)
			case piece%500 == 499:
				lab.phoneClient.setPace(0)
				lab.phoneClient.setPace(awayTestPace)
			}
		}
		phone, desk := lab.comeBack()
		saved += desk - phone
		if phone > desk {
			t.Errorf("seed %d: the phone received %d bytes, more than the %d there were", seed, phone, desk)
		}
	}
	t.Logf("%d bytes saved", saved)
	if saved <= 0 {
		t.Fatal("nothing was shortened")
	}
}

func TestShortAbsenceSendsWhatThereWas(t *testing.T) {
	lab := newAwayLab(t, 100, 40)
	for tick := 0; lab.desk.length() < awayOutputMinBytes-2048; tick++ {
		lab.output(inlineFrame(tick, ""))
		lab.settleDesk()
	}
	lab.phoneClient.setPace(0)
	lab.settle()
	if lab.phone.String() != lab.desk.String() {
		t.Fatal("a queue smaller than a replay was changed")
	}
}

func (c *recordingConn) length() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.Len()
}

func (l *awayLab) settleDesk() {
	l.server.mu.Lock()
	desk := l.server.attachClients[l.desk]
	l.server.mu.Unlock()
	for {
		desk.queueMu.Lock()
		left := desk.queuedBytes
		desk.queueMu.Unlock()
		if left == 0 {
			return
		}
		time.Sleep(50 * time.Microsecond)
	}
}

// Whatever does more than draw reaches the phone, once and in order.
func TestAwayOutputKeepsWhatIsNotDrawing(t *testing.T) {
	lab := newAwayLab(t, 100, 40)
	var want []string
	tokens := regexp.MustCompile("\x1b\\](?:7777;|7501;state=)[0-9]+\x07|\x1b\\[\\?[0-9]+[hl]|\x1b\\]52;c;[^\x07]*\x07|\x1b\\]9;[^\x07]*\x07")
	drawing := regexp.MustCompile("\\?(25|2026|9002)[hl]")
	for tick := range 4000 {
		news := ""
		if tick%150 == 0 {
			news = []string{
				fmt.Sprintf("\x1b]7501;state=%d\x07", tick), "\x1b[?1000h", "\x1b[?2004h", "\x1b]52;c;aGk=\x07",
				fmt.Sprintf("\x1b]9;note %d\x07", tick), "\x1b[?1000l", "\x1b[?1h",
			}[tick/150%7]
			want = append(want, news)
		}
		lab.output(inlineFrame(tick, news))
		if strings.HasPrefix(news, "\x1b]52") || strings.HasPrefix(news, "\x1b]9;") {
			// Output flows freely for a moment after one of these.
			time.Sleep(attachPaceUrgentTail + 20*time.Millisecond)
		}
		if tick%700 == 699 {
			// The server's own, which no window printed.
			message := fmt.Sprintf("\x1b]7777;%d\x07", 10000+tick)
			want = append(want, message)
			for _, client := range lab.server.attachClientsSnapshotLocked() {
				client.enqueue([]byte(message), false)
			}
		}
	}
	if phone, desk := lab.comeBack(); phone*2 > desk {
		t.Errorf("the phone received %d of %d bytes", phone, desk)
	}
	var got []string
	for _, token := range tokens.FindAllString(lab.phone.String(), -1) {
		if !drawing.MatchString(token) {
			got = append(got, token)
		}
	}
	if fmt.Sprintf("%q", got) != fmt.Sprintf("%q", want) {
		t.Fatalf("the phone received\n%q, want\n%q", got, want)
	}
}

func TestAwayOutputKeepsAnotherWindowsReplay(t *testing.T) {
	lab := newAwayLab(t, 100, 40)
	other := &muxWindow{id: "@2", index: 1, name: "shell", pty: &recordingPty{}, screenWidth: 100, screenHeight: 40, lastActivity: time.Now()}
	lab.server.mu.Lock()
	lab.server.windows = append(lab.server.windows, other)
	lab.server.mu.Unlock()
	draw := func(id string, from int) {
		for tick := range 1500 {
			lab.server.handleWindowOutput(id, []byte(inlineFrame(from+tick, "")))
		}
	}
	draw("@1", 0)
	if err := lab.server.selectWindow("@2"); err != nil {
		t.Fatal(err)
	}
	draw("@2", 0)
	lab.server.handleWindowOutput("@2", []byte("second window\r\n"))
	draw("@1", 1500)
	if err := lab.server.selectWindow("@1"); err != nil {
		t.Fatal(err)
	}
	draw("@1", 3000)
	phone, desk := lab.comeBack()
	if phone*8 > desk {
		t.Fatalf("the phone received %d of %d bytes", phone, desk)
	}
}

// A phone that suspends the app stops reading. What waits for it must not
// grow with the time it is away.
func TestSuspendedPhoneKeepsASmallQueue(t *testing.T) {
	lab := newAwayLab(t, 100, 40)
	near, far := net.Pipe()
	t.Cleanup(func() { _ = far.Close() })
	lab.server.mu.Lock()
	delete(lab.server.attachClients, lab.phone)
	lab.server.mu.Unlock()
	lab.phoneClient.close()
	// Nobody reads from the other end.
	lab.phoneClient = registerTestAttachClient(t, lab.server, near, "phone", 100, 40)
	t.Cleanup(lab.phoneClient.close)
	lab.phoneClient.setPace(awayTestPace)
	largest := 0
	for tick := range 20000 {
		news := ""
		if tick%50 == 0 {
			news = fmt.Sprintf("● step %d\x1b[K\r\n", tick/50)
		}
		lab.output(inlineFrame(tick, news))
		largest = max(largest, lab.queued())
	}
	t.Logf("at most %d bytes queued", largest)
	if largest > 2*awayOutputMinBytes {
		t.Fatalf("%d bytes waited for a phone that does not read", largest)
	}
}

// A connection may end between output being queued and being shortened.
func TestClosedClientIsNotShortened(t *testing.T) {
	lab := newAwayLab(t, 100, 40)
	for tick := range 800 {
		lab.output(inlineFrame(tick, ""))
	}
	lab.phoneClient.queueMu.Lock()
	from := lab.phoneClient.pace.stretch.from
	lab.phoneClient.queueMu.Unlock()
	if from == 0 {
		t.Fatal("nothing was queued before the stretch")
	}
	lab.phoneClient.close()
	lab.phoneClient.failQueuedWrites(io.ErrClosedPipe)
	lab.server.mu.Lock()
	defer lab.server.mu.Unlock()
	if lab.server.attachClients[lab.phone] != lab.phoneClient {
		t.Fatal("the server has let go of the client")
	}
	lab.server.shortenAwayOutputLocked(lab.window, 100)
	if lab.server.keepsAwayOutput {
		t.Error("shortening the output of a closed client failed")
	}
}

// A mistake in this code costs the redraws it would have saved, no more.
func TestShorteningThatFailsIsSwitchedOff(t *testing.T) {
	for name, fail := range map[string]func(*awayLab){
		"a panic": func(l *awayLab) { l.phoneClient.pace.stretch.mark.shown = nil },
		"a wrong painting": func(l *awayLab) {
			// A line that does not fit takes two.
			lines := &l.window.screen.scrollback
			lines.at(lines.len() - 1).text = []byte(strings.Repeat("x", l.width+1))
		},
	} {
		t.Run(name, func(t *testing.T) {
			lab := newAwayLab(t, 100, 40)
			frame := func(tick int) string { return inlineFrame(tick, fmt.Sprintf("line %d\x1b[K\r\n", tick)) }
			for tick := range 800 {
				lab.output(frame(tick))
			}
			lab.server.mu.Lock()
			lab.phoneClient.queueMu.Lock()
			if scrolled := lab.window.screen.ScrolledSince(lab.phoneClient.pace.stretch.mark); scrolled == 0 || lab.server.keepsAwayOutput {
				t.Errorf("%d lines scrolled off, shortening is off: %v", scrolled, lab.server.keepsAwayOutput)
			}
			fail(lab)
			lab.phoneClient.queueMu.Unlock()
			lab.server.mu.Unlock()
			for tick := range 800 {
				lab.output(frame(800 + tick))
			}
			if !lab.server.keepsAwayOutput {
				t.Error("the server goes on shortening output")
			}
			phone, desk := lab.comeBack()
			if phone*10 < desk*4 {
				t.Errorf("the phone received %d of %d bytes, though nothing was shortened after half of them", phone, desk)
			}
		})
	}
}

func TestAwayOutputCanBeLeftAlone(t *testing.T) {
	t.Setenv(awayOutputDisableEnv, "0")
	lab := newAwayLab(t, 100, 40)
	for tick := range 800 {
		lab.output(inlineFrame(tick, ""))
	}
	lab.phoneClient.setPace(0)
	lab.settle()
	if lab.phone.String() != lab.desk.String() {
		t.Fatal("output was changed though the server was told not to")
	}
}

// A device that shows the terminal, or a preview of it, gets every redraw.
func TestVisibleTerminalIsNotShortened(t *testing.T) {
	for _, pace := range []time.Duration{0, 150 * time.Millisecond, attachPaceAnimationMin} {
		lab := newAwayLab(t, 100, 40)
		lab.phoneClient.setPace(pace)
		for tick := range 800 {
			lab.output(inlineFrame(tick, ""))
		}
		lab.phoneClient.setPace(0)
		lab.settle()
		if lab.phone.String() != lab.desk.String() {
			t.Fatalf("output was changed at a pace of %v", pace)
		}
	}
}
