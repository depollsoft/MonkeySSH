package main

import (
	"encoding/json"
	"slices"
)

// A bridge can outlive a session, for the others it runs. A view that attaches
// without a load or a resume must know that the agent still has its session
// open, or its next prompt goes to one that is gone. The hello names those
// that are.

// acpEndsSession reports whether the agent no longer has a session open once
// it has carried out method.
func acpEndsSession(method string) bool {
	switch method {
	case "session/close", "session/delete", "session/archive":
		return true
	}
	return false
}

// noteSessionOpenLocked records that the agent has set sessionID up, as setup
// request id asked, unless a client has asked it to end the session since.
func (b *acpBridge) noteSessionOpenLocked(id, sessionID string) {
	if b.endedSetups[id] == sessionID {
		return
	}
	if b.openSessions == nil {
		b.openSessions = make(map[string]struct{})
	}
	if len(b.openSessions) < acpSessionSetupsMax {
		b.openSessions[sessionID] = struct{}{}
	}
}

// noteSessionEndRequestedLocked stops vouching for sessionID as soon as a
// client asks the agent to end it. If the agent refuses, the next view sets it
// up once more than needed.
func (b *acpBridge) noteSessionEndRequestedLocked(id, sessionID string) {
	if b.endingSessions == nil {
		b.endingSessions = make(map[string]string)
	}
	b.endingSessions[id] = sessionID
	delete(b.openSessions, sessionID)
	// The agent may answer a setup asked for before this only after it has
	// ended the session.
	for setup, target := range b.sessionSetupRequests {
		if target == sessionID {
			if b.endedSetups == nil {
				b.endedSetups = make(map[string]string)
			}
			b.endedSetups[setup] = sessionID
		}
	}
}

// finishSessionEndLocked runs on the agent's answer. A setup asked for after
// the end may have been answered in between.
func (b *acpBridge) finishSessionEndLocked(id string, succeeded bool) {
	if sessionID, ok := b.endingSessions[id]; ok {
		delete(b.endingSessions, id)
		if succeeded {
			_, reopened := b.openSessions[sessionID]
			delete(b.openSessions, sessionID)
			// A setup answered in between has already given up the servers of
			// the ended session, and the ones left are its own.
			if b.mcpUi != nil && !reopened {
				b.mcpUi.mu.Lock()
				b.mcpUi.markSessionStaleLocked(sessionID)
				b.mcpUi.mu.Unlock()
			}
		}
	}
}

// acpOpenSessionsMaxBytes bounds the names of the open sessions in a hello. The
// app refuses a hello above 64 KiB, and a session ID alone can have 4 KiB.
const acpOpenSessionsMaxBytes = 16 * 1024

// openSessionsLocked names the sessions the agent has open, as many as fit. A
// view of one left out sets it up once more than needed.
func (b *acpBridge) openSessionsLocked() []string {
	if b.state != "running" {
		return nil
	}
	names := make([]string, 0, len(b.openSessions))
	for sessionID := range b.openSessions {
		names = append(names, sessionID)
	}
	slices.Sort(names)
	sessions, size := names[:0], 0
	for _, sessionID := range names {
		encoded, err := json.Marshal(sessionID)
		if err != nil || size+len(encoded)+1 > acpOpenSessionsMaxBytes {
			continue
		}
		size += len(encoded) + 1
		sessions = append(sessions, sessionID)
	}
	return sessions
}
