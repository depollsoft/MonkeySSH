package main

import (
	"bytes"
	"encoding/json"
	"strings"
)

// A view that reattaches to a running bridge rebuilds its conversation with
// session/load. When the provider cannot replay it (a turn is still running,
// it reports the session as already loaded, or it answers the load with only
// setup), the bridge's own transcript is all the view has, so it carries far
// more than the adaptive replay. The client waits up to a minute for the
// replay behind it, which bounds how much a slow link can be sent.
const (
	acpTranscriptTailMaxBytes = 8 * 1024 * 1024
	// Adjacent streamed text deltas are merged up to this size, so a long
	// answer costs a few frames rather than one per token.
	acpTranscriptMergedChunkMaxBytes = 64 * 1024
	// Prompts are client input, which the replay buffer does not hold.
	acpPromptTranscriptMaxBytes      = 4 * 1024 * 1024
	acpPromptTranscriptMaxBlockBytes = 1024 * 1024
	acpPromptEchoSessionsMax         = 256
)

type acpTranscriptState struct {
	// base is the sequence after which the last successful session/load
	// replayed the conversation, or a new conversation began. Transcript
	// events at or before it are superseded copies.
	base  uint64
	loads map[string]*acpTranscriptLoad
	// prompts holds user prompts, in the order the bridge forwarded them.
	prompts      []acpPromptRecord
	promptBytes  int
	promptSerial uint64
	// echoSessions are sessions whose provider echoes prompts outside a load;
	// the transcript already holds their prompts.
	echoSessions map[string]struct{}
}

type acpTranscriptLoad struct {
	after        uint64
	promptSerial uint64
	sessionID    string
	// newSession is a session/new, which starts an empty conversation.
	newSession    bool
	sawTranscript bool
}

type acpPromptRecord struct {
	requestID string
	serial    uint64
	// after is the last sequence published before the prompt was forwarded.
	after     uint64
	sessionID string
	frames    []json.RawMessage
	bytes     int
}

func (b *acpBridge) startTranscriptLoadLocked(id, method string, params json.RawMessage) {
	if b.transcript.loads == nil {
		b.transcript.loads = make(map[string]*acpTranscriptLoad)
	}
	b.transcript.loads[id] = &acpTranscriptLoad{
		after:        b.nextSequence,
		promptSerial: b.transcript.promptSerial,
		sessionID:    acpSessionID(params),
		newSession:   method == "session/new",
	}
}

// finishTranscriptLoadLocked runs on the provider's response to a tracked
// setup request, before the response updates b.sessionID.
func (b *acpBridge) finishTranscriptLoadLocked(id string, succeeded bool) {
	load, ok := b.transcript.loads[id]
	if !ok {
		return
	}
	delete(b.transcript.loads, id)
	if !succeeded {
		return
	}
	// A load that replayed nothing leaves the earlier transcript as the only
	// copy, unless it switched the bridge to another conversation.
	if !load.newSession && !load.sawTranscript &&
		(load.sessionID == "" || load.sessionID == b.sessionID) {
		return
	}
	b.transcript.base = load.after
	kept := b.transcript.prompts[:0]
	for _, prompt := range b.transcript.prompts {
		if prompt.serial < load.promptSerial {
			b.transcript.promptBytes -= prompt.bytes
			continue
		}
		kept = append(kept, prompt)
	}
	clear(b.transcript.prompts[len(kept):])
	b.transcript.prompts = kept
}

func (b *acpBridge) observeTranscriptLocked(kind, sessionID string) {
	if b.childInLoadLocked(sessionID) {
		for _, load := range b.transcript.loads {
			if !load.newSession {
				load.sawTranscript = true
			}
		}
		return
	}
	if kind != "user_message_chunk" {
		return
	}
	if b.transcript.echoSessions == nil {
		b.transcript.echoSessions = make(map[string]struct{})
	}
	if len(b.transcript.echoSessions) < acpPromptEchoSessionsMax {
		b.transcript.echoSessions[sessionID] = struct{}{}
	}
}

func (b *acpBridge) recordPromptTranscriptLocked(id string, raw json.RawMessage) {
	var prompt struct {
		SessionID string            `json:"sessionId"`
		MessageID json.RawMessage   `json:"messageId"`
		Prompt    []json.RawMessage `json:"prompt"`
	}
	if json.Unmarshal(raw, &prompt) != nil || !validAcpSessionID(prompt.SessionID) {
		return
	}
	type update struct {
		Kind      string          `json:"sessionUpdate"`
		Content   json.RawMessage `json:"content"`
		MessageID json.RawMessage `json:"messageId,omitempty"`
	}
	type params struct {
		SessionID string `json:"sessionId"`
		Update    update `json:"update"`
	}
	type notification struct {
		Version string `json:"jsonrpc"`
		Method  string `json:"method"`
		Params  params `json:"params"`
	}
	messageID := prompt.MessageID
	if string(messageID) == "null" {
		messageID = nil
	}
	record := acpPromptRecord{
		requestID: id,
		serial:    b.transcript.promptSerial,
		after:     b.nextSequence,
		sessionID: prompt.SessionID,
	}
	b.transcript.promptSerial++
	for _, block := range prompt.Prompt {
		// A large attachment is left out rather than crowding out the
		// conversation; the provider's own load still restores it.
		if len(block) > acpPromptTranscriptMaxBlockBytes {
			continue
		}
		data, err := json.Marshal(notification{
			Version: "2.0",
			Method:  "session/update",
			Params: params{
				SessionID: prompt.SessionID,
				Update: update{
					Kind:      "user_message_chunk",
					Content:   block,
					MessageID: messageID,
				},
			},
		})
		if err != nil {
			continue
		}
		record.frames = append(record.frames, data)
		record.bytes += len(data) + acpReplayEventOverheadBytes
	}
	if len(record.frames) == 0 {
		return
	}
	b.transcript.prompts = append(b.transcript.prompts, record)
	b.transcript.promptBytes += record.bytes
	drop := 0
	for b.transcript.promptBytes > acpPromptTranscriptMaxBytes && drop < len(b.transcript.prompts) {
		b.transcript.promptBytes -= b.transcript.prompts[drop].bytes
		drop++
	}
	if drop > 0 {
		clear(b.transcript.prompts[:drop])
		b.transcript.prompts = b.transcript.prompts[drop:]
	}
}

// forgetTranscriptRequestLocked drops what a request recorded when it never
// reached the provider.
func (b *acpBridge) forgetTranscriptRequestLocked(id string) {
	delete(b.transcript.loads, id)
	for index := len(b.transcript.prompts) - 1; index >= 0; index-- {
		if b.transcript.prompts[index].requestID != id {
			continue
		}
		b.transcript.promptBytes -= b.transcript.prompts[index].bytes
		b.transcript.prompts = append(b.transcript.prompts[:index], b.transcript.prompts[index+1:]...)
		return
	}
}

type acpTranscriptTailItem struct {
	data json.RawMessage
	// index is the replay position of the last event in data, or -1 for a
	// prompt, which never merges.
	index int
	kind  string
	chunk *acpTextChunk
	// parsed is set once chunk was read from data, even if it is not text.
	parsed bool
}

// appendTranscriptTailLocked appends the display transcript since the last
// history replay as pending frames: provider notifications and, for providers
// that do not echo them, the user's prompts, in the order they happened.
func (b *acpBridge) appendTranscriptTailLocked(frames []acpWireMessage, replay []acpReplayEvent) []acpWireMessage {
	oldestRetained := b.nextSequence + 1
	if len(replay) > 0 {
		oldestRetained = replay[0].message.Sequence
	}
	prompts := make([]acpPromptRecord, 0, len(b.transcript.prompts))
	for _, prompt := range b.transcript.prompts {
		if _, echoed := b.transcript.echoSessions[prompt.sessionID]; echoed {
			continue
		}
		// The replies to a prompt older than the retained replay are gone.
		if prompt.after+1 < oldestRetained {
			continue
		}
		prompts = append(prompts, prompt)
	}
	items := make([]acpTranscriptTailItem, 0)
	appendPrompt := func(prompt acpPromptRecord) {
		for _, data := range prompt.frames {
			items = append(items, acpTranscriptTailItem{data: data, index: -1})
		}
	}
	next := 0
	for index := range replay {
		event := &replay[index]
		sequence := event.message.Sequence
		for next < len(prompts) && prompts[next].after < sequence {
			appendPrompt(prompts[next])
			next++
		}
		kind := event.message.transcriptKind
		if kind == "" || sequence <= b.transcript.base {
			continue
		}
		item := acpTranscriptTailItem{data: event.message.Data, index: index, kind: kind}
		if acpMergeableTextKind(kind) && len(items) > 0 {
			last := &items[len(items)-1]
			if last.index == index-1 && last.kind == kind {
				if !last.parsed {
					last.chunk, last.parsed = parseAcpTextChunk(last.data), true
				}
				item.chunk, item.parsed = parseAcpTextChunk(item.data), true
				if last.chunk.merge(item.chunk) {
					last.index = index
					continue
				}
			}
		}
		items = append(items, item)
	}
	for ; next < len(prompts); next++ {
		appendPrompt(prompts[next])
	}
	remaining := acpTranscriptTailMaxBytes
	start := len(items)
	for start > 0 {
		item := &items[start-1]
		if item.chunk != nil && item.chunk.merged {
			if data, ok := item.chunk.encode(); ok {
				item.data = data
			}
		}
		size := len(item.data) + acpReplayEventOverheadBytes
		if size > remaining {
			break
		}
		remaining -= size
		start--
	}
	for _, item := range items[start:] {
		frames = append(frames, acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "pending",
			BridgeID: b.id,
			Data:     item.data,
		})
	}
	return frames
}

func acpMergeableTextKind(kind string) bool {
	switch kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
		return true
	}
	return false
}

// acpTextChunk is a text content session/update split at each level that
// merging rewrites, so everything else can be compared and kept verbatim.
type acpTextChunk struct {
	envelope map[string]json.RawMessage
	params   map[string]json.RawMessage
	update   map[string]json.RawMessage
	content  map[string]json.RawMessage
	text     strings.Builder
	merged   bool
}

func parseAcpTextChunk(data json.RawMessage) *acpTextChunk {
	chunk := &acpTextChunk{}
	if json.Unmarshal(data, &chunk.envelope) != nil ||
		json.Unmarshal(chunk.envelope["params"], &chunk.params) != nil ||
		json.Unmarshal(chunk.params["update"], &chunk.update) != nil ||
		json.Unmarshal(chunk.update["content"], &chunk.content) != nil ||
		string(chunk.content["type"]) != `"text"` {
		return nil
	}
	var text string
	if json.Unmarshal(chunk.content["text"], &text) != nil {
		return nil
	}
	chunk.text.WriteString(text)
	return chunk
}

// merge appends next's text when the two chunks differ only in it.
func (c *acpTextChunk) merge(next *acpTextChunk) bool {
	if c == nil || next == nil ||
		c.text.Len()+next.text.Len() > acpTranscriptMergedChunkMaxBytes ||
		!sameAcpFieldsExcept(c.envelope, next.envelope, "params") ||
		!sameAcpFieldsExcept(c.params, next.params, "update") ||
		!sameAcpFieldsExcept(c.update, next.update, "content") ||
		!sameAcpFieldsExcept(c.content, next.content, "text") {
		return false
	}
	c.text.WriteString(next.text.String())
	c.merged = true
	return true
}

func (c *acpTextChunk) encode() (json.RawMessage, bool) {
	var err error
	set := func(object map[string]json.RawMessage, key string, value any) {
		if err != nil {
			return
		}
		object[key], err = json.Marshal(value)
	}
	set(c.content, "text", c.text.String())
	set(c.update, "content", c.content)
	set(c.params, "update", c.update)
	set(c.envelope, "params", c.params)
	if err != nil {
		return nil, false
	}
	data, err := json.Marshal(c.envelope)
	return data, err == nil
}

func sameAcpFieldsExcept(a, b map[string]json.RawMessage, except string) bool {
	if len(a) != len(b) {
		return false
	}
	for key, value := range a {
		if key == except {
			continue
		}
		other, ok := b[key]
		if !ok || !bytes.Equal(value, other) {
			return false
		}
	}
	return true
}
