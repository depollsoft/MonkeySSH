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
	sessionMetadataSchemaVersion = 1
	sessionMetadataMaxEntries    = 500
	sessionMetadataTTL           = 90 * 24 * time.Hour
)

var (
	errSessionMetadataVersion = errors.New("session metadata state was written by a newer MonkeyMux")

	sessionMetadataNow = time.Now

	// sessionMetadataStatePath is the per-user file mapping agent sessions to
	// durable MonkeyMux metadata (such as the active git worktree), shared
	// across workspaces so resumed sessions keep their state.
	sessionMetadataStatePath = func() (string, error) {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		return filepath.Join(home, ".monkeyssh", "state", "session-metadata.json"), nil
	}
)

type sessionMetadataKey struct {
	tool      string
	sessionID string
}

// sessionMetadataRecord stores durable metadata for one agent session.
// Unknown JSON fields are retained across updates so older helpers do not drop
// fields written by newer versions sharing the same schema version.
type sessionMetadataRecord struct {
	Tool         string
	SessionID    string
	WorktreePath string
	UpdatedAt    int64
	extra        map[string]json.RawMessage
}

func (r sessionMetadataRecord) isEmpty() bool {
	return strings.TrimSpace(r.WorktreePath) == "" && len(r.extra) == 0
}

func (r *sessionMetadataRecord) UnmarshalJSON(data []byte) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	var out sessionMetadataRecord
	for k, v := range raw {
		switch k {
		case "tool":
			if err := json.Unmarshal(v, &out.Tool); err != nil {
				return err
			}
		case "sessionId":
			if err := json.Unmarshal(v, &out.SessionID); err != nil {
				return err
			}
		case "worktreePath":
			if err := json.Unmarshal(v, &out.WorktreePath); err != nil {
				return err
			}
		case "updatedAt":
			if err := json.Unmarshal(v, &out.UpdatedAt); err != nil {
				return err
			}
		default:
			if out.extra == nil {
				out.extra = make(map[string]json.RawMessage)
			}
			out.extra[k] = append(json.RawMessage(nil), v...)
		}
	}
	*r = out
	return nil
}

func (r sessionMetadataRecord) MarshalJSON() ([]byte, error) {
	out := make(map[string]any, len(r.extra)+4)
	for k, v := range r.extra {
		out[k] = v
	}
	out["tool"] = r.Tool
	out["sessionId"] = r.SessionID
	if trimmed := strings.TrimSpace(r.WorktreePath); trimmed != "" {
		out["worktreePath"] = trimmed
	} else {
		delete(out, "worktreePath")
	}
	out["updatedAt"] = r.UpdatedAt
	return json.Marshal(out)
}

type sessionMetadataFile struct {
	Version int                     `json:"version"`
	Entries []sessionMetadataRecord `json:"entries,omitempty"`
}

func makeSessionMetadataKey(toolOrProvider, sessionID string) (sessionMetadataKey, bool) {
	sid := strings.TrimSpace(sessionID)
	rawTool := strings.TrimSpace(toolOrProvider)
	if sid == "" || rawTool == "" {
		return sessionMetadataKey{}, false
	}
	if canonical := nativeAgentToolForProvider(rawTool); canonical != "" {
		rawTool = canonical
	}
	tool := strings.ToLower(strings.TrimSpace(rawTool))
	if tool == "" {
		return sessionMetadataKey{}, false
	}
	return sessionMetadataKey{tool: tool, sessionID: sid}, true
}

func (w *muxWindow) sessionMetadataKeyLocked() (sessionMetadataKey, bool) {
	if w == nil || w.closed {
		return sessionMetadataKey{}, false
	}
	if w.nativeAcpBridgeID != "" {
		return makeSessionMetadataKey(w.nativeAcpProviderID, w.nativeAcpSessionID)
	}
	return makeSessionMetadataKey(w.agentToolLocked(), w.agentSessionID)
}

func readSessionMetadataFile(path string) (sessionMetadataFile, error) {
	empty := sessionMetadataFile{Version: sessionMetadataSchemaVersion}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return empty, nil
	}
	if err != nil {
		return empty, err
	}
	var parsed sessionMetadataFile
	if json.Unmarshal(data, &parsed) != nil {
		return empty, nil
	}
	if parsed.Version > sessionMetadataSchemaVersion {
		return empty, errSessionMetadataVersion
	}
	if parsed.Version != sessionMetadataSchemaVersion {
		return empty, nil
	}
	return parsed, nil
}

func pruneSessionMetadata(state *sessionMetadataFile, now time.Time) {
	kept := state.Entries[:0]
	for _, entry := range state.Entries {
		key, ok := makeSessionMetadataKey(entry.Tool, entry.SessionID)
		if !ok {
			continue
		}
		if entry.UpdatedAt <= 0 || now.Sub(time.Unix(entry.UpdatedAt, 0)) > sessionMetadataTTL {
			continue
		}
		wt := strings.TrimSpace(entry.WorktreePath)
		if strings.ContainsRune(wt, 0) || len(wt) > maxWorktreePathBytes {
			wt = ""
		}
		entry.Tool = key.tool
		entry.SessionID = key.sessionID
		entry.WorktreePath = wt
		if entry.isEmpty() {
			continue
		}
		kept = append(kept, entry)
	}
	if len(kept) > sessionMetadataMaxEntries {
		slices.SortFunc(kept, func(a, b sessionMetadataRecord) int {
			return cmp.Compare(a.UpdatedAt, b.UpdatedAt)
		})
		kept = kept[len(kept)-sessionMetadataMaxEntries:]
	}
	state.Entries = kept
}

func lookupSessionMetadata(key sessionMetadataKey) (sessionMetadataRecord, bool) {
	if key.tool == "" || key.sessionID == "" {
		return sessionMetadataRecord{}, false
	}
	path, err := sessionMetadataStatePath()
	if err != nil {
		return sessionMetadataRecord{}, false
	}
	if _, err := os.Stat(path); err != nil {
		return sessionMetadataRecord{}, false
	}
	unlock, err := lockPushState(path)
	if err != nil {
		return sessionMetadataRecord{}, false
	}
	defer unlock()
	state, err := readSessionMetadataFile(path)
	if err != nil {
		return sessionMetadataRecord{}, false
	}
	pruneSessionMetadata(&state, sessionMetadataNow())
	for _, entry := range state.Entries {
		if entry.Tool == key.tool && entry.SessionID == key.sessionID {
			return entry, true
		}
	}
	return sessionMetadataRecord{}, false
}

// mutateSessionMetadata performs a cross-process locked read-modify-write for
// key. edit receives the existing record (or a new zero record pre-populated
// with Tool and SessionID) and reports whether the record should be persisted.
// When the resulting record has no metadata fields left, its entry is removed.
func mutateSessionMetadata(
	key sessionMetadataKey,
	createIfMissing bool,
	edit func(record *sessionMetadataRecord) bool,
) error {
	if key.tool == "" || key.sessionID == "" {
		return nil
	}
	path, err := sessionMetadataStatePath()
	if err != nil {
		return err
	}
	if !createIfMissing {
		if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
			return nil
		}
	}
	unlock, err := lockPushState(path)
	if err != nil {
		return err
	}
	defer unlock()
	state, err := readSessionMetadataFile(path)
	if err != nil {
		return err
	}
	now := sessionMetadataNow()
	pruneSessionMetadata(&state, now)

	record := sessionMetadataRecord{
		Tool:      key.tool,
		SessionID: key.sessionID,
	}
	foundIndex := -1
	for i, entry := range state.Entries {
		if entry.Tool == key.tool && entry.SessionID == key.sessionID {
			record = entry
			foundIndex = i
			break
		}
	}
	if !edit(&record) {
		return nil
	}
	if foundIndex >= 0 {
		state.Entries = append(state.Entries[:foundIndex], state.Entries[foundIndex+1:]...)
	}
	if !record.isEmpty() {
		record.Tool = key.tool
		record.SessionID = key.sessionID
		record.UpdatedAt = now.Unix()
		state.Entries = append(state.Entries, record)
		pruneSessionMetadata(&state, now)
	}
	state.Version = sessionMetadataSchemaVersion
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return writePrivateStateFile(path, ".session-metadata-*.json", data, os.Rename)
}

func lookupSessionWorktree(key sessionMetadataKey) string {
	record, ok := lookupSessionMetadata(key)
	if !ok {
		return ""
	}
	return record.WorktreePath
}

// hydrateSessionWorktree returns the persisted worktree for key when that
// directory still exists on disk. Missing directories are skipped without
// deleting the record so temporarily unmounted volumes stay recoverable.
func hydrateSessionWorktree(key sessionMetadataKey) string {
	saved := lookupSessionWorktree(key)
	if saved == "" || !directoryExists(saved) {
		return ""
	}
	return saved
}

func saveSessionWorktree(key sessionMetadataKey, worktreePath string) error {
	trimmed := strings.TrimSpace(worktreePath)
	return mutateSessionMetadata(key, trimmed != "", func(record *sessionMetadataRecord) bool {
		if trimmed == "" && record.WorktreePath == "" {
			return false
		}
		record.WorktreePath = trimmed
		return true
	})
}

func (s *muxServer) scheduleWindowSessionWorktreeSyncLocked(w *muxWindow) {
	if s == nil || s.closed || w == nil || w.closed {
		return
	}
	key, ok := w.sessionMetadataKeyLocked()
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
	key, ok := w.sessionMetadataKeyLocked()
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
	curKey, ok := w.sessionMetadataKeyLocked()
	if !ok || curKey != key || w.worktreeSessionKey == key {
		s.mu.Unlock()
		return
	}
	prevKey := w.worktreeSessionKey
	w.worktreeSessionKey = key
	nextPath := hydrated
	if nextPath == "" && prevKey == (sessionMetadataKey{}) && w.worktreePath != "" {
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
