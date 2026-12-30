package main

import (
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"os"
	"reflect"
	"strconv"
	"strings"
	"testing"
)

// catchUpStreams is how many generated streams a randomized test reads. Set
// MONKEYMUX_CATCHUP_STREAMS for a longer run by hand.
func catchUpStreams(t *testing.T, normal int) int {
	t.Helper()
	if value, err := strconv.Atoi(os.Getenv("MONKEYMUX_CATCHUP_STREAMS")); err == nil {
		return value
	}
	return normal
}

// screenDifference names the first thing that a user could see or a program
// could run into that differs between two screens, or "".
func screenDifference(gotScreen, wantScreen *terminalScreen) string {
	link := func(s *terminalScreen, c vtCell) string {
		if c.link == 0 {
			return ""
		}
		return s.links.targets[c.link-1]
	}
	lines := func(s *terminalScreen) (out []vtLine) {
		var decoder vtLineDecoder
		for i := range s.scrollback.len() {
			line := s.scrollback.at(i)
			out = append(out, vtLine{cells: line.decode(&decoder, s.width), wrapped: line.wrapped, prompt: line.prompt})
		}
		return out
	}
	grid := func(g *vtGrid) (out []vtLine) {
		for i, row := range g.rows {
			out = append(out, vtLine{cells: row, wrapped: g.wrapped[i], prompt: g.prompt[i]})
		}
		return out
	}
	compare := func(name string, got, want []vtLine) string {
		if len(got) != len(want) {
			return fmt.Sprintf("%s has %d lines, want %d", name, len(got), len(want))
		}
		for i := range want {
			if got[i].wrapped != want[i].wrapped || got[i].prompt != want[i].prompt {
				return fmt.Sprintf("%s line %d is wrapped %v and prompt %d, want %v and %d",
					name, i, got[i].wrapped, got[i].prompt, want[i].wrapped, want[i].prompt)
			}
			for c := range want[i].cells {
				a, b := got[i].cells[c], want[i].cells[c]
				if a.r != b.r || a.width != b.width || a.sem != b.sem || a.attrs != b.attrs || string(a.comb) != string(b.comb) || link(gotScreen, a) != link(wantScreen, b) {
					return fmt.Sprintf("%s line %d column %d is %+v in link %q, want %+v in link %q\n got %q\nwant %q",
						name, i, c, a, link(gotScreen, a), b, link(wantScreen, b), vtRowText(got[i].cells), vtRowText(want[i].cells))
				}
			}
		}
		return ""
	}
	if d := compare("scrollback", lines(gotScreen), lines(wantScreen)); d != "" {
		return d
	}
	if d := compare("main screen", grid(&gotScreen.main), grid(&wantScreen.main)); d != "" {
		return d
	}
	if d := compare("alternate screen", grid(&gotScreen.alt), grid(&wantScreen.alt)); d != "" {
		return d
	}
	type state struct {
		Row, Col                 int
		PendingWrap, Alt         bool
		Attrs                    vtAttrs
		SavedMain, SavedAlt      vtSavedCursor
		Top, Bottom              int
		Origin, Autowrap, Insert bool
		G0, G1, Shift, Cluster   bool
		Tabs                     []bool
		Title, Icon              string
		Cursor                   byte
		Sync, Link               bool
		Scrolled                 int64
		Content                  uint8
		Shell                    vtShellState
		DecoderInString          bool
	}
	of := func(s *terminalScreen) state {
		g := s.grid()
		return state{
			g.cursorRow, g.cursorCol, g.pendingWrap, s.altActive, s.attrs, s.savedMain, s.savedAlt, s.top, s.bottom,
			s.originMode, s.autowrap, s.insertMode, s.g0Graphics, s.g1Graphics, s.shiftOut, s.graphemeCluster,
			s.tabs, string(s.trail.title), string(s.trail.icon), s.trail.cursor, s.trail.syncOpen, s.trail.linkOpen,
			s.trail.pushed - s.trail.clearedAt, s.semantic().content, s.shell, s.decoderInString,
		}
	}
	if a, b := of(gotScreen), of(wantScreen); !reflect.DeepEqual(a, b) {
		return fmt.Sprintf("state is\n%+v, want\n%+v", a, b)
	}
	return ""
}

// terminalStream generates what programs send: frames of agents, full-screen
// programs, plain lines, and sequences a catch-up cannot carry.
type terminalStream struct {
	*rand.Rand
	width, height int
	// unsafe is how often, in 1,000 pieces, a sequence is one that a catch-up
	// cannot carry.
	unsafe int
}

var streamGlyphs = []string{
	"a", "b", "Z", "0", "7", " ", " ", "-", "é", "e\u0301", "\u0301", "漢", "字", "ｗ", "한", "\u1112\u1161\u11ab",
	"👍", "👍🏽", "👩\u200d👩\u200d👧", "🇫🇷", "❤\ufe0f", "☺", "│", "─", "╭", "⠋", "✻", "…", "\u200d", "\u00a0", "न\u094dद",
}

func (s *terminalStream) pick(options ...string) string { return options[s.IntN(len(options))] }

func (s *terminalStream) text(limit int) string {
	var b strings.Builder
	plain := s.IntN(3) > 0
	for range 1 + s.IntN(limit) {
		if plain {
			b.WriteByte(byte(' ' + s.IntN(95)))
		} else {
			b.WriteString(s.pick(streamGlyphs...))
		}
	}
	return b.String()
}

func (s *terminalStream) sgr() string {
	return s.pick("\x1b[0m", "\x1b[m", "\x1b[1;31m", "\x1b[2m", "\x1b[7m", "\x1b[48;5;236m", "\x1b[38;2;215;119;87m",
		"\x1b[4:3;58:5:9m", "\x1b[39;49m", "\x1b[22;24;27m", "\x1b[41m")
}

func (s *terminalStream) barrier() string {
	return s.pick("\x1b[?1000h", "\x1b[?1000l", "\x1b[?1049h", "\x1b[?1049l", "\x1b[?47h", "\x1b[?47l", "\x1b[?7l", "\x1b[?7h",
		"\x1b[?6h", "\x1b[?6l", "\x1b[4h", "\x1b[4l", "\x1b[?2027l", "\x1b[?2027h", "\x1b[>1u", "\x1b[<u", "\x1b[2 q",
		"\x1b[3g", "\x1bH", "\x1bc", "\x1b[!p", "\x1b#8", "\x1b=", "\x1b>", "\x05", "\x07", "\x1b[6n", "\x1b[c", "\x1b[8;5;9t",
		"\x1b]8;;https://example.com\x07", "\x1b]8;;https://example.com/"+strings.Repeat("long", 200)+"\x07", "\x1b]7;file://host/tmp\x07", "\x1b]133;A\x07", "\x1b]133;B\x07",
		"\x1b]133;C\x07", "\x1b]133;D;0\x07", "\x1b]9;4;1;50\x07", "\x1b]52;c;aGk=\x07", "\x1bPq#0\x1b\\", "\x1b_Gi=1;AAAA\x1b\\",
		"\x1b[12\x18", "\x1b[1\x1b[2m", "\xff", "\x9b1m", "\xe6\x20", "\x1b[99m", "\x1b[>4;2m", "\x1b[20h", "\x1b(A")
}

func (s *terminalStream) piece() string {
	if s.IntN(1000) < s.unsafe {
		// Most programs leave a mode again soon.
		return s.barrier() + s.pick("", "\x1b\\\x1b[?7;2027h\x1b[?6l\x1b[4l\x1b]8;;\x07\x1b]133;C\x07")
	}
	n := strconv.Itoa(1 + s.IntN(s.height+1))
	column := strconv.Itoa(1 + s.IntN(s.width+1))
	switch s.IntN(28) {
	case 0, 1, 2, 3:
		// An inline agent draws its block again.
		var b strings.Builder
		up := s.IntN(s.height)
		b.WriteString("\x1b[?2026h\r")
		if up > 0 {
			fmt.Fprintf(&b, "\x1b[%dA", up)
		}
		b.WriteString(s.pick("", "\x1b[J"))
		for range up + s.IntN(2) {
			b.WriteString(s.pick("\x1b[2K", "\x1b[K", "") + s.sgr() + s.text(s.width+2) + s.pick("\r\n", "\x1b[0m\r\n", "\x1b[K\r\n"))
		}
		b.WriteString(s.text(s.width) + "\x1b[?2026l")
		return b.String()
	case 4, 5, 6:
		return s.text(2*s.width+3) + "\r\n"
	case 7:
		return strings.Repeat(s.text(s.width)+"\r\n", 1+s.IntN(2*s.height))
	case 8, 9:
		return "\x1b[" + n + ";" + column + "H" + s.text(s.width)
	case 10:
		return s.sgr()
	case 11:
		return "\x1b[" + s.pick("", "0", "1", "2") + "J"
	case 12:
		return "\x1b[" + s.pick("", "0", "1", "2") + "K"
	case 13:
		return "\x1b[" + n + s.pick("L", "M", "S", "T", "A", "B", "E", "F", "d", "e")
	case 14:
		return "\x1b[" + column + s.pick("@", "P", "X", "C", "D", "G", "`", "a")
	case 15:
		return s.pick("\x1b7", "\x1b8", "\x1b[s", "\x1b[u")
	case 16:
		return s.pick("\x1bD", "\x1bE", "\x1bM", "\n", "\r", "\b", "\t", "\x1b[I", "\x1b[Z")
	case 17:
		// Codex inserts transcript lines above its block this way.
		return "\x1b[1;" + n + "r\x1b[" + n + ";1H\r\n" + s.text(s.width) + "\x1b[r"
	case 18:
		return "\x1b[2;" + n + "r" + s.pick("\x1bM", "\n\n", "\x1b[S", "\x1b[T") + "\x1b[r"
	case 19:
		return "\x1b]" + s.pick("0", "1", "2") + ";" + s.pick("⠋ working", "⠙ working", "idle", "") + s.pick("\x07", "\x1b\\")
	case 20:
		return s.pick("\x1b[?25l", "\x1b[?25h", "\x1b[?2026h", "\x1b[?2026l", "\x1b[?25;2026l")
	case 21:
		return s.pick("\x1b(0", "\x1b)0", "\x0e", "") + s.text(4) + "\x0f\x1b(B\x1b)B"
	case 22:
		if s.IntN(4) == 0 {
			return "\x1b[2J\x1b[3J\x1b[H"
		}
		return "\x1b[H\x1b[2J"
	case 23:
		return "x\x1b[" + column + "b"
	case 24:
		// Text up to the edge leaves a wrap pending.
		return "\r" + strings.Repeat("w", s.width) + s.pick("", "\x1b[m", "\x1b7", "漢", "z")
	case 25, 26:
		return fmt.Sprintf("\x1b[%s;%sH\x1b]8;%s;https://example.com/%d\x07%s\x1b]8;;\x07", n, column,
			s.pick("", "", "id=a", "id="+n), s.IntN(400), s.pick("", s.sgr())+s.text(s.width))
	default:
		return s.text(6)
	}
}

func TestCatchUpEndsWhereTheOutputDoes(t *testing.T) {
	widths, heights := []int{2, 3, 7, 20, 80, 100}, []int{1, 2, 5, 24, 40}
	caughtUp, refused, read, sent := 0, 0, 0, 0
	for seed := range uint64(catchUpStreams(t, 400)) {
		stream := &terminalStream{Rand: rand.New(rand.NewPCG(seed, 1)), unsafe: []int{0, 5, 40, 200}[seed%4]}
		stream.width, stream.height = widths[stream.IntN(len(widths))], heights[stream.IntN(len(heights))]
		program := newTerminalScreen(stream.width, stream.height)
		client := newTerminalScreen(stream.width, stream.height)
		mark := program.Mark()
		var queued []byte
		var since []string
		flush := func() {
			client.Write(queued)
			queued = queued[:0]
		}
		for piece := range 150 {
			output := []byte(stream.piece())
			since = append(since, string(output))
			for len(output) > 0 {
				n := min(len(output), 1+stream.IntN(1+stream.IntN(400)))
				program.Write(output[:n])
				queued = append(queued, output[:n]...)
				output = output[n:]
				if stream.IntN(4) > 0 || !program.Settled() && stream.IntN(20) > 0 {
					continue
				}
				if catchUp, ok := program.CatchUp(mark); ok {
					caughtUp++
					read += len(queued)
					sent += len(catchUp)
					queued = append(queued[:0], catchUp...)
				} else {
					refused++
				}
				flush()
				if difference := screenDifference(client, program); difference != "" {
					t.Fatalf("seed %d, %dx%d, piece %d: %s\nafter %q, marked %v", seed, stream.width, stream.height, piece, difference, since, mark != nil)
				}
				mark, since = program.Mark(), since[:0]
			}
			if stream.IntN(60) == 0 {
				// The client learns the new size between two writes.
				stream.width, stream.height = widths[stream.IntN(len(widths))], heights[stream.IntN(len(heights))]
				program.Resize(stream.width, stream.height)
				if _, ok := program.CatchUp(mark); ok && mark != nil && len(mark.rows) != stream.height {
					t.Fatalf("seed %d: a catch-up crosses a resize", seed)
				}
				flush()
				client.Resize(stream.width, stream.height)
				mark = nil
			}
		}
	}
	t.Logf("%d catch-ups of %d bytes for %d bytes of output, %d refused", caughtUp, sent, read, refused)
	if caughtUp < refused {
		t.Fatalf("only %d of %d cuts had a catch-up", caughtUp, caughtUp+refused)
	}
}

// catchUpParityCase is output that ran on a terminal and the catch-up that
// stands in for it. The app's terminal must end up the same with either:
// monkeymux_catch_up_cases.dart runs the same file.
type catchUpParityCase struct {
	Name    string   `json:"name"`
	Size    [2]int   `json:"size"`
	Before  string   `json:"before"`
	After   string   `json:"after"`
	CatchUp string   `json:"catchUp"`
	Links   [][3]any `json:"links"`
}

func TestCatchUpParityWithClient(t *testing.T) {
	const path = "testdata/catch_up_parity.json"
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var cases []catchUpParityCase
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	for i, c := range cases {
		program, client := newTerminalScreen(c.Size[0], c.Size[1]), newTerminalScreen(c.Size[0], c.Size[1])
		program.Write([]byte(c.Before))
		client.Write([]byte(c.Before))
		mark := program.Mark()
		program.Write([]byte(c.After))
		catchUp, ok := program.CatchUp(mark)
		if !ok {
			t.Fatalf("%s: no catch-up", c.Name)
		}
		client.Write(catchUp)
		if difference := screenDifference(client, program); difference != "" {
			t.Errorf("%s: %s", c.Name, difference)
		}
		if cases[i].CatchUp = string(catchUp); string(catchUp) != c.CatchUp && os.Getenv("MONKEYMUX_UPDATE_TESTDATA") == "" {
			t.Errorf("%s: the catch-up is\n%q, want\n%q\nset MONKEYMUX_UPDATE_TESTDATA to write it", c.Name, catchUp, c.CatchUp)
		}
	}
	if os.Getenv("MONKEYMUX_UPDATE_TESTDATA") != "" {
		data, err := json.MarshalIndent(cases, "", " ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, append(data, '\n'), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

// What a catch-up cannot stand in for ends it, and output is not cut inside
// anything it would have to finish.
func TestCatchUpRefusesWhatItCannotCarry(t *testing.T) {
	const link = "\x1b]8;;https://example.com\x07"
	for name, c := range map[string]struct{ before, after string }{
		"a hyperlink open at the first cut":  {link + "no", "tes\x1b]8;;\x07\x1b[0m"},
		"a hyperlink open at the second cut": {"", link + "notes\x1b[0m"},
		"a hyperlink that scrolls off":       {"", link + "notes\x1b]8;;\x07" + strings.Repeat("\r\n", 30)},
		"a hyperlink that starts above":      {link + strings.Repeat("a", 110) + "\x1b]8;;\x07\x1b[0m", "\x1b[1;1Hnotes\x1b[0m"},
		"an address longer than is kept":     {"", "\x1b]8;;https://example.com/" + strings.Repeat("a", 600) + "\x07notes\x1b]8;;\x07"},
		"a glyph that may go on":             {"", "e"},
		"half a sequence":                    {"", "\x1b[3"},
		"a synchronized block":               {"", "\x1b[?2026h"},
		"a scroll region":                    {"\x1b[2;5r", "x\r"},
		"a bell":                             {"", "\x07"},
		"a mode":                             {"", "\x1b[?1h"},
		"the alternate screen":               {"", "\x1b[?1049h"},
		"a notice":                           {"", "\x1b]9;done\x07"},
		"a clipboard write":                  {"", "\x1b]52;c;aGk=\x07"},
		"a query":                            {"", "\x1b[6n"},
		"a program's state":                  {"", "\x1b]7501;state=done\x1b\\"},
		"an unknown sequence":                {"", "\x1b[5y"},
	} {
		screen := newTerminalScreen(20, 5)
		screen.Write([]byte(c.before))
		mark := screen.Mark()
		screen.Write([]byte(c.after))
		if catchUp, ok := screen.CatchUp(mark); ok {
			t.Errorf("%s is replaced by %q", name, catchUp)
		}
	}
}
