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
// tens of kilobytes at a time. A client that says so in its hello gets such a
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
	// acpCardFirstLines is how many lines after the beginning are looked for in
	// the last card, and acpCardSearches in how many places each.
	acpCardFirstLines = 4
	acpCardSearches   = 256
)

// acpCardOwnFields are, from the outside in, the fields of a line that say what
// was called and that no output gets into. Any other can have some: a title can
// say what a tool does right now, and an agent can add fields of its own.
var acpCardOwnFields = [][]string{
	{"version", "type", "bridgeId", "sequence", "data"},
	{"jsonrpc", "method", "params"},
	{"sessionId", "update"},
	{"sessionUpdate", "toolCallId", "kind", "status", "rawInput"},
}

// acpCardOf says which call an event is the card of.
type acpCardOf struct {
	kind string
	acpCardCall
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
	if kind != "tool_call" && kind != "tool_call_update" ||
		len(data) < acpCardMinBytes || len(data) > acpCardMaxBytes {
		return nil
	}
	fields := acpFields(params)
	call := parseAcpCardCall(fields, acpFields(fields["update"]))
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
	if last.line != nil && last.card.acpCardCall == message.card.acpCardCall {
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
		if l[i].line != nil && l[i].card.acpCardCall == card.acpCardCall {
			return i
		}
		if l[i].sequence < l[oldest].sequence {
			oldest = i
		}
	}
	return oldest
}

// acpCardParts returns the parts that make line out of base, or nil if they
// would not save half of it. It compares each JSON string in line with the one
// at the same place in base. In the fields that no output gets into, see
// acpCardOwnFields, it takes over a string that is the same. In all others it
// takes over only whole lines.
//
// What a tool adds to its output is not looked for in what it printed before:
// the size of a packet would tell whether the two are alike. The two cards alone
// cannot show whether a line is still there or was printed again, so a size can
// confirm a guess of a whole line that was printed exactly where the old one
// would have been. That is accepted, because no card that repeats its text would
// shrink without such lines. A size says nothing about a part of a line, from
// which a guess could be built up piece by piece. So the lines at both ends of
// a text, where an agent can have cut one, always go as text; see acpCardEdge.
func acpCardParts(base, line []byte) []any {
	var parts []any
	var same struct{ at, from, bytes int } // line[at:] is base[from:], not in parts yet
	text, added := 0, 0                    // where the text not in parts starts
	characters := true                     // half a character would change in JSON
	add := func(to int) {
		if to > text {
			parts = append(parts, string(line[text:to]))
			added += to - text
			characters = characters && utf8.Valid(line[text:to])
		}
	}
	flush := func() {
		if same.bytes >= acpCardMatchBytes {
			add(same.at)
			parts = append(parts, same.from, same.bytes)
			text = same.at + same.bytes
		}
	}
	take := func(at, from, bytes int) {
		if at != same.at+same.bytes || from != same.from+same.bytes {
			flush()
			same.at, same.from, same.bytes = at, from, 0
		}
		same.bytes += bytes
	}
	depth, foreign := 0, 0 // foreign is the depth of a field that output can be in
	for was, at := 0, 0; at < len(line); {
		oldStart, oldEnd := acpCardString(base, was)
		start, end := acpCardString(line, at)
		if bytes.Equal(base[was:oldStart], line[at:start]) {
			take(at, was, oldStart-was)
		}
		for _, c := range line[at:start] {
			switch c {
			case '{', '[':
				depth++
			case '}', ']':
				depth--
			}
		}
		old, now := base[oldStart:oldEnd], line[start:end]
		if bytes.HasPrefix(line[end:], []byte(`":`)) && (depth <= foreign || foreign == 0 && depth <= len(acpCardOwnFields)) {
			foreign = depth
			if slices.Contains(acpCardOwnFields[depth-1], string(now)) {
				foreign = 0
			}
		}
		if foreign == 0 && bytes.Equal(old, now) {
			take(start, oldStart, len(old))
		} else {
			acpCardSameLines(old, now, func(at, from, bytes int) {
				take(start+at, oldStart+from, bytes)
			})
		}
		was, at = oldEnd, end
	}
	flush()
	add(len(line))
	if !characters || added > len(line)/2 || !bytes.Equal(joinAcpCardParts(base, parts), line) {
		return nil
	}
	return parts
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

// acpCardLineEnds returns 0 and where each line ends in the text of a JSON
// string, without what is behind the last one. A backslash that the text itself
// has is written as two, so an n after it is no line break.
func acpCardLineEnds(text []byte) []int {
	ends := []int{0}
	for at := 0; ; {
		next := bytes.IndexByte(text[at:], '\\')
		if next < 0 {
			return ends
		}
		at = min(at+next+2, len(text))
		if text[at-1] == 'n' {
			ends = append(ends, at)
		}
	}
}

// acpCardWholeLines returns acpCardLineEnds, and the first and the last of them
// between which every line is a whole one.
func acpCardWholeLines(text []byte) (ends []int, first, last int) {
	ends = acpCardLineEnds(text)
	lines := len(ends) - 1
	size := func(line int) int { return ends[line+1] - ends[line] }
	first = acpCardEdge(lines, size)
	last = lines - acpCardEdge(lines, func(line int) int { return size(lines - 1 - line) })
	return ends, first, max(first, last)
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
	olds, next, oldLast := acpCardWholeLines(old)
	nows, first, nowLast := acpCardWholeLines(now)
	for line := first; line < min(nowLast, first+acpCardFirstLines); line++ {
		rest, searches := now[nows[line]:nows[nowLast]], 0
		for place := next; place < oldLast && searches < acpCardSearches; place++ {
			kept := old[olds[place]:olds[oldLast]]
			if len(kept) < acpCardMatchBytes {
				break
			}
			if bytes.HasPrefix(rest, kept[:acpCardMatchBytes]) {
				searches++
				if bytes.HasPrefix(rest, kept) {
					report(nows[line], olds[place], len(kept))
					return
				}
			}
		}
	}
	more := len(olds) - len(nows)
	for line, shift := first, 0; line < nowLast; line++ {
		text := now[nows[line]:nows[line+1]]
		same := func(place int) bool {
			return place >= next && place < oldLast && bytes.Equal(text, old[olds[place]:olds[place+1]])
		}
		if shift == 0 && !same(line) && same(line+more) {
			shift = more
		}
		if place := line + shift; same(place) {
			report(nows[line], olds[place], len(text))
			next = place + 1
		}
	}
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
