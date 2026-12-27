package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	sessionWorktreeSchemaVersion = 1
	sessionWorktreeMaxEntries    = 500
	sessionWorktreeTTL           = 90 * 24 * time.Hour
)

var (
	errSessionWorktreeVersion = errors.New("session worktree state was written by a newer MonkeyMux")

	sessionWorktreeNow = time.Now

	// sessionWorktreeStatePath is the per-user file mapping agent sessions to
	// their last reported git worktree directory, shared across workspaces so
	// resumed sessions keep their diff location.
	sessionWorktreeStatePath = func() (string, error) {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		return filepath.Join(home, ".monkeyssh", "state", "session-worktrees.json"), nil
	}
)

type sessionWorktreeKey struct {
	tool      string
	sessionID string
}

type sessionWorktreeRecord struct {
	Tool         string `json:"tool"`
	SessionID    string `json:"sessionId"`
	WorktreePath string `json:"worktreePath"`
	UpdatedAt    int64  `json:"updatedAt"`
}

type sessionWorktreeFile struct {
	Version int                     `json:"version"`
	Entries []sessionWorktreeRecord `json:"entries,omitempty"`
}

func makeSessionWorktreeKey(toolOrProvider, sessionID string) (sessionWorktreeKey, bool) {
	sid := strings.TrimSpace(sessionID)
	rawTool := strings.TrimSpace(toolOrProvider)
	if sid == "" || rawTool == "" {
		return sessionWorktreeKey{}, false
	}
	if canonical := nativeAgentToolForProvider(rawTool); canonical != "" {
		rawTool = canonical
	}
	tool := strings.ToLower(strings.TrimSpace(rawTool))
	if tool == "" {
		return sessionWorktreeKey{}, false
	}
	return sessionWorktreeKey{tool: tool, sessionID: sid}, true
}

func (w *muxWindow) sessionWorktreeKeyLocked() (sessionWorktreeKey, bool) {
	if w == nil || w.closed {
		return sessionWorktreeKey{}, false
	}
	if w.nativeAcpBridgeID != "" {
		return makeSessionWorktreeKey(w.nativeAcpProviderID, w.nativeAcpSessionID)
	}
	return makeSessionWorktreeKey(w.agentToolLocked(), w.agentSessionID)
}

func readSessionWorktreeFile(path string) (sessionWorktreeFile, error) {
	empty := sessionWorktreeFile{Version: sessionWorktreeSchemaVersion}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return empty, nil
	}
	if err != nil {
		return empty, err
	}
	var parsed sessionWorktreeFile
	if json.Unmarshal(data, &parsed) != nil {
		return empty, nil
	}
	if parsed.Version > sessionWorktreeSchemaVersion {
		return empty, errSessionWorktreeVersion
	}
	if parsed.Version != sessionWorktreeSchemaVersion {
		return empty, nil
	}
	return parsed, nil
}

func pruneSessionWorktrees(state *sessionWorktreeFile, now time.Time) {
	kept := state.Entries[:0]
	for _, entry := range state.Entries {
		key, ok := makeSessionWorktreeKey(entry.Tool, entry.SessionID)
		path := strings.TrimSpace(entry.WorktreePath)
		if !ok || path == "" || strings.ContainsRune(path, 0) || len(path) > maxWorktreePathBytes {
			continue
		}
		if entry.UpdatedAt <= 0 || now.Sub(time.Unix(entry.UpdatedAt, 0)) > sessionWorktreeTTL {
			continue
		}
		entry.Tool = key.tool
		entry.SessionID = key.sessionID
		entry.WorktreePath = path
		kept = append(kept, entry)
	}
	if len(kept) > sessionWorktreeMaxEntries {
		slices.SortFunc(kept, func(a, b sessionWorktreeRecord) int {
			return cmp.Compare(a.UpdatedAt, b.UpdatedAt)
		})
		kept = kept[len(kept)-sessionWorktreeMaxEntries:]
	}
	state.Entries = kept
}

func lookupSessionWorktree(key sessionWorktreeKey) string {
	if key.tool == "" || key.sessionID == "" {
		return ""
	}
	path, err := sessionWorktreeStatePath()
	if err != nil {
		return ""
	}
	if _, err := os.Stat(path); err != nil {
		return ""
	}
	unlock, err := lockPushState(path)
	if err != nil {
		return ""
	}
	defer unlock()
	state, err := readSessionWorktreeFile(path)
	if err != nil {
		return ""
	}
	pruneSessionWorktrees(&state, sessionWorktreeNow())
	for _, entry := range state.Entries {
		if entry.Tool == key.tool && entry.SessionID == key.sessionID {
			return entry.WorktreePath
		}
	}
	return ""
}

// hydrateSessionWorktree returns the persisted worktree for key when that
// directory still exists on disk. Missing directories are skipped without
// deleting the record so temporarily unmounted volumes stay recoverable.
func hydrateSessionWorktree(key sessionWorktreeKey) string {
	saved := lookupSessionWorktree(key)
	if saved == "" || !directoryExists(saved) {
		return ""
	}
	return saved
}

func saveSessionWorktree(key sessionWorktreeKey, worktreePath string) error {
	if key.tool == "" || key.sessionID == "" {
		return nil
	}
	path, err := sessionWorktreeStatePath()
	if err != nil {
		return err
	}
	// Clearing a key when no store file exists yet is a no-op; avoid creating
	// the state directory or lock file unnecessarily.
	trimmed := strings.TrimSpace(worktreePath)
	if trimmed == "" {
		if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
			return nil
		}
	}
	unlock, err := lockPushState(path)
	if err != nil {
		return err
	}
	defer unlock()
	state, err := readSessionWorktreeFile(path)
	if err != nil {
		return err
	}
	now := sessionWorktreeNow()
	pruneSessionWorktrees(&state, now)
	kept := state.Entries[:0]
	for _, entry := range state.Entries {
		if entry.Tool == key.tool && entry.SessionID == key.sessionID {
			continue
		}
		kept = append(kept, entry)
	}
	state.Entries = kept
	if trimmed != "" {
		state.Entries = append(state.Entries, sessionWorktreeRecord{
			Tool:         key.tool,
			SessionID:    key.sessionID,
			WorktreePath: trimmed,
			UpdatedAt:    now.Unix(),
		})
		pruneSessionWorktrees(&state, now)
	}
	state.Version = sessionWorktreeSchemaVersion
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return writePrivateStateFile(path, ".session-worktrees-*.json", data, os.Rename)
}

func (s *muxServer) scheduleWindowSessionWorktreeSyncLocked(w *muxWindow) {
	if s == nil || s.closed || w == nil || w.closed {
		return
	}
	key, ok := w.sessionWorktreeKeyLocked()
	if !ok || (!w.worktreeSessionPending && w.worktreeSessionKey == key) {
		return
	}
	windowID := w.id
	go s.syncWindowSessionWorktree(windowID)
}

// syncWindowSessionWorktree persists a worktree that was reported before the
// window's agent session ID was known, or hydrates/updates the window's
// worktree when a session is resumed or switched.
func (s *muxServer) syncWindowSessionWorktree(windowID string) {
	if s == nil || windowID == "" {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	w := s.windowByIDLocked(windowID)
	if w == nil || w.closed {
		s.mu.Unlock()
		return
	}
	key, ok := w.sessionWorktreeKeyLocked()
	if !ok {
		s.mu.Unlock()
		return
	}
	if w.worktreeSessionPending {
		pendingPath := w.worktreePath
		w.worktreeSessionPending = false
		w.worktreeSessionKey = key
		s.mu.Unlock()
		_ = saveSessionWorktree(key, pendingPath)
		return
	}
	if w.worktreeSessionKey == key {
		s.mu.Unlock()
		return
	}
	s.mu.Unlock()

	hydrated := hydrateSessionWorktree(key)

	var persistPath string
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	w = s.windowByIDLocked(windowID)
	if w == nil || w.closed || w.worktreeSessionPending {
		s.mu.Unlock()
		return
	}
	curKey, ok := w.sessionWorktreeKeyLocked()
	if !ok || curKey != key || w.worktreeSessionKey == key {
		s.mu.Unlock()
		return
	}
	prevKey := w.worktreeSessionKey
	w.worktreeSessionKey = key
	nextPath := hydrated
	if nextPath == "" && prevKey == (sessionWorktreeKey{}) && w.worktreePath != "" {
		// Preserve a worktree carried over from a window restore or promote/demote
		// when no entry was stored yet, and persist it under the newly bound session.
		nextPath = w.worktreePath
		persistPath = nextPath
	}
	if w.worktreePath != nextPath {
		w.worktreePath = nextPath
		snapshot := s.snapshotLocked(w)
		serverID := s.serverIDLocked()
		orderRevision := s.orderRevisionLocked()
		stateRevision := s.bumpStateRevisionLocked()
		w.lastBroadcast = time.Now()
		s.broadcastLocked(controlResponse{
			Type:          "window_updated",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Window:        &snapshot,
		})
	}
	s.mu.Unlock()

	if persistPath != "" {
		_ = saveSessionWorktree(key, persistPath)
	}
}
