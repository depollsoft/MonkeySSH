package main

import (
	"bytes"
	"slices"
)

// A catch-up takes a terminal that shows an earlier state of the screen
// (vtMark) to the current one with the fewest bytes: the lines that scrolled
// off meanwhile and the rows that changed, instead of every redraw between
// the two. Output nobody watches is replaced by it (away_output.go).
//
// It carries the screen with its hyperlinks, the scrollback, the cursor, the
// saved cursor, the rendition, the title and the cursor's visibility. So this
// file sorts what programs send into three kinds:
//
//   - Drawing that the model reads as the app's terminal does. A catch-up
//     stands in for it.
//   - What acts once, such as a bell or a question, or sets something that a
//     catch-up does not carry. It is a barrier: it goes out as it came, and so
//     does everything back to the last cut. The next stretch starts behind it.
//   - Anything else, known or not. It may have left the app's terminal in a
//     state that the model does not have, so there are no more catch-ups until
//     the program resets the terminal (RIS).
//
// Only the first two are listed, so a sequence that was forgotten here costs
// bytes, but never a wrong screen.

// vtTrail is what a catch-up needs to know about the output read so far.
type vtTrail struct {
	// barriers counts the sequences a catch-up cannot stand in for.
	barriers int64
	// pushed counts the lines that entered the scrollback, clears how often
	// it was emptied, and clearedAt is pushed when that last happened.
	pushed, clears, clearedAt int64
	// title and icon are the names last set (OSC 0, 1 and 2), titles and icons
	// how often that was. An attach gives the window a name of its own, so the
	// same one again still counts.
	title, icon   []byte
	titles, icons int64
	// cursor is the last DEC private mode 25 change: 'h', 'l' or 0 for none.
	cursor byte
	// syncOpen is DEC private mode 2026.
	syncOpen bool
	// afterGlyph is set while a glyph is the last thing read. A repeat (REP)
	// or a combining mark that follows needs it on the terminal too.
	afterGlyph bool
	// strayed is set once the app's terminal may have what the model does not.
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

// stray notes output that the app's terminal may read in another way.
func (s *terminalScreen) stray() {
	s.cursorKnown = false
	s.trail.strayed = true
}

func (s *terminalScreen) noteOSC(payload []byte) {
	t := &s.trail
	t.afterGlyph = false
	// The parser may have cut a longer one short.
	whole := len(payload) < vtSemanticOSCLimit
	switch {
	case isTitleOSC(payload):
		name := bytes.Clone(payload[2:])
		if payload[0] != '1' {
			t.title = name
			t.titles++
		}
		if payload[0] != '2' {
			t.icon = name
			t.icons++
		}
		if !whole {
			t.barriers++
		}
	case isLinkOSC(payload):
		s.closeLink()
		if _, uri, _ := bytes.Cut(payload[2:], []byte{';'}); len(uri) > 0 {
			target := string(payload[2:])
			if !whole {
				// Its cells cannot be printed again.
				target = ""
				t.barriers++
			}
			s.links.open, s.links.openTarget = true, target
			s.links.row, s.links.col = s.grid().cursorRow, s.grid().cursorCol
		}
	default:
		code, rest, _ := bytes.Cut(payload, []byte{';'})
		switch string(code) {
		case "4", "10", "11", "12", "17", "19", "104", "110", "111", "112", "117", "119": // Colours.
			t.barriers++
		case "7", "9", "52", "99", "133", "633", "777", "3008", "7501": // Folder, notices, clipboard, prompts, status.
			t.barriers++
		case "1337":
			key, _, _ := bytes.Cut(rest, []byte{'='})
			switch string(key) {
			case "MonkeyMuxAgent", "MonkeyMuxPi": // A launch says which session it is. The app never gets these.
				t.barriers++
			case "RemoteHost", "CurrentDir", "ShellIntegrationVersion": // The shell integration of iTerm2.
				t.barriers++
			default:
				t.strayed = true
			}
		default:
			t.strayed = true
		}
	}
}

func (t *vtTrail) noteControl(b byte, ground bool) {
	t.afterGlyph = false
	switch {
	case !ground:
		t.strayed = true
	case b == 0x05 || b == 0x07: // ENQ and BEL.
		t.barriers++
	case b != 0 && (b < 0x08 || b > 0x0f):
		t.strayed = true
	}
}

func (s *terminalScreen) noteEscape(intermediates []byte, final byte) {
	t := &s.trail
	t.afterGlyph = false
	switch string(intermediates) {
	case "":
		switch final {
		case '7', '8', 'D', 'E', 'M', '\\': // Cursor, line moves and a stray ST.
			t.strayed = t.strayed || final == 'M' && s.links.open
			return
		case '=', '>': // Keypad.
			t.barriers++
			return
		case 'c':
			t.barriers++
			// The app's terminal does not see one inside a string, and keeps a
			// size that the program asked for.
			t.cursor, t.syncOpen, t.strayed = 'h', false, s.decoderInString || s.sizeUnsynced
			return
		}
	case "(", ")":
		if final == 'B' || final == '0' {
			return
		}
	}
	t.strayed = true
}

func (s *terminalScreen) noteCSI(groups [][]int, final byte) {
	p, t := &s.parser, &s.trail
	t.afterGlyph = false
	plain := p.private == 0 && len(p.intermediates) == 0
	first := p.param(groups, 0, 0)
	draws, barrier := false, false
	switch {
	case p.truncated || final != 'm' && bytes.IndexByte(p.params, ':') >= 0:
	case plain:
		switch final {
		case 'm': // applySGR notes what the model does not know.
			draws = true
		case 'H', 'f', 'r':
			draws = len(groups) <= 2
		case 'J':
			draws = len(groups) == 1 && first <= 3
		case 'K':
			draws = len(groups) == 1 && first <= 2
		case 's', 'u':
			draws = len(p.params) == 0
		case 'c', 'n': // Questions.
			barrier = true
		case 'h', 'l':
			barrier = len(groups) == 1 && first == 4
		case 't': // Questions and the stack of titles.
			barrier = first >= 11 && first <= 23
		default:
			draws = len(groups) == 1 && bytes.IndexByte([]byte("@ABCDEFGILMPSTXZ`abde"), final) >= 0
		}
	case p.private == '?' && len(p.intermediates) == 0 && (final == 'h' || final == 'l'):
		draws = true
		for _, group := range groups {
			switch mode := group[0]; mode {
			case 25:
				t.cursor = final
			case 2026:
				t.syncOpen = final == 'h'
			case 7, 47, 1034, 1047, 1048, 1049, 7727, 9001:
				barrier = true
			case 3, 4, 69: // The reset command turns them off, and the app has none of them.
				barrier = true
				t.strayed = t.strayed || final == 'h'
			default:
				barrier = true
				t.strayed = t.strayed || !cursorNeutralPrivateMode(mode)
			}
		}
	default:
		// Reset (DECSTR), the cursor's shape, the keyboard, questions and a
		// probe of Vim.
		switch form := string(append([]byte{p.private}, p.intermediates...)) + string(final); form {
		case "\x00!p":
			t.cursor = 'h'
			barrier = true
		case "\x00 q", ">m", "?m", ">u", "<u", "=u", "?u", ">q", ">c", "=c", "?n", "\x00$p", "?$p", "\x00%m":
			barrier = true
		}
	}
	if barrier {
		t.barriers++
	}
	// These can move or drop the start of a hyperlink that is open.
	moves := s.links.open && plain && bytes.IndexByte([]byte("@JKLMPTXhl"), final) >= 0
	t.strayed = t.strayed || !draws && !barrier || moves
}

// vtLinksKept is how many hyperlinks the model knows the address of: as many as
// the app keeps (TerminalHyperlinkTracker).
const vtLinksKept = 200

// vtLinks are the hyperlinks (OSC 8), numbered from 1 as they were closed. An
// agent opens one again each time that it draws its text.
type vtLinks struct {
	// kept are the last vtLinksKept, each at its number modulo vtLinksKept.
	kept []vtLink
	last uint32
	// open reports one that is not closed yet, openTarget its parameters and
	// address, and row and col where it was opened. The row is negative once it
	// scrolled off.
	open       bool
	openTarget string
	row, col   int
	// above is how many rows of the main screen one may go on into from the
	// scrollback.
	above int
}

type vtLink struct {
	// target is the parameters and the address.
	target string
	// rows is how many rows below its first one it ends at most.
	rows int
}

// closeLink ends the hyperlink that is open. As in the app it then covers the
// cells from where it was opened to the cursor, whatever was printed between.
func (s *terminalScreen) closeLink() {
	g, l := s.grid(), &s.links
	if !l.open {
		return
	}
	l.open = false
	if s.insertMode {
		s.trail.strayed = true
	}
	start, end := l.row*s.width+l.col, g.cursorRow*s.width+g.cursorCol
	if end <= start {
		return
	}
	if l.kept == nil {
		l.kept = make([]vtLink, vtLinksKept)
	}
	l.last++
	for i := max(start, 0); i < end; i++ {
		g.rows[i/s.width][i%s.width].link = l.last
	}
	last := (end - 1) / s.width
	l.kept[l.last%vtLinksKept] = vtLink{target: l.openTarget, rows: last - l.row}
	if l.row < 0 {
		l.above = max(l.above, last+1)
		s.trail.barriers++
	}
}

// reach returns how far from a row a hyperlink in it can start or end. The
// cells there may show something else by now.
func (l *vtLinks) reach(row []vtCell) int {
	rows := 0
	for _, cell := range row {
		if cell.link != 0 && l.last-cell.link < vtLinksKept {
			rows = max(rows, l.kept[cell.link%vtLinksKept].rows)
		}
	}
	return rows
}

// rowsMoved follows rows that moved past others, where a hyperlink may go on.
func (l *vtLinks) rowsMoved(n, height int) {
	for i := range l.kept {
		if link := &l.kept[i]; link.rows > 0 {
			link.rows = min(link.rows+n, height)
		}
	}
	if l.above > 0 {
		l.above += n
	}
}

// resized follows a new size, which can wrap every hyperlink in another way and
// move lines between the scrollback and the screen.
func (l *vtLinks) resized(from, width, height int) {
	l.above = 0
	for i := range l.kept {
		link := &l.kept[i]
		if width != from {
			link.rows = min((link.rows+1)*((from+width-1)/width), height)
		}
		l.above = max(l.above, link.rows)
	}
}

// target is empty for a hyperlink that cannot be printed again.
func (l *vtLinks) target(link uint32) string {
	if l.last-link >= vtLinksKept {
		return ""
	}
	return l.kept[link%vtLinksKept].target
}

// plainVTGlyph reports whether the glyph at column c can be printed again on
// its own: one of a hyperlink belongs to its address, and one of a prompt or
// its input would become output.
func plainVTGlyph(row []vtCell, c int) bool {
	if row[c].width == 0 && c > 0 {
		c--
	}
	for _, cell := range row[c:min(c+max(int(row[c].width), 1), len(row))] {
		if cell.link != 0 || cell.sem != vtSemOutput {
			return false
		}
	}
	return true
}

// appendLinks prints the hyperlinks in the painted rows again, each with its
// cells. One that goes on in the row below stays open. One whose last cell is at
// the right edge is closed in the row below, because the cursor would stay on
// that cell. ok is false when that takes more than most hyperlinks.
func (s *terminalScreen) appendLinks(out []byte, painted []bool, most uint32) (_ []byte, ok bool) {
	const end = "\x1b]8;;\x07\x1b[0m"
	open, current, rows := uint32(0), vtAttrs{}, s.grid().rows
	for r, row := range rows {
		if !painted[r] {
			continue
		}
		left := vtCell{}
		for i, cell := range row {
			if cell.width == 0 && i > 0 && cell.link != row[i-1].link {
				// Half a glyph cannot be printed again.
				return nil, false
			}
			if open != 0 && cell.link != open {
				out = append(out, end...)
				current = vtAttrs{}
			}
			if cell.link != 0 && (cell.link != open || i == 0) {
				out = appendVTCursorPosition(out, r, i)
				left = vtGlyphBefore(row, i)
			}
			if cell.link != open {
				if open = cell.link; open != 0 {
					target := s.links.target(open)
					if target == "" || most == 0 {
						return nil, false
					}
					most--
					out = append(append(append(out, "\x1b]8;"...), target...), 0x07)
				}
			}
			if open == 0 || cell.width == 0 {
				continue
			}
			if cell.r == 0 {
				if i < s.width-1 {
					out = append(out, "\x1b[C"...)
				}
				left = cell
				continue
			}
			plan := planVTGlyph(cell, left, true, vtColumnAt(s.width, i))
			if !plan.whole(cell) || cell.sem != vtSemOutput {
				return nil, false
			}
			if cell.attrs != current {
				out = appendVTSGR(out, cell.attrs)
				current = cell.attrs
			}
			out = appendVTGlyph(out, cell, plan, true, vtGlyphHalf(row, i), nil)
			left = cell
		}
		if open != 0 && r+1 == s.height {
			return nil, false
		}
		// The row below is painted too if it goes on there.
		if open != 0 && rows[r+1][0].link != open {
			out = append(appendVTCursorPosition(out, r+1, 0), end...)
			open, current = 0, vtAttrs{}
		}
	}
	return out, true
}

// vtMark is a state of the screen that a terminal has reached.
type vtMark struct {
	of *terminalScreen
	// shown is a copy of the screen, without the scrollback and the main or
	// alternate screen behind it.
	shown *terminalScreen
}

// renderedRow is row r of the screen as a line, until the next call.
func (s *terminalScreen) renderedRow(r int) vtScrollbackLine {
	g := s.grid()
	s.scrollbackScratch = renderVTCells(s.scrollbackScratch[:0], g.rows[r])
	sem, _ := vtScrollbackSem(g.rows[r])
	return vtScrollbackLine{s.scrollbackScratch, g.wrapped[r], g.prompt[r], sem}
}

// Settled reports whether output can be cut here and a terminal be painted:
// between sequences, characters and synchronized blocks, with everything a
// painting changes on the way at its default.
func (s *terminalScreen) Settled() bool {
	sem := s.semantic()
	return s.AtGround() && !s.trail.strayed && !s.trail.afterGlyph && !s.trail.syncOpen && !s.links.open &&
		s.top == 0 && s.bottom == s.height-1 && s.autowrap && !s.insertMode &&
		!s.g0Graphics && !s.g1Graphics && !s.shiftOut && s.graphemeCluster &&
		// The app's terminal may have been told another size.
		!s.sizeUnsynced &&
		sem.content == vtSemOutput && !sem.eolInput &&
		// Images stay on the cells they were placed on, which move.
		len(s.kittyDirect) == 0 && !s.kittyPending.valid
}

// Paintable reports whether a painting can end here: settled, with the glyph
// that was printed last still on the screen.
func (s *terminalScreen) Paintable() bool {
	_, ok := s.appendLastGlyph(nil)
	return ok && s.Settled()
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
			if cell.r != s.lastPrinted || !plainVTGlyph(row, c) ||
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
	if !s.Settled() {
		return nil
	}
	shown := *s
	shown.scrollback = vtScrollback{}
	if s.altActive {
		shown.main = vtGrid{}
	} else {
		shown.alt = vtGrid{}
	}
	return &vtMark{of: s, shown: shown.Clone()}
}

// Follows reports whether a catch-up can stand in for all output since mark.
func (s *terminalScreen) Follows(mark *vtMark) bool {
	return mark != nil && mark.of == s && mark.shown.trail.barriers == s.trail.barriers
}

// ScrolledSince counts the lines that scrolled off since mark.
func (s *terminalScreen) ScrolledSince(mark *vtMark) int {
	return int(s.trail.pushed - mark.shown.trail.pushed)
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
	if !s.Follows(mark) || !s.Paintable() ||
		// The app drops a hyperlink with the cell that it ends in, up there too.
		mark.shown.links.above > 0 && !s.altActive {
		return nil, false
	}
	g, height := s.grid(), s.height
	scrolled := s.ScrolledSince(mark)
	sinceClear := int(s.trail.pushed - s.trail.clearedAt)
	cleared := s.trail.clears != mark.shown.trail.clears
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
		if i < height {
			shown := mark.shown.renderedRow(i)
			shown.wrapped = shown.wrapped && (i > 0 || !cleared)
			if sameVTLine(&line, &shown) && (row == nil || slices.EqualFunc(mark.shown.grid().rows[i], row, mark.sameLinks(mark.shown))) {
				continue
			}
			switch {
			case shown.prompt != vtPromptNone || i == 0 && line.wrapped && !shown.wrapped:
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
		if line.prompt != vtPromptNone || len(line.sem) > 0 ||
			// To wrap onto the line, the row above printed its last glyph again.
			line.wrapped && i > 0 && cells(i - 1)[s.width-1].sem != vtSemOutput {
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
	for again := true; again; {
		again = false
		for r, row := range g.rows {
			if reach := s.links.reach(row); reach > 0 && !painted[r] &&
				slices.Contains(painted[max(r-reach, 0):min(r+reach+1, height)], true) {
				painted[r], again = true, true
			}
		}
	}
	// The app keeps a number of them, so more than the program printed would
	// drop others.
	if out, ok = s.appendLinks(out, painted, max(s.links.last, vtLinksKept)-mark.shown.links.last); !ok {
		return nil, false
	}
	if saved := *s.saved(); saved != *mark.shown.saved() {
		// One waiting to wrap prints the last glyph of its row again.
		if saved.untouched() || saved.pendingWrap && !plainVTGlyph(g.rows[saved.row], s.width-1) {
			return nil, false
		}
		out = s.appendSavedCursor(out, g, saved, nil)
	}
	out, _ = s.appendLastGlyph(out)
	out = s.appendVTCursor(out, g.rows[g.cursorRow], g.cursorRow, g.cursorCol, g.pendingWrap, nil, g.cursorRow)
	out = appendVTSGR(out, s.attrs)
	if s.trail.cursor != mark.shown.trail.cursor {
		out = append(out, "\x1b[?25"...)
		out = append(out, s.trail.cursor)
	}
	for _, name := range []struct {
		kind string
		text []byte
		set  bool
	}{{"2", s.trail.title, s.trail.titles != mark.shown.trail.titles}, {"1", s.trail.icon, s.trail.icons != mark.shown.trail.icons}} {
		if name.set {
			out = append(append(append(out, "\x1b]"+name.kind+";"...), name.text...), 0x07)
		}
	}
	return append(out, terminalSynchronizedOutputEnd...), true
}

// sameLinks compares the hyperlink of a cell of a terminal that was at mark
// with that of a cell of the current screen. They number new ones each.
func (m *vtMark) sameLinks(terminal *terminalScreen) func(a, b vtCell) bool {
	return func(a, b vtCell) bool {
		if a.link == 0 || b.link == 0 {
			return a.link == b.link
		}
		target, shown := m.of.links.target(b.link), terminal.links.target(a.link)
		if a.link == b.link && b.link <= m.shown.links.last {
			return target == "" || shown != ""
		}
		return target != "" && target == shown
	}
}

func sameVTCell(a, b vtCell) bool {
	return a.r == b.r && a.width == b.width && a.sem == b.sem && a.attrs == b.attrs && slices.Equal(a.comb, b.comb)
}

func sameVTLine(a, b *vtScrollbackLine) bool {
	return a.wrapped == b.wrapped && a.prompt == b.prompt &&
		bytes.Equal(a.text, b.text) && slices.Equal(a.sem, b.sem)
}

// vtState is what of a screen, besides its lines, the output that follows
// builds on.
type vtState struct {
	width, height, cursorRow, cursorCol, top, bottom  int
	altActive, pendingWrap                            bool
	originMode, autowrap, insertMode, graphemeCluster bool
	g0Graphics, g1Graphics, shiftOut, syncOpen        bool
	attrs                                             vtAttrs
	saved                                             vtSavedCursor
	cursor, content                                   uint8
	title, icon                                       string
	lastPrinted                                       rune
	linkOpen                                          bool
	scrolled                                          int64
}

func (s *terminalScreen) state() vtState {
	g, t := s.grid(), &s.trail
	return vtState{
		s.width, s.height, g.cursorRow, g.cursorCol, s.top, s.bottom,
		s.altActive, g.pendingWrap,
		s.originMode, s.autowrap, s.insertMode, s.graphemeCluster,
		s.g0Graphics, s.g1Graphics, s.shiftOut, t.syncOpen,
		s.attrs, *s.saved(), t.cursor, s.semantic().content,
		string(t.title), string(t.icon), s.lastPrinted, s.links.open, t.pushed - t.clearedAt,
	}
}

// Reaches reports whether output takes a terminal from mark to the current
// state. It is the check of CatchUp, which reads what that printed as the
// output of any program.
func (s *terminalScreen) Reaches(mark *vtMark, output []byte) bool {
	got := mark.shown.Clone()
	got.Write(output)
	if got.state() != s.state() {
		return false
	}
	a, b := got.grid(), s.grid()
	if !slices.Equal(a.wrapped, b.wrapped) || !slices.Equal(a.prompt, b.prompt) {
		return false
	}
	for i := range b.rows {
		if !slices.EqualFunc(a.rows[i], b.rows[i], sameVTCell) || !slices.EqualFunc(a.rows[i], b.rows[i], mark.sameLinks(got)) {
			return false
		}
	}
	scrolled := got.scrollback.len()
	for i := range scrolled {
		if !sameVTLine(got.scrollback.at(i), s.scrollback.at(s.scrollback.len()-scrolled+i)) {
			return false
		}
	}
	return true
}
