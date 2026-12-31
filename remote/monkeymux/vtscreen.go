package main

import (
	"bytes"
	"slices"
	"strconv"
	"unicode/utf8"
)

// terminalScreen is an authoritative screen model for a window: an xterm-style
// emulation of the pane output that can be rendered back into escape sequences
// at any time. MonkeyMux forwards raw bytes to attached clients, but whenever it
// needs to paint a client from scratch (a client attached while the foreground
// app coalesced its resize, an oversized repaint) the picture must come from
// here rather than from a tail of the byte history: a byte tail is not a frame.
//
// The model keeps the main and alternate grids, a bounded main-screen
// scrollback, the cursor, current rendition, tab stops, charsets, the scroll
// region and the DEC private modes that affect layout. Parser state persists
// across Write calls so sequences may be split at any byte boundary.
type terminalScreen struct {
	width  int
	height int

	main      vtGrid
	alt       vtGrid
	altActive bool
	// altSavedCursor records that the alternate screen was entered with mode
	// 1049, which saved the main cursor into savedMain for its exit to restore.
	altSavedCursor bool
	// scratchRows holds the rows leaving a scroll region while they are
	// recycled as the rows entering it, so scrolling allocates nothing.
	scratchRows [][]vtCell

	// scrollback holds main-screen lines that scrolled off the top.
	scrollback        vtScrollback
	scrollbackScratch []byte

	attrs      vtAttrs
	top        int // scroll region, 0-based inclusive
	bottom     int
	originMode bool
	autowrap   bool
	insertMode bool
	tabs       []bool
	g0Graphics bool
	g1Graphics bool
	shiftOut   bool
	// graphemeCluster is DEC private mode 2027: printed code points join
	// into grapheme clusters (vtscreen_grapheme.go). graphemeChanges are the
	// offsets of the output (Written) where it changed since, in order, and
	// graphemeBefore what it was before the first of them
	// (GraphemeClusterAt).
	graphemeCluster bool
	graphemeChanges []int64
	graphemeBefore  bool

	// cursorKnown records that the cursor is where the app's terminal has it
	// too: the last thing that moved it was an absolute position (CUP or HVP
	// outside origin mode), followed only by sequences that move the cursor
	// in neither. The two differ on many other moves (a pending wrap, LNM,
	// per-buffer margins, sequences one of them ignores), so anything else
	// leaves the cursor unknown until the next absolute position.
	// kittyPlacementPending marks a chunked Kitty transmission whose last
	// chunk places an image, which moves the client's cursor.
	cursorKnown           bool
	kittyPlacementPending bool
	// absoluteUntrusted records output after which even a CUP may land
	// elsewhere in the app's terminal: origin mode, which it saves and
	// restores differently, or a CSI the model dropped (ignored, cut short or
	// too long to keep), which could hide it. Only a reset clears it.
	// sizeUnsynced records a resize request (CSI 8 t), or a dropped CSI that
	// could hide one, which the app's terminal may have acted on; only the
	// next real resize clears it.
	absoluteUntrusted bool
	sizeUnsynced      bool
	// decoderInString records that the model ended a string the app's
	// output decoder is still inside: that decoder ends strings only at BEL
	// or ESC \, and holds everything after until one arrives. lastByteESC
	// tracks the byte before, to see an ESC \ in any state.
	decoderInString bool
	lastByteESC     bool
	// afterAbandon records that an ESC abandoned the sequence before it. The
	// output decoder of older app versions can misframe the sequence that ESC
	// starts (in insert mode it injects ICH into its parameters), so that one
	// cannot make the cursor known.
	afterAbandon bool

	savedMain vtSavedCursor
	savedAlt  vtSavedCursor

	lastPrinted rune

	// redrewInPlace records that output moved the cursor back up to an
	// earlier row, which a program printing line after line never does; see
	// TakeRedrewInPlace.
	redrewInPlace bool

	// Kitty unicode-placeholder bookkeeping. A rendered frame reproduces the
	// placeholder cells but never the APC image transmissions that fill them
	// (the parser skips APC strings), so a replay built from RenderFrame must
	// re-send the images those cells point at. kittyPlaceholderOrder is the
	// bounded, insertion-ordered set of ids, kittyPending is the placeholder
	// cell still accepting diacritics, and kittyLast is the previous one, whose
	// high byte a following cell with the same colours inherits.
	kittyPlaceholderIDs   map[string]struct{}
	kittyPlaceholderOrder []string
	kittyPending          vtKittyPlaceholder
	kittyLast             vtKittyPlaceholder
	// kittyEvictedPlaceholders has bit n set once a line the scrollback
	// dropped held a placeholder cell whose image id's low byte is n. The
	// client keeps a longer scrollback, so it may still hold that cell.
	kittyEvictedPlaceholders [4]uint64
	// kittyDirect are the direct Kitty placements the client keeps,
	// kittyStores what it holds in the image store of the main screen and
	// of the alternate one, and kittyChunk a transmission still arriving;
	// see vtscreen_kitty_placements.go.
	kittyDirect []vtKittyPlacement
	kittyStores [2]vtKittyStore
	kittyChunk  vtKittyChunk
	// kittyCommands are the latest commands that placed an image at the
	// cursor on the main screen (vtKittyCommand). written counts the bytes
	// Write has read, escAt is the offset of the last ESC among them, and
	// kittyAPCStart that of the ESC that began the APC string being read.
	kittyCommands []vtKittyCommand
	written       int64
	escAt         int64
	kittyAPCStart int64
	// kittyColumnLost is set once an image placed at the cursor on the main
	// screen moved the client's cursor past it, which the model does not
	// follow, until the main screen's column is set again.
	kittyColumnLost bool

	// Semantic prompt (OSC 133) state of each screen, and the shell status
	// the app keeps from both; see vtscreen_prompt.go.
	semMain vtSemanticState
	semAlt  vtSemanticState
	shell   vtShellState

	// trail is what a catch-up needs to know about the output read so far;
	// see vtscreen_catchup.go.
	trail vtTrail
	links vtLinks

	parser vtParser
}

// vtKittyPlaceholder is the state of one placeholder cell while its row,
// column and high-byte diacritics arrive. Mirror of _PendingKittyPlaceholder in
// third_party/xterm/lib/src/terminal.dart.
type vtKittyPlaceholder struct {
	valid      bool
	fg         vtColor
	ul         vtColor
	highByte   uint32
	diacritics int
}

// imageID derives the Kitty image id the placeholder refers to exactly as the
// client does: a 24-bit RGB foreground carries the low 24 bits, an indexed
// foreground the low 8, and the third diacritic supplies bits 24-31.
func (p vtKittyPlaceholder) imageID() uint32 {
	var low uint32
	switch p.fg.kind {
	case vtColorRGB:
		low = uint32(p.fg.r)<<16 | uint32(p.fg.g)<<8 | uint32(p.fg.b)
	case vtColorIndexed:
		low = uint32(p.fg.index)
	}
	return low | p.highByte<<24
}

const (
	vtScrollbackLimit = 1000
	// vtScrollbackByteLimit bounds the rendered scrollback as a whole: a wide
	// grid with per-cell renditions can make one line tens of kilobytes.
	vtScrollbackByteLimit = 1 << 20
	// Bounds on the grid a client can ask for: a malformed size must not
	// allocate an unbounded pair of cell grids.
	vtMaxColumns = 4096
	vtMaxRows    = 1024
	vtMaxCells   = 400_000
	// Per-sequence parser bounds; longer input is ignored, never retained.
	vtIntermediateLimit = 8
	// vtCombiningLimit bounds the code points a cell keeps after its base,
	// as the client's cells do; any more are dropped.
	vtCombiningLimit = 15
	// kittyPlaceholderRune is the Kitty graphics unicode placeholder code
	// point; a cell holding it displays part of an image instead of a glyph.
	kittyPlaceholderRune = rune(0x10EEEE)
	// vtKittyPlaceholderIDLimit bounds the retained placeholder id set: a
	// frame can only reference so many images, and the ids are kept only so a
	// replay can re-send the transmissions behind them.
	vtKittyPlaceholderIDLimit = 256
)

// clampVTSize bounds a requested geometry to something a terminal can show.
func clampVTSize(width, height int) (int, int) {
	if width <= 0 {
		width = defaultColumns
	}
	if height <= 0 {
		height = defaultRows
	}
	width = clampInt(width, 1, vtMaxColumns)
	height = clampInt(height, 1, vtMaxRows)
	for width*height > vtMaxCells {
		if height > width {
			height = vtMaxCells / width
		} else {
			width = vtMaxCells / height
		}
	}
	return width, height
}

const (
	vtScrollbackSlabSize    = 16 * 1024
	vtScrollbackSlabMaxLine = 2048
)

// vtScrollback holds scrolled-off lines, oldest first, in a ring, so evicting
// the oldest line from a full history costs the same however long it is.
type vtScrollback struct {
	lines     []vtScrollbackLine
	head      int // index in lines of the oldest line
	n         int
	bytes     int
	byteLimit int // overrides vtScrollbackByteLimit when positive (used by tests)
	lineLimit int // overrides vtScrollbackLimit when positive (used by tests)
	slab      []byte
	slabOff   int
}

func (b *vtScrollback) maxBytes() int {
	if b.byteLimit > 0 {
		return b.byteLimit
	}
	return vtScrollbackByteLimit
}

func (b *vtScrollback) maxLines() int {
	if b.lineLimit > 0 {
		return b.lineLimit
	}
	return vtScrollbackLimit
}

// copyBytes returns an immutable copy of src, carving from a shared slab for
// typical lines so steady-state scrolling avoids per-line heap allocations.
func (b *vtScrollback) copyBytes(src []byte) []byte {
	n := len(src)
	if n == 0 {
		return nil
	}
	if n > vtScrollbackSlabMaxLine {
		return bytes.Clone(src)
	}
	if len(b.slab)-b.slabOff < n {
		b.slab = make([]byte, vtScrollbackSlabSize)
		b.slabOff = 0
	}
	start := b.slabOff
	end := start + n
	b.slabOff = end
	dst := b.slab[start:end:end]
	copy(dst, src)
	return dst
}

// vtScrollbackLine is one line rendered to escape sequences (attributes
// included, rendition left at default), far cheaper than cell rows and exactly
// what RenderFrame emits, and whether it is the soft-wrapped continuation of
// the line before it.
type vtScrollbackLine struct {
	text    []byte
	wrapped bool
	// prompt is the line's semantic prompt row mark (vtPromptNone, ...), and
	// sem the semantic content of its cells (vtScrollbackSem), which the
	// rendered text cannot carry.
	prompt uint8
	sem    []uint8
}

// size is what the line counts against vtScrollbackByteLimit.
func (l *vtScrollbackLine) size() int { return len(l.text) + len(l.sem) }

func (b *vtScrollback) len() int { return b.n }

// at returns the i-th line, oldest first.
func (b *vtScrollback) at(i int) *vtScrollbackLine {
	return &b.lines[(b.head+i)%len(b.lines)]
}

func (b *vtScrollback) push(line vtScrollbackLine) {
	if b.n == len(b.lines) {
		grown := make([]vtScrollbackLine, max(16, 2*b.n))
		for i := range b.n {
			grown[i] = *b.at(i)
		}
		b.lines, b.head = grown, 0
	}
	b.n++
	*b.at(b.n - 1) = line
	b.bytes += line.size()
}

// popFront evicts the oldest line.
func (b *vtScrollback) popFront() {
	line := b.at(0)
	b.bytes -= line.size()
	*line = vtScrollbackLine{}
	b.head = (b.head + 1) % len(b.lines)
	b.n--
}

// popBack removes and returns the newest line.
func (b *vtScrollback) popBack() vtScrollbackLine {
	line := b.at(b.n - 1)
	out := *line
	*line = vtScrollbackLine{}
	b.n--
	b.bytes -= out.size()
	return out
}

// clear empties the ring, keeping its storage.
func (b *vtScrollback) clear() {
	clear(b.lines)
	b.head, b.n, b.bytes = 0, 0, 0
	b.slab, b.slabOff = nil, 0
}

// clone copies the ring; the rendered lines are never mutated and are shared.
func (b *vtScrollback) clone() vtScrollback {
	c := vtScrollback{lines: make([]vtScrollbackLine, b.n), n: b.n, bytes: b.bytes, byteLimit: b.byteLimit, lineLimit: b.lineLimit}
	for i := range c.lines {
		c.lines[i] = *b.at(i)
	}
	return c
}

type vtGrid struct {
	rows [][]vtCell
	// wrapped[i] marks rows[i] as the soft-wrapped continuation of the row
	// above it, as BufferLine.isWrapped does in the client: autowrap sets it
	// and erasing the row clears it. A width change reflows the main grid
	// along it.
	wrapped []bool
	// prompt[i] is the semantic prompt mark of rows[i] (vtPromptNone, ...),
	// as BufferLine.semanticPrompt in the client: it moves with the row and
	// an erase of the whole row clears it.
	prompt      []uint8
	cursorRow   int
	cursorCol   int
	pendingWrap bool
}

type vtSavedCursor struct {
	// valid records a DECSC; the zero value is the power-up state DECRC
	// restores otherwise, whose row a resize can still move.
	valid bool
	row   int
	col   int
	// pendingWrap is a cursor saved past the last glyph of a full row: the
	// client keeps it at viewWidth and DECRC restores the deferred wrap.
	pendingWrap bool
	attrs       vtAttrs
	originMode  bool
	g0Graphics  bool
	g1Graphics  bool
	shiftOut    bool
	// kittyColumnLost is the screen's when it was saved: DECRC puts back
	// the column the client's cursor had then.
	kittyColumnLost bool
}

// untouched reports a cursor never saved that no resize moved, which DECRC
// restores as the power-up state, home with the default rendition.
func (c vtSavedCursor) untouched() bool {
	return !c.valid && c.row == 0 && c.col == 0
}

// vtCell holds one grid cell. r == 0 means blank. width is 1 or 2 for a cell
// that starts a glyph and 0 for the continuation cell of a wide glyph.
type vtCell struct {
	r rune
	// link is the hyperlink the cell was written in (vtLinks), or 0. It takes no
	// room here.
	link  uint32
	comb  []rune
	width uint8
	// sem is what the cell was written as (vtSemOutput, ...).
	sem   uint8
	attrs vtAttrs
}

func (c vtCell) blank() bool {
	return (c.r == 0 || c.r == ' ') && len(c.comb) == 0 && c.width != 0
}

// unwritten reports a cell nothing was written to, or one an erase cleared;
// a written space does not count.
func (c vtCell) unwritten() bool {
	return c.r == 0 && len(c.comb) == 0 && c.width != 0
}

func (c vtCell) isDefaultUnwritten() bool {
	return c.unwritten() && c.attrs == (vtAttrs{})
}

type vtColorKind uint8

const (
	vtColorDefault vtColorKind = iota
	vtColorIndexed
	vtColorRGB
)

type vtColor struct {
	kind  vtColorKind
	index uint8
	r     uint8
	g     uint8
	b     uint8
}

const (
	vtAttrBold uint16 = 1 << iota
	vtAttrDim
	vtAttrItalic
	vtAttrBlink
	vtAttrInverse
	vtAttrHidden
	vtAttrStrike
)

type vtAttrs struct {
	fg      vtColor
	bg      vtColor
	ul      vtColor
	flags   uint16
	ulStyle uint8 // 0 none, 1 single, 2 double, 3 curly, 4 dotted, 5 dashed
}

func newTerminalScreen(width, height int) *terminalScreen {
	width, height = clampVTSize(width, height)
	s := &terminalScreen{width: width, height: height, graphemeCluster: true, graphemeBefore: true}
	s.main = newVTGrid(width, height)
	s.alt = newVTGrid(width, height)
	s.resetState()
	return s
}

func newVTGrid(width, height int) vtGrid {
	g := vtGrid{rows: make([][]vtCell, height), wrapped: make([]bool, height), prompt: make([]uint8, height)}
	for i := range g.rows {
		g.rows[i] = newVTRow(width)
	}
	return g
}

func newVTRow(width int) []vtCell {
	row := make([]vtCell, width)
	for i := range row {
		row[i].width = 1
	}
	return row
}

func (s *terminalScreen) resetState() {
	s.softReset()
	s.setGraphemeCluster(true)
	s.tabs = make([]bool, s.width)
	for i := 8; i < s.width; i += 8 {
		s.tabs[i] = true
	}
	s.parser = vtParser{}
}

// Reset is RIS: both grids are cleared and every mode returns to its default.
// The scrollback is kept.
func (s *terminalScreen) Reset() {
	s.cursorKnown = false
	s.kittyPlacementPending = false
	// The app's terminal keeps a size it was asked for through a reset, so
	// sizeUnsynced stays.
	s.absoluteUntrusted = false
	s.main = newVTGrid(s.width, s.height)
	s.alt = newVTGrid(s.width, s.height)
	s.altActive = false
	// The placeholder id set is kept with the scrollback that references it;
	// a frame rendered after RIS still reproduces those cells.
	s.kittyPending = vtKittyPlaceholder{}
	s.kittyLast = vtKittyPlaceholder{}
	// Nothing is left for REP to repeat, as in the client.
	s.lastPrinted = 0
	s.links.open = false
	// The client clears both screens' placements but keeps the images, with
	// their virtual placements, and a transmission still open (fullReset).
	s.kittyDirect = nil
	s.kittyStores[0].relative, s.kittyStores[1].relative = nil, nil
	s.semMain = vtSemanticState{}
	s.semAlt = vtSemanticState{}
	s.shell = vtShellState{}
	s.kittyColumnLost = false
	s.resetState()
}

func (s *terminalScreen) Size() (int, int) {
	return s.width, s.height
}

func (s *terminalScreen) AlternateScreenActive() bool {
	return s.altActive
}

func (s *terminalScreen) grid() *vtGrid {
	if s.altActive {
		return &s.alt
	}
	return &s.main
}

// CursorPosition is 0-based and absolute on the active grid.
func (s *terminalScreen) CursorPosition() (int, int) {
	g := s.grid()
	return g.cursorRow, g.cursorCol
}

// CursorPositionReport is the app terminal's answer to a cursor position
// query (CSI 6 n): the 1-based row and column of the cursor. ok is false
// unless the model knows the app's terminal has its cursor in the same place;
// see cursorKnown.
func (s *terminalScreen) CursorPositionReport() (report []byte, ok bool) {
	if !s.cursorKnown {
		return nil, false
	}
	row, col := s.CursorPosition()
	out := append([]byte(nil), "\x1b["...)
	out = strconv.AppendInt(out, int64(row+1), 10)
	out = append(out, ';')
	out = strconv.AppendInt(out, int64(col+1), 10)
	return append(out, 'R'), true
}

// escapeKeepsCursor reports whether an ESC sequence leaves the cursor where
// it was in both the model and the app's terminal: keypad modes, a stray
// string terminator, and charset designations.
func escapeKeepsCursor(intermediates []byte, final byte) bool {
	if len(intermediates) == 0 {
		return final == '=' || final == '>' || final == '\\'
	}
	return len(intermediates) == 1 && bytes.IndexByte([]byte("()*+"), intermediates[0]) >= 0
}

// csiKeepsCursor reports whether a CSI sequence leaves the cursor where it
// was in both the model and the app's terminal. With the cursor known there
// is no pending wrap, so erasing in the display or line moves nothing either.
func csiKeepsCursor(p *vtParser, final byte) bool {
	switch string(p.intermediates) {
	case "":
	case "$":
		return final == 'p' // DECRQM
	case " ":
		return final == 'q' // DECSCUSR
	default:
		return false
	}
	switch final {
	case 'm', 'n', 'c':
		return true
	case 'J', 'K':
		return p.private == 0
	case 'q':
		return p.private == '>' // XTVERSION
	case 'u':
		// Kitty keyboard flags; a plain CSI u restores an SCO cursor.
		return p.private == '>' || p.private == '<' || p.private == '=' ||
			p.private == '?'
	case 'h', 'l':
		if p.private != '?' {
			return false
		}
		for _, group := range p.csiParams() {
			if !cursorNeutralPrivateMode(group[0]) {
				return false
			}
		}
		return true
	}
	return false
}

// distrustCursor notes a CSI the model dropped or cut short, which the app's
// terminal may have run as a mode change or a resize: the cursor is unknown,
// and stays so through CUPs until a reset and a real resize.
func (s *terminalScreen) distrustCursor() {
	s.stray()
	s.absoluteUntrusted = true
	s.sizeUnsynced = true
}

// noteUnsyncedCursorState records sequences after which a CUP may no longer
// land in the same place in the model and the app's terminal.
func (s *terminalScreen) noteUnsyncedCursorState(final byte) {
	p := &s.parser
	if p.truncated {
		s.distrustCursor()
		return
	}
	// The app's terminal runs mode changes and window operations whatever
	// intermediates they carry.
	groups := p.csiParams()
	switch {
	case p.private == '?' && (final == 'h' || final == 'l'):
		for _, group := range groups {
			if group[0] == 6 {
				s.absoluteUntrusted = true
			}
		}
	case (p.private == 0 || p.private == '?') && final == 't' && len(groups) > 0 &&
		groups[0][0] == 8:
		s.sizeUnsynced = true
	}
}

// cursorNeutralPrivateMode reports whether setting or resetting DEC private
// mode leaves the cursor in place in both the model and the app's terminal.
func cursorNeutralPrivateMode(mode int) bool {
	switch mode {
	case 1, 12, 25, 67, 1000, 1002, 1003, 1004, 1005, 1006, 1007, 1015, 1016,
		2004, 2026, 2027, 2031, 2033, 5522:
		return true
	}
	return false
}

// Clone returns an independent deep copy.
func (s *terminalScreen) Clone() *terminalScreen {
	if s == nil {
		return nil
	}
	c := *s
	c.main = s.main.clone()
	c.alt = s.alt.clone()
	c.scratchRows = nil
	c.scrollbackScratch = nil
	c.scrollback = s.scrollback.clone()
	c.tabs = append([]bool(nil), s.tabs...)
	c.parser = s.parser.clone()
	c.links.kept = slices.Clone(s.links.kept)
	c.kittyPlaceholderOrder = append([]string(nil), s.kittyPlaceholderOrder...)
	c.kittyDirect = append([]vtKittyPlacement(nil), s.kittyDirect...)
	c.kittyCommands = append([]vtKittyCommand(nil), s.kittyCommands...)
	c.graphemeChanges = slices.Clone(s.graphemeChanges)
	for i, store := range s.kittyStores {
		c.kittyStores[i] = store.clone()
	}
	if s.kittyPlaceholderIDs != nil {
		c.kittyPlaceholderIDs = make(map[string]struct{}, len(s.kittyPlaceholderIDs))
		for id := range s.kittyPlaceholderIDs {
			c.kittyPlaceholderIDs[id] = struct{}{}
		}
	}
	return &c
}

func (g vtGrid) clone() vtGrid {
	c := g
	c.rows = make([][]vtCell, len(g.rows))
	for i, row := range g.rows {
		c.rows[i] = cloneVTRow(row)
	}
	c.wrapped = append([]bool(nil), g.wrapped...)
	c.prompt = append([]uint8(nil), g.prompt...)
	return c
}

func cloneVTRow(row []vtCell) []vtCell {
	out := make([]vtCell, len(row))
	copy(out, row)
	for i := range out {
		if len(out[i].comb) > 0 {
			out[i].comb = append([]rune(nil), out[i].comb...)
		}
	}
	return out
}

// Resize changes both grids to width x height. The main grid reflows its
// soft-wrapped lines to a new width as the client does (reflowMain); the
// alternate grid is cut.
func (s *terminalScreen) Resize(width, height int) {
	if width <= 0 || height <= 0 {
		return
	}
	width, height = clampVTSize(width, height)
	if width == s.width && height == s.height {
		return
	}
	// Both sides move the cursor on a resize, by rules the model does not
	// track closely enough to answer for the client. The size itself is in
	// step again.
	s.cursorKnown = false
	s.sizeUnsynced = false
	s.trail.barriers++
	s.resizeMain(width, height)
	s.resizeAlt(width, height)
	s.links.resized(s.width, width, height)
	if s.links.open {
		s.stray()
	}
	if width != s.width {
		tabs := make([]bool, width)
		for i := range tabs {
			if i < len(s.tabs) {
				tabs[i] = s.tabs[i]
			} else {
				tabs[i] = i%8 == 0
			}
		}
		s.tabs = tabs
	}
	oldWidth := s.width
	s.width = width
	s.height = height
	s.top = 0
	s.bottom = height - 1
	for _, saved := range []*vtSavedCursor{&s.savedMain, &s.savedAlt} {
		// The client keeps a deferred wrap as the column past the old edge
		// and clamps it like any other saved column, so a resize ends it.
		if saved.pendingWrap {
			saved.col = oldWidth
			saved.pendingWrap = false
		}
		saved.row = clampInt(saved.row, 0, height-1)
		if saved.col >= width {
			saved.col = width - 1
		}
	}
}

// resizeMain follows the client's Buffer.resize for the main screen: the
// height changes first, at the old width, and only then is every line
// reflowed to the new width.
func (s *terminalScreen) resizeMain(width, height int) {
	g := &s.main
	rows, cursorRow := len(g.rows), g.cursorRow
	s.resizeMainRows(g, s.width, height)
	s.kittyMainRowsResized(rows, cursorRow)
	// The saved cursor, which ?1049l restores, moves with the rows the height
	// change scrolled, as the client's does (Buffer.resize).
	s.savedMain.row += g.cursorRow - cursorRow
	for len(g.rows) < height {
		g.rows = append(g.rows, newVTRow(s.width))
		g.wrapped = append(g.wrapped, false)
		g.prompt = append(g.prompt, vtPromptNone)
	}
	// The cursor's cell, past the last column when a wrap is pending, for
	// the reflow to carry along.
	cursorX := g.cursorCol
	if g.pendingWrap {
		cursorX = s.width
	}
	s.clampVTCursor(g, width, height)
	if width != s.width {
		// A cursor right after its line's text, or with a wrap pending, is
		// where printing that text at the new width leaves it.
		followsText := cursorX >= s.width ||
			cursorX == vtTrimmedLength(g.rows[g.cursorRow], s.width)
		s.reflowMain(width, height, cursorX, followsText)
	}
}

// resizeAlt cuts the alternate grid to the new size. It has no scrollback, so
// the rows below the cursor go first, blank or not, and then rows leave the
// top so the cursor row survives. This is what tmux and the client do there.
func (s *terminalScreen) resizeAlt(width, height int) {
	g := &s.alt
	for i := range g.rows {
		g.rows[i] = resizeVTRow(g.rows[i], width)
	}
	rows, fromTop, drop := len(g.rows), 0, 0
	if height < len(g.rows) {
		drop = len(g.rows) - height
		if g.cursorRow >= height {
			fromTop = g.cursorRow - height + 1
		}
		if fromTop > 0 {
			g.rows = g.rows[fromTop:]
			g.wrapped = g.wrapped[fromTop:]
			g.prompt = g.prompt[fromTop:]
			g.cursorRow -= fromTop
			s.savedAlt.row -= fromTop
			drop -= fromTop
			// The new top row continues nothing, as in the client.
			g.wrapped[0] = false
		}
		if drop > 0 {
			g.rows = g.rows[:len(g.rows)-drop]
			g.wrapped = g.wrapped[:len(g.wrapped)-drop]
			g.prompt = g.prompt[:len(g.prompt)-drop]
		}
	}
	for len(g.rows) < height {
		g.rows = append(g.rows, newVTRow(width))
		g.wrapped = append(g.wrapped, false)
		g.prompt = append(g.prompt, vtPromptNone)
	}
	s.kittyAltResized(rows, fromTop, drop, width)
	s.clampVTCursor(g, width, height)
}

// clampVTCursor keeps the cursor on the resized grid. A deferred wrap counts
// as the column past the old edge, where the client keeps its cursor, so a
// wider screen leaves the cursor after the glyph that filled the line.
func (s *terminalScreen) clampVTCursor(g *vtGrid, width, height int) {
	if g.pendingWrap {
		g.cursorCol = s.width
	}
	if g.cursorCol >= width {
		g.cursorCol = width - 1
	}
	if g.cursorRow >= height {
		g.cursorRow = height - 1
	}
	g.pendingWrap = false
}

// resizeMainRows changes the main grid's height the way the client terminal
// changes its own (third_party/xterm Buffer.resize). The client keeps its
// picture between frames, so every frame painted from this model has to land
// on the rows the client already shows:
//
//   - Shrinking gives up empty rows below the cursor first, then scrolls rows
//     into the scrollback, keeping rows an application drew below its cursor,
//     such as an agent's input box border, and rows an image is anchored to.
//   - Growing brings scrolled-off lines back above the content while the
//     content reaches the bottom row (the cursor is on it, or something was
//     written there), and adds blank rows once the scrollback runs out.
//     Otherwise it adds blank rows below, as Ghostty and xterm.js do when the
//     cursor is above the bottom row.
//
// Appending blank rows on growth left an inline agent's input box mid-screen,
// with blank rows under it, on every switch back after the phone keyboard
// closed; the agent's footer below its input line keeps it at the bottom. But
// pulling rows back whatever the screen held brought a screen cleared at the
// prompt back above it.
func (s *terminalScreen) resizeMainRows(g *vtGrid, width, height int) {
	if last := len(g.rows) - 1; len(g.rows) < height && g.cursorRow < last && vtRowReclaimable(g.rows[last]) {
		return
	}
	// scrolled counts the rows pushed into the scrollback so far, to find a
	// row's placements, which keep the old row numbers until the resize ends.
	scrolled := 0
	for len(g.rows) > height {
		last := len(g.rows) - 1
		belowCursor := last > g.cursorRow
		switch {
		case belowCursor && vtRowReclaimable(g.rows[last]) && !s.kittyPlacementAnchoredOnMainRow(last+scrolled):
			g.rows = g.rows[:last]
			g.wrapped = g.wrapped[:last]
			g.prompt = g.prompt[:last]
		case g.cursorRow > 0:
			s.pushScrollback(g.rows[0], g.wrapped[0], g.prompt[0])
			g.rows = g.rows[1:]
			g.wrapped = g.wrapped[1:]
			g.prompt = g.prompt[1:]
			g.cursorRow--
			scrolled++
		default:
			g.rows = g.rows[:last]
			g.wrapped = g.wrapped[:last]
			g.prompt = g.prompt[:last]
		}
	}
	restore := min(height-len(g.rows), s.scrollback.len())
	if restore <= 0 {
		return
	}
	rows := make([][]vtCell, restore, height)
	wrapped := make([]bool, restore, height)
	prompt := make([]uint8, restore, height)
	var decoder vtLineDecoder
	for i := restore - 1; i >= 0; i-- {
		line := s.scrollback.popBack()
		rows[i] = line.decode(&decoder, width)
		wrapped[i] = line.wrapped
		prompt[i] = line.prompt
	}
	g.rows = append(rows, g.rows...)
	g.wrapped = append(wrapped, g.wrapped...)
	g.prompt = append(prompt, g.prompt...)
	g.cursorRow += restore
}

// reflowMain rewraps the main screen and its scrollback to a new width as the
// client's Buffer.resize does once it has changed the height: every logical
// line, a row and the soft-wrapped rows under it, is joined and split again at
// the new width (vtReflow), the screen is the last rows of the result, and the
// cursor stays on its cell, cursorX on its row; it keeps its screen row only
// when the reflow drops that cell.
//
// An application that redraws after a width change by moving the cursor up
// over what it drew, as Hermes's prompt_toolkit UI does, counts the rows a
// reflowing terminal lays out. Cutting rows to the new width instead put that
// redraw rows away from where the client put it, so the frame painted from the
// model on the next switch back erased the transcript lines above the prompt.
func (s *terminalScreen) reflowMain(width, height, cursorX int, cursorFollowsText bool) {
	g := &s.main
	history := s.scrollback.len()
	lines := make([]vtLine, 0, history+len(g.rows))
	var backing []vtCell
	if history > 0 {
		backing = make([]vtCell, history*s.width)
	}
	var decoder vtLineDecoder
	for i := range history {
		line := s.scrollback.at(i)
		dst := backing[i*s.width : (i+1)*s.width : (i+1)*s.width]
		lines = append(lines, vtLine{cells: line.decodeInto(&decoder, s.width, dst), wrapped: line.wrapped, prompt: line.prompt})
	}
	for i, row := range g.rows {
		lines = append(lines, vtLine{cells: row, wrapped: g.wrapped[i], prompt: g.prompt[i]})
	}
	cursor := &lines[history+g.cursorRow]
	cursor.anchors = append(cursor.anchors, vtReflowAnchor{id: vtReflowCursorAnchor, x: cursorX})
	s.anchorKittyPlacements(lines, history)
	lines = vtReflow(lines, s.width, width)
	for len(lines) < height {
		lines = append(lines, vtLine{cells: newVTRow(width)})
	}
	screenStart := len(lines) - height
	// The old lines are decoded into lines above; drop them from the ring's
	// storage too, or rows a widening no longer needs stay allocated there.
	s.scrollback.clear()
	for _, line := range lines[:screenStart] {
		s.appendScrollback(line.cells, line.wrapped, line.prompt)
	}
	s.trimScrollback()
	g.rows = make([][]vtCell, height)
	g.wrapped = make([]bool, height)
	g.prompt = make([]uint8, height)
	for i, line := range lines[screenStart:] {
		if history > 0 {
			// Detach live grid rows from the temporary decode slab so it is
			// eligible for collection as soon as reflowMain returns.
			g.rows[i] = cloneVTRow(line.cells)
		} else {
			g.rows[i] = line.cells
		}
		g.wrapped[i] = line.wrapped
		g.prompt[i] = line.prompt
	}
	s.reflowedKittyPlacements(lines, screenStart)
	for i, line := range lines {
		for _, anchor := range line.anchors {
			if anchor.id != vtReflowCursorAnchor {
				continue
			}
			g.cursorRow = clampInt(i-screenStart, 0, height-1)
			g.cursorCol = min(anchor.x, width-1)
			// Past the last column a wrap is pending only for a cursor that
			// follows its text, which now fills the row, and only with
			// autowrap on; any other cursor the new edge cut short sits on
			// the last column.
			g.pendingWrap = anchor.x >= width && cursorFollowsText && s.autowrap
			return
		}
	}
}

// vtRowReclaimable reports whether a row holds nothing a shrink must keep. As
// in the client, a cell counts once anything was written to it, a space
// included; only never-written and erased cells are empty, whatever their
// background.
func vtRowReclaimable(row []vtCell) bool {
	for _, cell := range row {
		if cell.r != 0 || len(cell.comb) != 0 {
			return false
		}
	}
	return true
}

// vtLineDecoder turns stored scrollback lines back into cells. A line is what
// renderVTCells produced: SGR runs and glyphs, with no cursor movement other
// than skips within the row, so writing it onto a scratch row wide enough to
// hold all of it reproduces the cells, which are then cut to width like any
// other row. One scratch row serves every line a decoder reads.
type vtLineDecoder struct {
	scratch *terminalScreen
}

func (d *vtLineDecoder) decode(line []byte, width int) []vtCell {
	return d.decodeInto(line, width, make([]vtCell, width))
}

func (d *vtLineDecoder) decodeInto(line []byte, width int, dst []vtCell) []vtCell {
	if len(line) == 0 {
		for i := range dst {
			dst[i] = vtCell{width: 1}
		}
		return dst
	}
	columns := max(width, renderedLineColumns(line))
	if d.scratch == nil || d.scratch.width < columns {
		d.scratch = newTerminalScreen(columns, 1)
	} else {
		g := &d.scratch.main
		for i := range g.rows[0] {
			g.rows[0][i] = vtCell{width: 1}
		}
		g.cursorRow, g.cursorCol, g.pendingWrap = 0, 0, false
		d.scratch.attrs = vtAttrs{}
	}
	d.scratch.Write(line)
	src := d.scratch.main.rows[0][:width]
	copy(dst, src)
	for i := range dst {
		if len(dst[i].comb) > 0 {
			dst[i].comb = append([]rune(nil), dst[i].comb...)
		}
	}
	// A wide glyph cut in half becomes a blank, as in resizeVTRow.
	if width > 1 && dst[width-1].width == 2 {
		dst[width-1] = vtCell{width: 1}
	}
	return dst
}

// renderedLineColumns bounds the columns a rendered scrollback line covers:
// one per ASCII byte, two per multi-byte glyph, skipping its SGR sequences.
func renderedLineColumns(line []byte) int {
	columns := 0
	for i := 0; i < len(line); {
		b := line[i]
		if b == 0x1b {
			i++
			if i < len(line) && line[i] == '[' {
				i++
				for i < len(line) && (line[i] < 0x40 || line[i] > 0x7e) {
					i++
				}
			}
			i++
			continue
		}
		if b < 0x80 {
			i++
			columns++
			continue
		}
		_, size := utf8.DecodeRune(line[i:])
		i += size
		columns += 2
	}
	return columns
}

func resizeVTRow(row []vtCell, width int) []vtCell {
	if len(row) == width {
		return row
	}
	if len(row) > width {
		row = row[:width]
		// A wide glyph cut in half becomes a blank, but for one a one-column
		// row holds without its second half, as printing it there does.
		if width > 1 && row[width-1].width == 2 {
			row[width-1] = vtCell{width: 1}
		}
		return row
	}
	out := make([]vtCell, width)
	copy(out, row)
	for i := len(row); i < width; i++ {
		out[i].width = 1
	}
	if len(row) == 1 && row[0].width == 2 {
		out[1] = vtOneColumnHalf(row[0])
	}
	return out
}

// vtOneColumnHalf is the second half of wide, a glyph a one-column row holds
// without one, that a wider row has room for: the client writes it past the
// row's end when it prints the glyph there, in the same rendition.
func vtOneColumnHalf(wide vtCell) vtCell {
	return vtCell{width: 0, sem: wide.sem, attrs: wide.attrs}
}

func (s *terminalScreen) pushScrollback(row []vtCell, wrapped bool, prompt uint8) {
	s.appendScrollback(row, wrapped, prompt)
	s.trimScrollback()
}

func (s *terminalScreen) appendScrollback(row []vtCell, wrapped bool, prompt uint8) {
	s.trail.pushed++
	sem, linked := vtScrollbackSem(row)
	s.links.above = max(s.links.above-1, 0)
	if linked {
		s.links.above = max(s.links.above, s.links.reach(row))
		s.trail.barriers++
	}
	s.scrollbackScratch = renderVTCells(s.scrollbackScratch[:0], row)
	s.scrollback.push(vtScrollbackLine{
		text:    s.scrollback.copyBytes(s.scrollbackScratch),
		wrapped: wrapped,
		prompt:  prompt,
		sem:     sem,
	})
}

// trimScrollback drops the oldest lines beyond the line and byte limits. The
// oldest line left has nothing above it to continue, as in a client painted
// from a frame, so it is no longer marked as wrapped.
func (s *terminalScreen) trimScrollback() {
	b := &s.scrollback
	trimmed := false
	for b.len() > b.maxLines() || (b.len() > 0 && b.bytes > b.maxBytes()) {
		s.noteEvictedKittyPlaceholders(b.at(0))
		b.popFront()
		trimmed = true
	}
	if trimmed && b.len() > 0 {
		b.at(0).wrapped = false
	} else if trimmed {
		s.main.wrapped[0] = false
	}
}

// HasVisibleContent reports whether the active grid paints anything: a glyph
// or a coloured background.
func (s *terminalScreen) HasVisibleContent() bool {
	if s == nil {
		return false
	}
	for _, row := range s.grid().rows {
		for _, cell := range row {
			if !cell.blank() || cell.attrs.bg.kind != vtColorDefault ||
				(cell.attrs.flags&vtAttrInverse != 0) {
				return true
			}
		}
	}
	return false
}

// TextRows returns the active grid as plain text, one string per row, with
// trailing spaces trimmed and wide glyphs emitted once.
func (s *terminalScreen) TextRows() []string {
	rows := make([]string, 0, s.height)
	for _, row := range s.grid().rows {
		rows = append(rows, vtRowText(row))
	}
	return rows
}

// PlainTextLines returns plain text rows for the active grid, optionally
// preceded by main-screen scrollback lines when not on the alternate screen.
func (s *terminalScreen) PlainTextLines(includeScrollback bool) []string {
	if s == nil {
		return nil
	}
	var out []string
	if includeScrollback && !s.altActive && s.scrollback.len() > 0 {
		out = make([]string, 0, s.scrollback.len()+s.height)
		var decoder vtLineDecoder
		scratch := make([]vtCell, s.width)
		for i := range s.scrollback.len() {
			scratch = s.scrollback.at(i).decodeInto(&decoder, s.width, scratch)
			out = append(out, vtRowText(scratch))
		}
	} else {
		out = make([]string, 0, s.height)
	}
	for _, row := range s.grid().rows {
		out = append(out, vtRowText(row))
	}
	return out
}

func vtRowText(row []vtCell) string {
	buf := make([]rune, 0, len(row))
	end := len(row)
	for end > 0 && row[end-1].blank() {
		end--
	}
	for _, cell := range row[:end] {
		if cell.width == 0 {
			continue
		}
		if cell.r == 0 {
			buf = append(buf, ' ')
		} else {
			buf = append(buf, cell.r)
		}
		buf = append(buf, cell.comb...)
	}
	return string(buf)
}

// ---- parser ---------------------------------------------------------------

type vtParserState uint8

const (
	vtGround vtParserState = iota
	vtEscape
	vtEscapeIntermediate
	vtCSIEntry
	vtCSIParam
	vtCSIIntermediate
	vtCSIIgnore
	vtOSCString
	vtOSCEscape
	vtSOSString // DCS, SOS, PM, APC: skipped until ST
	vtSOSEscape
)

const vtCSIParamLimit = 64

type vtParser struct {
	state         vtParserState
	params        []byte
	intermediates []byte
	private       byte
	utf8          [4]byte
	utf8Len       int
	utf8Need      int
	// stringUtf8 counts UTF-8 continuation bytes still expected inside an
	// OSC/DCS/APC string, so a 0x9c continuation byte is not taken for ST.
	stringUtf8 int
	// stringKind is the introducer of the DCS, SOS, PM or APC string being
	// skipped. apcHead keeps the start of an APC string, up to its first
	// ';', so a Kitty graphics command's control keys can be read when it
	// ends; apcTruncated records that the keys ran past vtAPCHeadLimit.
	stringKind   byte
	apcHead      []byte
	apcCapture   bool
	apcTruncated bool
	// c1 records that the CSI being parsed began with the 8-bit 0x9b, which
	// the app's terminal does not take for CSI. truncated records that its
	// parameters ran past vtCSIParamLimit.
	c1        bool
	truncated bool
	// oscHead keeps the start of an OSC payload, enough to recognise an
	// iTerm2 inline image.
	oscHead []byte
	// Scratch space reused by csiParams so dispatch allocates nothing.
	values []int
	starts []int
	groups [][]int
}

func (p vtParser) clone() vtParser {
	c := p
	c.params = append([]byte(nil), p.params...)
	c.intermediates = append([]byte(nil), p.intermediates...)
	c.apcHead = append([]byte(nil), p.apcHead...)
	c.oscHead = append([]byte(nil), p.oscHead...)
	c.values, c.starts, c.groups = nil, nil, nil
	return c
}

// inStringRune tracks multi-byte UTF-8 inside a control string and reports
// whether b is part of such a rune (and therefore never a terminator).
func (p *vtParser) inStringRune(b byte) bool {
	if p.stringUtf8 > 0 {
		if b&0xC0 == 0x80 {
			p.stringUtf8--
			return true
		}
		p.stringUtf8 = 0
		return false
	}
	switch {
	case b&0xE0 == 0xC0:
		p.stringUtf8 = 1
	case b&0xF0 == 0xE0:
		p.stringUtf8 = 2
	case b&0xF8 == 0xF0:
		p.stringUtf8 = 3
	default:
		return false
	}
	return true
}

func (p *vtParser) clear() {
	p.params = p.params[:0]
	p.intermediates = p.intermediates[:0]
	p.private = 0
	p.truncated = false
}

// Write parses and applies pane output.
func (s *terminalScreen) Write(data []byte) {
	for i := 0; i < len(data); {
		b := data[i]
		if s.parser.state == vtGround && s.parser.utf8Need == 0 &&
			b >= 0x20 && b < 0x7f {
			n := s.printASCIIRun(data[i:])
			s.written += int64(n)
			i += n
			continue
		}
		s.written++
		s.step(b)
		i++
	}
}

// Written is how many bytes of output the model has read: the offset just
// past the last one, in the terms vtKittyCommand gives offsets in.
func (s *terminalScreen) Written() int64 {
	if s == nil {
		return 0
	}
	return s.written
}

// printASCIIRun writes a run of printable ASCII straight into the grid, the
// common case for transcript text, without the per-byte state machine. It
// returns how many bytes it consumed.
func (s *terminalScreen) printASCIIRun(data []byte) int {
	s.cursorKnown = false
	s.trail.afterGlyph = true
	s.lastByteESC = false
	if s.kittyPending.valid {
		// Printable ASCII is never a placeholder diacritic, so the placeholder
		// cell that was collecting them has ended. print() does this too; the
		// fast path bypasses it.
		s.flushKittyPlaceholder()
	}
	n := 0
	for n < len(data) && data[n] >= 0x20 && data[n] < 0x7f {
		n++
	}
	graphics := s.g0Graphics
	if s.shiftOut {
		graphics = s.g1Graphics
	}
	if graphics || s.insertMode {
		for _, b := range data[:n] {
			s.print(rune(b))
		}
		return n
	}
	g := s.grid()
	i := 0
	for i < n {
		if g.pendingWrap {
			s.print(rune(data[i]))
			i++
			continue
		}
		row := g.rows[g.cursorRow]
		col := g.cursorCol
		count := n - i
		sem := s.semantic().content
		if count > s.width-col {
			count = s.width - col
		}
		if row[col].width == 0 && col > 0 {
			row[col-1] = s.blankCell()
		}
		for j := 0; j < count; j++ {
			row[col+j] = vtCell{r: rune(data[i+j]), width: 1, sem: sem, attrs: s.attrs}
		}
		if col+count < len(row) && row[col+count].width == 0 {
			row[col+count] = blankedHalf(row[col+count])
		}
		s.lastPrinted = rune(data[i+count-1])
		i += count
		if col+count >= s.width {
			g.cursorCol = s.width - 1
			g.pendingWrap = true
		} else {
			g.cursorCol = col + count
		}
	}
	return n
}

func (s *terminalScreen) step(b byte) {
	p := &s.parser
	if s.decoderInString && (b == 0x07 || b == '\\' && s.lastByteESC) {
		s.decoderInString = false
	}
	s.lastByteESC = b == 0x1b
	if s.lastByteESC {
		s.escAt = s.written - 1
	}
	switch p.state {
	case vtGround:
		if p.utf8Need > 0 {
			if b&0xC0 == 0x80 {
				p.utf8[p.utf8Len] = b
				p.utf8Len++
				if p.utf8Len == p.utf8Need {
					r, size := utf8.DecodeRune(p.utf8[:p.utf8Len])
					if size != p.utf8Len {
						// The app's terminal may print several replacements.
						s.stray()
					}
					p.utf8Need = 0
					p.utf8Len = 0
					s.print(r)
				}
				return
			}
			// Invalid continuation: emit a replacement and reprocess b.
			p.utf8Need = 0
			p.utf8Len = 0
			s.stray()
			s.print(utf8.RuneError)
		}
		switch {
		case b == 0x1b:
			p.state = vtEscape
			p.clear()
		case b < 0x20 || b == 0x7f:
			s.execute(b)
		case b < 0x80:
			s.print(rune(b))
		case b == 0x9b:
			// Raw 8-bit CSI, as the server's own output parser reads it. The
			// app's terminal prints it as a replacement character instead.
			p.state = vtCSIEntry
			p.clear()
			p.c1 = true
			s.stray()
		case b == 0x9d:
			p.state = vtOSCString
			p.stringUtf8 = 0
			p.oscHead = p.oscHead[:0]
			s.stray()
		case b == 0x90:
			p.beginString('P')
			s.stray()
		case b == 0x9c:
			// A stray string terminator.
			s.stray()
		case b&0xE0 == 0xC0:
			p.utf8[0] = b
			p.utf8Len = 1
			p.utf8Need = 2
		case b&0xF0 == 0xE0:
			p.utf8[0] = b
			p.utf8Len = 1
			p.utf8Need = 3
		case b&0xF8 == 0xF0:
			p.utf8[0] = b
			p.utf8Len = 1
			p.utf8Need = 4
		default:
			s.stray()
			s.print(utf8.RuneError)
		}
	case vtEscape:
		switch {
		case b == 0x1b:
			s.stray()
			s.afterAbandon = true
			p.clear()
		case b == '[':
			p.state = vtCSIEntry
			p.clear()
			p.c1 = false
		case b == ']':
			p.state = vtOSCString
			p.stringUtf8 = 0
			p.oscHead = p.oscHead[:0]
		case b == 'P' || b == 'X' || b == '^' || b == '_':
			p.beginString(b)
			s.trail.barriers++
			// Another ESC would have begun the sequence again, so the last
			// one began this one.
			s.kittyAPCStart = s.escAt
		case b >= 0x20 && b <= 0x2f:
			p.intermediates = append(p.intermediates, b)
			p.state = vtEscapeIntermediate
		case b < 0x20:
			s.execute(b)
		default:
			p.state = vtGround
			s.escapeDispatch(b)
		}
	case vtEscapeIntermediate:
		switch {
		case b == 0x1b:
			s.stray()
			s.afterAbandon = true
			p.state = vtEscape
			p.clear()
		case b >= 0x20 && b <= 0x2f:
			if len(p.intermediates) < vtIntermediateLimit {
				p.intermediates = append(p.intermediates, b)
			} else {
				s.stray()
				p.state = vtCSIIgnore
			}
		case b < 0x20:
			s.execute(b)
		default:
			p.state = vtGround
			s.escapeDispatch(b)
		}
	case vtCSIEntry, vtCSIParam, vtCSIIntermediate, vtCSIIgnore:
		s.stepCSI(b)
	case vtOSCString:
		switch {
		case p.inStringRune(b):
			if keepsOSC(p.oscHead) {
				p.oscHead = append(p.oscHead, b)
			}
		case b == 0x07:
			p.state = vtGround
			s.endOSC()
		case b == 0x9c:
			p.state = vtGround
			s.endStringEarly()
		case b == 0x1b:
			p.state = vtOSCEscape
		case b == 0x18 || b == 0x1a:
			p.state = vtGround
			s.endStringEarly()
		default:
			if len(p.oscHead) < vtOSCHeadLimit || keepsOSC(p.oscHead) ||
				(len(p.oscHead) < vtSemanticOSCLimit && isSemanticPromptOSC(p.oscHead)) {
				p.oscHead = append(p.oscHead, b)
			}
		}
	case vtOSCEscape:
		if b == '\\' {
			p.state = vtGround
			s.endOSC()
		} else if b == 0x1b {
			p.state = vtOSCEscape
		} else {
			// Not a string terminator: xterm treats ESC as ending the OSC and
			// starts a new escape sequence with this byte.
			s.endStringEarly()
			p.state = vtEscape
			p.clear()
			s.step(b)
		}
	case vtSOSString:
		switch {
		case p.inStringRune(b):
		case b == 0x1b:
			p.state = vtSOSEscape
		case b == 0x9c:
			p.state = vtGround
			s.endString()
			s.endStringEarly()
		case b == 0x18, b == 0x1a:
			// A cancelled string runs nothing, and a cancelled graphics
			// command abandons the transmission it continued
			// (graphicsCommandAbort).
			if p.stringKind == '_' && len(p.apcHead) > 0 && p.apcHead[0] == 'G' {
				s.abandonKittyChunk()
			}
			p.state = vtGround
			p.beginString(0)
			s.endStringEarly()
		case b == 0x07:
			// The app's terminal ends a DCS or APC string here and prints
			// what follows, which the model keeps skipping. It skips SOS
			// and PM up to ST, as the model does, but this state does not
			// tell those apart.
			s.stray()
		default:
			if p.apcCapture {
				switch {
				case b == ';':
					p.apcCapture = false
				case len(p.apcHead) >= vtAPCHeadLimit:
					p.apcCapture = false
					p.apcTruncated = true
				default:
					p.apcHead = append(p.apcHead, b)
				}
			}
		}
	case vtSOSEscape:
		if b == '\\' {
			p.state = vtGround
			s.endString()
		} else if b != 0x1b {
			// The app's terminal ends the string here and runs what follows
			// as a new sequence, a mode change for all the model knows (tmux
			// passthrough wraps whole sequences this way); the model keeps
			// skipping.
			s.distrustCursor()
			p.state = vtSOSString
		}
	}
}

// vtAPCHeadLimit bounds how much of an APC string the parser keeps. Kitty
// graphics control keys fit well within it, and a longer header is treated
// as a placement.
const vtAPCHeadLimit = 256

// vtOSCHeadLimit bounds how much of an OSC payload the parser keeps.
const vtOSCHeadLimit = 32

// endOSC finishes an OSC string. The app places an iTerm2 inline image
// (OSC 1337 ; File=...) like a Kitty one, moving the cursor past it.
func (s *terminalScreen) endOSC() {
	if bytes.HasPrefix(s.parser.oscHead, []byte("1337;File=")) {
		s.cursorKnown = false
	}
	if isSemanticPromptOSC(s.parser.oscHead) {
		s.applySemanticPromptOSC(s.parser.oscHead)
	}
	s.noteOSC(s.parser.oscHead)
	s.parser.oscHead = s.parser.oscHead[:0]
}

// AtGround reports whether the parser is between sequences and characters,
// where a byte starts something new in the app's terminal too.
func (s *terminalScreen) AtGround() bool {
	return s.parser.state == vtGround && s.parser.utf8Need == 0
}

// endStringEarly notes a string the model ended where the app's output
// decoder did not: at an 8-bit ST, a CAN or SUB, or an ESC that starts a new
// sequence. The decoder holds everything after it until a BEL or ESC \.
func (s *terminalScreen) endStringEarly() {
	s.stray()
	s.decoderInString = true
}

// beginString starts skipping a DCS, SOS, PM or APC string; kind is its
// introducer ('P', 'X', '^' or '_'), or 0 to drop the state of the last one.
func (p *vtParser) beginString(kind byte) {
	if kind != 0 {
		p.state = vtSOSString
	}
	p.stringUtf8 = 0
	p.stringKind = kind
	p.apcHead = p.apcHead[:0]
	p.apcCapture = kind == '_'
	p.apcTruncated = false
}

// endString finishes a skipped string. Only a Kitty graphics APC is read.
// The app's terminal skips SOS and PM strings too, but answers some DCS
// requests the model does not follow, so a DCS leaves the cursor unknown.
func (s *terminalScreen) endString() {
	p := &s.parser
	kind, head, truncated := p.stringKind, p.apcHead, p.apcTruncated
	p.beginString(0)
	if kind != '_' {
		if kind == 'P' {
			s.cursorKnown = false
		}
		return
	}
	if len(head) == 0 || head[0] != 'G' {
		return
	}
	s.observeKittyGraphics(head[1:], truncated)
	if truncated {
		// Keys past the limit were not read; assume the command places an
		// image, whether now or with a later chunk.
		s.stray()
		s.kittyPlacementPending = true
		return
	}
	action, hasAction, noMove, virtual, more := byte('t'), false, false, false, false
	for _, field := range bytes.Split(head[1:], []byte{','}) {
		key, value, _ := bytes.Cut(field, []byte{'='})
		switch {
		case bytes.Equal(key, []byte("a")) && len(value) == 1:
			action, hasAction = value[0], true
		case bytes.Equal(key, []byte("C")):
			noMove = bytes.Equal(value, []byte("1"))
		case bytes.Equal(key, []byte("U")), bytes.Equal(key, []byte("P")):
			// Like Kitty, the client reads U as set for any non-zero value,
			// and a placement relative to a parent (P) never moves the
			// cursor either.
			virtual = virtual || kittyNonZero(string(value))
		case bytes.Equal(key, []byte("m")):
			more = bytes.Equal(value, []byte("1"))
		}
	}
	if hasAction {
		s.kittyPlacementPending = false
	}
	// The client moves its cursor past a placed image unless the command
	// says C=1 or makes a virtual placement (U=1). A chunked transmission
	// names its action only in the first chunk and places the image with
	// the last one (m=0).
	switch {
	case (action == 'T' || action == 'p') && !noMove && !virtual:
		s.stray()
		s.kittyPlacementPending = more
	case !hasAction && s.kittyPlacementPending && !more:
		s.stray()
		s.kittyPlacementPending = false
	}
}

func (s *terminalScreen) stepCSI(b byte) {
	p := &s.parser
	switch {
	case b == 0x1b:
		// An abandoned CSI is not modelled the way the app's terminal treats
		// it, so neither is the cursor after it.
		s.distrustCursor()
		s.afterAbandon = true
		p.state = vtEscape
		p.clear()
		return
	case b == 0x18 || b == 0x1a:
		s.distrustCursor()
		p.state = vtGround
		return
	case b < 0x20:
		s.execute(b)
		return
	case b == 0x7f:
		return
	}
	switch p.state {
	case vtCSIEntry:
		switch {
		case b >= '0' && b <= '9' || b == ';' || b == ':':
			p.params = append(p.params, b)
			p.state = vtCSIParam
		case b >= '<' && b <= '?':
			p.private = b
			p.state = vtCSIParam
		case b >= 0x20 && b <= 0x2f:
			p.intermediates = append(p.intermediates, b)
			p.state = vtCSIIntermediate
		default:
			p.state = vtGround
			s.csiDispatch(b)
		}
	case vtCSIParam:
		switch {
		case b >= '0' && b <= '9' || b == ';' || b == ':':
			if len(p.params) < vtCSIParamLimit {
				p.params = append(p.params, b)
			} else {
				p.truncated = true
			}
		case b >= '<' && b <= '?':
			// The app's terminal reads such a sequence differently, as a
			// mode change for all the model knows.
			s.distrustCursor()
			p.state = vtCSIIgnore
		case b >= 0x20 && b <= 0x2f:
			p.intermediates = append(p.intermediates, b)
			p.state = vtCSIIntermediate
		default:
			p.state = vtGround
			s.csiDispatch(b)
		}
	case vtCSIIntermediate:
		switch {
		case b >= 0x20 && b <= 0x2f:
			if len(p.intermediates) < vtIntermediateLimit {
				p.intermediates = append(p.intermediates, b)
			} else {
				s.distrustCursor()
				p.state = vtCSIIgnore
			}
		case b >= 0x40 && b <= 0x7e:
			p.state = vtGround
			s.csiDispatch(b)
		default:
			s.distrustCursor()
			p.state = vtCSIIgnore
		}
	case vtCSIIgnore:
		if b >= 0x40 && b <= 0x7e {
			p.state = vtGround
		}
	}
}

// csiParams splits the raw parameter bytes into groups of sub-parameters:
// "1;2:3;;4" -> [[1] [2 3] [0] [4]]. Missing values read as 0. The returned
// slices alias parser scratch space and are only valid until the next call.
func (p *vtParser) csiParams() [][]int {
	p.values = append(p.values[:0], 0)
	p.starts = append(p.starts[:0], 0)
	value := 0
	for _, b := range p.params {
		switch {
		case b >= '0' && b <= '9':
			if value < 100000 {
				value = value*10 + int(b-'0')
			}
			p.values[len(p.values)-1] = value
		case b == ':':
			p.values = append(p.values, 0)
			value = 0
		case b == ';':
			p.starts = append(p.starts, len(p.values))
			p.values = append(p.values, 0)
			value = 0
		}
	}
	p.starts = append(p.starts, len(p.values))
	p.groups = p.groups[:0]
	for i := 0; i+1 < len(p.starts); i++ {
		p.groups = append(p.groups, p.values[p.starts[i]:p.starts[i+1]])
	}
	return p.groups
}

func (p *vtParser) param(groups [][]int, index int, fallback int) int {
	if index < len(groups) && groups[index][0] != 0 {
		return groups[index][0]
	}
	return fallback
}

// ---- execution ------------------------------------------------------------

func (s *terminalScreen) execute(b byte) {
	// A BEL rings in both only on its own: inside an escape sequence the
	// app's terminal ends the sequence differently.
	if b != 0x07 || s.parser.state != vtGround {
		s.cursorKnown = false
	}
	s.trail.noteControl(b, s.parser.state == vtGround)
	g := s.grid()
	switch b {
	case 0x08: // BS
		if g.cursorCol > 0 {
			g.cursorCol--
		}
		g.pendingWrap = false
	case 0x09: // HT
		s.tabForward(1)
	case 0x0a, 0x0b, 0x0c: // LF VT FF
		s.index()
	case 0x0d: // CR
		g.cursorCol = 0
		g.pendingWrap = false
		s.kittyColumnFound()
	case 0x0e: // SO
		s.shiftOut = true
	case 0x0f: // SI
		s.shiftOut = false
	}
}

func (s *terminalScreen) escapeDispatch(final byte) {
	p := &s.parser
	s.afterAbandon = false
	if !escapeKeepsCursor(p.intermediates, final) {
		s.cursorKnown = false
	}
	s.noteEscape(p.intermediates, final)
	if len(p.intermediates) > 0 {
		switch p.intermediates[0] {
		case '(':
			s.g0Graphics = final == '0'
		case ')':
			s.g1Graphics = final == '0'
		case '#':
			if final == '8' {
				s.screenAlignment()
			}
		}
		return
	}
	g := s.grid()
	switch final {
	case '7':
		s.saveCursor()
	case '8':
		s.restoreCursor()
	case 'D':
		s.index()
	case 'E':
		g.cursorCol = 0
		g.pendingWrap = false
		s.index()
		s.kittyColumnFound()
	case 'H':
		if g.cursorCol < len(s.tabs) {
			s.tabs[g.cursorCol] = true
		}
	case 'M':
		s.reverseIndex()
	case 'c':
		s.Reset()
	}
}

func (s *terminalScreen) saved() *vtSavedCursor {
	if s.altActive {
		return &s.savedAlt
	}
	return &s.savedMain
}

func (s *terminalScreen) saveCursor() {
	g := s.grid()
	*s.saved() = vtSavedCursor{
		valid:       true,
		row:         g.cursorRow,
		col:         g.cursorCol,
		pendingWrap: g.pendingWrap,
		attrs:       s.attrs,
		originMode:  s.originMode,
		g0Graphics:  s.g0Graphics,
		g1Graphics:  s.g1Graphics,
		shiftOut:    s.shiftOut,

		kittyColumnLost: s.kittyColumnLost,
	}
}

// TakeRedrewInPlace reports whether output since the last call moved the
// cursor back up to an earlier row, as an application that redraws what it
// drew does, and clears the record.
func (s *terminalScreen) TakeRedrewInPlace() bool {
	redrew := s.redrewInPlace
	s.redrewInPlace = false
	return redrew
}

// noteCursorRow records an upward cursor move from row before.
func (s *terminalScreen) noteCursorRow(before int) {
	if s.grid().cursorRow < before {
		s.redrewInPlace = true
	}
}

func (s *terminalScreen) restoreCursor() {
	saved := *s.saved()
	g := s.grid()
	defer s.noteCursorRow(g.cursorRow)
	// A cursor never saved restores the power-up state, home with the
	// default rendition, which a height change moves like a saved cursor
	// (resizeMain), as the client's and xterm's AdjustSavedCursor do.
	s.restoreSavedPosition(g, saved)
	s.attrs = saved.attrs
	s.originMode = saved.originMode
	s.g0Graphics = saved.g0Graphics
	s.g1Graphics = saved.g1Graphics
	s.shiftOut = saved.shiftOut
	if !s.altActive {
		s.kittyColumnLost = saved.kittyColumnLost
	}
}

// restoreSavedPosition puts the cursor back where saved left it, deferred
// wrap included, as the client's Buffer.restoreCursor does.
func (s *terminalScreen) restoreSavedPosition(g *vtGrid, saved vtSavedCursor) {
	g.cursorRow = clampInt(saved.row, 0, s.height-1)
	g.cursorCol = clampInt(saved.col, 0, s.width-1)
	g.pendingWrap = saved.pendingWrap && g.cursorCol == s.width-1
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func (s *terminalScreen) index() {
	g := s.grid()
	if g.cursorRow == s.bottom {
		s.scrollUp(1)
	} else if g.cursorRow < s.height-1 {
		g.cursorRow++
	}
	g.pendingWrap = false
	s.semanticAfterIndex()
}

func (s *terminalScreen) reverseIndex() {
	g := s.grid()
	s.redrewInPlace = true
	if g.cursorRow == s.top {
		s.scrollDown(1)
	} else if g.cursorRow > 0 {
		g.cursorRow--
	}
	g.pendingWrap = false
}

// scrollUp scrolls the region up by n lines; lines leaving a main-screen
// region whose top margin is the first row enter the scrollback.
func (s *terminalScreen) scrollUp(n int) {
	s.scrollRegionUp(s.top, s.bottom, n)
}

func (s *terminalScreen) scrollRegionUp(top, bottom, n int) {
	g := s.grid()
	if n <= 0 || top > bottom {
		return
	}
	size := bottom - top + 1
	if n > size {
		n = size
	}
	// xterm saves the lines leaving a region whenever its top margin is the
	// first row, whatever the bottom margin (top_marg == 0), and the client's
	// buffer does the same. ratatui's inline viewport (the Codex CLI) relies
	// on it: transcript lines are pushed out of a "CSI 1 ; N r" region above
	// the viewport and must stay reachable by scrolling up, including in a
	// frame rendered from this model. A region that starts lower drops them.
	if !s.altActive && top == 0 {
		for i := 0; i < n; i++ {
			s.pushScrollback(g.rows[top+i], g.wrapped[top+i], g.prompt[top+i])
		}
	}
	if top != 0 || bottom != s.height-1 {
		s.links.rowsMoved(n, s.height)
	}
	if s.links.open {
		s.links.row -= n
		if top != 0 || bottom != s.height-1 || s.altActive && s.links.row < 0 {
			s.stray()
		}
	}
	// Recycle the rows leaving the region as the fresh rows entering it, so
	// scrolling output allocates nothing per line.
	recycled := s.recycleRows(g.rows[top : top+n])
	copy(g.rows[top:bottom+1], g.rows[top+n:bottom+1])
	copy(g.wrapped[top:bottom+1], g.wrapped[top+n:bottom+1])
	copy(g.prompt[top:bottom+1], g.prompt[top+n:bottom+1])
	for i := 0; i < n; i++ {
		g.rows[bottom-n+1+i] = s.clearRow(recycled[i])
		g.wrapped[bottom-n+1+i] = false
		g.prompt[bottom-n+1+i] = vtPromptNone
	}
	// Rows leaving a region at the top of the main screen stay right above
	// it in the scrollback; otherwise the row moved to the top follows a
	// different row now.
	if s.altActive || top > 0 {
		g.endContinuation(top)
	}
	g.endContinuation(bottom + 1)
	s.scrollKittyPlacementsUp(top, bottom, n)
}

// endContinuation marks the row at index, if any, as no longer continuing the
// row above it, as the client does: a row a scroll or a line insertion or
// deletion moves next to a different row is a line of its own, and keeping
// the flag made the next reflow join it to whatever sits above it now.
func (g *vtGrid) endContinuation(index int) {
	if index >= 0 && index < len(g.wrapped) {
		g.wrapped[index] = false
	}
}

func (s *terminalScreen) scrollDown(n int) {
	s.scrollRegionDown(s.top, s.bottom, n)
	if n > 0 {
		s.scrollKittyPlacementRegion(s.top, s.bottom, min(n, s.bottom-s.top+1))
	}
}

func (s *terminalScreen) scrollRegionDown(top, bottom, n int) {
	g := s.grid()
	if n <= 0 || top > bottom {
		return
	}
	size := bottom - top + 1
	if n > size {
		n = size
	}
	s.links.rowsMoved(n, s.height)
	recycled := s.recycleRows(g.rows[bottom+1-n : bottom+1])
	copy(g.rows[top+n:bottom+1], g.rows[top:bottom+1-n])
	copy(g.wrapped[top+n:bottom+1], g.wrapped[top:bottom+1-n])
	copy(g.prompt[top+n:bottom+1], g.prompt[top:bottom+1-n])
	for i := 0; i < n; i++ {
		g.rows[top+i] = s.clearRow(recycled[i])
		g.wrapped[top+i] = false
		g.prompt[top+i] = vtPromptNone
	}
	g.endContinuation(top + n)
	g.endContinuation(bottom + 1)
}

func (s *terminalScreen) tabForward(n int) {
	g := s.grid()
	for ; n > 0; n-- {
		col := g.cursorCol + 1
		for col < s.width && !s.tabs[col] {
			col++
		}
		if col >= s.width {
			// With no stop left the client leaves its cursor past the edge,
			// in its pending-wrap state (Terminal.tab), so the next glyph
			// starts the next line there; a reflow carries that state too.
			g.cursorCol = s.width - 1
			g.pendingWrap = true
			return
		}
		g.cursorCol = col
	}
	g.pendingWrap = false
}

func (s *terminalScreen) tabBackward(n int) {
	g := s.grid()
	for ; n > 0; n-- {
		col := g.cursorCol - 1
		for col > 0 && !s.tabs[col] {
			col--
		}
		if col < 0 {
			col = 0
		}
		g.cursorCol = col
	}
	g.pendingWrap = false
}

var decGraphicsMap = map[rune]rune{
	'`': '◆', 'a': '▒', 'b': '␉', 'c': '␌', 'd': '␍', 'e': '␊', 'f': '°', 'g': '±',
	'h': '␤', 'i': '␋', 'j': '┘', 'k': '┐', 'l': '┌', 'm': '└', 'n': '┼', 'o': '⎺',
	'p': '⎻', 'q': '─', 'r': '⎼', 's': '⎽', 't': '├', 'u': '┤', 'v': '┴', 'w': '┬',
	'x': '│', 'y': '≤', 'z': '≥', '{': 'π', '|': '≠', '}': '£', '~': '·', '_': '\u00a0',
}

func (s *terminalScreen) print(r rune) {
	s.cursorKnown = false
	s.trail.afterGlyph = true
	graphics := s.g0Graphics
	if s.shiftOut {
		graphics = s.g1Graphics
	}
	if graphics {
		if mapped, ok := decGraphicsMap[r]; ok {
			r = mapped
		}
	}
	if s.kittyPending.valid || r == kittyPlaceholderRune {
		s.trackKittyPlaceholder(r)
	}
	if r >= 0x80 && r < 0xA0 {
		// C1 controls arriving as UTF-8 are not glyphs; modern terminals
		// ignore them in UTF-8 mode.
		return
	}
	if s.graphemeCluster && graphemeMayContinue(r) && s.joinCluster(r) {
		return
	}
	width := runeWidth(r)
	if width == 0 && s.graphemeCluster {
		// Only a code point of width 0 starts a cluster wider:
		// TestGraphemeStartWidthDiffersOnlyFromNoWidth.
		width = graphemeStartWidth(r)
	}
	g := s.grid()
	if width == 0 {
		if !s.graphemeCluster {
			s.attachCombining(r)
		}
		return
	}
	if g.pendingWrap {
		if s.autowrap {
			s.wrapToNextLine()
		}
		g.pendingWrap = false
	}
	if width == 2 && g.cursorCol == s.width-1 && s.width >= 2 {
		// A wide glyph does not fit in the last column, which is erased like
		// any other, keeping only the background. A one-column screen has no
		// room for it anywhere, and prints it there without its second half,
		// as the client does.
		if s.autowrap {
			s.eraseCells(g.rows[g.cursorRow], g.cursorCol, g.cursorCol+1)
			s.wrapToNextLine()
		} else {
			g.cursorCol = s.width - 2
		}
	}
	row := g.rows[g.cursorRow]
	if s.insertMode {
		// Never split a wide glyph: blank the pair straddling the insertion
		// point, and the pair whose continuation falls off the right edge.
		// The client erases the first half and the glyph at the edge in the
		// current background, and moves the second half on as it was.
		if row[g.cursorCol].width == 0 && g.cursorCol > 0 {
			row[g.cursorCol-1] = s.blankCell()
			row[g.cursorCol] = blankedHalf(row[g.cursorCol])
		}
		if g.cursorCol+width <= len(row) {
			copy(row[g.cursorCol+width:], row[g.cursorCol:len(row)-width])
		}
		for i := g.cursorCol; i < g.cursorCol+width && i < len(row); i++ {
			row[i] = vtCell{width: 1}
		}
		if last := len(row) - 1; last >= 0 && row[last].width == 2 {
			row[last] = s.blankCell()
		}
		s.shiftKittyPlacementCells(g.cursorCol, width)
	}
	col := g.cursorCol
	// Overwriting half of a wide glyph blanks the other half: the first one
	// in the current background, as the client erases it.
	if row[col].width == 0 && col > 0 {
		row[col-1] = s.blankCell()
	}
	if width == 1 && row[col].width == 2 && col+1 < len(row) {
		row[col+1] = blankedHalf(row[col+1])
	}
	sem := s.semantic().content
	row[col] = vtCell{r: r, width: uint8(width), sem: sem, attrs: s.attrs}
	s.lastPrinted = r
	// A one-column screen has no room for the second half.
	if width == 2 && col+1 < len(row) {
		if col+2 < len(row) && row[col+1].width == 2 {
			row[col+2] = blankedHalf(row[col+2])
		}
		row[col+1] = vtCell{width: 0, sem: sem, attrs: s.attrs}
	}
	if col+width >= s.width {
		g.cursorCol = s.width - 1
		g.pendingWrap = true
	} else {
		g.cursorCol = col + width
	}
}

// wrapToNextLine is autowrap: the cursor moves to the start of the next line,
// which becomes the soft-wrapped continuation of the one it left.
func (s *terminalScreen) wrapToNextLine() {
	g := s.grid()
	g.cursorCol = 0
	s.index()
	// On a one-row alternate screen the row it continues has scrolled away
	// for good, and a row continues nothing then, as in the client.
	g.wrapped[g.cursorRow] = !s.altActive || s.height > 1
}

// attachCombining adds r, a code point of width 0, to the glyph before the
// cursor with clustering off: the one an autowrap is pending after, or else
// the one left of the cursor. An emoji variation selector attaches only to an
// emoji, and nothing attaches to an empty cell or past vtCombiningLimit.
func (s *terminalScreen) attachCombining(r rune) {
	g := s.grid()
	row := g.rows[g.cursorRow]
	col := g.cursorCol
	if !g.pendingWrap {
		if col == 0 {
			return
		}
		col--
	}
	if row[col].width == 0 && col > 0 {
		col--
	}
	cell := &row[col]
	if cell.r == 0 || len(cell.comb) >= vtCombiningLimit ||
		isEmojiVariationSelector(r) && !isExtendedPictographic(cell.r) {
		return
	}
	cell.comb = append(cell.comb, r)
}

// trackKittyPlaceholder records which Kitty image a placeholder cell refers to.
// It runs only for a placeholder cell or while one is still collecting
// diacritics, so ordinary text pays one comparison and allocates nothing. The
// rules mirror Terminal.writeChar in
// third_party/xterm/lib/src/terminal.dart so both sides resolve the same id.
func (s *terminalScreen) trackKittyPlaceholder(r rune) {
	if s.kittyPending.valid {
		if value, ok := kittyPlaceholderDiacriticValue(r); ok {
			s.addKittyPlaceholderDiacritic(value)
			return
		}
		s.flushKittyPlaceholder()
	}
	if r != kittyPlaceholderRune {
		return
	}
	// Which part of the image a cell shows depends on the cell that the program
	// printed before it.
	s.stray()
	pending := vtKittyPlaceholder{valid: true, fg: s.attrs.fg, ul: s.attrs.ul}
	// A run of placeholder cells with the same colours belongs to the same
	// image, so the high byte carries over from the previous cell.
	if s.kittyLast.valid &&
		s.kittyLast.fg == pending.fg &&
		s.kittyLast.ul == pending.ul {
		pending.highByte = s.kittyLast.highByte
	}
	s.kittyPending = pending
	s.kittyLast = pending
}

func (s *terminalScreen) addKittyPlaceholderDiacritic(value int) {
	switch s.kittyPending.diacritics {
	case 0, 1:
		// Row and column: they place the cell within the image, not the image.
		s.kittyPending.diacritics++
	case 2:
		s.kittyPending.highByte = uint32(value) & 0xFF
		s.kittyPending.diacritics++
		s.kittyLast.highByte = s.kittyPending.highByte
	}
}

// flushKittyPlaceholder retains the id of the placeholder cell that just ended.
// Recording is deferred to here because the third diacritic can still change
// the id after the cell itself was printed.
func (s *terminalScreen) flushKittyPlaceholder() {
	if !s.kittyPending.valid {
		return
	}
	id := s.kittyPending.imageID()
	s.kittyPending = vtKittyPlaceholder{}
	if id == 0 {
		// Image id 0 is not a valid Kitty id: the cell has no image to fetch.
		return
	}
	s.recordKittyPlaceholderID(strconv.FormatUint(uint64(id), 10))
}

func (s *terminalScreen) recordKittyPlaceholderID(id string) {
	if _, ok := s.kittyPlaceholderIDs[id]; ok {
		return
	}
	if s.kittyPlaceholderIDs == nil {
		s.kittyPlaceholderIDs = make(map[string]struct{}, 8)
	}
	s.kittyPlaceholderIDs[id] = struct{}{}
	s.kittyPlaceholderOrder = append(s.kittyPlaceholderOrder, id)
	if len(s.kittyPlaceholderOrder) > vtKittyPlaceholderIDLimit {
		delete(s.kittyPlaceholderIDs, s.kittyPlaceholderOrder[0])
		s.kittyPlaceholderOrder = s.kittyPlaceholderOrder[1:]
	}
}

// PlaceholderImageIDs returns the Kitty image ids the model has seen unicode
// placeholder cells refer to, oldest first, as the decimal strings the retained
// transmissions are keyed by. The set survives alternate-screen switches,
// screen clears and RIS, because a placeholder can still sit in the main-screen
// scrollback a rendered frame reproduces; it is bounded by
// vtKittyPlaceholderIDLimit instead.
func (s *terminalScreen) PlaceholderImageIDs() []string {
	if s == nil {
		return nil
	}
	s.flushKittyPlaceholder()
	if len(s.kittyPlaceholderOrder) == 0 {
		return nil
	}
	return append([]string(nil), s.kittyPlaceholderOrder...)
}

func (s *terminalScreen) moveCursor(row, col int) {
	g := s.grid()
	defer s.noteCursorRow(g.cursorRow)
	minRow, maxRow := 0, s.height-1
	if s.originMode {
		minRow, maxRow = s.top, s.bottom
	}
	g.cursorRow = clampInt(row, minRow, maxRow)
	g.cursorCol = clampInt(col, 0, s.width-1)
	g.pendingWrap = false
}

func (s *terminalScreen) csiDispatch(final byte) {
	p := &s.parser
	abandoned := s.afterAbandon
	s.afterAbandon = false
	if !csiKeepsCursor(p, final) {
		s.cursorKnown = false
	}
	s.noteUnsyncedCursorState(final)
	groups := p.csiParams()
	s.noteCSI(groups, final)
	if len(p.intermediates) > 0 {
		if string(p.intermediates) == "!" && final == 'p' {
			s.softReset()
		}
		return
	}
	g := s.grid()
	if p.private != 0 {
		if p.private == '?' && (final == 'h' || final == 'l') {
			for _, group := range groups {
				s.setPrivateMode(group[0], final == 'h')
			}
		}
		return
	}
	n := p.param(groups, 0, 1)
	switch final {
	case '@':
		s.insertChars(n)
	case 'A':
		s.moveCursorRelative(-n, 0)
	case 'B':
		s.moveCursorRelative(n, 0)
	case 'C':
		s.moveCursorRelative(0, n)
	case 'D':
		s.moveCursorRelative(0, -n)
	case 'E':
		g.cursorCol = 0
		s.moveCursorRelative(n, 0)
		s.kittyColumnFound()
	case 'F':
		g.cursorCol = 0
		s.moveCursorRelative(-n, 0)
		s.kittyColumnFound()
	case 'G', '`':
		g.cursorCol = clampInt(n-1, 0, s.width-1)
		g.pendingWrap = false
		s.kittyColumnFound()
	case 'H', 'f':
		s.kittyColumnFound()
		row := p.param(groups, 0, 1) - 1
		col := p.param(groups, 1, 1) - 1
		if s.originMode {
			row += s.top
		}
		s.moveCursor(row, col)
		// Origin mode counts rows from the margin, which the app's terminal
		// keeps per screen and does not restore with DECRC, as the model
		// does; see absoluteUntrusted.
		s.cursorKnown = !s.originMode && !s.absoluteUntrusted &&
			!s.sizeUnsynced && !s.decoderInString && !p.c1 && !abandoned
	case 'I':
		s.tabForward(n)
	case 'J':
		s.eraseDisplay(p.param(groups, 0, 0))
	case 'K':
		s.eraseLine(p.param(groups, 0, 0))
	case 'L':
		s.insertLines(n)
	case 'M':
		s.deleteLines(n)
	case 'P':
		s.deleteChars(n)
	case 'S':
		s.scrollUp(n)
	case 'T':
		s.scrollDown(n)
	case 'X':
		s.eraseChars(n)
	case 'Z':
		s.tabBackward(n)
	case 'a':
		s.moveCursorRelative(0, n)
	case 'b':
		if s.lastPrinted != 0 {
			for i := 0; i < n && i < s.width; i++ {
				s.print(s.lastPrinted)
			}
		}
	case 'd':
		row := n - 1
		if s.originMode {
			row += s.top
		}
		s.moveCursor(row, g.cursorCol)
	case 'e':
		s.moveCursorRelative(n, 0)
	case 'g':
		switch p.param(groups, 0, 0) {
		case 0:
			if g.cursorCol < len(s.tabs) {
				s.tabs[g.cursorCol] = false
			}
		case 3:
			for i := range s.tabs {
				s.tabs[i] = false
			}
		}
	case 'h', 'l':
		for _, group := range groups {
			if group[0] == 4 {
				s.insertMode = final == 'h'
			}
		}
	case 'm':
		s.applySGR(groups)
	case 'r':
		top := p.param(groups, 0, 1) - 1
		bottom := p.param(groups, 1, s.height) - 1
		top = clampInt(top, 0, s.height-1)
		bottom = clampInt(bottom, 0, s.height-1)
		if top < bottom {
			s.top = top
			s.bottom = bottom
			if s.originMode {
				s.moveCursor(s.top, 0)
			} else {
				s.moveCursor(0, 0)
			}
		}
	case 's':
		// SCOSC and SCORC are DECSC and DECRC in xterm and the client while
		// left and right margins are off, which neither supports.
		s.saveCursor()
	case 'u':
		s.restoreCursor()
	}
}

func (s *terminalScreen) moveCursorRelative(dRow, dCol int) {
	g := s.grid()
	defer s.noteCursorRow(g.cursorRow)
	row := g.cursorRow + dRow
	col := g.cursorCol + dCol
	minRow, maxRow := 0, s.height-1
	if g.cursorRow >= s.top && g.cursorRow <= s.bottom {
		if dRow < 0 {
			minRow = s.top
		}
		if dRow > 0 {
			maxRow = s.bottom
		}
	}
	g.cursorRow = clampInt(row, minRow, maxRow)
	g.cursorCol = clampInt(col, 0, s.width-1)
	g.pendingWrap = false
}

func (s *terminalScreen) setPrivateMode(mode int, on bool) {
	switch mode {
	case 6:
		s.originMode = on
		s.moveCursor(0, 0)
	case 7:
		s.autowrap = on
	case 2027:
		s.setGraphemeCluster(on)
	case 47:
		s.switchScreen(on, false)
	case 1048:
		if on {
			s.saveCursor()
		} else {
			s.restoreCursor()
		}
	case 1047:
		// As in xterm and the client, 1047 clears the alternate screen on
		// the way out, not the way in.
		if !on {
			s.clearAlt()
		}
		s.switchScreen(on, false)
	case 1049:
		// The client saves and restores the cursor even when the screen
		// doesn't change, as xterm does.
		if on {
			s.saveCursor()
			s.clearAlt()
			s.switchScreen(true, true)
		} else {
			s.switchScreen(false, false)
			s.restoreCursor()
		}
	}
}

// softReset is DECSTR.
func (s *terminalScreen) softReset() {
	s.attrs = vtAttrs{}
	s.top = 0
	s.bottom = s.height - 1
	s.originMode = false
	s.autowrap = true
	s.insertMode = false
	s.g0Graphics = false
	s.g1Graphics = false
	s.shiftOut = false
	// DECSTR resets the terminal, not the visible screen: both screens'
	// saved cursors go, as in the client's softReset.
	s.savedMain = vtSavedCursor{}
	s.savedAlt = vtSavedCursor{}
	// The cursor stays where it is, a pending wrap included, as in xterm and
	// the client.
}

// screenAlignment is DECALN: fill the screen with E and home the cursor.
func (s *terminalScreen) screenAlignment() {
	g := s.grid()
	for r := range g.rows {
		for c := range g.rows[r] {
			g.rows[r][c] = vtCell{r: 'E', width: 1}
		}
		// Every row is written anew, so none continues the one above.
		g.wrapped[r] = false
		g.prompt[r] = vtPromptNone
	}
	s.top = 0
	s.bottom = s.height - 1
	s.originMode = false
	g.cursorRow, g.cursorCol = 0, 0
	g.pendingWrap = false
}

// switchScreen shows the alternate or the main screen; savedCursor records
// that mode 1049 saved the main cursor on the way in. Each screen keeps its
// own cursor, but switching leaves the cursor where it was, deferred wrap
// included, as in xterm and the client.
func (s *terminalScreen) switchScreen(toAlt bool, savedCursor bool) {
	if toAlt == s.altActive {
		return
	}
	// The client keeps the scroll region and the character sets per screen.
	if s.top != 0 || s.bottom != s.height-1 || s.g0Graphics || s.g1Graphics || s.shiftOut || s.links.open {
		s.trail.strayed = true
	}
	from := s.grid()
	s.altActive = toAlt
	if toAlt {
		s.altSavedCursor = savedCursor
	}
	to := s.grid()
	to.cursorRow, to.cursorCol, to.pendingWrap = from.cursorRow, from.cursorCol, from.pendingWrap
}

// clearAlt blanks the alternate screen, shown or not, keeping its cursor as
// the client's clearAltBuffer does.
func (s *terminalScreen) clearAlt() {
	cleared := newVTGrid(s.width, s.height)
	cleared.cursorRow, cleared.cursorCol, cleared.pendingWrap = s.alt.cursorRow, s.alt.cursorCol, s.alt.pendingWrap
	s.alt = cleared
	s.dropKittyAltPlacements()
}

func (s *terminalScreen) eraseDisplay(mode int) {
	g := s.grid()
	// Erased rows stop continuing the row above them, as in the client.
	switch mode {
	case 0:
		s.eraseLine(0)
		for r := g.cursorRow + 1; r < s.height; r++ {
			s.clearRow(g.rows[r])
			g.wrapped[r] = false
			g.prompt[r] = vtPromptNone
		}
	case 1:
		s.eraseLine(1)
		for r := 0; r < g.cursorRow; r++ {
			s.clearRow(g.rows[r])
			g.wrapped[r] = false
			g.prompt[r] = vtPromptNone
		}
	case 2:
		s.scrollClearAtPrompt()
		for r := range g.rows {
			s.clearRow(g.rows[r])
			g.wrapped[r] = false
			g.prompt[r] = vtPromptNone
		}
	case 3:
		// Only the main screen has a scrollback; on the alternate screen
		// this erases nothing, as in the client's Buffer.clearScrollback.
		if !s.altActive {
			s.scrollback = vtScrollback{byteLimit: s.scrollback.byteLimit, lineLimit: s.scrollback.lineLimit}
			s.trail.clears++
			s.trail.clearedAt = s.trail.pushed
			// The top row continues nothing now, as in the client.
			g.wrapped[0] = false
			// The client empties its own, however long.
			s.kittyEvictedPlaceholders = [4]uint64{}
			s.dropKittyScrollbackPlacements()
		}
		// A replay prefix ends with it, so the client ends an open prompt.
		s.semantic().resetCursor()
		// It erases only the scrollback, so a deferred wrap stays, as in the
		// client and Ghostty.
		return
	}
	g.pendingWrap = false
}

// recycleRows copies the row slice headers into the screen's scratch slice so
// the caller can shift the grid over them and reuse them as fresh rows.
func (s *terminalScreen) recycleRows(rows [][]vtCell) [][]vtCell {
	s.scratchRows = append(s.scratchRows[:0], rows...)
	return s.scratchRows
}

// clearRow blanks a row in place with the current background.
func (s *terminalScreen) clearRow(row []vtCell) []vtCell {
	blank := s.blankCell()
	for i := range row {
		row[i] = blank
	}
	return row
}

// blankedHalf is what remains of a wide glyph's other half when one half is
// overwritten or cut: an erased cell with the glyph's background, the only
// part of its rendition a blank cell shows and the only part a frame can
// erase it with.
func blankedHalf(c vtCell) vtCell {
	return vtCell{width: 1, attrs: vtAttrs{bg: c.attrs.bg}}
}

func (s *terminalScreen) blankCell() vtCell {
	cell := vtCell{width: 1}
	cell.attrs.bg = s.attrs.bg
	return cell
}

func (s *terminalScreen) eraseLine(mode int) {
	g := s.grid()
	row := g.rows[g.cursorRow]
	from, to := 0, s.width
	switch mode {
	case 0:
		from = g.cursorCol
	case 1:
		to = g.cursorCol + 1
	}
	s.eraseCells(row, from, to)
	g.wrapped[g.cursorRow] = false
	g.pendingWrap = false
}

func (s *terminalScreen) eraseCells(row []vtCell, from, to int) {
	from = clampInt(from, 0, len(row))
	to = clampInt(to, 0, len(row))
	// The other half of a wide glyph the range cuts is erased with it, in
	// the current background, as the client's BufferLine.eraseRange does.
	if from > 0 && from < len(row) && row[from].width == 0 {
		row[from-1] = s.blankCell()
	}
	if to < len(row) && row[to].width == 0 {
		row[to] = s.blankCell()
	}
	for i := from; i < to; i++ {
		row[i] = s.blankCell()
	}
}

func (s *terminalScreen) eraseChars(n int) {
	g := s.grid()
	s.eraseCells(g.rows[g.cursorRow], g.cursorCol, g.cursorCol+n)
	g.pendingWrap = false
}

func (s *terminalScreen) insertChars(n int) {
	g := s.grid()
	row := g.rows[g.cursorRow]
	col := g.cursorCol
	if n > s.width-col {
		n = s.width - col
	}
	// As in the client's BufferLine.insertCells: the first half of a wide
	// glyph the insertion splits, and one at the edge, are erased in the
	// current background; the second half moves on as it was.
	if row[col].width == 0 && col > 0 {
		row[col-1] = s.blankCell()
		row[col] = blankedHalf(row[col])
	}
	copy(row[col+n:], row[col:s.width-n])
	for i := col; i < col+n; i++ {
		row[i] = s.blankCell()
	}
	if row[s.width-1].width == 2 {
		row[s.width-1] = s.blankCell()
	}
	s.shiftKittyPlacementCells(col, n)
	g.pendingWrap = false
}

func (s *terminalScreen) deleteChars(n int) {
	g := s.grid()
	row := g.rows[g.cursorRow]
	col := g.cursorCol
	if n > s.width-col {
		n = s.width - col
	}
	// As in the client's BufferLine.removeCells: the first half of a wide
	// glyph the deletion splits is erased in the current background; a second
	// half moved to the cursor stays as it was.
	if row[col].width == 0 && col > 0 {
		row[col-1] = s.blankCell()
	}
	copy(row[col:], row[col+n:])
	for i := s.width - n; i < s.width; i++ {
		row[i] = s.blankCell()
	}
	if row[col].width == 0 {
		row[col] = blankedHalf(row[col])
	}
	s.shiftKittyPlacementCells(col, -n)
	g.pendingWrap = false
}

func (s *terminalScreen) insertLines(n int) {
	g := s.grid()
	if g.cursorRow < s.top || g.cursorRow > s.bottom {
		return
	}
	s.scrollRegionDown(g.cursorRow, s.bottom, n)
	if n > 0 {
		s.shiftKittyPlacementLines(g.cursorRow, s.bottom, n)
	}
	g.cursorCol = 0
	g.pendingWrap = false
}

func (s *terminalScreen) deleteLines(n int) {
	g := s.grid()
	if g.cursorRow < s.top || g.cursorRow > s.bottom {
		return
	}
	// Lines deleted inside a region never reach the scrollback.
	if n > s.bottom-g.cursorRow+1 {
		n = s.bottom - g.cursorRow + 1
	}
	s.links.rowsMoved(n, s.height)
	recycled := s.recycleRows(g.rows[g.cursorRow : g.cursorRow+n])
	copy(g.rows[g.cursorRow:s.bottom+1], g.rows[g.cursorRow+n:s.bottom+1])
	copy(g.wrapped[g.cursorRow:s.bottom+1], g.wrapped[g.cursorRow+n:s.bottom+1])
	copy(g.prompt[g.cursorRow:s.bottom+1], g.prompt[g.cursorRow+n:s.bottom+1])
	for i := 0; i < n; i++ {
		g.rows[s.bottom-n+1+i] = s.clearRow(recycled[i])
		g.wrapped[s.bottom-n+1+i] = false
		g.prompt[s.bottom-n+1+i] = vtPromptNone
	}
	g.endContinuation(g.cursorRow)
	g.endContinuation(s.bottom + 1)
	s.shiftKittyPlacementLines(g.cursorRow, s.bottom, -n)
	g.cursorCol = 0
	g.pendingWrap = false
}

func (s *terminalScreen) applySGR(groups [][]int) {
	if len(groups) == 1 && len(groups[0]) == 1 && groups[0][0] == 0 {
		s.attrs = vtAttrs{}
		return
	}
	for i := 0; i < len(groups); i++ {
		group := groups[i]
		code := group[0]
		switch {
		case code == 0:
			s.attrs = vtAttrs{}
		case code == 1:
			s.attrs.flags |= vtAttrBold
		case code == 2:
			s.attrs.flags |= vtAttrDim
		case code == 3:
			s.attrs.flags |= vtAttrItalic
		case code == 4:
			style := 1
			if len(group) > 1 {
				style = group[1]
			}
			if style > 5 {
				style = 1
			}
			s.attrs.ulStyle = uint8(style)
		case code == 5 || code == 6:
			s.attrs.flags |= vtAttrBlink
			// The client does not blink fast.
			s.trail.strayed = s.trail.strayed || code == 6
		case code == 7:
			s.attrs.flags |= vtAttrInverse
		case code == 8:
			s.attrs.flags |= vtAttrHidden
		case code == 9:
			s.attrs.flags |= vtAttrStrike
		case code == 21:
			s.attrs.ulStyle = 2
		case code == 22:
			s.attrs.flags &^= vtAttrBold | vtAttrDim
		case code == 23:
			s.attrs.flags &^= vtAttrItalic
		case code == 24:
			s.attrs.ulStyle = 0
		case code == 25:
			s.attrs.flags &^= vtAttrBlink
		case code == 27:
			s.attrs.flags &^= vtAttrInverse
		case code == 28:
			s.attrs.flags &^= vtAttrHidden
		case code == 29:
			s.attrs.flags &^= vtAttrStrike
		case code >= 30 && code <= 37:
			s.attrs.fg = vtColor{kind: vtColorIndexed, index: uint8(code - 30)}
		case code == 38 || code == 48 || code == 58:
			color, consumed := parseExtendedColor(groups, i)
			i += consumed
			// The client reads one that is incomplete or out of range in its
			// own way.
			if color.kind == vtColorDefault || len(group) > 6 || slices.Max(s.parser.values) > 255 {
				s.trail.strayed = true
			}
			switch code {
			case 38:
				s.attrs.fg = color
			case 48:
				s.attrs.bg = color
			default:
				s.attrs.ul = color
			}
		case code == 39:
			s.attrs.fg = vtColor{}
		case code >= 40 && code <= 47:
			s.attrs.bg = vtColor{kind: vtColorIndexed, index: uint8(code - 40)}
		case code == 49:
			s.attrs.bg = vtColor{}
		case code == 59:
			s.attrs.ul = vtColor{}
		case code >= 90 && code <= 97:
			s.attrs.fg = vtColor{kind: vtColorIndexed, index: uint8(code - 90 + 8)}
		case code >= 100 && code <= 107:
			s.attrs.bg = vtColor{kind: vtColorIndexed, index: uint8(code - 100 + 8)}
		default:
			s.trail.strayed = true
		}
	}
}

// parseExtendedColor reads a 38/48/58 colour spec starting at groups[index].
// It returns the colour and how many additional groups were consumed.
func parseExtendedColor(groups [][]int, index int) (vtColor, int) {
	group := groups[index]
	if len(group) > 1 {
		// Colon form: 38:5:n or 38:2:[cs:]r:g:b
		switch group[1] {
		case 5:
			if len(group) > 2 {
				return vtColor{kind: vtColorIndexed, index: uint8(clampInt(group[2], 0, 255))}, 0
			}
		case 2:
			args := group[2:]
			if len(args) >= 4 {
				args = args[len(args)-3:]
			}
			if len(args) >= 3 {
				return vtColor{
					kind: vtColorRGB,
					r:    uint8(clampInt(args[0], 0, 255)),
					g:    uint8(clampInt(args[1], 0, 255)),
					b:    uint8(clampInt(args[2], 0, 255)),
				}, 0
			}
		}
		return vtColor{}, 0
	}
	if index+1 >= len(groups) {
		return vtColor{}, 0
	}
	switch groups[index+1][0] {
	case 5:
		if index+2 < len(groups) {
			return vtColor{kind: vtColorIndexed, index: uint8(clampInt(groups[index+2][0], 0, 255))}, 2
		}
		return vtColor{}, 1
	case 2:
		if index+4 < len(groups) {
			return vtColor{
				kind: vtColorRGB,
				r:    uint8(clampInt(groups[index+2][0], 0, 255)),
				g:    uint8(clampInt(groups[index+3][0], 0, 255)),
				b:    uint8(clampInt(groups[index+4][0], 0, 255)),
			}, 4
		}
		return vtColor{}, len(groups) - index - 1
	}
	return vtColor{}, 0
}

// CharsetSequence returns the sequence that puts a reset client into this
// screen's character-set state: the reset itself, then any DEC line-drawing
// designation and shift that is active.
func (s *terminalScreen) CharsetSequence() []byte {
	out := []byte("\x0f\x1b(B\x1b)B")
	if s == nil {
		return out
	}
	if s.g0Graphics {
		out = append(out, "\x1b(0"...)
	}
	if s.g1Graphics {
		out = append(out, "\x1b)0"...)
	}
	if s.shiftOut {
		out = append(out, 0x0e)
	}
	return out
}
