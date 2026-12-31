package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"io"
	"slices"
	"unicode/utf8"
)

// Some agents send a tool's whole card again with every piece of its output,
// tens of kilobytes at a time, and Codex sends a plan that way while it writes
// it, which is a card here too. A client that says so in its hello gets such a
// card as what changed since the last one of the same call. Its transport puts
// the line together again (lib/domain/services/acp_card_deltas.dart), so the
// layers above it see what every other client is sent.
//
// The bridge decides alone what is kept: a line sent whole names the slot that
// the client keeps it in, and a line sent as a change names the slot and the
// sequence it builds on, and takes its place there. Both sides keep at most
// acpCardSlots lines of acpCardMaxBytes for each connection, and a new
// connection starts with none.

const (
	acpCardDeltasCapability = "card_deltas"
	acpCardSlots            = 8
	acpCardMinBytes         = 2 * 1024
	acpCardMaxBytes         = 128 * 1024
	// acpCardMatchBytes is the shortest text taken from the last card.
	acpCardMatchBytes = 32
	// acpCardNoteLines is how many short lines at an end of a text are taken for
	// a note next to a line that was cut. The agents known to cut a text put at
	// most two there. Without a limit, output that has only short lines would
	// always go whole.
	acpCardNoteLines = 16
	// acpCardFirstLines is how many of the first whole lines are looked for in the
	// last card, in case the first ones are only a note and a line that was cut.
	acpCardFirstLines = 4
)

// acpCardOf says which call an event is the card of, or which plan.
type acpCardOf struct {
	kind string
	acpCardCall
}

// follows says whether both are cards of one call or of one plan. A call and a
// plan can have the same ID.
func (c acpCardOf) follows(last acpCardOf) bool {
	return c.acpCardCall == last.acpCardCall && (c.kind == "plan_update") == (last.kind == "plan_update")
}

// acpCardMark goes in front of a line. Without a base, the line is whole.
type acpCardMark struct {
	Slot     int    `json:"slot"`
	Sequence uint64 `json:"sequence"`
	Base     uint64 `json:"base,omitempty"`
	Sum      string `json:"sum,omitempty"` // see acpCardSum
	// Parts are, in order, a text to add, or an offset in the base and how
	// many bytes to take from there; see acpCardParts.
	Parts []any `json:"parts,omitempty"`
}

// acpCardLines holds what one client keeps, for its writer goroutine alone.
type acpCardLines [acpCardSlots]struct {
	card     acpCardOf
	sequence uint64
	line     []byte
}

// parseAcpCardOf returns the call that a session update of kind is about, or
// nil if the update is not a card, does not name its call, or is not of a size
// worth comparing.
func parseAcpCardOf(kind string, params, data json.RawMessage) *acpCardOf {
	if kind != "tool_call" && kind != "tool_call_update" && kind != "plan_update" ||
		len(data) < acpCardMinBytes || len(data) > acpCardMaxBytes {
		return nil
	}
	fields := acpFields(params)
	update := acpFields(fields["update"])
	if kind == "plan_update" {
		update = map[string]json.RawMessage{"toolCallId": acpFields(update["plan"])["planId"]}
	}
	call := parseAcpCardCall(fields, update)
	if call == nil {
		return nil
	}
	return &acpCardOf{kind, *call}
}

// writeFrame writes message as writeAcpWireFrame does, or as what changed.
func (c *acpBridgeClient) writeFrame(writer io.Writer, message acpWireMessage) error {
	if c.cards == nil || message.card == nil || message.Sequence == 0 || len(message.Data) < acpCardMinBytes {
		return writeAcpWireFrame(writer, message)
	}
	line, err := marshalAcpWireFrame(message)
	if err != nil {
		return err
	}
	line = bytes.TrimSuffix(line, []byte{'\n'})
	// Text that is not valid Unicode changes on its way to the client.
	if len(line) > acpCardMaxBytes || !utf8.Valid(line) {
		return writeAcpWireFrame(writer, message)
	}
	slot := c.cards.slotFor(*message.card)
	last := &c.cards[slot]
	mark := acpCardMark{Slot: slot, Sequence: message.Sequence}
	send := acpWireMessage{Card: &mark}
	if last.line != nil && message.card.follows(last.card) {
		if parts := acpCardParts(last.line, line); parts != nil {
			mark.Base, mark.Sum, mark.Parts = last.sequence, acpCardSum(line), parts
			send.Version, send.Type, send.BridgeID = message.Version, message.Type, message.BridgeID
			send.Sequence, send.Data = message.Sequence, message.card.outline()
		}
	}
	last.card, last.sequence, last.line = *message.card, message.Sequence, line
	if mark.Parts != nil {
		if delta, err := marshalAcpWireFrame(send); err == nil && len(delta) < len(line)/2 {
			_, err = writer.Write(delta)
			return err
		}
		mark = acpCardMark{Slot: slot, Sequence: message.Sequence}
	}
	prefix, err := json.Marshal(mark)
	if err != nil {
		return err
	}
	_, err = writer.Write(slices.Concat([]byte(`{"card":`), prefix, []byte{','}, line[1:], []byte{'\n'}))
	return err
}

// acpCardSum is the CRC-32 of the line that a change stands for.
func acpCardSum(line []byte) string {
	return fmt.Sprintf("%08x", crc32.ChecksumIEEE(line))
}

// outline is an update that changes nothing. It tells the relay on the way to
// the client what the line is about; see acp_stream_pace.go.
func (c acpCardOf) outline() json.RawMessage {
	data, _ := json.Marshal(map[string]any{
		"method": "session/update",
		"params": map[string]any{
			"sessionId": c.sessionID,
			"update":    map[string]any{"sessionUpdate": c.kind},
		},
	})
	return data
}

// slotFor returns the slot of card's call, or else the one unused the longest.
func (l *acpCardLines) slotFor(card acpCardOf) int {
	oldest := 0
	for i := range l {
		if l[i].line != nil && card.follows(l[i].card) {
			return i
		}
		if l[i].sequence < l[oldest].sequence {
			oldest = i
		}
	}
	return oldest
}

// acpCardParts returns the parts that make line out of base, or nil if they
// would not save half of it. Only one thing is ever taken from base: whole lines
// of its texts, for the text with the same number in line, see acpCardTexts and
// acpCardSameLines. All else goes as text, also what is the same: short texts,
// numbers, names of fields, and what is around them.
//
// So the size of a packet depends on nothing but how many values there are and
// how long, and which whole lines are alike. It says nothing about a part of a
// line, a value or a name, from which a guess could be built up piece by piece.
// What a tool adds to its output is not looked for in what it printed before
// either. The two cards alone cannot show whether a line is still there or was
// printed again, so a size can confirm a guess of a whole line that was printed
// exactly where the old one would have been. That is accepted, because no card
// that repeats its text would shrink without it.
func acpCardParts(base, line []byte) []any {
	var parts []any
	var same struct{ at, from, bytes int } // line[at:] is base[from:], not in parts yet
	text, added := 0, 0                    // where the text not in parts starts
	add := func(to int) {
		if to > text {
			parts = append(parts, string(line[text:to]))
			added += to - text
		}
	}
	flush := func() {
		if same.bytes >= acpCardMatchBytes {
			add(same.at)
			parts = append(parts, same.from, same.bytes)
			text = same.at + same.bytes
		}
	}
	olds := acpCardTexts(base)
	for number, now := range acpCardTexts(line) {
		if number == len(olds) {
			break
		}
		old := olds[number]
		acpCardSameLines(base[old.start:old.end], line[now.start:now.end], func(at, from, bytes int) {
			at, from = now.start+at, old.start+from
			if at != same.at+same.bytes || from != same.from+same.bytes {
				flush()
				same.at, same.from, same.bytes = at, from, 0
			}
			same.bytes += bytes
		})
	}
	flush()
	add(len(line))
	if added > len(line)/2 || !bytes.Equal(joinAcpCardParts(base, parts), line) {
		return nil
	}
	return parts
}

// acpCardSpan is where a text starts and ends in a line.
type acpCardSpan struct{ start, end int }

// acpCardTexts returns the strings in line that are values, in order. Their
// numbers stand for the fields that they are in: comparing the names of those
// would tell whether a guess of a name is right.
func acpCardTexts(line []byte) (texts []acpCardSpan) {
	for start, end := acpCardString(line, 0); end < len(line); start, end = acpCardString(line, end) {
		if !bytes.HasPrefix(line[end:], []byte(`":`)) {
			texts = append(texts, acpCardSpan{start, end})
		}
	}
	return texts
}

// acpCardString returns where the first JSON string after line[at] starts and
// where it ends, or the end of line if there is none.
func acpCardString(line []byte, at int) (start, end int) {
	quote := func(from int) int {
		from = min(from, len(line))
		if next := bytes.IndexByte(line[from:], '"'); next >= 0 {
			return from + next
		}
		return len(line)
	}
	start = min(quote(at+1)+1, len(line))
	for end = quote(start); end < len(line); end = quote(end + 1) {
		slash := end
		for line[slash-1] == '\\' {
			slash--
		}
		if (end-slash)%2 == 0 {
			break
		}
	}
	return start, end
}

// acpCardText is the text of a JSON string. Its line i is text[ends[i]:ends[i+1]],
// and what is behind the last line break is no line. Those from first on that are
// before last are whole lines.
type acpCardText struct {
	text        []byte
	ends        []int
	first, last int
}

func (t acpCardText) line(i int) []byte { return t.text[t.ends[i]:t.ends[i+1]] }

// newAcpCardText finds the lines of text. A backslash that the text itself has
// is written as two, so an n after it is no line break.
func newAcpCardText(text []byte) acpCardText {
	t := acpCardText{text: text, ends: []int{0}}
	for at := 0; ; {
		next := bytes.IndexByte(text[at:], '\\')
		if next < 0 {
			break
		}
		at = min(at+next+2, len(text))
		if text[at-1] == 'n' {
			t.ends = append(t.ends, at)
		}
	}
	lines := len(t.ends) - 1
	t.first = acpCardEdge(lines, func(line int) int { return len(t.line(line)) })
	t.last = lines - acpCardEdge(lines, func(line int) int { return len(t.line(lines - 1 - line)) })
	return t
}

// acpCardEdge returns how many lines at an end of a text may not be whole. An
// agent that shortens a text can cut a line there and put a note next to it: a
// few short lines, such as "...", or a longer one and a blank line. Output that
// has not gone on to its next line can look like a line in the same way. A line
// cut in the middle of a text, in front of or behind a note there, looks whole.
func acpCardEdge(lines int, size func(line int) int) int {
	edge := min(lines, acpCardNoteLines+1)
	for line := range edge {
		note := line == 0 && lines > 1 && size(1) <= len(`\r\n`)
		if size(line) >= acpCardMatchBytes && !note {
			return line + 1
		}
	}
	return edge
}

// acpCardSameLines reports the whole lines of now that it has from old: those
// that a text kept when more was added, and possibly its beginning removed. If
// there are none, it reports the lines at the same place, counted from the
// start, and from the first one of which that is true only from the end, counted
// from there.
func acpCardSameLines(old, now []byte, report func(at, from, bytes int)) {
	was, is := newAcpCardText(old), newAcpCardText(now)
	for line := is.first; line < min(is.last, is.first+acpCardFirstLines); line++ {
		from := was.ends[was.last-acpCardKept(was, is, line)]
		if kept := was.ends[was.last] - from; kept >= acpCardMatchBytes {
			report(is.ends[line], from, kept)
			return
		}
	}
	next, more := was.first, len(was.ends)-len(is.ends)
	for line, shift := is.first, 0; line < is.last; line++ {
		text := is.line(line)
		same := func(place int) bool {
			return place >= next && place < was.last && bytes.Equal(text, was.line(place))
		}
		if shift == 0 && !same(line) && same(line+more) {
			shift = more
		}
		if place := line + shift; same(place) {
			report(is.ends[line], was.ends[place], len(text))
			next = place + 1
		}
	}
}

// acpCardKept returns how many of the last lines of was are, in the same order,
// the lines of is from first on. It is the search of Knuth, Morris and Pratt,
// which needs no limit: one on lines that only begin alike would show in the size.
func acpCardKept(was, is acpCardText, first int) int {
	lines, kept := is.last-first, 0
	fewer := make([]int, lines+1) // how many can still be right if one more is not
	try := func(line []byte) {
		for kept > 0 && !bytes.Equal(line, is.line(first+kept)) {
			kept = fewer[kept]
		}
		if bytes.Equal(line, is.line(first+kept)) {
			kept++
		}
	}
	for line := 1; line < lines; line++ {
		try(is.line(first + line))
		fewer[line+1] = kept
	}
	kept = 0
	for place := max(was.first, was.last-lines); place < was.last; place++ {
		try(was.line(place))
	}
	return kept
}

// joinAcpCardParts is what the client does with the parts.
func joinAcpCardParts(base []byte, parts []any) []byte {
	var line []byte
	for i := 0; i < len(parts); i++ {
		switch part := parts[i].(type) {
		case string:
			line = append(line, part...)
		case int:
			i++
			line = append(line, base[part:part+parts[i].(int)]...)
		}
	}
	return line
}
