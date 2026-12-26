package main

import (
	"bytes"
	"cmp"
	"encoding/json"
	"slices"
	"strings"
	"unicode/utf8"
)

// Some tools send their whole card again with every step: Claude's Workflow
// tool sends some 28 KB about once a second. A device that was away shows only
// the newest copy, so the replay buffer keeps the first and the newest copy of
// a run, and of the ones between only the ID of their call. Every event keeps
// its sequence and its place, and the transcript keeps every copy.

const (
	// acpCardCopyMinBytes is the smallest frame taken for a copy. Emptying a
	// smaller one is not worth parsing it.
	acpCardCopyMinBytes = 2 * 1024
	// acpCardRunsMax bounds the runs a bridge follows at once.
	acpCardRunsMax = 64
)

// acpCardRunMarks are byte strings. Any frame that can end a run contains one
// of them: it names a call or a rewind, or it spells a name with an escaped
// letter, such as \u0049 for I. Encoders escape control characters, but not
// letters.
var acpCardRunMarks = [][]byte{
	[]byte(`"toolCallId"`), []byte("session_rewound"),
	[]byte(`\u004`), []byte(`\u005`), []byte(`\u006`), []byte(`\u007`),
}

type acpCardCall struct {
	sessionID  string
	toolCallID string
}

// acpCardRun is a run of copies of one call's card, with no other update for
// the call between them.
type acpCardRun struct {
	copies int
	newest uint64 // the sequence of the newest copy
	route  acpEventRoute
}

// parseAcpCardCopy returns the call that data sends the whole card of, or nil
// for any other message. A copy is a title and one block of text, and nothing
// else: that much the next copy replaces entirely. Any further field could
// change what a client shows, or the paths it decides permissions by.
func parseAcpCardCopy(kind string, params, data json.RawMessage) *acpCardCall {
	if kind != "tool_call_update" || len(data) < acpCardCopyMinBytes {
		return nil
	}
	fields := acpExactFields(params, "sessionId", "update")
	update := acpExactFields(fields["update"], "sessionUpdate", "toolCallId", "title", "content")
	var content []json.RawMessage
	if json.Unmarshal(update["content"], &content) != nil || len(content) != 1 {
		return nil
	}
	item := acpExactFields(content[0], "type", "content")
	block := acpExactFields(item["content"], "type", "text")
	frame := acpExactFields(data, "jsonrpc", "method", "params")
	isString := func(value json.RawMessage) bool { return bytes.HasPrefix(value, []byte{'"'}) }
	if string(frame["jsonrpc"]) != `"2.0"` || string(update["sessionUpdate"]) != `"tool_call_update"` ||
		string(item["type"]) != `"content"` || string(block["type"]) != `"text"` ||
		!isString(update["title"]) || !isString(block["text"]) {
		return nil
	}
	return parseAcpCardCall(fields, update)
}

// parseAcpCardCall returns the call that a session/update with these fields is
// about, or nil if it does not say.
func parseAcpCardCall(params, update map[string]json.RawMessage) *acpCardCall {
	var call acpCardCall
	if json.Unmarshal(params["sessionId"], &call.sessionID) != nil ||
		json.Unmarshal(update["toolCallId"], &call.toolCallID) != nil {
		return nil
	}
	for _, id := range []string{call.sessionID, call.toolCallID} {
		// Two IDs that are not valid Unicode can read the same.
		if !validAcpSessionID(id) || strings.ContainsRune(id, utf8.RuneError) {
			return nil
		}
	}
	return &call
}

// acpFields returns the fields of a JSON object as the app reads them: by their
// exact names, and the last of two with one name. A struct would not.
func acpFields(data json.RawMessage) map[string]json.RawMessage {
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil {
		return nil
	}
	return fields
}

// acpExactFields returns the fields of a JSON object that has all of names and
// no others, or nil.
func acpExactFields(data json.RawMessage, names ...string) map[string]json.RawMessage {
	fields := acpFields(data)
	if len(fields) != len(names) {
		return nil
	}
	for _, name := range names {
		if _, ok := fields[name]; !ok {
			return nil
		}
	}
	return fields
}

// supersedeCardCopyLocked empties the copy that message, about to join the
// replay buffer, supersedes. It goes first so that the buffer is trimmed by
// what it still has to hold. card is nil for any message but a copy.
func (b *acpBridge) supersedeCardCopyLocked(
	message acpWireMessage,
	card *acpCardCall,
	route acpEventRoute,
) {
	if card == nil {
		if len(b.cardRuns) > 0 {
			b.endCardRunsLocked(message.Data)
		}
		return
	}
	if b.keepCardCopies || len(b.loadingSessions) > 0 {
		// History that a load replays is not part of a run.
		return
	}
	run, known := b.cardRuns[*card]
	if run.route != route {
		// Another device may have been sent only one of the two.
		run = acpCardRun{route: route}
	}
	// writeClientReplay reads the buffered events without the lock, so while
	// it does, the copy stays whole.
	if run.copies > 1 && b.replayReaders == 0 {
		b.emptyCardCopyLocked(run.newest, *card)
	}
	if b.cardRuns == nil {
		b.cardRuns = make(map[acpCardCall]acpCardRun)
	}
	if !known && len(b.cardRuns) >= acpCardRunsMax {
		// Starting over leaves a few more copies whole.
		clear(b.cardRuns)
	}
	run.copies++
	run.newest = message.Sequence
	b.cardRuns[*card] = run
}

// keepAllCardCopies leaves every later copy whole. The app joins an MCP app
// event to a card by its title, right away or when a later copy has the title
// it looks for, and any copy can change the title.
func (b *acpBridge) keepAllCardCopies() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.keepCardCopies = true
	clear(b.cardRuns)
}

// endCardRunsLocked ends the run of the call that data is an update for. A
// rewind, and a mention of a call in anything else, such as a permission
// request, end them all.
func (b *acpBridge) endCardRunsLocked(data json.RawMessage) {
	if !slices.ContainsFunc(acpCardRunMarks, func(mark []byte) bool { return bytes.Contains(data, mark) }) {
		return
	}
	params := acpFields(acpFields(data)["params"])
	update := acpFields(params["update"])
	call := parseAcpCardCall(params, update)
	if call == nil || !bytes.HasPrefix(update["sessionUpdate"], []byte(`"tool_call`)) {
		clear(b.cardRuns)
		return
	}
	delete(b.cardRuns, *call)
}

// emptyCardCopyLocked leaves only the ID of call in the copy of its card at
// sequence, unless the buffer has dropped that event.
func (b *acpBridge) emptyCardCopyLocked(sequence uint64, call acpCardCall) {
	index, found := slices.BinarySearchFunc(b.replay, sequence, func(event acpReplayEvent, sequence uint64) int {
		return cmp.Compare(event.message.Sequence, sequence)
	})
	if !found {
		return
	}
	data, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  "session/update",
		"params": map[string]any{
			"sessionId": call.sessionID,
			"update":    map[string]any{"sessionUpdate": "tool_call_update", "toolCallId": call.toolCallID},
		},
	})
	if err != nil {
		return
	}
	event := &b.replay[index]
	event.message.Data = data
	b.replayBytes -= event.bytes
	event.bytes = len(data) + acpReplayEventOverheadBytes
	b.replayBytes += event.bytes
}
