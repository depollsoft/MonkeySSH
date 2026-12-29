package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	sessionMetadataSchemaVersion = 1
	sessionMetadataMaxEntries    = 500
	sessionMetadataTTL           = 90 * 24 * time.Hour
	maxWindowWorktreePaths       = 16
)

var (
	errSessionMetadataVersion = errors.New("session metadata state was written by a newer MonkeyMux")

	sessionMetadataNow = time.Now

	// sessionMetadataFileMu serializes in-process file-lock operations and
	// pairs with sessionMetadataRev so live window caches never regress to an
	// older disk snapshot. It is strictly a leaf lock and never calls muxServer.
	sessionMetadataFileMu sync.Mutex
	sessionMetadataRev    atomic.Uint64

	// sessionMetadataStatePath is the per-user file mapping agent sessions to
	// durable MonkeyMux metadata (such as active git worktrees), shared across
	// workspaces so resumed sessions keep their state.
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

func primaryWorktreePath(paths []string) string {
	if len(paths) == 0 {
		return ""
	}
	return paths[0]
}

func normalizeWorktreePaths(paths []string, legacyPrimary string) []string {
	var raw []string
	if len(paths) > 0 {
		raw = paths
	} else if strings.TrimSpace(legacyPrimary) != "" {
		raw = []string{legacyPrimary}
	}
	if len(raw) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, min(len(raw), maxWindowWorktreePaths))
	for _, entry := range raw {
		if strings.TrimSpace(entry) == "" || strings.ContainsRune(entry, 0) || len(entry) > maxWorktreePathBytes {
			continue
		}
		cleaned := filepath.Clean(entry)
		if _, dup := seen[cleaned]; dup {
			continue
		}
		seen[cleaned] = struct{}{}
		out = append(out, cleaned)
		if len(out) >= maxWindowWorktreePaths {
			break
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func applyWindowWorktreeChange(existing []string, action, resolvedPath string) []string {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "clear":
		return nil
	case "remove":
		if resolvedPath == "" || len(existing) == 0 {
			return slices.Clone(existing)
		}
		target := filepath.Clean(resolvedPath)
		kept := make([]string, 0, len(existing))
		for _, p := range existing {
			if filepath.Clean(p) != target {
				kept = append(kept, p)
			}
		}
		if len(kept) == 0 {
			return nil
		}
		return kept
	case "replace":
		if resolvedPath == "" {
			return nil
		}
		return []string{filepath.Clean(resolvedPath)}
	default: // "add" or empty
		if resolvedPath == "" {
			return nil
		}
		target := filepath.Clean(resolvedPath)
		out := make([]string, 0, min(len(existing)+1, maxWindowWorktreePaths))
		out = append(out, target)
		for _, p := range existing {
			cleaned := filepath.Clean(p)
			if cleaned == target {
				continue
			}
			out = append(out, cleaned)
			if len(out) >= maxWindowWorktreePaths {
				break
			}
		}
		return out
	}
}

// sessionMetadataRecord stores durable metadata for one agent session.
// Unknown JSON fields are retained across updates so older helpers do not drop
// fields written by newer versions sharing the same schema version.
type sessionMetadataRecord struct {
	Tool          string
	SessionID     string
	WorktreePaths []string
	UpdatedAt     int64
	extra         map[string]json.RawMessage
}

func (r sessionMetadataRecord) isEmpty() bool {
	return len(r.WorktreePaths) == 0 && len(r.extra) == 0
}

func (r *sessionMetadataRecord) UnmarshalJSON(data []byte) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	var out sessionMetadataRecord
	var legacyWorktree string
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
			if err := json.Unmarshal(v, &legacyWorktree); err != nil {
				return err
			}
		case "worktreePaths":
			if err := json.Unmarshal(v, &out.WorktreePaths); err != nil {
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
	out.WorktreePaths = normalizeWorktreePaths(out.WorktreePaths, legacyWorktree)
	*r = out
	return nil
}

func (r sessionMetadataRecord) MarshalJSON() ([]byte, error) {
	out := make(map[string]any, len(r.extra)+5)
	for k, v := range r.extra {
		out[k] = v
	}
	out["tool"] = r.Tool
	out["sessionId"] = r.SessionID
	normalized := normalizeWorktreePaths(r.WorktreePaths, "")
	if len(normalized) > 0 {
		out["worktreePath"] = normalized[0]
		out["worktreePaths"] = normalized
	} else {
		delete(out, "worktreePath")
		delete(out, "worktreePaths")
	}
	out["updatedAt"] = r.UpdatedAt
	return json.Marshal(out)
}

type sessionMetadataFile struct {
	Version int                     `json:"version"`
	Entries []sessionMetadataRecord `json:"entries,omitempty"`
}

func sessionMetadataToolUsesProfileScopedIDs(tool string) bool {
	// Hermes and OpenClaw scope session IDs to a launch profile/store (see
	// window_recovery.go). Without a verified profile namespace, persisting
	// globally by (tool, sessionID) would collide across profiles.
	return tool == "hermes" || tool == "openclaw"
}

func (k sessionMetadataKey) isPersistable() bool {
	return k.tool != "" && k.sessionID != "" && !sessionMetadataToolUsesProfileScopedIDs(k.tool)
}

// makeWindowSessionKey normalizes (tool, sessionID) for window-local session
// tracking across all agents, including profile-scoped tools whose metadata is
// kept window-local rather than persisted globally.
func makeWindowSessionKey(toolOrProvider, sessionID string) (sessionMetadataKey, bool) {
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

func makeSessionMetadataKey(toolOrProvider, sessionID string) (sessionMetadataKey, bool) {
	key, ok := makeWindowSessionKey(toolOrProvider, sessionID)
	if !ok || !key.isPersistable() {
		return sessionMetadataKey{}, false
	}
	return key, true
}

func (w *muxWindow) windowSessionKeyLocked() (sessionMetadataKey, bool) {
	if w == nil || w.closed {
		return sessionMetadataKey{}, false
	}
	if w.nativeAcpBridgeID != "" {
		return makeWindowSessionKey(w.nativeAcpProviderID, w.nativeAcpSessionID)
	}
	return makeWindowSessionKey(w.agentToolLocked(), w.agentSessionID)
}

func (w *muxWindow) sessionMetadataKeyLocked() (sessionMetadataKey, bool) {
	key, ok := w.windowSessionKeyLocked()
	if !ok || !key.isPersistable() {
		return sessionMetadataKey{}, false
	}
	return key, true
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
		entry.Tool = key.tool
		entry.SessionID = key.sessionID
		entry.WorktreePaths = normalizeWorktreePaths(entry.WorktreePaths, "")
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
	sessionMetadataFileMu.Lock()
	defer sessionMetadataFileMu.Unlock()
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
	sessionMetadataFileMu.Lock()
	defer sessionMetadataFileMu.Unlock()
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

func lookupSessionWorktrees(key sessionMetadataKey) []string {
	record, ok := lookupSessionMetadata(key)
	if !ok {
		return nil
	}
	return slices.Clone(record.WorktreePaths)
}

func lookupSessionWorktree(key sessionMetadataKey) string {
	return primaryWorktreePath(lookupSessionWorktrees(key))
}

// filterExistingWorktreePaths keeps only paths that currently exist as
// directories on disk, preserving recency order.
func filterExistingWorktreePaths(paths []string) []string {
	if len(paths) == 0 {
		return nil
	}
	live := make([]string, 0, len(paths))
	for _, p := range paths {
		if directoryExists(p) {
			live = append(live, p)
		}
	}
	if len(live) == 0 {
		return nil
	}
	return live
}

// hydrateSessionWorktrees returns the persisted worktrees for key whose
// directories still exist on disk, preserving recency order. Missing
// directories are skipped without deleting the record so temporarily unmounted
// volumes stay recoverable.
func hydrateSessionWorktrees(key sessionMetadataKey) []string {
	return filterExistingWorktreePaths(lookupSessionWorktrees(key))
}

func hydrateSessionWorktree(key sessionMetadataKey) string {
	return primaryWorktreePath(hydrateSessionWorktrees(key))
}

func saveSessionWorktrees(key sessionMetadataKey, paths []string) error {
	normalized := normalizeWorktreePaths(paths, "")
	return mutateSessionMetadata(key, len(normalized) > 0, func(record *sessionMetadataRecord) bool {
		if len(normalized) == 0 && len(record.WorktreePaths) == 0 {
			return false
		}
		record.WorktreePaths = normalized
		return true
	})
}

func saveSessionWorktree(key sessionMetadataKey, worktreePath string) error {
	return saveSessionWorktrees(key, normalizeWorktreePaths(nil, worktreePath))
}

// mutateSessionWorktrees atomically updates key's persisted worktrees inside a
// single cross-process file-locked transaction, preserving temporarily
// unmounted entries on incremental add/remove and returning the live-filtered
// paths along with a monotonic revision.
func mutateSessionWorktrees(
	key sessionMetadataKey,
	seedPaths []string,
	action string,
	path string,
) (live []string, rev uint64, err error) {
	if !key.isPersistable() {
		return nil, 0, nil
	}
	createIfMissing := action == "add" || action == "replace" || len(seedPaths) > 0
	var finalRaw []string
	err = mutateSessionMetadata(key, createIfMissing, func(record *sessionMetadataRecord) bool {
		current := normalizeWorktreePaths(record.WorktreePaths, "")
		base := current
		if len(base) == 0 && len(seedPaths) > 0 && (action == "add" || action == "remove") {
			base = slices.Clone(seedPaths)
		}
		updated := normalizeWorktreePaths(applyWindowWorktreeChange(base, action, path), "")
		finalRaw = updated
		rev = sessionMetadataRev.Add(1)
		if len(current) == 0 && len(updated) == 0 {
			return false
		}
		record.WorktreePaths = updated
		return true
	})
	if err != nil {
		return nil, 0, err
	}
	if rev == 0 {
		rev = sessionMetadataRev.Add(1)
	}
	return filterExistingWorktreePaths(finalRaw), rev, nil
}

// hydrateOrSeedSessionWorktrees loads key's persisted worktrees (or seeds
// seedPaths when no entry exists yet) inside a single file-locked transaction.
func hydrateOrSeedSessionWorktrees(
	key sessionMetadataKey,
	seedPaths []string,
) (live []string, rev uint64, seeded bool, err error) {
	if !key.isPersistable() {
		return nil, 0, false, nil
	}
	var finalRaw []string
	err = mutateSessionMetadata(key, len(seedPaths) > 0, func(record *sessionMetadataRecord) bool {
		current := normalizeWorktreePaths(record.WorktreePaths, "")
		if len(current) > 0 {
			finalRaw = current
			rev = sessionMetadataRev.Add(1)
			return false
		}
		if len(seedPaths) > 0 {
			finalRaw = normalizeWorktreePaths(seedPaths, "")
			if len(finalRaw) > 0 {
				record.WorktreePaths = finalRaw
				seeded = true
				rev = sessionMetadataRev.Add(1)
				return true
			}
		}
		rev = sessionMetadataRev.Add(1)
		return false
	})
	if err != nil {
		return nil, 0, false, err
	}
	if rev == 0 {
		rev = sessionMetadataRev.Add(1)
	}
	return filterExistingWorktreePaths(finalRaw), rev, seeded, nil
}

func (s *muxServer) scheduleWindowSessionWorktreeSyncLocked(w *muxWindow) {
	if s == nil || s.closed || w == nil || w.closed {
		return
	}
	key, ok := w.windowSessionKeyLocked()
	if !ok || w.worktreeOwnerKey == key {
		return
	}
	windowID := w.id
	go s.syncWindowSessionWorktree(windowID)
}

// syncWindowSessionWorktree binds a window's cached worktrees to its current
// session ID: clearing stale paths immediately when switching sessions, seeding
// pre-bind/restored paths into an empty record, or hydrating persisted paths.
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
	key, ok := w.windowSessionKeyLocked()
	if !ok || w.worktreeOwnerKey == key {
		s.mu.Unlock()
		return
	}
	var seedPaths []string
	if w.worktreeOwnerKey != (sessionMetadataKey{}) {
		// Session switched from another session: clear stale paths immediately
		// so a hydration failure never leaves the previous session's worktrees
		// visible under the new session ID.
		cleared := len(w.worktreePaths) > 0
		w.worktreePaths = nil
		w.worktreeOwnerKey = sessionMetadataKey{}
		w.worktreeRev = 0
		if !key.isPersistable() {
			w.worktreeOwnerKey = key
		}
		if cleared {
			s.broadcastWindowUpdatedLocked(w)
		}
		if !key.isPersistable() {
			s.mu.Unlock()
			return
		}
	} else {
		if !key.isPersistable() {
			w.worktreeOwnerKey = key
			s.mu.Unlock()
			return
		}
		seedPaths = slices.Clone(w.worktreePaths)
	}
	s.mu.Unlock()

	livePaths, rev, seeded, err := hydrateOrSeedSessionWorktrees(key, seedPaths)
	if err != nil {
		return
	}
	if seeded {
		_, _, _, _, _ = s.applySessionWorktrees(key, livePaths, rev, "")
		return
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	w = s.windowByIDLocked(windowID)
	if w == nil || w.closed {
		s.mu.Unlock()
		return
	}
	curKey, ok := w.windowSessionKeyLocked()
	if !ok || curKey != key {
		s.mu.Unlock()
		return
	}
	if w.worktreeOwnerKey == key && w.worktreeRev > rev {
		s.mu.Unlock()
		return
	}
	w.worktreeOwnerKey = key
	w.worktreeRev = rev
	if !slices.Equal(w.worktreePaths, livePaths) {
		w.worktreePaths = slices.Clone(livePaths)
		s.broadcastWindowUpdatedLocked(w)
	}
	s.mu.Unlock()
}

func (s *muxServer) broadcastWindowUpdatedLocked(w *muxWindow) {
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
