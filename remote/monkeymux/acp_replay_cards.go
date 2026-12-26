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

// acpToolCallIDSpellings are byte strings of which every frame with a toolCallId
// field contains at least one: the plain name, or the start of an escaped ASCII
// letter, such as \u0049 for I. Encoders escape control characters, but not
// letters, so few other frames contain any.
var acpToolCallIDSpellings = [][]byte{
	[]byte(`"toolCallId"`), []byte(`\u004`), []byte(`\u005`), []byte(`\u006`), []byte(`\u007`),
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
	if string(frame["jsonrpc"]) != `"2.0"` || !isString(update["title"]) ||
		string(item["type"]) != `"content"` || string(block["type"]) != `"text"` || !isString(block["text"]) {
		return nil
	}
	var call acpCardCall
	if json.Unmarshal(fields["sessionId"], &call.sessionID) != nil ||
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

// acpExactFields returns the fields of a JSON object that has all of names and
// no others, or nil.
func acpExactFields(data json.RawMessage, names ...string) map[string]json.RawMessage {
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil || len(fields) != len(names) {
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
// what it still has to hold. card is nil for any message but a copy, and kind
// is that of its session/update.
func (b *acpBridge) supersedeCardCopyLocked(
	message acpWireMessage,
	card *acpCardCall,
	kind string,
	route acpEventRoute,
) {
	if card == nil {
		if len(b.cardRuns) > 0 {
			b.endCardRunsLocked(message.Data, kind)
		}
		return
	}
	if len(b.loadingSessions) > 0 {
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

// endCardRunsLocked ends the run of the call that data is about. A rewind, and
// a mention of a call anywhere but in an update for it, such as in a permission
// request, end them all.
func (b *acpBridge) endCardRunsLocked(data json.RawMessage, kind string) {
	if kind == "session_rewound" {
		clear(b.cardRuns)
		return
	}
	if !slices.ContainsFunc(acpToolCallIDSpellings, func(spelling []byte) bool {
		return bytes.Contains(data, spelling)
	}) {
		return
	}
	var frame struct {
		Params struct {
			SessionID string `json:"sessionId"`
			Update    struct {
				ToolCallID string `json:"toolCallId"`
			} `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &frame) != nil || frame.Params.Update.ToolCallID == "" {
		clear(b.cardRuns)
		return
	}
	delete(b.cardRuns, acpCardCall{frame.Params.SessionID, frame.Params.Update.ToolCallID})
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
