package main

import (
	"bytes"
	"hash/maphash"
	"math"
)

// A catch-up takes a terminal that shows an earlier state of the screen
// (vtMark) to the current one with the fewest bytes: the lines that scrolled
// off meanwhile and the rows that changed, instead of every redraw between
// the two. Output nobody watches is replaced by it (away_output.go).
//
// It carries the screen with its hyperlinks, the scrollback, the cursor, the
// saved cursor, the rendition, the title and the cursor's visibility. The model
// counts every sequence that may do anything else as a barrier, and output with
// a barrier is never replaced. So this file lists what is known to be safe: a
// sequence added to the model stays a barrier until it is listed here.

// vtTrail is what a catch-up needs to know about the output read so far.
type vtTrail struct {
	// barriers counts the sequences a catch-up cannot stand in for.
	barriers int64
	// pushed counts the lines that entered the scrollback, clears how often
	// it was emptied, and clearedAt is pushed when that last happened.
	pushed, clears, clearedAt int64
	// title and icon are the names last set (OSC 0, 1 and 2).
	title, icon []byte
	// cursor is the last DEC private mode 25 change: 'h', 'l' or 0 for none.
	cursor byte
	// syncOpen is DEC private mode 2026, and linkOpen an OSC 8 hyperlink that
	// what is printed next belongs to.
	syncOpen, linkOpen bool
	// linkCut is set while the line that scrolled off last ends in a
	// hyperlink, which may go on in the first row of the screen.
	linkCut bool
	// afterGlyph is set while a glyph is the last thing read. A repeat (REP)
	// or a combining mark that follows needs it on the terminal too.
	afterGlyph bool
}

// isTitleOSC reports an OSC payload that sets the title or the icon name.
func isTitleOSC(head []byte) bool {
	return len(head) >= 2 && head[1] == ';' && head[0] >= '0' && head[0] <= '2'
}

// isLinkOSC reports an OSC payload that opens or closes a hyperlink.
func isLinkOSC(head []byte) bool {
	return len(head) >= 2 && head[0] == '8' && head[1] == ';'
}

// keepsOSC reports whether the parser keeps the next byte of a title or a
// hyperlink, up to vtSemanticOSCLimit.
func keepsOSC(head []byte) bool {
	return len(head) < vtSemanticOSCLimit && (isTitleOSC(head) || isLinkOSC(head))
}

func (s *terminalScreen) noteOSC(payload []byte) {
	t := &s.trail
	t.afterGlyph = false
	// The parser may have cut a longer one short.
	whole := len(payload) < vtSemanticOSCLimit
	switch {
	case isTitleOSC(payload) && whole:
		name := payload[2:]
		if payload[0] != '1' && !bytes.Equal(t.title, name) {
			t.title = bytes.Clone(name)
		}
		if payload[0] != '2' && !bytes.Equal(t.icon, name) {
			t.icon = bytes.Clone(name)
		}
	case isLinkOSC(payload):
		target := payload[2:]
		_, uri, _ := bytes.Cut(target, []byte{';'})
		t.linkOpen = len(uri) > 0
		s.links.open = 0
		if t.linkOpen && !(whole && s.openLink(target)) {
			t.barriers++
		}
	default:
		t.barriers++
	}
}

func (t *vtTrail) noteControl(b byte, ground bool) {
	t.afterGlyph = false
	// A bell rings, and ENQ asks for an answer. Inside a sequence the app's
	// terminal does not read a control the way the model does.
	if b == 0x07 || b == 0x05 || !ground {
		t.barriers++
	}
}

func (t *vtTrail) noteEscape(intermediates []byte, final byte) {
	t.afterGlyph = false
	switch string(intermediates) {
	case "":
		// Save and restore the cursor, index, next line, reverse index and a
		// stray string terminator.
		if bytes.IndexByte([]byte("78DEM\\"), final) >= 0 {
			return
		}
	case "(", ")":
		if final == 'B' || final == '0' {
			return
		}
	}
	t.barriers++
}

func (t *vtTrail) noteCSI(p *vtParser, final byte) {
	t.afterGlyph = false
	if len(p.intermediates) > 0 || p.truncated {
		t.barriers++
		return
	}
	groups := p.csiParams()
	first := p.param(groups, 0, 0)
	safe := false
	switch {
	case p.private == '?' && (final == 'h' || final == 'l'):
		safe = true
		for _, group := range groups {
			switch group[0] {
			case 25:
				t.cursor = final
			case 2026:
				t.syncOpen = final == 'h'
			default:
				safe = false
			}
		}
	case p.private != 0:
	case final == 'J':
		safe = first <= 3
	case final == 'K':
		safe = first <= 2
	case final == 's' || final == 'u':
		safe = len(p.params) == 0
	case final == 'T':
		safe = len(groups) == 1
	default:
		safe = bytes.IndexByte([]byte("@ABCDEFGHILMPSXZ`abdefmr"), final) >= 0
	}
	if !safe {
		t.barriers++
	}
}

// vtLinks are the hyperlinks (OSC 8) of the cells on both screens.
type vtLinks struct {
	// targets holds the parameters and address of each, and open is the one
	// that what is printed next belongs to: its place in targets, from 1.
	targets []string
	open    uint16
	// limit is how many there may be before the unused ones are dropped.
	limit int
}

func (s *terminalScreen) openLink(target []byte) bool {
	l := &s.links
	if n := len(l.targets); n == 0 || l.targets[n-1] != string(target) {
		if n >= max(l.limit, 256) {
			s.dropUnusedLinks()
		}
		if len(l.targets) == math.MaxUint16 {
			return false
		}
		l.targets = append(l.targets, string(target))
	}
	l.open = uint16(len(l.targets))
	return true
}

func (s *terminalScreen) dropUnusedLinks() {
	moved := make([]uint16, len(s.links.targets)+1)
	var used []string
	for _, g := range []*vtGrid{&s.main, &s.alt} {
		for _, row := range g.rows {
			for i := range row {
				if link := row[i].link; link != 0 {
					if moved[link] == 0 {
						used = append(used, s.links.targets[link-1])
						moved[link] = uint16(len(used))
					}
					row[i].link = moved[link]
				}
			}
		}
	}
	s.links = vtLinks{targets: used, limit: 2 * len(used)}
}

// vtLinkAtEnd reports whether a hyperlink may go on in the row below. A wide
// glyph that did not fit leaves the last cell blank.
func vtLinkAtEnd(row []vtCell) bool {
	return row[len(row)-1].link != 0 || len(row) > 1 && row[len(row)-2].link != 0
}

// appendLinks prints the cells of row r that belong to hyperlinks again, as
// part of them. A hyperlink that wraps goes on into the rows below, for the
// app's terminal takes one that ends at the edge for a cell shorter.
func (s *terminalScreen) appendLinks(out []byte, r int) ([]byte, bool) {
	g := s.grid()
	for i := 0; i < s.width; {
		link := g.rows[r][i].link
		if link == 0 {
			i++
			continue
		}
		out = appendVTCursorPosition(out, r, i)
		out = append(append(append(out, "\x1b]8;"...), s.links.targets[link-1]...), 0x07)
		current, left := vtAttrs{}, vtGlyphBefore(g.rows[r], i)
		for row, col := r, i; ; col++ {
			if col == s.width && row+1 < s.height && g.wrapped[row+1] {
				row, col = row+1, 0
			}
			if col == s.width || g.rows[row][col].link != link {
				break
			}
			if row == r {
				i = col + 1
			}
			cell := g.rows[row][col]
			if cell.width == 0 {
				continue
			}
			plan := planVTGlyph(cell, left, true, vtColumnAt(s.width, col))
			if !plan.whole(cell) {
				return nil, false
			}
			if cell.attrs != current {
				out = appendVTSGR(out, cell.attrs)
				current = cell.attrs
			}
			out = appendVTGlyph(out, cell, plan, true, vtGlyphHalf(g.rows[row], col), nil)
			left = cell
		}
		out = append(out, "\x1b]8;;\x07\x1b[0m"...)
	}
	return out, true
}

// vtMark is a state of the screen that a terminal has reached.
type vtMark struct {
	screen *terminalScreen
	trail  vtTrail
	saved  vtSavedCursor
	rows   []vtRowMark
}

type vtRowMark struct {
	hash            uint64
	wrapped, prompt bool
}

var vtRowSeed = maphash.MakeSeed()

// markRow is the mark of a line, with its cells if it is on the screen.
func (s *terminalScreen) markRow(line vtScrollbackLine, row []vtCell) vtRowMark {
	var h maphash.Hash
	h.SetSeed(vtRowSeed)
	_, _ = h.Write(line.text)
	_, _ = h.Write([]byte{0xff, line.prompt})
	_, _ = h.Write(line.sem)
	for i := range row {
		if link := row[i].link; link != 0 {
			_, _ = h.Write([]byte{0xff, byte(i), byte(i >> 8)})
			_, _ = h.WriteString(s.links.targets[link-1])
		}
	}
	return vtRowMark{hash: h.Sum64(), wrapped: line.wrapped, prompt: line.prompt != vtPromptNone}
}

// renderedRow is row r of the screen as a line, until the next call.
func (s *terminalScreen) renderedRow(r int) vtScrollbackLine {
	g := s.grid()
	s.scrollbackScratch = renderVTCells(s.scrollbackScratch[:0], g.rows[r])
	return vtScrollbackLine{s.scrollbackScratch, g.wrapped[r], g.prompt[r], vtScrollbackSem(g.rows[r])}
}

// Settled reports whether output can be cut here and a terminal be painted:
// between sequences, characters and synchronized blocks, with everything a
// painting changes on the way at its default.
func (s *terminalScreen) Settled() bool {
	sem := s.semantic()
	return s.AtGround() && !s.decoderInString && !s.afterAbandon &&
		!s.trail.afterGlyph && !s.trail.syncOpen && !s.trail.linkOpen &&
		s.top == 0 && s.bottom == s.height-1 && !s.originMode && s.autowrap && !s.insertMode &&
		!s.g0Graphics && !s.g1Graphics && !s.shiftOut && s.graphemeCluster &&
		// The app's terminal may have another size, or put a cursor elsewhere.
		!s.sizeUnsynced && !s.absoluteUntrusted &&
		sem.content == vtSemOutput && !sem.eolInput &&
		// Images stay on the cells they were placed on, which move.
		len(s.kittyDirect) == 0 && !s.kittyPending.valid
}

// Mark records the current state, or nil where output cannot be cut.
func (s *terminalScreen) Mark() *vtMark {
	if !s.Settled() {
		return nil
	}
	g := s.grid()
	mark := &vtMark{screen: s, trail: s.trail, saved: *s.saved(), rows: make([]vtRowMark, len(g.rows))}
	for i, row := range g.rows {
		mark.rows[i] = s.markRow(s.renderedRow(i), row)
	}
	return mark
}

// Follows reports whether a catch-up can stand in for all output since mark.
func (s *terminalScreen) Follows(mark *vtMark) bool {
	return mark != nil && mark.screen == s && mark.trail.barriers == s.trail.barriers
}

// ScrolledSince counts the lines that scrolled off since mark.
func (s *terminalScreen) ScrolledSince(mark *vtMark) int {
	return int(s.trail.pushed - mark.trail.pushed)
}

// CatchUp returns the output that takes a terminal from mark to the current
// state, or ok false when there is none and the output since has to be sent.
//
// The lines that scrolled off since mark and the rows of the screen follow
// one another on the terminal, the first of them where the marked rows are.
// So the rows that differ from the marked ones are painted over them, and
// what does not fit on the screen is printed below its last row, which
// scrolls the terminal as the program did and leaves its scrollback whole.
func (s *terminalScreen) CatchUp(mark *vtMark) (out []byte, ok bool) {
	if !s.Follows(mark) || !s.Settled() {
		return nil, false
	}
	g, height := s.grid(), s.height
	scrolled := s.ScrolledSince(mark)
	sinceClear := int(s.trail.pushed - s.trail.clearedAt)
	cleared := s.trail.clears != mark.trail.clears
	if cleared {
		scrolled = sinceClear
	}
	history := s.scrollback.len()
	// The oldest line left after others were dropped has lost its wrap flag.
	if scrolled > history || scrolled == history && sinceClear > history {
		return nil, false
	}
	var decoder vtLineDecoder
	cells := func(i int) []vtCell {
		if i < scrolled {
			return s.scrollback.at(history-scrolled+i).decode(&decoder, s.width)
		}
		return g.rows[i-scrolled]
	}
	// cut is set when the first marked row may belong to a hyperlink that
	// starts above it, where it cannot be painted.
	cut := mark.trail.linkCut && !s.altActive
	// painted holds the rows of the screen that need their hyperlinks again.
	painted := make([]bool, height)
	// softWrap wraps the row above onto line i, which it clears.
	softWrap := func(out []byte, i int) []byte {
		if i > scrolled {
			painted[i-scrolled-1] = true
		}
		out = appendVTSoftWrap(out, cells(i-1), cells(i), nil, true)
		return appendVTCSICount(out, s.width, 'X')
	}
	out = append(make([]byte, 0, 2048), terminalSynchronizedOutputBegin+"\x1b[0m"...)
	if cleared {
		out = append(out, "\x1b[3J"...)
	}
	for i := range scrolled + height {
		var line vtScrollbackLine
		var row []vtCell
		if r := i - scrolled; r < 0 {
			line = *s.scrollback.at(history + r)
		} else {
			line, row = s.renderedRow(r), g.rows[r]
		}
		now := s.markRow(line, row)
		if i < height {
			shown := mark.rows[i]
			shown.wrapped = shown.wrapped && (i > 0 || !cleared)
			if now == shown {
				continue
			}
			switch {
			case shown.prompt || i == 0 && (cut || line.wrapped && !shown.wrapped):
				return nil, false
			case line.wrapped && !shown.wrapped:
				out = appendVTCursorPosition(out, i-1, 0)
				out = softWrap(out, i)
			case line.wrapped:
				// EL would also clear the wrap flag.
				out = appendVTCursorPosition(out, i, 0)
				out = appendVTCSICount(out, s.width, 'X')
			default:
				out = appendVTCursorPosition(out, i, 0)
				out = append(out, "\x1b[2K"...)
			}
		} else {
			if i == height {
				out = appendVTCursorPosition(out, height-1, 0)
			}
			if line.wrapped {
				out = softWrap(out, i)
			} else {
				out = append(out, "\r\n"...)
			}
		}
		if line.prompt != vtPromptNone || len(line.sem) > 0 {
			return nil, false
		}
		if len(line.text) > 0 {
			out = append(out, line.text...)
			out = append(out, "\x1b[0m"...)
		}
		painted[max(i-scrolled, 0)] = true
	}
	// The app drops a hyperlink when a row that it starts or ends in is
	// erased, so one that goes over several rows is painted whole.
	joined := func(r int) bool { return vtLinkAtEnd(g.rows[r-1]) || g.rows[r][0].link != 0 }
	for r := height - 1; r > 0; r-- {
		painted[r-1] = painted[r-1] || painted[r] && joined(r)
	}
	for r := 1; r < height; r++ {
		painted[r] = painted[r] || painted[r-1] && joined(r)
	}
	if cut && scrolled == 0 && painted[0] {
		return nil, false
	}
	for r := range painted {
		if painted[r] {
			if out, ok = s.appendLinks(out, r); !ok {
				return nil, false
			}
		}
	}
	// A cursor waiting to wrap prints the last glyph of its row again.
	unlinks := func(row int, pendingWrap bool) bool {
		return pendingWrap && g.rows[row][s.width-1].link != 0
	}
	if unlinks(g.cursorRow, g.pendingWrap) {
		return nil, false
	}
	if saved := *s.saved(); saved != mark.saved {
		if saved.originMode || saved.untouched() || unlinks(saved.row, saved.pendingWrap) {
			return nil, false
		}
		out = s.appendSavedCursor(out, g, saved, nil)
	}
	out = s.appendVTCursor(out, g.rows[g.cursorRow], g.cursorRow, g.cursorCol, g.pendingWrap, nil, g.cursorRow)
	out = appendVTSGR(out, s.attrs)
	if s.trail.cursor != mark.trail.cursor {
		out = append(out, "\x1b[?25"...)
		out = append(out, s.trail.cursor)
	}
	for _, name := range []struct {
		kind        string
		now, before []byte
	}{{"2", s.trail.title, mark.trail.title}, {"1", s.trail.icon, mark.trail.icon}} {
		if !bytes.Equal(name.now, name.before) {
			out = append(append(append(out, "\x1b]"+name.kind+";"...), name.now...), 0x07)
		}
	}
	return append(out, terminalSynchronizedOutputEnd...), true
}
