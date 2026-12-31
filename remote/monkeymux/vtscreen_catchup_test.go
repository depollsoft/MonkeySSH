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
			return "none"
		}
		return s.links.target(c.link)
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
		LastPrinted              rune
	}
	of := func(s *terminalScreen) state {
		g := s.grid()
		return state{
			g.cursorRow, g.cursorCol, g.pendingWrap, s.altActive, s.attrs, s.savedMain, s.savedAlt, s.top, s.bottom,
			s.originMode, s.autowrap, s.insertMode, s.g0Graphics, s.g1Graphics, s.shiftOut, s.graphemeCluster,
			s.tabs, string(s.trail.title), string(s.trail.icon), s.trail.cursor, s.trail.syncOpen, s.links.open,
			s.trail.pushed - s.trail.clearedAt, s.semantic().content, s.shell, s.decoderInString, s.lastPrinted,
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

// unknown is what the app's terminal may read in another way than the model.
func (s *terminalStream) unknown() string {
	return s.pick("\x1b[?6h", "\x1b[?5h", "\x1b[?J", "\x1b[20h", "\x1b[53m", "\x1b[6m", "\x1b[38;2;1m", "\x1b[99m", "\x1b(A", "\x1b*0", "\x1b#8",
		"\x1bZ", "\x1b[3g", "\x1bH", "\x1b[8;5;9t", "\x1b[12\x18", "\x1b[1\x1b[2m", "\x1b\x1b[2m", "\x1bPq\x07", "\x1b_Ga=T;AAAA\x1b\\", "\x1b]1337;File=inline=1:aGk=\x07",
		"\xff", "\xc0\xaf", "\x9b1m", "\xe6 ", "\x1c", "\x1b[2r\x1b[?1049h", "\x1b(0\x1b[?47h")
}

func (s *terminalStream) barrier() string {
	return s.pick("\x1b[?1000h", "\x1b[?1000l", "\x1b[?1049h", "\x1b[?1049l", "\x1b[?47h", "\x1b[?47l", "\x1b[?7l", "\x1b[?7h",
		"\x1b[4h", "\x1b[4l", "\x1b[?2027l", "\x1b[?2027h", "\x1b[>1u", "\x1b[<u", "\x1b[2 q",
		"\x1bc", "\x1b[!p", "\x1b=", "\x1b>", "\x05", "\x07", "\x1b[6n", "\x1b[c",
		"\x1b]8;;https://example.com\x07", "\x1b]8;;https://example.com/"+strings.Repeat("long", 200)+"\x07", "\x1b]7;file://host/tmp\x07", "\x1b]133;A\x07", "\x1b]133;B\x07",
		"\x1b]133;C\x07", "\x1b]133;D;0\x07", "\x1b]9;4;1;50\x07", "\x1b]52;c;aGk=\x07", "\x1bPq#0\x1b\\", "\x1b_Gi=1;AAAA\x1b\\",
		"\x1b[?25l\x1bc\x1b[?25l", "\x1b[?25l\x1b[!p", "\x1b[?2026h\x1bc", "\x1b]0;"+strings.Repeat("name", 200)+"\x07\x1b]0;idle\x07", "\x1b[>4;2m")
}

func (s *terminalStream) piece() string {
	if s.IntN(1000) < s.unsafe {
		// Most programs leave a mode again soon.
		undo := s.pick("", "\x1b\\\x1b[?7;2027h\x1b[4l\x1b]8;;\x07\x1b]133;C\x07")
		if s.IntN(8) == 0 {
			return s.unknown() + undo + s.text(9) + s.pick("", "\x1b\\\x1b[r\x1bc")
		}
		return s.barrier() + undo
	}
	n := strconv.Itoa(1 + s.IntN(s.height+1))
	column := strconv.Itoa(1 + s.IntN(s.width+1))
	switch s.IntN(31) {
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
			s.pick("", "", "id=a", "id="+n), s.IntN(400), s.pick("", s.sgr())+
				// The cursor may jump before or in the label.
				s.pick("", "", "\x1b["+strconv.Itoa(1+s.IntN(s.height))+";"+column+"H")+s.text(s.width)+s.pick("", "", "\x1b[C", "\x1b["+column+"G", "\r\n", "\b", "\x1b[A")+s.text(4))
	case 27:
		// A hyperlink that loses its first or its last cells.
		first, text := 1+s.IntN(s.width), strings.Repeat("l", 1+s.IntN(s.width))
		at := func(column int) string { return fmt.Sprintf("\x1b[%s;%dH", n, column) }
		return at(first) + "\x1b]8;;https://example.com/cut\x07" + text + "\x1b]8;;\x07" + at(s.pickInt(first, first+len(text)-1)) +
			s.pick("\x1b[X", "\x1b[K", "\x1b[1K", "\x1b[P", "\x1b[2@", "x", "漢", "\x1b]8;;https://example.com/cut\x07l\x1b]8;;\x07")
	case 28:
		// A repeat of what was printed before it moved on.
		return s.sgr() + s.pick("", "\r", "\x1b[H") + "\x1b[" + column + "b"
	default:
		return s.text(6)
	}
}

func (s *terminalStream) pickInt(options ...int) int { return options[s.IntN(len(options))] }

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
					if !program.Reaches(mark, catchUp) {
						t.Fatalf("seed %d, %dx%d, piece %d: %q fails its check after %q", seed, stream.width, stream.height, piece, catchUp, since)
					}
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
				if _, ok := program.CatchUp(mark); ok && mark != nil && mark.shown.height != stream.height {
					t.Fatalf("seed %d: a catch-up crosses a resize", seed)
				}
				flush()
				client.Resize(stream.width, stream.height)
				mark = nil
			}
		}
	}
	t.Logf("%d catch-ups of %d bytes for %d bytes of output, %d refused", caughtUp, sent, read, refused)
	if 2*caughtUp < refused {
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

// A catch-up is only used once the model has read it and ended on the same
// screen (away_output.go), so that has to notice what is wrong with one.
func TestReachesNoticesAWrongCatchUp(t *testing.T) {
	screen := newTerminalScreen(20, 5)
	screen.Write([]byte("first\r\nsecond\r\nthird\r\n"))
	mark := screen.Mark()
	screen.Write([]byte("\x1b[31mred\x1b[0m line\r\n1\r\n2\r\n3\r\n4\r\n\x1b]8;;https://example.com/a\x07link\x1b]8;;\x07\r\nlast\r\n" +
		"\x1b[2;3H\x1b7\x1b[4;2H\x1b]0;name\x07\x1b[?25l\x1b[1m"))
	catchUp, ok := screen.CatchUp(mark)
	if !ok {
		t.Fatal("no catch-up")
	}
	if !screen.Reaches(mark, catchUp) {
		t.Fatalf("%q does not end on the screen", catchUp)
	}
	for part, wrong := range map[string]string{
		"red":             "rod",
		"last":            "lost",
		"\x1b[0;31m":      "\x1b[0;32m",
		"example.com/a":   "example.com/b",
		"\r\n":            "",
		"\x1b7":           "",
		"\x1b]2;name\x07": "",
		"\x1b[?25l":       "",
		"\x1b[0;1m":       "",
		"\x1b[4;2H":       "\x1b[4;3H",
	} {
		at := strings.LastIndex(string(catchUp), part)
		if at < 0 {
			t.Errorf("%q is not in %q", part, catchUp)
			continue
		}
		if screen.Reaches(mark, []byte(string(catchUp[:at])+wrong+string(catchUp[at+len(part):]))) {
			t.Errorf("%q in place of %q goes unnoticed", wrong, part)
		}
	}
}

// What a barrier changed is known afterwards, so a change back is not lost.
// Nor is a name that the program gave before, for an attach set another one.
func TestCatchUpAfterABarrier(t *testing.T) {
	longName := "\x1b]0;" + strings.Repeat("a", 600) + "\x07"
	for name, c := range map[string]struct{ before, after, want string }{
		"a name longer than is kept": {"\x1b]0;idle\x07" + longName, "\x1b]0;idle\x07", "\x1b]2;idle\x07\x1b]1;idle\x07"},
		"a name that is cleared":     {"\x1b]0;\x07", "\x1b]0;\x07", "\x1b]2;\x07\x1b]1;\x07"},
		"a cursor shown by RIS":      {"\x1b[?25l\x1bc", "\x1b[?25l", "\x1b[?25l"},
		"a cursor shown by DECSTR":   {"\x1b[?25l\x1b[!p", "\x1b[?25l", "\x1b[?25l"},
		"a block ended by RIS":       {"\x1b[?2026h\x1bc", "notes\r", "notes"},
		"an image cleared by RIS":    {"\x1b]1337;File=inline=1:aGVsbG8=\x07\x1bc", "notes\r", "notes"},
	} {
		screen := newTerminalScreen(20, 5)
		screen.Write([]byte(c.before))
		mark := screen.Mark()
		screen.Write([]byte(c.after))
		if catchUp, ok := screen.CatchUp(mark); !ok || !strings.Contains(string(catchUp), c.want) {
			t.Errorf("%s: the catch-up is %q, want one with %q", name, catchUp, c.want)
		}
	}
}

// A repeat (REP) prints what the program printed last, not the catch-up.
func TestCatchUpEndsWithTheLastGlyph(t *testing.T) {
	for _, output := range []string{
		"ab\x1b[1;1Hz\x1b[0m", "\x1b[3;1H漢字\x1b[1;4H\x1b[44m \x1b[0m\x1b[2Hq\r", "\x1b[2;1Hfirst\x1b[1;1H" + strings.Repeat("w", 19) + "e\x1b[0m",
	} {
		program, client := newTerminalScreen(20, 5), newTerminalScreen(20, 5)
		mark := program.Mark()
		program.Write([]byte(output))
		catchUp, ok := program.CatchUp(mark)
		if !ok {
			t.Fatalf("no catch-up for %q", output)
		}
		client.Write(catchUp)
		for _, screen := range []*terminalScreen{program, client} {
			screen.Write([]byte("\x1b[3b"))
		}
		if difference := screenDifference(client, program); difference != "" {
			t.Errorf("after %q and a repeat: %s", output, difference)
		}
	}
	screen := newTerminalScreen(20, 5)
	mark := screen.Mark()
	screen.Write([]byte("a glyph\x1b[1;7H\x1b[X"))
	if catchUp, ok := screen.CatchUp(mark); ok {
		t.Errorf("the glyph printed last is gone, but the output is replaced by %q", catchUp)
	}
}

// The app's terminal may read any of these in another way, or not at all. What
// it set would last, so nothing is replaced before a reset.
func TestCatchUpStopsWhereTheAppMayDiffer(t *testing.T) {
	for _, sequence := range []string{
		"\x1b[53m", "\x1b[6m", "\x1b[38;2;1m", "\x1b[38;5;300m", "\x1b(A", "\x1b*0", "\x1b#8", "\x1bZ", "\x1bN", "\x1bH", "\x1b[3g",
		"\x1b[20h", "\x1b[2l", "\x1b[?3h", "\x1b[?5h", "\x1b[?6h", "\x1b[?1;1999h", "\x1b[?J", "\x1b[1;2;3r", "\x1b[1:2H", "\x1b[5y", "\x1b[4$h", "\x1b[8;5;9t",
		"\x1b[2;4r\x1b[?1049h\x1b[r", "\x1b(0\x1b[?47h\x1b(B", "\x0e\x1b[?47h\x0f",
		"\x1b[1\x1b[m", "\x1b[1\x18", "\x1b\x1b[m", "\x1b[\n1m", "\x1c", "\x1bPq\x07", "\x1bPtmux;\x1b\x1b[m\x1b\\", "\x1b]0;name\x18\x07",
		"\x9b1m", "\x9d0;name\x07", "\xff", "\xe6 ", "\xc0\xaf", "\xed\xa0\x80",
		"\x1b]8;;https://example.com\x07notes\x1b[1K\x1b]8;;\x07", "\x1b]8;;https://example.com\x07\x1bM\x1b]8;;\x07",
		"\x1b]8;;https://example.com\x07\x1b[?1049h\x1b]8;;\x07", "\x1b[4h\x1b]8;;https://example.com\x07notes\x1b]8;;\x07\x1b[4l",
		"\x1b]1337\x07", "\x1b]1337;ClearScrollback\x07", "\U0010eeeex\x1b[m", "\x1b_Ga=T;AAAA\x1b\\", "\x1b]1337;File=inline=1:aGVsbG8=\x07", "\x1b]66;s=2;big\x07", "\x1b]8\x07",
	} {
		screen := newTerminalScreen(20, 5)
		screen.Write([]byte("notes\r\n" + sequence + "\x1b\\\x1b[0m\r\n"))
		if screen.Mark() != nil {
			t.Errorf("output after %q can be replaced", sequence)
		}
		// Only a real resize makes up for a size that the program asked for.
		screen.Resize(20, 6)
		screen.Write([]byte("\x1bc"))
		if screen.Mark() == nil {
			t.Errorf("output cannot be replaced after %q and a reset", sequence)
		}
	}
	screen := newTerminalScreen(20, 5)
	screen.Write([]byte("\x1b[8;5;9t\x1bcnotes at that size\r\n"))
	screen.Resize(20, 6)
	if screen.Mark() != nil {
		t.Error("output after what another size wrapped can be replaced")
	}
}

// What agents, editors and shells send when they start must not end it for
// good. monkeymux_catch_up_cases.dart checks that these leave the screen of the
// app's terminal as it was.
func TestCatchUpGoesOnAfterAProgramStarted(t *testing.T) {
	data, err := os.ReadFile("testdata/catch_up_harmless.json")
	if err != nil {
		t.Fatal(err)
	}
	var harmless []string
	if err := json.Unmarshal(data, &harmless); err != nil {
		t.Fatal(err)
	}
	launch := encodeAgentIdentityMarker(agentIdentity{Tool: "codex", ID: strings.Repeat("a", 36), Source: "assigned"})
	for _, sequence := range append(harmless, launch, "\x1b]1337;"+monkeyMuxPiIdentityOSCPrefix+"e30\x07", "\x1b[?1049h", "\x1b]133;A\x07$ \x1b]133;B\x07ls\x1b]133;C\x07") {
		screen := newTerminalScreen(20, 5)
		screen.Write([]byte(sequence + "\x1b[1;1Hnotes\x1b[0m"))
		if screen.Mark() == nil {
			t.Errorf("output after %q cannot be replaced", sequence)
		}
	}
}

// What a catch-up cannot stand in for ends it, and output is not cut inside
// anything it would have to finish.
func TestCatchUpRefusesWhatItCannotCarry(t *testing.T) {
	const link = "\x1b]8;;https://example.com\x07"
	// The glyph printed last has to stay on the screen, or that is the reason.
	const last = "\x1b[5;9Hz\x1b[0m"
	for name, c := range map[string]struct{ before, after string }{
		"a hyperlink open at the first cut":  {link + "no", "tes\x1b]8;;\x07\x1b[0m"},
		"a hyperlink open at the second cut": {"", link + "notes\x1b[0m"},
		"a hyperlink that scrolls off":       {"", link + "notes\x1b]8;;\x07" + strings.Repeat("\r\n", 30) + last},
		"one that begins in the scrollback":  {"\x1b[5;1H" + link + strings.Repeat("a", 25) + "\x1b]8;;\x07\r\n\n\n\n\x1b[0m", "\x1b[1;1Hnotes" + last},
		"one that ends below its first row":  {"\x1b[5;1H" + link + strings.Repeat("a", 45) + "\x1b]8;;\x07\r\n\n\n\x1b[0m", "\x1b[2;1Hnotes" + last},
		"one longer than the screen":         {"", link + strings.Repeat("a", 150) + "\x1b]8;;\x07" + last},
		"a title longer than is kept":        {"", "\x1b]0;" + strings.Repeat("a", 600) + "\x07"},
		"an address longer than is kept":     {"", "\x1b]8;;https://example.com/" + strings.Repeat("a", 600) + "\x07notes\x1b]8;;\x07" + last},
		"an address before many others":      {"", link + "notes\x1b]8;;\x07" + strings.Repeat("\x1b[2;1H\x1b]8;;https://example.com/2\x07x\x1b]8;;\x07", vtLinksKept) + last},
		"a hyperlink more than were printed": {strings.Repeat(link+"notes\x1b]8;;\x07\r", vtLinksKept) + "\x1b[0m", link + "\x1b]8;;\x07\x1b[1;9Hmore" + last},
		"a row with such an address":         {"\x1b]8;;https://example.com/" + strings.Repeat("a", 600) + "\x07notes\x1b]8;;\x07\x1b[0m", "\x1b[1;9Hmore" + last},
		"a hyperlink on half a glyph":        {"\u2764\x1b[0m", link + "\ufe0f\x1b]8;;\x07" + last},
		"one on half of the last glyph":      {"\x1b[2;1Hnotes\x1b[1;1H漢\x1b[1;2H" + link + "\x1b[C\x1b]8;;\x07\x1b[0m", "\x1b[2;1H\x1b[K"},
		"a glyph that may go on":             {"", "e"},
		"half a sequence":                    {"", "\x1b[3"},
		"a synchronized block":               {"", "\x1b[?2026h"},
		"a hyperlink in a prompt":            {"\r\n\x1b]133;B\x07" + link + strings.Repeat("a", 25) + "\x1b]8;;\x07\x1b]133;C\x07\x1b[0m", "\x1b[1;1Hnotes" + last},
		"a cursor saved behind a prompt":     {"\x1b]133;B\x07" + strings.Repeat("a", 20) + "\x1b]133;C\x07\x1b[0m", "\x1b7" + last},
		"a line wrapped below a prompt":      {"\x1b]133;B\x07" + strings.Repeat("a", 20) + "\x1b]133;C\x07", "notes" + last},
		"a scroll region":                    {"\x1b[2;5r", last},
		"a bell":                             {"", "\x07"},
		"a mode":                             {"", "\x1b[?1h"},
		"the alternate screen":               {"", "\x1b[?1049h"},
		"a notice":                           {"", "\x1b]9;done\x07"},
		"a clipboard write":                  {"", "\x1b]52;c;aGk=\x07"},
		"a query":                            {"", "\x1b[6n"},
		"a program's state":                  {"", "\x1b]7501;state=done\x1b\\"},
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
