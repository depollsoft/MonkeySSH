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
	// cutLink is a hyperlink of the line that scrolled off last with cells
	// elsewhere, or 0, and cutCells how many of them scrolled off.
	cutLink  uint16
	cutCells int
	// linkMoved is set once more than text and colours came in a hyperlink.
	// The app's terminal takes everything from where one opens to where it
	// closes as part of it, or drops it.
	linkMoved bool
	// afterGlyph is set while a glyph is the last thing read. A repeat (REP)
	// or a combining mark that follows needs it on the terminal too.
	afterGlyph bool
	// strayed is set once the app's terminal has what the model does not, such
	// as an iTerm2 image, which moves its cursor and its lines.
	strayed bool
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
	case isTitleOSC(payload):
		// What is kept of a longer one still differs from every whole name, so
		// the next one is set again.
		name := payload[2:]
		if payload[0] != '1' && !bytes.Equal(t.title, name) {
			t.title = bytes.Clone(name)
		}
		if payload[0] != '2' && !bytes.Equal(t.icon, name) {
			t.icon = bytes.Clone(name)
		}
		if !whole {
			t.barriers++
		}
	case isLinkOSC(payload):
		if t.linkMoved && s.links.open != 0 {
			s.links.all[s.links.open-1].target = ""
		}
		t.linkMoved = false
		target := payload[2:]
		_, uri, _ := bytes.Cut(target, []byte{';'})
		t.linkOpen = len(uri) > 0
		s.links.open = 0
		if !whole {
			// Its cells belong to a hyperlink that cannot be printed again.
			target = nil
		}
		if t.linkOpen {
			s.openLink(target)
			if !whole {
				t.barriers++
			}
		}
	default:
		t.barriers++
		t.strayed = t.strayed || bytes.HasPrefix(payload, []byte("1337;File="))
	}
}

func (t *vtTrail) noteControl(b byte, ground bool) {
	t.afterGlyph, t.linkMoved = false, true
	// A bell rings, and ENQ asks for an answer. Inside a sequence the app's
	// terminal does not read a control the way the model does.
	if b == 0x07 || b == 0x05 || !ground {
		t.barriers++
	}
}

func (t *vtTrail) noteEscape(intermediates []byte, final byte) {
	t.afterGlyph, t.linkMoved = false, true
	switch string(intermediates) {
	case "":
		if final == 'c' {
			t.cursor, t.syncOpen, t.strayed, t.cutLink = 'h', false, false, 0
		}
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
	t.afterGlyph, t.linkMoved = false, t.linkMoved || final != 'm'
	if len(p.intermediates) > 0 || p.truncated {
		if string(p.intermediates) == "!" && final == 'p' {
			t.cursor = 'h'
		}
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

// vtLinks are the hyperlinks (OSC 8) of the cells on both screens, one for
// each time that the program opened one.
type vtLinks struct {
	all []vtLink
	// open is the one that what is printed next belongs to: its place in all,
	// from 1.
	open uint16
	// limit is how many there may be before the unused ones are dropped.
	limit int
}

type vtLink struct {
	// target holds the parameters and the address, or nothing if it cannot be
	// printed again.
	target string
	// cells is how many cells were printed in it.
	cells int
}

func (s *terminalScreen) openLink(target []byte) {
	if len(s.links.all) >= max(s.links.limit, 256) {
		s.dropUnusedLinks()
	}
	if len(s.links.all) == math.MaxUint16 {
		s.trail.strayed = true
		return
	}
	s.links.all = append(s.links.all, vtLink{target: string(target)})
	s.links.open = uint16(len(s.links.all))
}

// noteLinked counts cells printed in the open hyperlink.
func (l *vtLinks) noteLinked(cells int) {
	if l.open != 0 {
		l.all[l.open-1].cells += cells
	}
}

// vtLinkCells counts the cells of each hyperlink in rows.
func vtLinkCells(rows ...[]vtCell) map[uint16]int {
	cells := map[uint16]int{}
	for _, row := range rows {
		for i := range row {
			if link := row[i].link; link != 0 {
				cells[link]++
			}
		}
	}
	return cells
}

// noteScrolledLinks notes the hyperlinks of a line that scrolls off. The
// scrollback does not keep them.
func (s *terminalScreen) noteScrolledLinks(row []vtCell) {
	t, cells := &s.trail, vtLinkCells(row)
	if len(cells) > 0 {
		t.barriers++
	}
	if cells[t.cutLink] > 0 {
		cells[t.cutLink] += t.cutCells
	}
	t.cutLink = 0
	for link, n := range cells {
		if n != s.links.all[link-1].cells {
			t.cutLink, t.cutCells = link, n
		}
	}
}

// linksWhole reports whether no hyperlink on the screen has lost cells. The
// app's terminal drops one when its first or its last cell is erased, and
// after others were printed over them nothing tells where those are.
func (s *terminalScreen) linksWhole() bool {
	if len(s.links.all) == 0 {
		return true
	}
	cells := vtLinkCells(s.grid().rows...)
	if s.trail.cutLink != 0 && !s.altActive {
		cells[s.trail.cutLink] += s.trail.cutCells
	}
	for link, n := range cells {
		if n != s.links.all[link-1].cells {
			return false
		}
	}
	return true
}

func (s *terminalScreen) dropUnusedLinks() {
	moved := make([]uint16, len(s.links.all)+1)
	var used []vtLink
	if cut := s.trail.cutLink; cut != 0 {
		used = append(used, s.links.all[cut-1])
		moved[cut], s.trail.cutLink = 1, 1
	}
	for _, g := range []*vtGrid{&s.main, &s.alt} {
		for _, row := range g.rows {
			for i := range row {
				if link := row[i].link; link != 0 {
					if moved[link] == 0 {
						used = append(used, s.links.all[link-1])
						moved[link] = uint16(len(used))
					}
					row[i].link = moved[link]
				}
			}
		}
	}
	s.links = vtLinks{all: used, limit: 2 * len(used)}
}

// vtLinkAtEnd reports whether a hyperlink may go on in the row below. A wide
// glyph that did not fit leaves the last cell blank.
func vtLinkAtEnd(row []vtCell) bool {
	return row[len(row)-1].link != 0 || len(row) > 1 && row[len(row)-2].link != 0
}

// appendLinks prints the hyperlinks that start in row r again, with their
// cells in the rows below. One that starts above the screen cannot be.
func (s *terminalScreen) appendLinks(out []byte, r int) ([]byte, bool) {
	g := s.grid()
	var before uint16
	if r > 0 && g.wrapped[r] {
		before = g.rows[r-1][s.width-1].link
	}
	for i := range g.rows[r] {
		link := g.rows[r][i].link
		if link == 0 || link == before {
			before = link
			continue
		}
		before = link
		opened, cells := s.links.all[link-1], 0
		out = appendVTCursorPosition(out, r, i)
		out = append(append(append(out, "\x1b]8;"...), opened.target...), 0x07)
		current, left := vtAttrs{}, vtGlyphBefore(g.rows[r], i)
		for row, col := r, i; ; col++ {
			if col == s.width && row+1 < s.height && g.wrapped[row+1] {
				row, col = row+1, 0
			}
			if col == s.width || g.rows[row][col].link != link {
				break
			}
			cells++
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
		if opened.target == "" || cells != opened.cells {
			return nil, false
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
			opened := s.links.all[link-1]
			_, _ = h.Write([]byte{0xff, byte(i), byte(i >> 8), byte(opened.cells), byte(opened.cells >> 8)})
			_, _ = h.WriteString(opened.target)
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
		!s.sizeUnsynced && !s.absoluteUntrusted && !s.trail.strayed &&
		sem.content == vtSemOutput && !sem.eolInput &&
		// Images stay on the cells they were placed on, which move.
		len(s.kittyDirect) == 0 && !s.kittyPending.valid
}

// Paintable reports whether a painting can end here: settled, with whole
// hyperlinks and with the glyph that was printed last still there.
func (s *terminalScreen) Paintable() bool {
	if !s.Settled() || !s.linksWhole() {
		return false
	}
	_, ok := s.appendLastGlyph(nil)
	return ok
}

// appendLastGlyph prints the glyph that was printed last again, where it is on
// the screen, for a repeat (REP) that follows. A cursor waiting to wrap prints
// the one at the edge of its row itself. ok is false when it is gone.
func (s *terminalScreen) appendLastGlyph(out []byte) (_ []byte, ok bool) {
	if s.lastPrinted == 0 {
		return out, true
	}
	g := s.grid()
	for r, row := range g.rows {
		for c, cell := range row {
			if cell.r != s.lastPrinted || cell.r == kittyPlaceholderRune || cell.link != 0 || cell.sem != vtSemOutput ||
				g.pendingWrap && (r != g.cursorRow || c+int(cell.width) != s.width) {
				continue
			}
			plan := planVTGlyph(cell, vtGlyphBefore(row, c), true, vtColumnAt(s.width, c))
			if plan.whole(cell) {
				out = appendVTCursorPosition(out, r, c)
				out = renderVTGlyph(out, row, c, plan, true, nil)
				return append(out, "\x1b[0m"...), true
			}
		}
	}
	return out, false
}

// Mark records the current state, or nil where output cannot be cut.
func (s *terminalScreen) Mark() *vtMark {
	// A hyperlink that starts above the screen would lose its end if the rows
	// were painted.
	if !s.Settled() || s.trail.cutLink != 0 && !s.altActive {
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
	if !s.Follows(mark) || !s.Paintable() {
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
			case shown.prompt || i == 0 && line.wrapped && !shown.wrapped:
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
	for r := range painted {
		if painted[r] {
			if out, ok = s.appendLinks(out, r); !ok {
				return nil, false
			}
		}
	}
	if saved := *s.saved(); saved != mark.saved {
		// One waiting to wrap prints the last glyph of its row again.
		if saved.originMode || saved.untouched() || saved.pendingWrap && g.rows[saved.row][s.width-1].link != 0 {
			return nil, false
		}
		out = s.appendSavedCursor(out, g, saved, nil)
	}
	out, _ = s.appendLastGlyph(out)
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
