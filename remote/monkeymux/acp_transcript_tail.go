package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// A view that reattaches to a running bridge rebuilds its conversation with
// session/load. When the provider cannot replay it (a turn is still running,
// it reports the session as already loaded, or it answers the load with only
// setup), the bridge's own transcript is all the view has.
//
// That transcript is kept apart from the sequenced replay buffer and
// compacted as output arrives: the streamed text deltas of one message merge
// into a few entries, so a long conversation is not lost to the raw buffer's
// per-event overhead. It also holds the user's prompts, which are client
// input the replay buffer never sees.
const (
	// The client waits up to a minute for the replay behind the transcript,
	// which bounds how much a slow link can be sent.
	acpTranscriptTailMaxBytes = 8 * 1024 * 1024
	// Merged text entries stop growing at this size.
	acpTranscriptMergedChunkMaxBytes = 64 * 1024
	// A prompt keeps the blocks that fit this size; a larger attachment is
	// left out rather than crowding out the conversation.
	acpPromptTranscriptMaxBytes = 1024 * 1024
	// A larger provider notification (a big image or tool output) is left
	// out rather than evicting the conversation around it.
	acpTranscriptEntryMaxBytes = 1024 * 1024
	acpTranscriptSessionsMax   = 256
	// Merged session_info_update patches stop growing at this size; past it
	// only the newest patch and the title are kept.
	acpSessionInfoMergedMaxBytes = 64 * 1024
)

type acpTranscriptState struct {
	entries []*acpTranscriptEntry
	bytes   int
	serial  uint64
	loads   map[string]*acpTranscriptLoad
	// loadOrder numbers loads as they start, so the newest of overlapping
	// loads can own what they replay.
	loadOrder uint64
	// steering holds forwarded steers until the provider says whether it
	// injected them; one it declined is sent again as a prompt.
	steering map[string]struct{}
	// prompts holds forwarded prompts until the provider answers them. One it
	// rejects before any output did not run, and the client takes it back.
	prompts map[string]*acpTranscriptPrompt
	// echoes holds, per session, the prompts whose echo may still arrive.
	echoes map[string]*acpSessionEchoes
	// cursors holds where each announced session cursor sits, oldest first,
	// for a rewind that names one.
	cursors []acpTranscriptCursor
	// sessions interns session IDs so entries share one copy of each.
	sessions map[string]string
}

type acpTranscriptPrompt struct {
	sessionID         string
	output            bool
	concurrentSteer   bool
	concurrentV2Steer bool
}

type acpTranscriptEntry struct {
	serial uint64
	// sequence is the replay sequence of the provider event, or for a prompt
	// the last sequence published before it was forwarded.
	sequence  uint64
	sessionID string
	kind      string
	data      json.RawMessage
	bytes     int
	// requestID belongs to a prompt the bridge forwarded.
	requestID string
	// messageID is the normalized update.messageId for user message entries.
	messageID string
	prompt    bool
	// sent marks the provider's own copy of a prompt the bridge forwarded,
	// which takes the place of the entry with prompt set.
	sent bool
	// chunk is the parsed form of the newest entry while deltas still merge.
	chunk *acpTextChunk
	// sealed stops later deltas merging in, across a load's start or end.
	sealed bool
	// load is the in-flight session/load that replayed this entry; it is
	// discarded if that load fails.
	load *acpTranscriptLoad
}

type acpTranscriptLoad struct {
	id        string
	serial    uint64
	order     uint64
	sessionID string
	// newSession is a session/new, which starts an empty conversation.
	newSession    bool
	sawTranscript bool
	// returned holds the children a rewind had removed that this load lists.
	// They go again if it fails.
	returned map[string]bool
}

func (t *acpTranscriptState) internSession(sessionID string) string {
	if interned, ok := t.sessions[sessionID]; ok {
		return interned
	}
	if t.sessions == nil {
		t.sessions = make(map[string]string)
	}
	if len(t.sessions) < acpTranscriptSessionsMax {
		t.sessions[sessionID] = sessionID
	}
	return sessionID
}

// acpSessionStateKind reports a session/update that replaces earlier ones of
// its kind rather than adding to the conversation.
func acpSessionStateKind(kind string) bool {
	switch kind {
	case "available_commands_update", "current_mode_update", "current_model_update",
		"config_option_update", "session_info_update", "usage_update":
		return true
	}
	return false
}

func acpMergeableTextKind(kind string) bool {
	switch kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk":
		return true
	}
	return false
}

// sessionInTreeLocked reports whether session is root or one of its
// descendants, as the bridge's child announcements record them. A descendant
// that a rewind removed still belongs to the tree: it can go on asking.
func (b *acpBridge) sessionInTreeLocked(session, root string) bool {
	for depth := 0; depth <= len(b.childAssociations)+len(b.rewoundChildren); depth++ {
		if session == root {
			return true
		}
		if session = b.childParentLocked(session); session == "" {
			return false
		}
	}
	return false
}

// sealTranscriptLocked keeps the next delta out of the newest entry, so no
// entry spans a load's boundary.
func (b *acpBridge) sealTranscriptLocked() {
	if count := len(b.transcript.entries); count > 0 {
		b.transcript.entries[count-1].finish()
		b.transcript.entries[count-1].sealed = true
	}
}

func (b *acpBridge) startTranscriptLoadLocked(id, method string, params json.RawMessage) {
	b.sealTranscriptLocked()
	if b.transcript.loads == nil {
		b.transcript.loads = make(map[string]*acpTranscriptLoad)
	}
	b.transcript.loadOrder++
	b.transcript.loads[id] = &acpTranscriptLoad{
		id:         id,
		serial:     b.transcript.serial,
		order:      b.transcript.loadOrder,
		sessionID:  acpSessionID(params),
		newSession: method == "session/new",
	}
}

// stagedLoadLocked returns the in-flight load that replayed entry, if any.
// Until that load succeeds its entries are not the conversation.
func (b *acpBridge) stagedLoadLocked(entry *acpTranscriptEntry) *acpTranscriptLoad {
	if entry.load != nil && b.transcript.loads[entry.load.id] == entry.load {
		return entry.load
	}
	return nil
}

// acpPromptRunError reports an error response after which the client keeps
// its prompt even without output: a cancelled turn ran.
func acpPromptRunError(raw json.RawMessage) bool {
	var failure struct {
		Code int `json:"code"`
	}
	return json.Unmarshal(raw, &failure) == nil && failure.Code == -32800
}

// acpPromptPreAdmissionError reports a JSON-RPC protocol error indicating the
// provider rejected the request before admitting or executing it.
func acpPromptPreAdmissionError(raw json.RawMessage) bool {
	var failure struct {
		Code int `json:"code"`
	}
	if json.Unmarshal(raw, &failure) != nil {
		return false
	}
	return failure.Code == -32600 || failure.Code == -32601 || failure.Code == -32602
}

// finishTranscriptRequestLocked runs on the provider's response to a
// client request.
func (b *acpBridge) finishTranscriptRequestLocked(id string, response acpEnvelope) {
	succeeded := len(response.Error) == 0
	if _, ok := b.transcript.steering[id]; ok {
		delete(b.transcript.steering, id)
		var result struct {
			Outcome string `json:"outcome"`
		}
		if !succeeded || json.Unmarshal(response.Result, &result) != nil || result.Outcome != "injected" {
			b.forgetTranscriptRequestLocked(id)
		}
		return
	}
	if prompt, ok := b.transcript.prompts[id]; ok {
		delete(b.transcript.prompts, id)
		// Like the client, drop a prompt the provider rejected before it
		// produced any output (or with a confirmed pre-admission protocol
		// error); one that may have run stays above its output. In ACP v2,
		// -32800 on session/prompt means cancellation before insertion, and
		// output emitted by an active Turn 1 while a concurrent steer awaits
		// admission does not mean the rejected steer ran.
		if !succeeded &&
			((b.isAcpV2Locked() && (acpPromptRunError(response.Error) || prompt.concurrentV2Steer)) ||
				(prompt.concurrentSteer && acpPromptPreAdmissionError(response.Error)) ||
				(!prompt.output && !acpPromptRunError(response.Error))) {
			b.forgetTranscriptRequestLocked(id)
			return
		}
		if succeeded {
			var result struct {
				MessageID json.RawMessage `json:"messageId"`
			}
			if json.Unmarshal(response.Result, &result) == nil {
				if messageID := acpNormalizeMessageID(result.MessageID); messageID != "" {
					b.reconcilePromptMessageIDLocked(id, prompt.sessionID, messageID)
				}
			}
		}
		return
	}
	load, ok := b.transcript.loads[id]
	if !ok {
		return
	}
	delete(b.transcript.loads, id)
	b.sealTranscriptLocked()
	defer b.trimTranscriptLocked()
	if !succeeded {
		// A failed load's partial replay is not the conversation.
		b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
			return entry.load == load
		})
		b.forgetChildrenLocked(func(child *acpChildAssociation) bool {
			return load.returned[child.Update.Child]
		})
		return
	}
	// The load's session state is now current, and replaces what it staged
	// alongside.
	b.compactSessionStateLocked()
	// A new conversation has a new session ID, which no earlier entry names.
	// A load that replayed nothing leaves the earlier entries as the only
	// copy of its conversation.
	if load.newSession || !load.sawTranscript || load.sessionID == "" {
		return
	}
	// The load replayed the conversation of its session and descendants, so
	// their entries from before it are superseded copies. Other sessions on
	// the bridge, such as forks, keep theirs.
	b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
		return entry.serial < load.serial && !acpSessionStateKind(entry.kind) &&
			b.sessionInTreeLocked(entry.sessionID, load.sessionID)
	})
	for index := range b.childAssociations {
		if child := &b.childAssociations[index]; child.replayedIn == id {
			child.announcedAt = child.replayedAt
		}
	}
}

func (b *acpBridge) removeTranscriptEntriesLocked(remove func(int, *acpTranscriptEntry) bool) {
	entries := b.transcript.entries
	kept := entries[:0]
	for index, entry := range entries {
		if remove(index, entry) {
			b.transcript.bytes -= entry.bytes
			continue
		}
		kept = append(kept, entry)
	}
	clear(entries[len(kept):])
	b.transcript.entries = kept
}

// appendTranscriptLocked records a display notification the provider sent.
func (b *acpBridge) appendTranscriptLocked(kind, sessionID string, sequence uint64, data json.RawMessage) {
	if b.heardFromRewoundChildLocked(sessionID) {
		return
	}
	switch kind {
	case "cursor_update":
		b.recordTranscriptCursorLocked(sessionID, data)
		return
	case "session_rewound":
		b.rewindTranscriptLocked(sessionID, data)
		return
	}
	inLoad := b.childInLoadLocked(sessionID)
	if !inLoad {
		switch kind {
		case "agent_message_chunk", "agent_thought_chunk", "agent_message", "agent_thought", "tool_call", "tool_call_update":
			// Output the client saw live, even one too large to keep here,
			// means the prompt ran.
			for _, prompt := range b.transcript.prompts {
				if prompt.sessionID == sessionID {
					prompt.output = true
				}
			}
			// The agent answered: a later user chunk is not the prompt's echo.
			b.clearPendingPromptEchoLocked(sessionID)
		}
	}
	if !inLoad && kind == "user_message_chunk" && b.consumePromptEchoLocked(sessionID, data) {
		// The prompt it echoes is already in the transcript.
		return
	}
	if len(data)+acpReplayEventOverheadBytes > acpTranscriptEntryMaxBytes {
		return
	}
	var replaying *acpTranscriptLoad
	if inLoad {
		// Notifications do not say which load they answer. When loads of one
		// session overlap, the newest owns the replay: if it fails, an older
		// one that saw nothing keeps the earlier history rather than both
		// copies going.
		for _, load := range b.transcript.loads {
			if load.newSession || !b.sessionInTreeLocked(sessionID, load.sessionID) {
				continue
			}
			if replaying == nil || load.order > replaying.order {
				replaying = load
			}
		}
		// Session state and plans describe the session now, not its history,
		// so a load that sends only them replayed nothing.
		if replaying != nil && acpConversationKind(kind) {
			replaying.sawTranscript = true
		}
	}
	sessionID = b.transcript.internSession(sessionID)
	var entryMessageID string
	sent := false
	if kind == "user_message" {
		if userMsg, ok := parseAcpUserMessageUpdate(data); ok {
			if userMsg.hasContent {
				entryMessageID = userMsg.messageID
			}
			if !inLoad && !userMsg.isSubagent {
				if userMsg.messageID != "" && b.hasCommittedUserMessageLocked(sessionID, userMsg.messageID) {
					b.forgetPromptEchoesForMessageIDLocked(sessionID, userMsg.messageID)
					if userMsg.hasContent {
						b.replaceCommittedEntriesInPlaceLocked(func(entry *acpTranscriptEntry) bool {
							return b.stagedLoadLocked(entry) == nil &&
								entry.sessionID == sessionID &&
								(entry.kind == "user_message" || entry.kind == "user_message_chunk") &&
								entry.messageID == userMsg.messageID
						}, &acpTranscriptEntry{
							sequence:  sequence,
							sessionID: sessionID,
							kind:      kind,
							data:      data,
							messageID: userMsg.messageID,
						})
						return
					}
					entryMessageID = ""
				} else if matchedReqID, matched := b.matchUserMessageEchoLocked(sessionID, userMsg); matched {
					if userMsg.messageID == "" {
						return
					}
					sent = true
					if userMsg.hasContent {
						if b.replaceCommittedEntriesInPlaceLocked(func(entry *acpTranscriptEntry) bool {
							return b.stagedLoadLocked(entry) == nil &&
								entry.prompt &&
								entry.requestID == matchedReqID
						}, &acpTranscriptEntry{
							sequence:  sequence,
							sessionID: sessionID,
							kind:      kind,
							data:      data,
							messageID: userMsg.messageID,
						}) {
							return
						}
					} else {
						b.reconcilePromptMessageIDLocked(matchedReqID, sessionID, userMsg.messageID)
						entryMessageID = ""
					}
				}
			}
		}
	}
	if acpSessionStateKind(kind) {
		// Only the newest of each kind of session state is current. A load's
		// state stays staged beside the committed one until the load succeeds.
		for index := len(b.transcript.entries) - 1; index >= 0; index-- {
			entry := b.transcript.entries[index]
			if entry.kind == kind && entry.sessionID == sessionID && b.stagedLoadLocked(entry) == replaying {
				data = acpMergeSessionState(kind, entry.data, data)
				b.transcript.bytes -= entry.bytes
				b.transcript.entries = slices.Delete(b.transcript.entries, index, index+1)
				break
			}
		}
	}
	if count := len(b.transcript.entries); count > 0 && acpMergeableTextKind(kind) {
		last := b.transcript.entries[count-1]
		if !last.prompt && !last.sealed && last.load == replaying && last.kind == kind && last.sequence+1 == sequence {
			started := last.chunk == nil
			if started {
				last.chunk = parseAcpTextChunk(last.data)
			}
			next := parseAcpTextChunk(data)
			if last.chunk.merge(next) {
				// Count the entry as it is sent: re-encoding escapes what
				// the provider may have sent unescaped. Measure the whole
				// entry once, then each delta's encoded text.
				growth := acpEncodedTextLen(next.text.String())
				if started {
					if encoded, ok := last.chunk.encode(); ok {
						growth = len(encoded) + acpReplayEventOverheadBytes - last.bytes
					}
				}
				last.sequence = sequence
				last.bytes += growth
				b.transcript.bytes += growth
				b.trimTranscriptLocked()
				return
			}
		}
	}
	b.addTranscriptEntryLocked(&acpTranscriptEntry{
		sequence:  sequence,
		sessionID: sessionID,
		kind:      kind,
		data:      data,
		messageID: entryMessageID,
		sent:      sent,
		load:      replaying,
	})
}

// acpConversationKind reports a session/update that adds to the
// conversation a load replays.
func acpConversationKind(kind string) bool {
	switch kind {
	case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk",
		"user_message", "agent_message", "agent_thought",
		"tool_call", "tool_call_update", "tool_call_content_chunk",
		"terminal_update", "terminal_output_chunk",
		"compaction_update", "compaction_summary_chunk", "session_message",
		"session_message_chunk":
		return true
	}
	return false
}

// compactSessionStateLocked keeps the newest committed entry of each kind of
// session state per session, once a load's staged state is committed.
func (b *acpBridge) compactSessionStateLocked() {
	type key struct{ kind, sessionID string }
	newest := make(map[key]*acpTranscriptEntry)
	for index := len(b.transcript.entries) - 1; index >= 0; index-- {
		entry := b.transcript.entries[index]
		if !acpSessionStateKind(entry.kind) || b.stagedLoadLocked(entry) != nil {
			continue
		}
		k := key{entry.kind, entry.sessionID}
		if kept, ok := newest[k]; ok {
			// The newer entry absorbs what it did not replace.
			merged := acpMergeSessionState(entry.kind, entry.data, kept.data)
			b.transcript.bytes += len(merged) - len(kept.data)
			kept.bytes += len(merged) - len(kept.data)
			kept.data = merged
			continue
		}
		newest[k] = entry
	}
	b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
		if !acpSessionStateKind(entry.kind) || b.stagedLoadLocked(entry) != nil {
			return false
		}
		return newest[key{entry.kind, entry.sessionID}] != entry
	})
}

// acpMergeSessionState returns the state newer leaves current after older.
// Most session state replaces what came before, but session_info_update is a
// patch: a field it leaves out, such as the title, keeps its earlier value,
// while an explicit null still clears it.
func acpMergeSessionState(kind string, older, newer json.RawMessage) json.RawMessage {
	if kind != "session_info_update" {
		return newer
	}
	var oldEnvelope, oldParams, oldUpdate map[string]json.RawMessage
	var envelope, params, update map[string]json.RawMessage
	if json.Unmarshal(older, &oldEnvelope) != nil ||
		json.Unmarshal(oldEnvelope["params"], &oldParams) != nil ||
		json.Unmarshal(oldParams["update"], &oldUpdate) != nil ||
		json.Unmarshal(newer, &envelope) != nil ||
		json.Unmarshal(envelope["params"], &params) != nil ||
		json.Unmarshal(params["update"], &update) != nil {
		return newer
	}
	encode := func(update map[string]json.RawMessage) json.RawMessage {
		var err error
		if params["update"], err = json.Marshal(update); err != nil {
			return nil
		}
		if envelope["params"], err = json.Marshal(params); err != nil {
			return nil
		}
		merged, err := json.Marshal(envelope)
		if err != nil {
			return nil
		}
		return merged
	}
	merged := maps.Clone(update)
	for field, value := range oldUpdate {
		if _, ok := merged[field]; !ok {
			merged[field] = value
		}
	}
	if len(merged) == len(update) {
		return newer
	}
	if data := encode(merged); data != nil && len(data) <= acpSessionInfoMergedMaxBytes {
		return data
	}
	// Patches with ever new fields would grow without bound; keep the title.
	if title, ok := oldUpdate["title"]; ok {
		if _, replaced := update["title"]; !replaced {
			update["title"] = title
			if data := encode(update); data != nil && len(data) <= acpSessionInfoMergedMaxBytes {
				return data
			}
		}
	}
	return newer
}

// acpEncodedTextLen is the length of text once encoded as a JSON string,
// without its quotes.
func acpEncodedTextLen(text string) int {
	encoded, err := json.Marshal(text)
	if err != nil {
		return len(text)
	}
	return len(encoded) - 2
}

func (b *acpBridge) addTranscriptEntryLocked(entry *acpTranscriptEntry) {
	if count := len(b.transcript.entries); count > 0 {
		// Only the newest entry still merges; keep the rest encoded.
		b.transcript.entries[count-1].finish()
	}
	entry.serial = b.transcript.serial
	b.transcript.serial++
	entry.bytes = len(entry.data) + acpReplayEventOverheadBytes
	b.transcript.entries = append(b.transcript.entries, entry)
	b.transcript.bytes += entry.bytes
	b.trimTranscriptLocked()
}

// trimTranscriptLocked drops the oldest conversation entries over budget.
// Session state goes last: it is small and current however old it is, but
// many sessions' state can still outgrow the budget on its own.
//
// While a load is replaying, its entries are not yet the conversation: if it
// fails they are dropped, so they must not evict the history they would
// replace. The transcript may then hold up to twice its budget, and past that
// the load's own oldest entries go first. Once the load finishes, the usual
// budget applies again.
func (b *acpBridge) trimTranscriptLocked() {
	budget := acpTranscriptTailMaxBytes
	loading := false
	for _, load := range b.transcript.loads {
		if !load.newSession {
			loading = true
			budget = 2 * acpTranscriptTailMaxBytes
			break
		}
	}
	if b.transcript.bytes <= budget {
		return
	}
	newest := len(b.transcript.entries) - 1
	evict := func(staged bool) {
		b.removeTranscriptEntriesLocked(func(index int, entry *acpTranscriptEntry) bool {
			inFlight := entry.load != nil && b.transcript.loads[entry.load.id] == entry.load
			return b.transcript.bytes > budget && index < newest &&
				!acpSessionStateKind(entry.kind) && inFlight == staged
		})
	}
	if loading {
		evict(true)
		newest = len(b.transcript.entries) - 1
	}
	evict(false)
	if b.transcript.bytes > budget {
		newest = len(b.transcript.entries) - 1
		b.removeTranscriptEntriesLocked(func(index int, _ *acpTranscriptEntry) bool {
			return b.transcript.bytes > budget && index < newest
		})
	}
}

// finish encodes a merged entry, after which it no longer merges.
func (e *acpTranscriptEntry) finish() {
	if e.chunk == nil {
		return
	}
	e.data = e.encoded()
	e.chunk = nil
}

func (e *acpTranscriptEntry) encoded() json.RawMessage {
	if e.chunk != nil && e.chunk.merged {
		if data, ok := e.chunk.encode(); ok {
			return data
		}
	}
	return e.data
}

func (b *acpBridge) recordPromptTranscriptLocked(id, method string, raw json.RawMessage) {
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
	messageIDStr := acpNormalizeMessageID(messageID)
	if messageIDStr == "" {
		// Inputs without an ID would replay as one user message when nothing
		// separates them, such as two steers in a row.
		messageIDStr = fmt.Sprintf("monkeymux-input-%s-%d", b.id, b.transcript.serial)
		messageID, _ = json.Marshal(messageIDStr)
	}
	concurrentSteer := method == "session/prompt" &&
		b.push.hasActiveTurnExcludingLocked(prompt.SessionID, id)
	concurrentV2Steer := concurrentSteer && b.isAcpV2Locked()
	if method == "_session/steering" {
		if b.transcript.steering == nil {
			b.transcript.steering = make(map[string]struct{})
		}
		b.transcript.steering[id] = struct{}{}
	} else {
		if b.transcript.prompts == nil {
			b.transcript.prompts = make(map[string]*acpTranscriptPrompt)
		}
		b.transcript.prompts[id] = &acpTranscriptPrompt{
			sessionID:         prompt.SessionID,
			concurrentSteer:   concurrentSteer,
			concurrentV2Steer: concurrentV2Steer,
		}
	}
	b.expectPromptEchoLocked(prompt.SessionID, id, method == "_session/steering" || concurrentSteer, prompt.Prompt)
	sessionID := b.transcript.internSession(prompt.SessionID)
	remaining := acpPromptTranscriptMaxBytes
	for _, block := range prompt.Prompt {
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
		if err != nil || len(data) > remaining {
			continue
		}
		remaining -= len(data)
		b.addTranscriptEntryLocked(&acpTranscriptEntry{
			sequence:  b.nextSequence,
			sessionID: sessionID,
			kind:      "user_message_chunk",
			data:      data,
			requestID: id,
			messageID: messageIDStr,
			prompt:    true,
		})
	}
}

func (b *acpBridge) hasCommittedUserMessageLocked(sessionID, messageID string) bool {
	if messageID == "" {
		return false
	}
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) == nil &&
			entry.sessionID == sessionID &&
			(entry.kind == "user_message" || entry.kind == "user_message_chunk") &&
			entry.messageID == messageID {
			return true
		}
	}
	return false
}

func (b *acpBridge) forgetPromptEchoesForMessageIDLocked(sessionID, messageID string) {
	if messageID == "" {
		return
	}
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) == nil &&
			entry.sessionID == sessionID &&
			entry.prompt &&
			entry.requestID != "" &&
			entry.messageID == messageID {
			b.forgetPromptEchoLocked(sessionID, entry.requestID)
		}
	}
}

func (b *acpBridge) replaceCommittedEntriesInPlaceLocked(
	match func(*acpTranscriptEntry) bool,
	replacement *acpTranscriptEntry,
) bool {
	firstIndex := -1
	for i, entry := range b.transcript.entries {
		if match(entry) {
			firstIndex = i
			break
		}
	}
	if firstIndex < 0 {
		return false
	}
	replacement.serial = b.transcript.entries[firstIndex].serial
	replacement.bytes = len(replacement.data) + acpReplayEventOverheadBytes
	entries := b.transcript.entries
	kept := entries[:0]
	for i, entry := range entries {
		if match(entry) && (entry.prompt || entry.sent) {
			replacement.sent = true
		}
		if i == firstIndex {
			b.transcript.bytes -= entry.bytes
			b.transcript.bytes += replacement.bytes
			kept = append(kept, replacement)
			continue
		}
		if match(entry) {
			b.transcript.bytes -= entry.bytes
			continue
		}
		kept = append(kept, entry)
	}
	clear(entries[len(kept):])
	b.transcript.entries = kept
	b.trimTranscriptLocked()
	return true
}

func rewriteAcpUpdateMessageID(data json.RawMessage, messageID string) (json.RawMessage, bool) {
	var envelope, params, update map[string]json.RawMessage
	if json.Unmarshal(data, &envelope) != nil ||
		json.Unmarshal(envelope["params"], &params) != nil ||
		json.Unmarshal(params["update"], &update) != nil {
		return nil, false
	}
	encodedID, err := json.Marshal(messageID)
	if err != nil {
		return nil, false
	}
	update["messageId"] = encodedID
	if params["update"], err = json.Marshal(update); err != nil {
		return nil, false
	}
	if envelope["params"], err = json.Marshal(params); err != nil {
		return nil, false
	}
	rewritten, err := json.Marshal(envelope)
	if err != nil {
		return nil, false
	}
	return rewritten, true
}

// reconcilePromptMessageIDLocked aligns a recorded prompt's synthetic messageId
// with the provider-assigned messageId returned by a v2 session/prompt ack or
// metadata patch, dropping any duplicate synthetic copy if the authoritative
// user_message was already stored.
func (b *acpBridge) reconcilePromptMessageIDLocked(requestID, sessionID, messageID string) {
	if messageID == "" {
		return
	}
	b.bindPromptEchoRemoteIDLocked(sessionID, requestID, messageID)
	hasAuthoritative := false
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) == nil &&
			entry.sessionID == sessionID &&
			entry.kind == "user_message" &&
			entry.messageID == messageID {
			hasAuthoritative = true
			entry.sent = true
			break
		}
	}
	if hasAuthoritative {
		b.forgetPromptEchoLocked(sessionID, requestID)
		b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
			return b.stagedLoadLocked(entry) == nil && entry.prompt && entry.requestID == requestID
		})
		return
	}
	changed := false
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) != nil || !entry.prompt || entry.requestID != requestID {
			continue
		}
		entry.finish()
		if rewritten, ok := rewriteAcpUpdateMessageID(entry.data, messageID); ok {
			newBytes := len(rewritten) + acpReplayEventOverheadBytes
			b.transcript.bytes += newBytes - entry.bytes
			entry.data = rewritten
			entry.bytes = newBytes
			entry.messageID = messageID
			changed = true
		}
	}
	if changed {
		b.trimTranscriptLocked()
	}
}

// forgetTranscriptRequestLocked drops what a request recorded when it never
// reached the provider, or that the provider rejected without running.
func (b *acpBridge) forgetTranscriptRequestLocked(id string) {
	delete(b.transcript.loads, id)
	delete(b.transcript.steering, id)
	delete(b.transcript.prompts, id)
	for sessionID := range b.transcript.echoes {
		b.forgetPromptEchoLocked(sessionID, id)
	}
	b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
		return entry.prompt && entry.requestID == id
	})
}

// appendTranscriptTailLocked appends the transcript as pending frames: the
// conversation since each session's last history replay, its current session
// state, and the prompts the bridge forwarded, in the order they happened.
//
// What a load still in flight has replayed is left out: until the load
// succeeds the earlier history is the conversation, and a view sent both
// could not take back the partial copy if the load failed.
func (b *acpBridge) appendTranscriptTailLocked(frames []acpWireMessage) []acpWireMessage {
	for _, entry := range b.transcript.entries {
		if b.stagedLoadLocked(entry) != nil {
			continue
		}
		frames = append(frames, acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "pending",
			BridgeID: b.id,
			Data:     entry.encoded(),
		})
	}
	return frames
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
