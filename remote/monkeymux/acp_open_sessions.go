package main

import "slices"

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

// noteSessionOpenLocked records that the agent has set sessionID up.
func (b *acpBridge) noteSessionOpenLocked(sessionID string) {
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
}

// finishSessionEndLocked runs on the agent's answer. A setup asked for before
// the end may have been answered in between.
func (b *acpBridge) finishSessionEndLocked(id string, succeeded bool) {
	if sessionID, ok := b.endingSessions[id]; ok {
		delete(b.endingSessions, id)
		if succeeded {
			delete(b.openSessions, sessionID)
		}
	}
}

func (b *acpBridge) openSessionsLocked() []string {
	if b.state != "running" {
		return nil
	}
	sessions := make([]string, 0, len(b.openSessions))
	for sessionID := range b.openSessions {
		sessions = append(sessions, sessionID)
	}
	slices.Sort(sessions)
	return sessions
}
