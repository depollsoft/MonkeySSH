package main

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"
)

// A session/rewind removes the end of a conversation. The agent reports it as
// session_rewound, naming a cursor it announced before with cursor_update. The
// transcript drops the same entries as the client's AcpTimelineBuilder, so a
// view that reattaches does not get removed messages back.

// acpTranscriptCursorsMax bounds the cursors kept for all sessions of a bridge.
// An agent announces one or two for each turn.
const acpTranscriptCursorsMax = 8192

type acpTranscriptCursor struct {
	sessionID string
	cursorID  string
	// entity is the anchor's type, such as user_message, and entityID its ID.
	entity   string
	entityID string
	after    bool
	// anchor and capabilities are as the agent sent them, for a view that
	// attaches later.
	anchor       json.RawMessage
	capabilities json.RawMessage
	// load is the session/load that replayed the announcement.
	load *acpTranscriptLoad
	// stale marks a cursor that a later load of its session left out.
	stale bool
}

type acpTranscriptEntity struct {
	CursorID     json.RawMessage `json:"cursorId"`
	Capabilities json.RawMessage `json:"capabilities"`
	Anchor       *struct {
		Type     string `json:"type"`
		Position string `json:"position"`
		acpTranscriptEntityIDs
	} `json:"anchor"`
	acpTranscriptEntityIDs
}

type acpTranscriptEntityIDs struct {
	MessageID    json.RawMessage `json:"messageId"`
	ToolCallID   json.RawMessage `json:"toolCallId"`
	CompactionID json.RawMessage `json:"compactionId"`
	TerminalID   json.RawMessage `json:"terminalId"`
}

func (ids acpTranscriptEntityIDs) of(entity string) string {
	switch entity {
	case "tool_call":
		return acpNormalizeMessageID(ids.ToolCallID)
	case "compaction":
		return acpNormalizeMessageID(ids.CompactionID)
	case "terminal":
		return acpNormalizeMessageID(ids.TerminalID)
	}
	return acpNormalizeMessageID(ids.MessageID)
}

func parseAcpTranscriptEntity(data json.RawMessage) (acpTranscriptEntity, bool) {
	var notification struct {
		Params struct {
			Update acpTranscriptEntity `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &notification) != nil {
		return acpTranscriptEntity{}, false
	}
	return notification.Params.Update, true
}

// recordTranscriptCursorLocked remembers where an announced cursor sits and
// what the agent allows there. Like the client, the first update that carries
// an anchor places it, and it stays there until a load replays the session. An
// update that omits the capabilities keeps the earlier ones. A load starts over
// with both.
func (b *acpBridge) recordTranscriptCursorLocked(sessionID string, data json.RawMessage) {
	update, ok := parseAcpTranscriptEntity(data)
	if !ok {
		return
	}
	var load *acpTranscriptLoad
	if b.childInLoadLocked(sessionID) {
		load = b.replayingLoadLocked(sessionID)
	}
	if len(update.Capabilities) > acpTranscriptCursorFieldMaxBytes {
		b.noteTranscriptLossLocked(sessionID, load)
		return
	}
	cursorID := acpNormalizeMessageID(update.CursorID)
	at := slices.IndexFunc(b.transcript.cursors, func(known acpTranscriptCursor) bool {
		return known.sessionID == sessionID && known.cursorID == cursorID
	})
	placed := at >= 0 && !b.transcript.cursors[at].stale &&
		(load == nil || b.transcript.cursors[at].load == load)
	if update.Anchor == nil || placed {
		switch {
		case update.Capabilities == nil:
		case placed:
			b.transcript.cursors[at].capabilities = update.Capabilities
		default:
			// A client keeps these for when the anchor comes.
			b.noteTranscriptLossLocked(sessionID, load)
		}
		return
	}
	cursor := acpTranscriptCursor{
		sessionID:    b.transcript.internSession(sessionID),
		cursorID:     cursorID,
		entity:       update.Anchor.Type,
		entityID:     update.Anchor.of(update.Anchor.Type),
		after:        update.Anchor.Position == "after",
		anchor:       acpUpdateField(data, "anchor"),
		capabilities: update.Capabilities,
		load:         load,
	}
	if cursor.cursorID == "" || cursor.entityID == "" ||
		(!cursor.after && update.Anchor.Position != "before") {
		return
	}
	if len(cursor.anchor) > acpTranscriptCursorFieldMaxBytes {
		b.noteTranscriptLossLocked(sessionID, load)
		return
	}
	if at >= 0 {
		b.transcript.cursors = slices.Delete(b.transcript.cursors, at, at+1)
	}
	if len(b.transcript.cursors) >= acpTranscriptCursorsMax {
		oldest := b.transcript.cursors[0]
		b.transcript.cursors = slices.Delete(b.transcript.cursors, 0, 1)
		if !oldest.stale {
			evicted := oldest.load
			if evicted != nil && b.transcript.loads[evicted.id] != evicted {
				evicted = nil
			}
			b.noteTranscriptLossLocked(oldest.sessionID, evicted)
		}
	}
	b.transcript.cursors = append(b.transcript.cursors, cursor)
}

// acpUpdateField returns one field of a session/update as the agent sent it.
func acpUpdateField(data json.RawMessage, field string) json.RawMessage {
	var notification struct {
		Params struct {
			Update map[string]json.RawMessage `json:"update"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &notification) != nil {
		return nil
	}
	return notification.Params.Update[field]
}

// rewindTranscriptLocked drops the conversation of sessionID after the cursor
// a session_rewound names, and the subagents that part of it started. Session
// state and plans are not part of it.
//
// Entries are placed by the message, tool call, compaction or terminal they
// belong to, not by when they arrived: a tool that started before the cursor
// keeps the updates it got later.
//
// When the cursor's entry is not in the transcript, usually because it was
// trimmed, none of the session's conversation is kept: showing less until the
// next load beats bringing removed messages back.
func (b *acpBridge) rewindTranscriptLocked(sessionID string, data json.RawMessage) {
	update, ok := parseAcpTranscriptEntity(data)
	if !ok || b.childInLoadLocked(sessionID) {
		b.noteUnkeptOutputLocked(sessionID)
		return
	}
	b.sealTranscriptLocked()
	placed, units := b.placeTranscriptLocked(sessionID)
	found := false
	removed := func(uint64) bool { return true }
	cursorID := acpNormalizeMessageID(update.CursorID)
	if at := slices.IndexFunc(b.transcript.cursors, func(cursor acpTranscriptCursor) bool {
		return cursor.sessionID == sessionID && cursor.cursorID == cursorID
	}); at >= 0 {
		cursor := b.transcript.cursors[at]
		b.transcript.cursors = slices.Delete(b.transcript.cursors, at, at+1)
		if unit, ok := units[acpTranscriptUnitKey{cursor.entity, cursor.entityID}]; ok {
			found = true
			if cursor.after {
				removed = func(start uint64) bool { return start > unit.last }
			} else {
				removed = func(start uint64) bool { return start >= unit.first }
			}
		}
	}
	// Where what is removed begins. What stays started any subagent that was
	// announced before that.
	cut := b.transcript.serial
	for _, start := range placed {
		if removed(start) {
			cut = min(cut, start)
		}
	}
	b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
		start, ok := placed[entry]
		return ok && removed(start)
	})
	epoch := acpTranscriptEpoch{sessionID: sessionID}
	if found {
		epoch.cursorID, epoch.kept, epoch.end = cursorID, cut, b.transcript.serial
	} else {
		b.noteTranscriptLossLocked(sessionID, nil)
	}
	b.beginEpochLocked(epoch)
	// The cursors of what is gone go with it.
	b.transcript.cursors = slices.DeleteFunc(b.transcript.cursors, func(cursor acpTranscriptCursor) bool {
		unit, ok := units[acpTranscriptUnitKey{cursor.entity, cursor.entityID}]
		return cursor.sessionID == sessionID && ok && removed(unit.first)
	})
	// The agent has nothing left to echo from the turns it removed.
	delete(b.transcript.echoes, sessionID)
	b.forgetChildrenLocked(func(child *acpChildAssociation) bool {
		return child.Parent == sessionID && (!found || child.announcedAt > cut)
	})
}

// acpTranscriptUnitKey names a message, tool call, compaction or terminal of
// one session.
type acpTranscriptUnitKey struct {
	entity string
	id     string
}

// acpTranscriptUnit is where a unit begins, as a transcript serial. A message
// ID can recur, in which case first and last are where its earliest and
// latest parts begin.
type acpTranscriptUnit struct {
	first uint64
	last  uint64
	// newest is the entry of it that came last, and recurs whether one came
	// after a later message of the user in the same part. A load can replay
	// answers of several turns under one ID.
	newest uint64
	recurs bool
}

// placeTranscriptLocked returns where the unit each entry of sessionID's
// conversation belongs to begins, and the units by name. Like the client, it
// takes a message that goes on after a prompt sent from here, such as a
// steer, for a new part of the conversation. A user message of a loaded
// history does not split one.
func (b *acpBridge) placeTranscriptLocked(sessionID string) (
	map[*acpTranscriptEntry]uint64,
	map[acpTranscriptUnitKey]acpTranscriptUnit,
) {
	placed := b.placeConversationsLocked(func(other string) bool { return other == sessionID })
	return placed.starts, placed.units[sessionID]
}

// placeConversationsLocked does the same for each session that include picks.
func (b *acpBridge) placeConversationsLocked(include func(sessionID string) bool) acpHistoryUnits {
	placed := make(map[*acpTranscriptEntry]uint64)
	conversations := make(map[string]map[acpTranscriptUnitKey]acpTranscriptUnit)
	lastPrompts := make(map[string]uint64)
	// The message without an ID that each session said last, which its next
	// chunk of that kind goes on with.
	type message struct {
		kind  string
		start uint64
	}
	open := make(map[string]message)
	lastSaid := make(map[string]uint64)
	for _, entry := range b.transcript.entries {
		if !acpConversationKind(entry.kind) || !include(entry.sessionID) ||
			b.stagedLoadLocked(entry) != nil {
			continue
		}
		units := conversations[entry.sessionID]
		if units == nil {
			units = make(map[acpTranscriptUnitKey]acpTranscriptUnit)
			conversations[entry.sessionID] = units
		}
		lastPrompt, prompted := lastPrompts[entry.sessionID]
		start := entry.serial
		if key := acpTranscriptUnitOf(entry); key.id != "" {
			unit, known := units[key]
			continued := prompted && lastPrompt > unit.last &&
				(entry.kind == "agent_message_chunk" || entry.kind == "agent_thought_chunk")
			switch {
			case !known:
				unit = acpTranscriptUnit{first: start, last: start}
			case continued:
				unit.last = start
			default:
				start = unit.last
				unit.recurs = unit.recurs || (strings.HasPrefix(entry.kind, "agent_") &&
					lastSaid[entry.sessionID] > unit.newest)
			}
			unit.newest = entry.serial
			units[key] = unit
			delete(open, entry.sessionID)
		} else {
			if last, ok := open[entry.sessionID]; ok && last.kind == entry.kind &&
				strings.HasSuffix(entry.kind, "_chunk") && !entry.prompt && !entry.sent {
				start = last.start
			}
			open[entry.sessionID] = message{entry.kind, start}
		}
		placed[entry] = start
		if strings.HasPrefix(entry.kind, "user_message") && !entry.promptText().subagent {
			lastSaid[entry.sessionID] = entry.serial
		}
		if entry.prompt || entry.sent {
			lastPrompts[entry.sessionID] = start
		}
	}
	return acpHistoryUnits{starts: placed, units: conversations}
}

func acpTranscriptUnitOf(entry *acpTranscriptEntry) acpTranscriptUnitKey {
	entity := strings.TrimSuffix(entry.kind, "_chunk")
	switch entry.kind {
	case "tool_call_update", "tool_call_content_chunk":
		entity = "tool_call"
	case "compaction_update", "compaction_summary_chunk":
		entity = "compaction"
	case "terminal_update", "terminal_output_chunk":
		entity = "terminal"
	}
	if entry.messageID != "" {
		return acpTranscriptUnitKey{entity, entry.messageID}
	}
	if entry.unit == nil {
		entry.unit = &acpTranscriptUnitKey{}
		// Merging text never changes the IDs, so the unmerged form will do.
		if update, ok := parseAcpTranscriptEntity(entry.data); ok {
			*entry.unit = acpTranscriptUnitKey{entity, update.of(entity)}
		}
	}
	return *entry.unit
}

// forgetChildrenLocked drops the subagents forget picks, and every session
// below them, as if they had never been announced. What they still send is
// not kept either.
func (b *acpBridge) forgetChildrenLocked(forget func(*acpChildAssociation) bool) {
	gone := map[string]bool{}
	for index := range b.childAssociations {
		if child := &b.childAssociations[index]; forget(child) {
			gone[child.Update.Child] = true
		}
	}
	if len(gone) == 0 {
		return
	}
	for grew := true; grew; {
		grew = false
		for index := range b.childAssociations {
			child := &b.childAssociations[index]
			if gone[child.Parent] && !gone[child.Update.Child] {
				gone[child.Update.Child], grew = true, true
			}
		}
	}
	kept := make([]acpChildAssociation, 0, len(b.childAssociations)-len(gone))
	for _, child := range b.childAssociations {
		if !gone[child.Update.Child] {
			b.childIndex[child.Update.Child] = len(kept)
			kept = append(kept, child)
			continue
		}
		b.rememberRewoundChildLocked(child.Update.Child, child.Parent, child.root)
		delete(b.childIndex, child.Update.Child)
		if _, confirmed := b.rootChildCounts[child.root]; confirmed {
			b.rootChildCounts[child.root]--
		} else {
			b.provisionalChildren--
		}
	}
	b.childAssociations = kept
	b.removeTranscriptEntriesLocked(func(_ int, entry *acpTranscriptEntry) bool {
		return gone[entry.sessionID]
	})
	b.transcript.cursors = slices.DeleteFunc(b.transcript.cursors, func(cursor acpTranscriptCursor) bool {
		return gone[cursor.sessionID]
	})
	for child := range gone {
		delete(b.transcript.echoes, child)
		delete(b.subagents, child)
		delete(b.hostChildren, child)
		delete(b.hostChildReplays, child)
	}
	b.settleHeldTurnsLocked(b.clock())
	if b.handoff != nil {
		// Its lock is taken before this one elsewhere.
		go b.handoff.forgetRewound(b, gone)
	}
}

// acpRewoundChildrenMax bounds the removed subagents a bridge remembers.
const acpRewoundChildrenMax = 2048

// acpRewoundChild is a subagent that a rewind removed. It may still run, and
// what it asks for is asked in the chat it belonged to.
type acpRewoundChild struct {
	parent string
	root   string
	// heard is what rewoundHeard was when the child last sent something.
	heard uint64
}

// rememberRewoundChildLocked keeps child, which a rewind removed, from coming
// back with what it still sends. Past the bound, the child that has been
// quiet for longest is forgotten: one that still works is heard from.
func (b *acpBridge) rememberRewoundChildLocked(child, parent, root string) {
	if b.heardFromRewoundChildLocked(child) {
		return
	}
	if b.rewoundChildren == nil {
		b.rewoundChildren = make(map[string]acpRewoundChild)
	}
	b.rewoundHeard++
	b.rewoundChildren[child] = acpRewoundChild{parent: parent, root: root, heard: b.rewoundHeard}
	if len(b.rewoundChildren) <= acpRewoundChildrenMax {
		return
	}
	quietest, since := child, b.rewoundHeard
	for id, known := range b.rewoundChildren {
		if known.heard < since {
			quietest, since = id, known.heard
		}
	}
	delete(b.rewoundChildren, quietest)
	delete(b.hostAutoApproveBySession, quietest)
	delete(b.hostPermissionPolicyBySession, quietest)
	delete(b.hostReadOnlyAutoApproveReadsBySession, quietest)
}

// markAcpChildRemoved adds to an announcement of a subagent that a rewind
// removed it. A device that joined after the rewind cannot know, and would
// show it again. The announcement still goes out, since one that the subagent
// stopped settles what it asked.
func markAcpChildRemoved(data json.RawMessage) json.RawMessage {
	return setAcpField(data, json.RawMessage("true"), "params", "update", "_meta", "monkeyssh", "removed")
}

// setAcpField returns the object raw with value at path, making the objects
// on the way that are missing.
func setAcpField(raw, value json.RawMessage, path ...string) json.RawMessage {
	if len(path) == 0 {
		return value
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		fields = map[string]json.RawMessage{}
	}
	fields[path[0]] = setAcpField(fields[path[0]], value, path[1:]...)
	encoded, err := json.Marshal(fields)
	if err != nil {
		return raw
	}
	return encoded
}

// childParentLocked names the session that started sessionID, or nothing when
// it is not a subagent's session.
func (b *acpBridge) childParentLocked(sessionID string) string {
	if index, ok := b.childIndex[sessionID]; ok {
		return b.childAssociations[index].Parent
	}
	return b.rewoundChildren[sessionID].parent
}

// childSessionLocked reports whether sessionID is a subagent's session, also
// when a rewind removed the subagent. Such a session has no turns of its own
// for the chat to wait for or to tell the user about.
func (b *acpBridge) childSessionLocked(sessionID string) bool {
	if _, known := b.childIndex[sessionID]; known {
		return true
	}
	_, removed := b.rewoundChildren[sessionID]
	return removed
}

// heardFromRewoundChildLocked reports whether a rewind removed the session
// that just sent something, and notes that it still does.
func (b *acpBridge) heardFromRewoundChildLocked(sessionID string) bool {
	child, removed := b.rewoundChildren[sessionID]
	if !removed {
		return false
	}
	b.rewoundHeard++
	child.heard = b.rewoundHeard
	b.rewoundChildren[sessionID] = child
	return true
}

// acpRewindMaxWait is how long an unanswered rewind keeps prompts out. The
// client gives up on one after a minute.
const acpRewindMaxWait = 90 * time.Second

// acpRewindLoadWait is how long a device that opens a chat is kept waiting
// for another device's rewind of it.
const acpRewindLoadWait = 10 * time.Second

type acpRewindRequest struct {
	sessionID string
	since     time.Time
}

var (
	errAcpSessionRewinding = errors.New(
		"This chat is going back to an earlier message. Send your message again in a moment.")
	errAcpSessionWorking = errors.New("The agent is working. Wait for it to finish, then try again.")
	// A load and a rewind of the same chat are kept apart. While a load
	// replays, its device alone is sent what arrives, and what it replays
	// cannot be told from what the rewind removes.
	errAcpLoadDuringRewind = errors.New(
		"This chat is going back to an earlier message. Open it again in a moment.")
	errAcpRewindDuringLoad = errors.New("This chat is loading on a device. Try again in a moment.")
)

// rewindInFlightLocked reports whether the agent was asked to rewind
// sessionID and has not answered.
func (b *acpBridge) rewindInFlightLocked(sessionID string) bool {
	b.releaseStaleRewindsLocked()
	for _, rewind := range b.rewindRequests {
		if rewind.sessionID == sessionID {
			return true
		}
	}
	return false
}

// treeRewindingLocked reports whether the agent was asked to rewind sessionID,
// a session above it or one below it, and has not answered.
func (b *acpBridge) treeRewindingLocked(sessionID string) bool {
	b.releaseStaleRewindsLocked()
	for _, rewind := range b.rewindRequests {
		if b.sameSessionTreeLocked(rewind.sessionID, sessionID) {
			return true
		}
	}
	return false
}

// releaseStaleRewindsLocked stops counting a rewind the agent never answered
// as in flight, so that it holds up neither prompts nor the queue, and does
// not make the chat look busy.
func (b *acpBridge) releaseStaleRewindsLocked() {
	if len(b.rewindRequests) == 0 {
		return
	}
	now := b.clock()
	for id, rewind := range b.rewindRequests {
		if now.Sub(rewind.since) < acpRewindMaxWait {
			continue
		}
		delete(b.rewindRequests, id)
		delete(b.inFlightTurns, id)
		delete(b.inFlightSessions, id)
	}
}

// admitPrompt counts a prompt or a steer a client sends as in flight, or
// refuses it while the session is being rewound. The agent would run it after
// the rewind, but everyone would see it go with the messages being removed.
func (b *acpBridge) admitPrompt(envelope acpEnvelope) error {
	if len(envelope.ID) == 0 ||
		(envelope.method != acpPromptMethod && envelope.method != acpSteeringMethod) {
		return nil
	}
	session := acpSessionID(envelope.Params)
	key := acpRequestKey(envelope.ID)
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.rewindInFlightLocked(session) {
		return errAcpSessionRewinding
	}
	b.reserveInFlightLocked(key, session)
	if session != "" {
		b.notePromptInFlightLocked(envelope.method, key, session)
	}
	return nil
}

// notePromptInFlightLocked remembers which session a prompt or a steer is
// for, until the provider answers it.
func (b *acpBridge) notePromptInFlightLocked(method, id, session string) {
	switch method {
	case acpPromptMethod:
		if b.inFlightPromptSessions == nil {
			b.inFlightPromptSessions = make(map[string]string)
		}
		b.inFlightPromptSessions[id] = session
	case acpSteeringMethod:
		if b.inFlightSteers == nil {
			b.inFlightSteers = make(map[string]string)
		}
		b.inFlightSteers[id] = session
	}
}

// admitRewindLocked registers a client's session/rewind, or refuses it while
// a prompt is on its way to the agent or running, or the agent has not said
// whether it takes a steer: another device may have sent one that the device
// asking has not heard of. It also waits for a load of the chat to end.
func (b *acpBridge) admitRewindLocked(id, sessionID string) error {
	if b.promptInFlightLocked(sessionID) || b.hostTurns[sessionID] != nil ||
		b.rewindInFlightLocked(sessionID) {
		return errAcpSessionWorking
	}
	for _, inFlight := range []map[string]string{b.inFlightPromptSessions, b.inFlightSteers} {
		for _, session := range inFlight {
			if session == sessionID {
				return errAcpSessionWorking
			}
		}
	}
	for _, loading := range b.loadingSessions {
		if b.sameSessionTreeLocked(loading, sessionID) {
			return errAcpRewindDuringLoad
		}
	}
	if b.rewindRequests == nil {
		b.rewindRequests = make(map[string]acpRewindRequest)
	}
	b.rewindRequests[id] = acpRewindRequest{sessionID: sessionID, since: b.clock()}
	return nil
}
