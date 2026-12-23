package main

import (
	"encoding/json"
	"slices"
	"strings"
)

// A session/rewind removes the end of a conversation. The agent reports it as
// session_rewound, naming a cursor it announced before with cursor_update. The
// transcript drops the same entries as the client's AcpTimelineBuilder, so a
// view that reattaches does not get removed messages back.

// acpTranscriptCursorsMax bounds the cursors kept for all sessions of a bridge.
const acpTranscriptCursorsMax = 2048

type acpTranscriptCursor struct {
	sessionID string
	cursorID  string
	// entity is the anchor's type, such as user_message, and entityID its ID.
	entity   string
	entityID string
	after    bool
}

type acpTranscriptEntity struct {
	CursorID json.RawMessage `json:"cursorId"`
	Anchor   *struct {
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
}

func (ids acpTranscriptEntityIDs) of(entity string) string {
	switch entity {
	case "tool_call":
		return acpNormalizeMessageID(ids.ToolCallID)
	case "compaction":
		return acpNormalizeMessageID(ids.CompactionID)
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

// recordTranscriptCursorLocked remembers where an announced cursor sits. Only
// an update that carries an anchor places it.
func (b *acpBridge) recordTranscriptCursorLocked(sessionID string, data json.RawMessage) {
	update, ok := parseAcpTranscriptEntity(data)
	if !ok || update.Anchor == nil {
		return
	}
	cursor := acpTranscriptCursor{
		sessionID: b.transcript.internSession(sessionID),
		cursorID:  acpNormalizeMessageID(update.CursorID),
		entity:    update.Anchor.Type,
		entityID:  update.Anchor.of(update.Anchor.Type),
		after:     update.Anchor.Position == "after",
	}
	if cursor.cursorID == "" || cursor.entityID == "" ||
		(!cursor.after && update.Anchor.Position != "before") {
		return
	}
	b.transcript.cursors = slices.DeleteFunc(b.transcript.cursors, func(known acpTranscriptCursor) bool {
		return known.sessionID == cursor.sessionID && known.cursorID == cursor.cursorID
	})
	if len(b.transcript.cursors) >= acpTranscriptCursorsMax {
		b.transcript.cursors = slices.Delete(b.transcript.cursors, 0, 1)
	}
	b.transcript.cursors = append(b.transcript.cursors, cursor)
}

// rewindTranscriptLocked drops the conversation of sessionID after the cursor
// a session_rewound names. Session state and plans are not part of it.
//
// When the cursor's entry is not in the transcript, usually because it was
// trimmed, none of the session's conversation is kept: showing less until the
// next load beats bringing removed messages back.
func (b *acpBridge) rewindTranscriptLocked(sessionID string, data json.RawMessage) {
	update, ok := parseAcpTranscriptEntity(data)
	if !ok || b.childInLoadLocked(sessionID) {
		return
	}
	b.sealTranscriptLocked()
	cut := 0
	cursorID := acpNormalizeMessageID(update.CursorID)
	if at := slices.IndexFunc(b.transcript.cursors, func(cursor acpTranscriptCursor) bool {
		return cursor.sessionID == sessionID && cursor.cursorID == cursorID
	}); at >= 0 {
		cursor := b.transcript.cursors[at]
		b.transcript.cursors = slices.Delete(b.transcript.cursors, at, at+1)
		for index, entry := range b.transcript.entries {
			if !b.transcriptEntryIsLocked(entry, cursor) {
				continue
			}
			if !cursor.after {
				cut = index
				break
			}
			cut = index + 1
		}
	}
	b.removeTranscriptEntriesLocked(func(index int, entry *acpTranscriptEntry) bool {
		return index >= cut && entry.sessionID == sessionID &&
			acpConversationKind(entry.kind) && b.stagedLoadLocked(entry) == nil
	})
	// The agent has nothing left to echo from the turns it removed.
	delete(b.transcript.echoes, sessionID)
}

// transcriptEntryIsLocked reports whether entry is part of the message, tool
// call or compaction that cursor is anchored to.
func (b *acpBridge) transcriptEntryIsLocked(entry *acpTranscriptEntry, cursor acpTranscriptCursor) bool {
	if entry.sessionID != cursor.sessionID || b.stagedLoadLocked(entry) != nil ||
		!acpConversationKind(entry.kind) || !strings.HasPrefix(entry.kind, cursor.entity) {
		return false
	}
	if entry.messageID != "" {
		return entry.messageID == cursor.entityID
	}
	update, ok := parseAcpTranscriptEntity(entry.encoded())
	return ok && update.of(cursor.entity) == cursor.entityID
}
