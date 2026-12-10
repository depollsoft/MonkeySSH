package main

import (
	"bufio"
	"bytes"
	"io"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	// nativeAgentSessionLookupInterval bounds how often a native window asks
	// its ACP bridge which session it hosts and looks for that session's file.
	nativeAgentSessionLookupInterval = 5 * time.Second
	// nativeAgentTitleRecordLimitBytes skips oversized records (images, tool
	// payloads) without parsing them; titles and prompts are far smaller.
	nativeAgentTitleRecordLimitBytes = 1024 * 1024
	// copilotWorkspaceLimitBytes bounds the workspace.yaml read for a title.
	copilotWorkspaceLimitBytes = 64 * 1024
)

// agentSessionTitleReader incrementally reads a session's display label from
// an agent's own session store.
type agentSessionTitleReader interface {
	readTitle(home, sessionID, sessionPath, cwd string, now time.Time) string
}

// nativeAgentSessionTitle holds one window's store-backed title lookup (both
// native ACP windows and terminal windows whose agent registers
// titleInTerminalWindows). It serializes on its own lock because snapshots,
// terminal output, and the quiet title refresh all read it.
type nativeAgentSessionTitle struct {
	mu    sync.Mutex
	state nativeAgentTitleState
}

// nativeAgentTitleState tracks which session a window hosts and its
// incremental title reader.
type nativeAgentTitleState struct {
	bridgeID     string
	tool         string
	sessionID    string
	anySessionID string
	rawSessionID string
	cwd          string
	sessionTitle string
	checkedAt    time.Time
	reader       agentSessionTitleReader
}

// readAgentSessionTitle returns the label of a window's agent session.
// Native ACP windows consult their bridge first, then fall back to the agent's
// registered session title reader (or the builtin:any-agent router store).
// Terminal windows consult the store only for agents that opt in via
// titles.titleInTerminalWindows (Pi and Antigravity).
func (w *muxWindow) readAgentSessionTitle(tool, sessionID, sessionPath, bridgeID string, now time.Time) string {
	title, _ := w.readAgentSessionTitleAndNativeSessionID(tool, sessionID, sessionPath, bridgeID, "", now)
	return title
}

// readAgentSessionTitleAndNativeSessionID returns the window's agent session
// label and, for native ACP windows, the bridge's current ACP session ID.
// When knownNativeSessionID is non-empty and differs from the cached bridge
// session ID, the cache is bypassed so a newly loaded or forked session is not
// overwritten with stale identity or title data.
func (w *muxWindow) readAgentSessionTitleAndNativeSessionID(
	tool, sessionID, sessionPath, bridgeID, knownNativeSessionID string,
	now time.Time,
) (string, string) {
	if bridgeID != "" {
		// A native window is named after its provider's label, which the
		// command-name detection may not recognize. The provider id is set
		// when the window is created and never changes.
		if providerTool := nativeAgentToolForProvider(w.nativeAcpProviderID); providerTool != "" {
			tool = providerTool
		} else if w.nativeAcpProviderID == anyAgentProviderID {
			tool = anyAgentProviderID
		}
		return w.nativeAgentTitle.titleAndSessionID(tool, bridgeID, knownNativeSessionID, now)
	}
	return w.nativeAgentTitle.terminalTitle(tool, sessionID, sessionPath, now), ""
}

func (lookup *nativeAgentSessionTitle) terminalTitle(tool, sessionID, sessionPath string, now time.Time) string {
	titles := agentRegistry[tool].titles
	if titles == nil || !titles.titleInTerminalWindows || titles.newReader == nil {
		return ""
	}
	lookup.mu.Lock()
	defer lookup.mu.Unlock()
	state := &lookup.state
	if state.bridgeID != "" || state.tool != tool {
		*state = nativeAgentTitleState{tool: tool}
	}
	if state.reader == nil {
		state.reader = titles.newReader()
	}
	home, _ := os.UserHomeDir()
	return state.reader.readTitle(home, sessionID, sessionPath, "", now)
}

// title returns the label of the session hosted by a native window's bridge,
// or "" when neither the bridge nor the agent's session store has a title yet.
// Any ACP bridge (built-in or custom) can report the title it saw in
// session_info_update or session/set_title; built-in agents whose ACP adapter
// hosts the CLI's own session id (and builtin:any-agent, whose router persists
// session metadata in its own store) also fall back to reading that store.
func (lookup *nativeAgentSessionTitle) title(tool, bridgeID string, now time.Time) string {
	title, _ := lookup.titleAndSessionID(tool, bridgeID, "", now)
	return title
}

func (lookup *nativeAgentSessionTitle) titleAndSessionID(tool, bridgeID, knownSessionID string, now time.Time) (string, string) {
	if !validAcpBridgeID(bridgeID) {
		return "", ""
	}
	knownSessionID = strings.TrimSpace(knownSessionID)
	titles := agentRegistry[tool].titles
	lookup.mu.Lock()
	defer lookup.mu.Unlock()
	state := &lookup.state
	if state.bridgeID != bridgeID || state.tool != tool {
		*state = nativeAgentTitleState{bridgeID: bridgeID, tool: tool}
	}
	staleSession := knownSessionID != "" && state.rawSessionID != knownSessionID
	if state.checkedAt.IsZero() ||
		staleSession ||
		(state.rawSessionID == "" && state.sessionID == "" && state.anySessionID == "" && state.sessionTitle == "") ||
		now.Sub(state.checkedAt) >= nativeAgentSessionLookupInterval {
		// A bridge can load another session, rename the current one, and an
		// agent may write a new session's file only after its first prompt,
		// so both are rechecked.
		if info, err := acpBridgeStatusForMetadata(bridgeID); err == nil {
			state.checkedAt = now
			state.sessionTitle = summarizePiSessionTitle(info.SessionTitle)
			state.cwd = info.Cwd
			rawSessionID := strings.TrimSpace(info.SessionID)
			state.rawSessionID = rawSessionID
			if tool == anyAgentProviderID {
				state.anySessionID = rawSessionID
			} else {
				state.anySessionID = ""
			}
			sessionID := rawSessionID
			if !safePiSessionIDPattern.MatchString(sessionID) {
				sessionID = ""
			}
			if sessionID != state.sessionID {
				state.sessionID = sessionID
				state.reader = nil
			}
		} else if staleSession {
			// The window already moved to a newer session and the refresh
			// failed; drop the superseded session cache rather than returning
			// stale identity or title data.
			*state = nativeAgentTitleState{bridgeID: bridgeID, tool: tool}
			return "", ""
		} else {
			state.checkedAt = now
		}
	}
	if state.sessionTitle != "" {
		return state.sessionTitle, state.rawSessionID
	}
	if tool == anyAgentProviderID && state.anySessionID != "" {
		return anyAgentSessionTitle(state.anySessionID), state.rawSessionID
	}
	if titles == nil || titles.newReader == nil || state.sessionID == "" {
		return "", state.rawSessionID
	}
	if state.reader == nil {
		state.reader = titles.newReader()
	}
	home, err := os.UserHomeDir()
	if err != nil {
		home = ""
	}
	return state.reader.readTitle(home, state.sessionID, "", state.cwd, now), state.rawSessionID
}

// anyAgentSessionTitle reads the persisted title of a builtin:any-agent chat
// from the router's state store when the bridge has not seen a live
// session_info_update yet.
func anyAgentSessionTitle(sessionID string) string {
	dir, err := defaultAnyStoreDir()
	if err != nil {
		return ""
	}
	meta, ok := (&anyStore{dir: dir}).loadMeta(sessionID)
	if !ok {
		return ""
	}
	return summarizePiSessionTitle(meta.Title)
}

// jsonlTail reads an append-only JSON Lines file incrementally: each call
// passes only the complete records written since the previous one. A shorter
// file or a different path starts over, calling reset before any record so
// the caller can drop what it learned from the old contents.
type jsonlTail struct {
	path   string
	offset int64
}

func (tail *jsonlTail) read(path string, reset func(), observe func(line []byte, truncated bool)) {
	_ = tail.readLimit(path, nativeAgentTitleRecordLimitBytes, false, reset, observe)
}

func (tail *jsonlTail) readLimit(path string, limit int, resetOnOpenError bool, reset func(), observe func(line []byte, truncated bool)) error {
	if path != tail.path {
		*tail = jsonlTail{path: path}
		reset()
	}
	if path == "" {
		return nil
	}
	file, err := os.Open(path)
	if err != nil {
		if resetOnOpenError {
			*tail = jsonlTail{path: path}
			reset()
		}
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil
	}
	if info.Size() < tail.offset {
		*tail = jsonlTail{path: path}
		reset()
	}
	if info.Size() == tail.offset {
		return nil
	}
	if _, err := file.Seek(tail.offset, io.SeekStart); err != nil {
		return nil
	}
	reader := bufio.NewReaderSize(io.LimitReader(file, info.Size()-tail.offset), 64*1024)
	for {
		line, truncated, bytesRead, readErr := readBoundedLine(reader, limit)
		if readErr != nil {
			break
		}
		if !truncated && bytesRead == len(line) {
			// The agent is still writing this record; read it once its
			// newline lands.
			break
		}
		tail.offset += int64(bytesRead)
		if line = bytes.TrimSpace(line); len(line) > 0 {
			observe(line, truncated)
		}
	}
	return nil
}
