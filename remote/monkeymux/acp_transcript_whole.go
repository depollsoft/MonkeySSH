package main

import (
	"bytes"
	"encoding/json"
	"slices"
)

// A view that attaches to a running bridge used to ask the agent to replay the
// conversation every time, since the bridge's transcript may lack part of it.
// The agent then reads the conversation back from its own store and sends all
// of it again, which takes seconds for a long chat.
//
// Most transcripts lack nothing. The bridge started the session, or passed on
// a load of it, and has kept everything since. It names those sessions at the
// end of an attach's replay, and the view shows them without a load.
//
// Only a transcript the bridge can vouch for is named. Leaving anything out,
// because it is too large, over budget or of a kind this bridge does not know,
// ends that until the agent replays the conversation again.

const (
	// acpTranscriptCursorFieldMaxBytes bounds a cursor's anchor and its
	// capabilities, each a small object.
	acpTranscriptCursorFieldMaxBytes = 2048
	acpChildPromptMaxBytes           = 16384
)

// acpCopilotSessionEvent is a Copilot notification that clients turn into
// transcript entries of their own.
const acpCopilotSessionEvent = "github.com/copilot/sessionEvent"

// noteWholeTranscriptLocked records that the transcript holds all of
// sessionID's conversation.
func (b *acpBridge) noteWholeTranscriptLocked(sessionID string) {
	if !validAcpSessionID(sessionID) || b.childSessionLocked(sessionID) {
		return
	}
	if b.transcript.whole == nil {
		b.transcript.whole = make(map[string]struct{})
	}
	if len(b.transcript.whole) < acpTranscriptSessionsMax {
		b.transcript.whole[sessionID] = struct{}{}
	}
}

// noteTranscriptLossLocked records that something of sessionID's conversation
// was not kept. With load set, that load was replaying it.
func (b *acpBridge) noteTranscriptLossLocked(sessionID string, load *acpTranscriptLoad) {
	if load != nil {
		load.lossy = true
		return
	}
	known := false
	for root := range b.transcript.whole {
		if b.sessionInTreeLocked(sessionID, root) {
			delete(b.transcript.whole, root)
			known = true
		}
	}
	if known {
		return
	}
	// A provider can send updates before the session/new response names their
	// session.
	for _, pending := range b.transcript.loads {
		if pending.newSession {
			pending.lossy = true
		}
	}
	b.noteUnplacedLossLocked(sessionID)
}

// noteUnplacedLossLocked remembers a loss in a session that belongs to no
// conversation the bridge knows of. A subagent can be heard from before the
// update that names its parent.
func (b *acpBridge) noteUnplacedLossLocked(sessionID string) {
	for range len(b.childAssociations) + len(b.rewoundChildren) {
		parent := b.childParentLocked(sessionID)
		if parent == "" {
			break
		}
		sessionID = parent
	}
	if _, root := b.rootChildCounts[sessionID]; root || !validAcpSessionID(sessionID) {
		return
	}
	if _, noted := b.transcript.unplacedLosses[sessionID]; noted {
		return
	}
	if len(b.transcript.unplacedLosses) >= acpTranscriptSessionsMax {
		// It could turn out to belong to any of them.
		clear(b.transcript.whole)
		return
	}
	if b.transcript.unplacedLosses == nil {
		b.transcript.unplacedLosses = make(map[string]struct{})
	}
	b.transcript.unplacedLosses[sessionID] = struct{}{}
}

// placeLossLocked records what was lost of child before it was announced as a
// loss of the conversation it turns out to belong to.
func (b *acpBridge) placeLossLocked(child *acpChildAssociation) {
	if _, lost := b.transcript.unplacedLosses[child.Update.Child]; lost {
		delete(b.transcript.unplacedLosses, child.Update.Child)
		b.noteTranscriptLossLocked(child.Parent, b.transcript.loads[child.discoveredInLoad])
	}
}

// markLoadsAmbiguousLocked records that what the loads in flight of
// sessionID's tree replay cannot be told from other output, and reports
// whether there are any.
func (b *acpBridge) markLoadsAmbiguousLocked(sessionID string) bool {
	found := false
	for _, load := range b.transcript.loads {
		if !load.newSession && b.sameSessionTreeLocked(load.sessionID, sessionID) {
			load.partial = true
			found = true
		}
	}
	return found
}

// treeWorkingLocked reports whether the agent may send output of its own in
// sessionID's tree: it works on a turn, or a subagent does. One last heard to
// be working counts however long ago that was.
func (b *acpBridge) treeWorkingLocked(sessionID string) bool {
	if b.promptInFlightLocked(sessionID) || b.hostTurns[sessionID] != nil || b.handoffBusy[sessionID] {
		return true
	}
	for child := range b.subagents {
		if b.sameSessionTreeLocked(child, sessionID) {
			return true
		}
	}
	return false
}

// acpLoadsFromStart reports whether a load asks for all of the conversation. A
// v2 session/resume can ask for the part after a cursor instead.
func acpLoadsFromStart(method string, params json.RawMessage) bool {
	if method != "session/resume" {
		return true
	}
	var resume struct {
		ReplayFrom struct {
			Type string `json:"type"`
		} `json:"replayFrom"`
	}
	return json.Unmarshal(params, &resume) == nil && resume.ReplayFrom.Type == "start"
}

// replayingLoadLocked returns the load in flight that owns what arrives for
// sessionID, if any. Notifications do not say which load they answer. When
// loads of one session overlap, the newest owns the replay: if it fails, an
// older one that saw nothing keeps the earlier history rather than both copies
// going.
func (b *acpBridge) replayingLoadLocked(sessionID string) *acpTranscriptLoad {
	var replaying *acpTranscriptLoad
	for _, load := range b.transcript.loads {
		if load.newSession || !b.sessionInTreeLocked(sessionID, load.sessionID) {
			continue
		}
		if replaying == nil || load.order > replaying.order {
			replaying = load
		}
	}
	return replaying
}

// noteUnkeptOutputLocked records a loss for provider output that a client may
// show and the transcript does not keep.
func (b *acpBridge) noteUnkeptOutputLocked(sessionID string) {
	if sessionID == "" {
		return
	}
	var load *acpTranscriptLoad
	if b.childInLoadLocked(sessionID) {
		load = b.replayingLoadLocked(sessionID)
	}
	b.noteTranscriptLossLocked(sessionID, load)
}

// acpUnkeptUpdateSession returns the session of a session/update that is not in
// the transcript but may belong there: one of a kind this bridge does not
// know. An app newer than the bridge may show it.
func acpUnkeptUpdateSession(envelope acpEnvelope) string {
	if envelope.method != "session/update" || len(envelope.ID) != 0 {
		return ""
	}
	var params struct {
		SessionID string `json:"sessionId"`
		Update    struct {
			Kind string `json:"sessionUpdate"`
		} `json:"update"`
	}
	if json.Unmarshal(envelope.Params, &params) != nil || !validAcpSessionID(params.SessionID) {
		return ""
	}
	switch params.Update.Kind {
	case "", "state_update", "replay_complete", "notice", "prompt_suggestions_update", "subagent_update", "token_usage":
		// What the agent does now, not what was said.
		return ""
	}
	return params.SessionID
}

// acpUnkeptEventSession returns the session of a Copilot event that clients
// show as a subagent or a compaction, which no session/update repeats.
func acpUnkeptEventSession(data json.RawMessage) string {
	if !bytes.Contains(data, []byte(acpCopilotSessionEvent)) {
		return ""
	}
	var event struct {
		Method string `json:"method"`
		Params struct {
			SessionID string `json:"sessionId"`
			Type      string `json:"type"`
		} `json:"params"`
	}
	if json.Unmarshal(data, &event) != nil || event.Method != acpCopilotSessionEvent ||
		!validAcpSessionID(event.Params.SessionID) {
		return ""
	}
	switch event.Params.Type {
	case "subagent.started", "subagent.completed", "subagent.failed", "session.compaction_complete":
		return event.Params.SessionID
	}
	return ""
}

// acpChildUpdateLossy reports whether a subagent_update says something that
// its association does not keep.
func acpChildUpdateLossy(params json.RawMessage, kept *acpChildAssociation) bool {
	var raw struct {
		Update struct {
			Title       json.RawMessage `json:"title"`
			Description json.RawMessage `json:"description"`
			Prompt      json.RawMessage `json:"prompt"`
			Content     json.RawMessage `json:"content"`
			Status      json.RawMessage `json:"status"`
		} `json:"update"`
	}
	if json.Unmarshal(params, &raw) != nil {
		return true
	}
	return acpHasNonEmptyJSON(raw.Update.Content) || acpHasNonEmptyJSON(raw.Update.Status) ||
		(raw.Update.Title != nil && kept.Update.Title == nil) ||
		(raw.Update.Description != nil && kept.Update.Description == nil) ||
		(raw.Update.Prompt != nil && kept.Update.Prompt == nil)
}

// acpChildReplayTellsMore reports whether a load says something of a subagent
// that kept, which stays as it was before the load, does not. A view that
// loads the conversation itself shows it.
func acpChildReplayTellsMore(kept, replayed *acpChildAssociation) bool {
	missing := func(kept, replayed json.RawMessage) bool {
		return acpHasNonEmptyJSON(replayed) && !acpHasNonEmptyJSON(kept)
	}
	return missing(kept.Update.Title, replayed.Update.Title) ||
		missing(kept.Update.Description, replayed.Update.Description) ||
		(acpHasNonEmptyJSON(replayed.Update.Prompt) &&
			!bytes.Equal(kept.Update.Prompt, replayed.Update.Prompt))
}

// wholeSessionsLocked names the sessions whose entire conversation an
// attaching view has once it has read the transcript.
func (b *acpBridge) wholeSessionsLocked() []string {
	var sessions []string
	for sessionID := range b.transcript.whole {
		if _, open := b.openSessions[sessionID]; !open ||
			b.loadInTreeLocked(sessionID) || !b.transcriptCursorsPlacedLocked(sessionID) {
			continue
		}
		sessions = append(sessions, sessionID)
	}
	slices.Sort(sessions)
	return sessions
}

// loadInTreeLocked reports whether the agent is replaying sessionID or a
// session above or below it. A view that joins now may be sent part of that.
func (b *acpBridge) loadInTreeLocked(sessionID string) bool {
	for _, load := range b.transcript.loads {
		if !load.newSession && b.sameSessionTreeLocked(load.sessionID, sessionID) {
			return true
		}
	}
	return false
}

// transcriptCursorsPlacedLocked reports whether every cursor the agent
// announced for sessionID names an entry of the transcript. One that does not
// would leave its message without the actions a load brings.
func (b *acpBridge) transcriptCursorsPlacedLocked(sessionID string) bool {
	var units map[acpTranscriptUnitKey]acpTranscriptUnit
	for _, cursor := range b.transcript.cursors {
		if cursor.sessionID != sessionID || cursor.stale {
			continue
		}
		if units == nil {
			_, units = b.placeTranscriptLocked(sessionID)
		}
		if _, ok := units[acpTranscriptUnitKey{cursor.entity, cursor.entityID}]; !ok {
			return false
		}
	}
	return true
}

// acpTranscriptCursorFrame is a cursor as the agent would announce it now.
func acpTranscriptCursorFrame(cursor acpTranscriptCursor) (json.RawMessage, bool) {
	type update struct {
		Kind         string          `json:"sessionUpdate"`
		CursorID     string          `json:"cursorId"`
		Anchor       json.RawMessage `json:"anchor"`
		Capabilities json.RawMessage `json:"capabilities,omitempty"`
	}
	type params struct {
		SessionID string `json:"sessionId"`
		Update    update `json:"update"`
	}
	data, err := json.Marshal(struct {
		Version string `json:"jsonrpc"`
		Method  string `json:"method"`
		Params  params `json:"params"`
	}{"2.0", "session/update", params{
		SessionID: cursor.sessionID,
		Update: update{
			Kind:         "cursor_update",
			CursorID:     cursor.cursorID,
			Anchor:       cursor.anchor,
			Capabilities: cursor.capabilities,
		},
	}})
	return data, err == nil
}
