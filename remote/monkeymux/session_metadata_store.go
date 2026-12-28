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

	// sessionMetadataWriteSeq assigns monotonic mutation sequence numbers under
	// s.mu so out-of-order unlocked saves cannot overwrite a newer worktree
	// update or clear.
	sessionMetadataWriteSeq   atomic.Uint64
	sessionMetadataPersistMu  sync.Mutex
	sessionMetadataAppliedSeq = map[sessionMetadataKey]uint64{}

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
	} else if trimmed := strings.TrimSpace(legacyPrimary); trimmed != "" {
		raw = []string{trimmed}
	}
	if len(raw) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, min(len(raw), maxWindowWorktreePaths))
	for _, entry := range raw {
		trimmed := strings.TrimSpace(entry)
		if trimmed == "" || strings.ContainsRune(trimmed, 0) || len(trimmed) > maxWorktreePathBytes {
			continue
		}
		cleaned := filepath.Clean(trimmed)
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

// hydrateSessionWorktreesWithRaw returns both the currently existing worktrees
// (for live window display) and the full persisted list (so incremental updates
// preserve temporarily unmounted worktrees).
func hydrateSessionWorktreesWithRaw(key sessionMetadataKey) (live []string, raw []string) {
	raw = lookupSessionWorktrees(key)
	if len(raw) == 0 {
		return nil, nil
	}
	return filterExistingWorktreePaths(raw), raw
}

// hydrateSessionWorktrees returns the persisted worktrees for key whose
// directories still exist on disk, preserving recency order. Missing
// directories are skipped without deleting the record so temporarily unmounted
// volumes stay recoverable.
func hydrateSessionWorktrees(key sessionMetadataKey) []string {
	live, _ := hydrateSessionWorktreesWithRaw(key)
	return live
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

func nextSessionMetadataWriteSeq() uint64 {
	return sessionMetadataWriteSeq.Add(1)
}

// saveSessionWorktreesOrdered serializes persistence in-process and drops any
// write whose mutation sequence was superseded by a newer update for the same
// session key.
func saveSessionWorktreesOrdered(key sessionMetadataKey, paths []string, seq uint64) error {
	if key.tool == "" || key.sessionID == "" {
		return nil
	}
	sessionMetadataPersistMu.Lock()
	defer sessionMetadataPersistMu.Unlock()
	if seq > 0 && seq < sessionMetadataAppliedSeq[key] {
		return nil
	}
	err := saveSessionWorktrees(key, paths)
	if err == nil && seq > 0 {
		sessionMetadataAppliedSeq[key] = seq
	}
	return err
}

// applySessionWorktreesMutationLocked applies seedPaths, pendingOps, and
// optional (action, path) against the shared persisted session record inside a
// single cross-process file-locked read-modify-write transaction. Callers MUST
// hold sessionMetadataPersistMu and MUST NOT hold s.mu.
func applySessionWorktreesMutationLocked(
	key sessionMetadataKey,
	seedPaths []string,
	pendingOps []pendingWorktreeOp,
	action string,
	path string,
) (live []string, raw []string, seq uint64, saved bool, err error) {
	if !key.isPersistable() {
		return nil, nil, 0, false, nil
	}
	hasAction := action != ""
	createIfMissing := len(seedPaths) > 0 ||
		(hasAction && (action == "add" || action == "replace")) ||
		slices.ContainsFunc(pendingOps, func(op pendingWorktreeOp) bool {
			return op.action == "add" || op.action == "replace"
		})
	var finalRaw []string
	var didSave bool
	err = mutateSessionMetadata(key, createIfMissing, func(record *sessionMetadataRecord) bool {
		current := normalizeWorktreePaths(record.WorktreePaths, "")
		updatedRaw := current
		shouldWrite := false
		if len(pendingOps) > 0 {
			if hasAction && (action == "clear" || action == "replace") {
				updatedRaw = applyWindowWorktreeChange(nil, action, path)
			} else {
				base := current
				if !pendingWorktreeOpsNeedHydration(pendingOps) {
					base = nil
				}
				updatedRaw = replayPendingWorktreeOps(base, pendingOps)
				if hasAction {
					updatedRaw = applyWindowWorktreeChange(updatedRaw, action, path)
				}
			}
			shouldWrite = true
		} else if hasAction {
			base := current
			if len(base) == 0 && len(seedPaths) > 0 && (action == "add" || action == "remove") {
				base = slices.Clone(seedPaths)
			}
			updatedRaw = applyWindowWorktreeChange(base, action, path)
			shouldWrite = true
		} else if len(current) == 0 && len(seedPaths) > 0 {
			updatedRaw = slices.Clone(seedPaths)
			shouldWrite = true
		}
		updatedRaw = normalizeWorktreePaths(updatedRaw, "")
		finalRaw = updatedRaw
		if !shouldWrite || slices.Equal(current, updatedRaw) {
			return false
		}
		record.WorktreePaths = updatedRaw
		didSave = true
		return true
	})
	if err != nil {
		return nil, nil, 0, false, err
	}
	if didSave {
		seq = nextSessionMetadataWriteSeq()
		sessionMetadataAppliedSeq[key] = seq
	}
	return filterExistingWorktreePaths(finalRaw), finalRaw, seq, didSave, nil
}

// applySessionWorktreesMutation serializes a direct persisted session mutation
// under sessionMetadataPersistMu.
func applySessionWorktreesMutation(
	key sessionMetadataKey,
	seedPaths []string,
	pendingOps []pendingWorktreeOp,
	action string,
	path string,
) (live []string, raw []string, seq uint64, err error) {
	sessionMetadataPersistMu.Lock()
	defer sessionMetadataPersistMu.Unlock()
	live, raw, seq, _, err = applySessionWorktreesMutationLocked(key, seedPaths, pendingOps, action, path)
	return live, raw, seq, err
}

// updateSessionWorktreesOrdered applies action/path directly to the unfiltered
// persisted worktree list for key under sessionMetadataPersistMu (used when a
// forked ACP session updates its own metadata while the bridge window displays
// a different session), returning the live-filtered paths.
func updateSessionWorktreesOrdered(key sessionMetadataKey, action, path string) ([]string, error) {
	live, _, _, err := applySessionWorktreesMutation(key, nil, nil, action, path)
	return live, err
}

func saveSessionWorktree(key sessionMetadataKey, worktreePath string) error {
	return saveSessionWorktrees(key, normalizeWorktreePaths(nil, worktreePath))
}

type pendingWorktreeOp struct {
	action string // "add", "replace", "remove", "clear"
	path   string
}

const maxPendingWorktreeOps = 64

func appendPendingWorktreeOp(ops []pendingWorktreeOp, action, path string) []pendingWorktreeOp {
	if action == "clear" || action == "replace" {
		return []pendingWorktreeOp{{action: action, path: path}}
	}
	if len(ops) > 0 && (ops[0].action == "clear" || ops[0].action == "replace") {
		// Compact reset-based queues into an equivalent bounded reset sequence
		// so truncation can never discard the leading clear/replace.
		resolved := replayPendingWorktreeOps(nil, append(ops, pendingWorktreeOp{action: action, path: path}))
		if len(resolved) == 0 {
			return []pendingWorktreeOp{{action: "clear"}}
		}
		compacted := make([]pendingWorktreeOp, 0, len(resolved))
		compacted = append(compacted, pendingWorktreeOp{action: "replace", path: resolved[len(resolved)-1]})
		for i := len(resolved) - 2; i >= 0; i-- {
			compacted = append(compacted, pendingWorktreeOp{action: "add", path: resolved[i]})
		}
		return compacted
	}
	filtered := make([]pendingWorktreeOp, 0, len(ops)+1)
	for _, op := range ops {
		if op.path == path && (op.action == "add" || op.action == "remove") {
			continue
		}
		filtered = append(filtered, op)
	}
	filtered = append(filtered, pendingWorktreeOp{action: action, path: path})
	if len(filtered) > maxPendingWorktreeOps {
		filtered = append([]pendingWorktreeOp(nil), filtered[len(filtered)-maxPendingWorktreeOps:]...)
	}
	return filtered
}

func pendingWorktreeOpsNeedHydration(ops []pendingWorktreeOp) bool {
	if len(ops) == 0 {
		return true
	}
	return ops[0].action != "clear" && ops[0].action != "replace"
}

func replayPendingWorktreeOps(base []string, ops []pendingWorktreeOp) []string {
	paths := slices.Clone(base)
	for _, op := range ops {
		paths = applyWindowWorktreeChange(paths, op.action, op.path)
	}
	return paths
}

func (s *muxServer) scheduleWindowSessionWorktreeSyncLocked(w *muxWindow) {
	if s == nil || s.closed || w == nil || w.closed {
		return
	}
	key, ok := w.windowSessionKeyLocked()
	if !ok || (len(w.pendingWorktreeOps) == 0 && w.worktreeSessionKey == key) {
		return
	}
	windowID := w.id
	go s.syncWindowSessionWorktree(windowID)
}

// syncWindowSessionWorktree persists worktrees that were reported before the
// window's agent session ID was known, or hydrates/updates the window's
// worktrees when a session is resumed or switched. It runs under
// sessionMetadataPersistMu (always acquired before s.mu) so pending-op replay,
// persistence, and live-window updates are serialized with direct set_worktree
// calls and native ACP session bindings.
func (s *muxServer) syncWindowSessionWorktree(windowID string) {
	if s == nil || windowID == "" {
		return
	}
	sessionMetadataPersistMu.Lock()
	defer sessionMetadataPersistMu.Unlock()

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
	if !ok || (len(w.pendingWorktreeOps) == 0 && w.worktreeSessionKey == key) {
		s.mu.Unlock()
		return
	}
	if !key.isPersistable() {
		var nextLive []string
		if len(w.pendingWorktreeOps) > 0 {
			nextLive = replayPendingWorktreeOps(nil, w.pendingWorktreeOps)
			w.pendingWorktreeOps = nil
		} else if w.worktreeSessionKey == (sessionMetadataKey{}) && len(w.worktreePaths) > 0 {
			nextLive = slices.Clone(w.worktreePaths)
		}
		if w.worktreeSessionKey != key {
			w.worktreeAppliedSeq = 0
		}
		w.worktreeSessionKey = key
		w.worktreePersistedPaths = slices.Clone(nextLive)
		if !slices.Equal(w.worktreePaths, nextLive) {
			w.worktreePaths = nextLive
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
		return
	}

	pendingOps := slices.Clone(w.pendingWorktreeOps)
	var seedPaths []string
	if w.worktreeSessionKey == (sessionMetadataKey{}) && len(pendingOps) == 0 && len(w.worktreePaths) > 0 {
		seedPaths = slices.Clone(w.worktreePaths)
	}
	s.mu.Unlock()

	livePaths, rawPaths, seq, saved, err := applySessionWorktreesMutationLocked(key, seedPaths, pendingOps, "", "")
	if err != nil {
		return
	}
	if saved {
		_, _, _, _, _ = s.refreshWindowsForSessionWorktrees(key, livePaths, rawPaths, seq, "", windowID)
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
	if len(w.pendingWorktreeOps) > 0 && len(pendingOps) == 0 {
		s.mu.Unlock()
		return
	}
	w.pendingWorktreeOps = nil
	w.worktreeAppliedSeq = 0
	w.worktreeSessionKey = key
	w.worktreePersistedPaths = slices.Clone(rawPaths)
	if !slices.Equal(w.worktreePaths, livePaths) {
		w.worktreePaths = slices.Clone(livePaths)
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
}
