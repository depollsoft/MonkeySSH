package main

import (
	"bytes"
	"unicode"
)

// A working agent redraws its screen many times a second to turn a spinner and
// count seconds and tokens. This file tells such redraws from output that has
// something new to read, by comparing the window's screen model with what the
// client was last sent.

// pacedAnimationMaxRows is how many rows may change for a redraw to count as
// animation: a status line or a few, unlike a monitor that refreshes its table.
const pacedAnimationMaxRows = 4

// pacedRow is a row's text, whole and without what an animation changes.
type pacedRow struct{ text, steady uint64 }

// pacedScreenState compares a client's queued output with what it was sent.
// It is part of attachPace and guarded by queueMu.
type pacedScreenState struct {
	// sent is the screen as of the last write and queued as of the last
	// queued one. Nil means unknown, which never counts as an animation.
	sent, queued []pacedRow
	// noted is the screen after output that is about to be queued.
	noted      []pacedRow
	notedAlert bool
	// animates reports that the queue only animates the sent screen.
	animates bool
}

// noteQueued matches a write just queued with the screen noted for it and
// reports whether it holds an alert. A write without one, such as a replay,
// may change anything.
func (p *pacedScreenState) noteQueued() bool {
	alert := p.notedAlert
	p.queued = p.noted
	p.noted, p.notedAlert = nil, false
	p.animates = pacedRowsAnimate(p.sent, p.queued)
	return alert
}

func (p *pacedScreenState) noteSent() {
	p.sent = p.queued
	p.animates = false
}

// pacedRowsAnimate reports whether after differs from before by no more than
// an animation.
func pacedRowsAnimate(before, after []pacedRow) bool {
	if len(before) == 0 || len(before) != len(after) {
		return false
	}
	changed := 0
	for i := range after {
		if before[i].steady != after[i].steady {
			return false
		}
		if before[i].text != after[i].text {
			changed++
		}
	}
	return changed <= pacedAnimationMaxRows
}

// notePacedOutputLocked describes output of the active window that is about to
// be queued to the paced clients. Callers hold s.mu.
func (s *muxServer) notePacedOutputLocked(window *muxWindow, alert bool) {
	var rows []pacedRow
	for _, client := range s.attachClients {
		client.queueMu.Lock()
		if client.pace.interval > 0 {
			if rows == nil {
				rows = window.screenLocked().pacedRows()
			}
			client.pace.screen.noted = rows
			client.pace.screen.notedAlert = alert || client.pace.screen.notedAlert
		}
		client.queueMu.Unlock()
	}
}

// containsGraphics reports whether chunk holds any part of a Kitty graphics
// command. A large image takes many reads, so the parser state before and after
// the chunk counts too. It does not tell a graphics command from other control
// strings, which are rarely split.
func containsGraphics(before terminalOutputParserState, chunk []byte, after terminalOutputParserState) bool {
	return before.inString() || after.inString() ||
		bytes.Contains(chunk, []byte("\x1b_G")) ||
		(before == terminalOutputParserEscape && bytes.HasPrefix(chunk, []byte("_G")))
}

func (s terminalOutputParserState) inString() bool {
	return s == terminalOutputParserString || s == terminalOutputParserStringEscape
}

// containsClipboardOsc reports whether a program copied something, which the
// user may be about to paste elsewhere.
func containsClipboardOsc(oscs [][]byte) bool {
	for _, payload := range oscs {
		if bytes.HasPrefix(payload, []byte("52;")) || bytes.HasPrefix(payload, []byte("5522;")) {
			return true
		}
	}
	return false
}

const (
	fnvOffset = 14695981039346656037
	fnvPrime  = 1099511628211
)

func (s *terminalScreen) pacedRows() []pacedRow {
	grid := s.grid()
	rows := make([]pacedRow, len(grid.rows))
	for i, cells := range grid.rows {
		row := pacedRow{text: fnvOffset, steady: fnvOffset}
		for column := range cells {
			cell := &cells[column]
			if cell.r == 0 || cell.r == ' ' {
				continue
			}
			row.text = (row.text ^ uint64(column)<<32 ^ uint64(cell.r)) * fnvPrime
			if animatesInPlace(cell.r) {
				continue
			}
			row.steady = (row.steady ^ uint64(cell.r)) * fnvPrime
			for _, r := range cell.comb {
				row.steady = (row.steady ^ uint64(r)) * fnvPrime
			}
		}
		rows[i] = row
	}
	return rows
}

// animatesInPlace reports whether r is what spinners and counters are made of.
// Text that moves because a counter grew a digit stays the same text.
func animatesInPlace(r rune) bool {
	if r < 0x80 {
		return r >= '0' && r <= '9' || bytes.IndexByte([]byte("|/-\\.,:%*+"), byte(r)) >= 0
	}
	return isSpinnerGlyph(r) ||
		r >= 0x2190 && r <= 0x21ff || // arrows, as in ↑ 1.2k ↓ 300
		r >= 0x2722 && r <= 0x274b || // ✢✳✶✻✽ and other asterisks
		r >= 0x25a0 && r <= 0x25ff || // ■▪●○◆ and other shapes
		r >= 0x2b1d && r <= 0x2b2b || // ⬝⬞⬥⬩ and other small shapes
		r == '·' || r == '•' || r == '…' || r == '∗' || r == '⋅' ||
		unicode.IsDigit(r)
}

func isSpinnerGlyph(glyph rune) bool {
	switch {
	case glyph >= 0x2800 && glyph <= 0x28ff: // Braille dots, blank included
		return true
	case glyph >= 0x25d0 && glyph <= 0x25d7: // ◐◑◒◓ and half circles
		return true
	case glyph >= 0x25dc && glyph <= 0x25e1, // ◜◝◞◟◠◡
		glyph >= 0x25f0 && glyph <= 0x25f7: // ◴◵◶◷ and quadrant squares
		return true
	default:
		return false
	}
}
