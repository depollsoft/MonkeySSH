package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	orchestratorMcpSubcommand      = "mcp"
	orchestratorMcpAliasSubcommand = "mcp-orchestrator"
	orchestratorMcpCapability      = "orchestrator-mcp-v1"
	orchestratorMcpServerName      = "monkeymux"

	orchestratorSetPolicyCommand    = "set_orchestrator_mcp"
	orchestratorReloadPolicyCommand = "reload_orchestrator_mcp"

	// Strip this retired key when launching children of older workspaces.
	retiredSessionEnvVar = "MONKEYMUX_SESSION"

	orchestratorWorkspaceEnvVar   = "MONKEYMUX_WORKSPACE"
	orchestratorSocketEnvVar      = "MONKEYMUX_SOCKET"
	orchestratorWindowIDEnvVar    = "MONKEYMUX_WINDOW_ID"
	orchestratorWindowTokenEnvVar = "MONKEYMUX_WINDOW_TOKEN"
	orchestratorMcpEnableEnvVar   = "MONKEYMUX_ORCHESTRATOR_MCP"
	orchestratorMcpPolicyFileName = "orchestrator-mcp-policy.json"
	orchestratorMcpDisabledErrMsg = "Workspace controls are off for this host."

	orchestratorMcpMaxLineBytes = 4 * 1024 * 1024
	orchestratorMaxReadLines    = 1000
	orchestratorDefaultLines    = 120
	maxWorktreePathBytes        = 4096
)

var (
	errOrchestratorOff         = errors.New(orchestratorMcpDisabledErrMsg)
	errOrchestratorSessionOff  = errors.New("Workspace controls are off for this session.")
	errOrchestratorUnverified  = errors.New("Couldn’t verify workspace access. Try again.")
	errOrchestratorUnavailable = errors.New("Workspace controls are unavailable. Check the host setting and reconnect.")

	osEnvironSlice = os.Environ

	// orchestratorMcpCommandSpec returns the executable and argv for launching
	// the built-in MonkeyMux orchestrator MCP server. Tests may override it.
	orchestratorMcpCommandSpec = func(socketPath, session, windowID, windowToken, bridgeID string) (string, []string, error) {
		exe, err := helperExecutable()
		if err != nil {
			return "", nil, err
		}
		return exe, buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken, bridgeID), nil
	}
)

type windowContentSnapshot struct {
	Lines           []string `json:"lines"`
	TotalLines      int      `json:"totalLines"`
	Truncated       bool     `json:"truncated,omitempty"`
	Width           int      `json:"width"`
	Height          int      `json:"height"`
	CursorRow       int      `json:"cursorRow"`
	CursorCol       int      `json:"cursorCol"`
	AlternateScreen bool     `json:"alternateScreen,omitempty"`
	BracketedPaste  bool     `json:"bracketedPaste,omitempty"`
	WrittenBytes    int64    `json:"writtenBytes"`
}

func newWindowEnvToken() string {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return ""
	}
	return hex.EncodeToString(raw[:])
}

func (s *muxServer) windowIDForToken(token string) string {
	token = strings.TrimSpace(token)
	if token == "" {
		return ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, window := range s.windows {
		if !window.closed && window.envToken == token {
			return window.id
		}
	}
	return ""
}

func (s *muxServer) resolveRelativeWindowID(target string) (string, bool) {
	normalized := strings.ToLower(strings.TrimSpace(target))
	switch normalized {
	case "next", "previous", "prev", "last":
	default:
		return "", false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	open := make([]*muxWindow, 0, len(s.windows))
	activePos := -1
	for _, window := range s.windows {
		if window.closed {
			continue
		}
		if window.id == s.activeID {
			activePos = len(open)
		}
		open = append(open, window)
	}
	if len(open) == 0 {
		return "", true
	}
	switch normalized {
	case "next":
		if activePos < 0 {
			return open[0].id, true
		}
		return open[(activePos+1)%len(open)].id, true
	case "previous", "prev":
		if activePos < 0 {
			return open[len(open)-1].id, true
		}
		return open[(activePos-1+len(open))%len(open)].id, true
	case "last":
		if s.lastActiveID != "" {
			if last := s.windowByIDLocked(s.lastActiveID); last != nil && !last.closed {
				return last.id, true
			}
		}
		if activePos >= 0 {
			return open[activePos].id, true
		}
		return open[0].id, true
	}
	return "", false
}

func (s *muxServer) renameWindow(windowID, rawName string) (windowSnapshot, error) {
	name := strings.TrimSpace(safeDisplayText(rawName))
	if name == "" {
		return windowSnapshot{}, errors.New("window name is required")
	}
	if len(name) > maxTitleBytes {
		name = trimUTF8Prefix(name, maxTitleBytes)
	}
	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return windowSnapshot{}, fmt.Errorf("window %q not found", windowID)
	}
	window.name = name
	updated := s.snapshotLocked(window)
	snapshots := s.snapshotsLocked()
	s.mu.Unlock()

	s.broadcast(controlResponse{
		Type:    "window_updated",
		Session: s.session,
		Window:  ptrWindowSnapshot(updated),
	})
	s.broadcast(controlResponse{
		Type:    "window_list",
		Session: s.session,
		Windows: snapshots,
	})
	return updated, nil
}

func resolveWorktreePath(rawPath, fallbackCwd string, mustExist bool) (string, error) {
	if strings.TrimSpace(rawPath) == "" {
		return "", nil
	}
	if strings.ContainsRune(rawPath, 0) {
		return "", errors.New("worktree path contains NUL byte")
	}
	expanded, err := expandHomePath(rawPath)
	if err != nil {
		return "", err
	}
	if !filepath.IsAbs(expanded) {
		base := fallbackCwd
		if base == "" {
			base, _ = os.Getwd()
		}
		if base != "" {
			expanded = filepath.Join(base, expanded)
		}
	}
	cleaned := filepath.Clean(expanded)
	if mustExist && !directoryExists(cleaned) {
		return "", fmt.Errorf("working directory %q does not exist", cleaned)
	}
	return cleaned, nil
}

func (s *muxServer) setWindowWorktree(windowID, action, rawPath, sessionScope string) ([]string, windowSnapshot, string, uint64, uint64, error) {
	if strings.ContainsRune(rawPath, 0) {
		return nil, windowSnapshot{}, "", 0, 0, errors.New("worktree path contains NUL byte")
	}
	if len(rawPath) > maxWorktreePathBytes {
		return nil, windowSnapshot{}, "", 0, 0, errors.New("worktree path is too long")
	}
	isBlankPath := strings.TrimSpace(rawPath) == ""
	normalizedAction := strings.ToLower(strings.TrimSpace(action))
	switch normalizedAction {
	case "":
		if isBlankPath {
			normalizedAction = "clear"
		} else {
			normalizedAction = "add"
		}
	case "add", "replace", "remove", "clear":
	default:
		return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("invalid worktree action %q", action)
	}
	if normalizedAction != "clear" && isBlankPath {
		return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("worktree path is required for action %q", normalizedAction)
	}
	sessionScope = strings.TrimSpace(sessionScope)

	s.mu.Lock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("window %q not found", windowID)
	}
	windowCwd := window.cwd
	bridgeID := window.nativeAcpBridgeID
	needNativeSessionID := bridgeID != "" && sessionScope == "" && strings.TrimSpace(window.nativeAcpSessionID) == ""
	needTerminalSessionID := bridgeID == "" && strings.TrimSpace(window.agentSessionID) == ""
	s.mu.Unlock()

	resolvedPath := ""
	if normalizedAction != "clear" {
		var err error
		resolvedPath, err = resolveWorktreePath(rawPath, windowCwd, normalizedAction != "remove")
		if err != nil {
			return nil, windowSnapshot{}, "", 0, 0, err
		}
	}

	var scopedSessionID string
	hasSessionScope := sessionScope != "" && bridgeID != ""
	if hasSessionScope {
		var err error
		scopedSessionID, err = acpBridgeResolveSessionScope(context.Background(), bridgeID, sessionScope)
		if err != nil {
			return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("resolve ACP session scope: %w", err)
		}
	}

	var discoveredNativeSessionID string
	if needNativeSessionID {
		if info, err := acpBridgeStatusForMetadata(bridgeID); err == nil {
			discoveredNativeSessionID = strings.TrimSpace(info.SessionID)
		}
	} else if needTerminalSessionID {
		s.refreshProcessMetadata(windowID)
	}

	s.mu.Lock()
	window = s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		s.mu.Unlock()
		return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("window %q not found", windowID)
	}
	if hasSessionScope {
		if window.nativeAcpBridgeID != bridgeID {
			s.mu.Unlock()
			return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("window %q ACP bridge changed", windowID)
		}
		if scopedSessionID == "" {
			if window.nativeAcpSessionID != "" {
				s.mu.Unlock()
				return nil, windowSnapshot{}, "", 0, 0, fmt.Errorf("ACP session scope is not bound to the displayed session")
			}
		} else if window.nativeAcpSessionID != "" && window.nativeAcpSessionID != scopedSessionID {
			// Originating forked/parent session is not displayed on this
			// bridge window: update only that session's persisted metadata
			// (and any other live windows displaying that session).
			scopedKey, hasScopedKey := makeSessionMetadataKey(window.nativeAcpProviderID, scopedSessionID)
			updated := s.snapshotLocked(window)
			serverID := s.serverIDLocked()
			orderRevision := s.orderRevisionLocked()
			stateRevision := s.stateRevisionLocked()
			s.mu.Unlock()
			if !hasScopedKey {
				return nil, updated, serverID, orderRevision, stateRevision, nil
			}
			livePaths, rev, err := mutateSessionWorktrees(scopedKey, nil, normalizedAction, resolvedPath)
			if err != nil {
				return nil, windowSnapshot{}, "", 0, 0, err
			}
			_, _, _, _, _ = s.applySessionWorktrees(scopedKey, livePaths, rev, "")
			return livePaths, updated, serverID, orderRevision, stateRevision, nil
		} else if window.nativeAcpSessionID == "" {
			window.setNativeAcpSessionIDLocked(scopedSessionID)
		}
	} else if discoveredNativeSessionID != "" && window.nativeAcpBridgeID == bridgeID && window.nativeAcpSessionID == "" {
		window.setNativeAcpSessionIDLocked(discoveredNativeSessionID)
	}

	key, hasKey := window.windowSessionKeyLocked()
	if hasKey && key.isPersistable() {
		var seedPaths []string
		if window.worktreeOwnerKey == (sessionMetadataKey{}) && len(window.worktreePaths) > 0 {
			seedPaths = slices.Clone(window.worktreePaths)
		}
		s.mu.Unlock()

		livePaths, rev, err := mutateSessionWorktrees(key, seedPaths, normalizedAction, resolvedPath)
		if err != nil {
			return nil, windowSnapshot{}, "", 0, 0, err
		}
		updated, serverID, orderRevision, stateRevision, refreshErr := s.applySessionWorktrees(key, livePaths, rev, windowID)
		if refreshErr != nil {
			return nil, windowSnapshot{}, "", 0, 0, refreshErr
		}
		return slices.Clone(livePaths), updated, serverID, orderRevision, stateRevision, nil
	}

	// Unbound or profile-scoped (Hermes/OpenClaw) window: update in memory.
	if hasKey && window.worktreeOwnerKey != (sessionMetadataKey{}) && window.worktreeOwnerKey != key {
		window.worktreePaths = nil
	}
	window.worktreePaths = applyWindowWorktreeChange(window.worktreePaths, normalizedAction, resolvedPath)
	window.worktreeOwnerKey = key
	window.worktreeRev = 0
	reportedPaths := slices.Clone(window.worktreePaths)
	updated := s.snapshotLocked(window)
	snapshots := s.snapshotsLocked()
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.bumpStateRevisionLocked()
	s.broadcastLocked(controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        ptrWindowSnapshot(updated),
	})
	s.broadcastLocked(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	s.mu.Unlock()
	return reportedPaths, updated, serverID, orderRevision, stateRevision, nil
}

// applySessionWorktrees updates every live window bound to key whose cached
// revision is no newer than rev, broadcasting window_updated and window_list.
func (s *muxServer) applySessionWorktrees(
	key sessionMetadataKey,
	livePaths []string,
	rev uint64,
	targetWindowID string,
) (windowSnapshot, string, uint64, uint64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return windowSnapshot{}, "", 0, 0, errServerClosed
	}

	var updatedSnapshots []windowSnapshot
	for _, w := range s.windows {
		if w.closed {
			continue
		}
		wKey, ok := w.windowSessionKeyLocked()
		if !ok || wKey != key {
			continue
		}
		if w.worktreeOwnerKey == key && w.worktreeRev > rev {
			continue
		}
		w.worktreePaths = slices.Clone(livePaths)
		w.worktreeOwnerKey = key
		w.worktreeRev = rev
		w.lastBroadcast = time.Now()
		updatedSnapshots = append(updatedSnapshots, s.snapshotLocked(w))
	}

	var targetSnap windowSnapshot
	if targetWindowID != "" {
		target := s.windowByIDLocked(targetWindowID)
		if target == nil || target.closed {
			return windowSnapshot{}, "", 0, 0, fmt.Errorf("window %q not found", targetWindowID)
		}
		targetSnap = s.snapshotLocked(target)
	}
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	if len(updatedSnapshots) > 0 {
		stateRevision = s.bumpStateRevisionLocked()
		snapshots := s.snapshotsLocked()
		for i := range updatedSnapshots {
			s.broadcastLocked(controlResponse{
				Type:          "window_updated",
				Session:       s.session,
				ServerID:      serverID,
				OrderRevision: orderRevision,
				StateRevision: stateRevision,
				Window:        ptrWindowSnapshot(updatedSnapshots[i]),
			})
		}
		s.broadcastLocked(controlResponse{
			Type:          "window_list",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Windows:       snapshots,
		})
	}
	return targetSnap, serverID, orderRevision, stateRevision, nil
}

func (s *muxServer) readWindowContent(
	windowID string,
	maxLines int,
	includeScrollback bool,
) (windowSnapshot, *windowContentSnapshot, error) {
	if maxLines <= 0 {
		maxLines = orchestratorDefaultLines
	}
	if maxLines > orchestratorMaxReadLines {
		maxLines = orchestratorMaxReadLines
	}
	s.refreshProcessMetadata(windowID)
	s.mu.Lock()
	defer s.mu.Unlock()
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed {
		return windowSnapshot{}, nil, fmt.Errorf("window %q not found", windowID)
	}
	snap := s.snapshotLocked(window)
	if window.nativeAcpBridgeID != "" {
		return snap, nil, nil
	}
	screen := window.screenLocked()
	allLines := screen.PlainTextLines(includeScrollback)
	width, height := screen.Size()
	cursorRow, cursorCol := screen.CursorPosition()
	altScreen := screen.AlternateScreenActive()
	written := screen.Written()
	bracketedPaste := window.privateModes["2004"]

	// Trim trailing empty rows beyond the last non-empty row so screen dumps
	// stay concise while preserving internal blank lines.
	end := len(allLines)
	for end > 0 && allLines[end-1] == "" {
		end--
	}
	trimmed := allLines[:end]
	totalLines := len(trimmed)
	truncated := false
	if len(trimmed) > maxLines {
		trimmed = trimmed[len(trimmed)-maxLines:]
		truncated = true
	}
	copied := make([]string, len(trimmed))
	copy(copied, trimmed)
	content := &windowContentSnapshot{
		Lines:           copied,
		TotalLines:      totalLines,
		Truncated:       truncated,
		Width:           width,
		Height:          height,
		CursorRow:       cursorRow,
		CursorCol:       cursorCol,
		AlternateScreen: altScreen,
		BracketedPaste:  bracketedPaste,
		WrittenBytes:    written,
	}
	return snap, content, nil
}

// boundReadWindowControlResponse ensures the serialized control response fits
// within maxBytes (below controlMaxFrameBytes) even after JSON escaping of
// control characters and HTML-escaped runes such as '&', keeping the tail of
// the output and marking WindowContent.Truncated when trimmed.
func boundReadWindowControlResponse(resp controlResponse, maxBytes int) controlResponse {
	if resp.WindowContent == nil || maxBytes <= 0 {
		return resp
	}
	if data, err := json.Marshal(resp); err == nil && len(data) <= maxBytes {
		return resp
	}
	contentCopy := *resp.WindowContent
	resp.WindowContent = &contentCopy
	contentCopy.Truncated = true
	lines := contentCopy.Lines
	if len(lines) == 0 {
		return resp
	}
	// Binary search the longest tail suffix of lines whose full serialized
	// controlResponse fits within maxBytes.
	lo, hi := 0, len(lines)
	best := len(lines)
	for lo <= hi {
		mid := (lo + hi) / 2
		contentCopy.Lines = lines[mid:]
		data, err := json.Marshal(resp)
		if err == nil && len(data) <= maxBytes {
			best = mid
			hi = mid - 1
		} else {
			lo = mid + 1
		}
	}
	if best < len(lines) {
		kept := make([]string, len(lines)-best)
		copy(kept, lines[best:])
		contentCopy.Lines = kept
		return resp
	}
	// Even a single trailing line exceeded maxBytes; trim its UTF-8 suffix
	// until the full serialized control response fits.
	last := lines[len(lines)-1]
	lo, hi = 0, len(last)
	bestLen := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		contentCopy.Lines = []string{trimUTF8Suffix(last, mid)}
		data, err := json.Marshal(resp)
		if err == nil && len(data) <= maxBytes {
			bestLen = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	if bestLen > 0 {
		contentCopy.Lines = []string{trimUTF8Suffix(last, bestLen)}
	} else {
		contentCopy.Lines = nil
	}
	return resp
}

type orchestratorMcpPolicyFile struct {
	Enabled    bool   `json:"enabled"`
	Unverified bool   `json:"unverified,omitempty"`
	Revision   string `json:"revision,omitempty"`
}

// A failed revoke must survive a delayed reload of the old grant. Remember
// which file we distrusted so a subsequent successful write can recover.
type orchestratorMcpDeny struct {
	Revision string `json:"revision,omitempty"`
	Known    bool   `json:"known"`
	// Local only. Out-of-order failure notices cannot replace one another.
	other []string
}

func orchestratorPolicyDirForSocket(socketPath string) (string, error) {
	if trimmed := strings.TrimSpace(socketPath); trimmed != "" {
		return filepath.Dir(trimmed), nil
	}
	return runtimeDirectory()
}

func loadOrchestratorMcpPolicy(dir string) (orchestratorMcpPolicyFile, error) {
	var policy orchestratorMcpPolicyFile
	if strings.TrimSpace(dir) == "" {
		return policy, errors.New("missing policy directory")
	}
	data, err := os.ReadFile(filepath.Join(dir, orchestratorMcpPolicyFileName))
	if err != nil {
		return policy, err
	}
	// Older files have only "enabled". Its absence or null is not an
	// explicit choice, and an unreadable value must never grant access.
	var saved struct {
		Enabled    *bool  `json:"enabled"`
		Unverified bool   `json:"unverified"`
		Revision   string `json:"revision"`
	}
	if json.Unmarshal(data, &saved) != nil || saved.Enabled == nil || (saved.Unverified && *saved.Enabled) {
		return policy, errOrchestratorUnverified
	}
	return orchestratorMcpPolicyFile{Enabled: *saved.Enabled, Unverified: saved.Unverified, Revision: saved.Revision}, nil
}

func readOrchestratorMcpPolicy(dir string) (enabled bool, exists bool) {
	policy, err := loadOrchestratorMcpPolicy(dir)
	return err == nil && policy.Enabled, err == nil
}

func denyOrchestratorMcp(dir string) *orchestratorMcpDeny {
	policy, err := loadOrchestratorMcpPolicy(dir)
	return &orchestratorMcpDeny{
		Revision: policy.Revision,
		// A malformed file has no usable grant. A later valid versioned
		// write is distinguishable from it. An I/O error is ambiguous.
		Known: err == nil || errors.Is(err, os.ErrNotExist) || errors.Is(err, errOrchestratorUnverified),
	}
}

// An unreadable previous policy gives us no way to prove that a grant is
// fresh. Only an explicit direct update can clear that failed revoke.
func (deny *orchestratorMcpDeny) blocks(policy orchestratorMcpPolicyFile) bool {
	return deny != nil && (!deny.Known || policy.Revision == "" ||
		policy.Revision == deny.Revision || slices.Contains(deny.other, policy.Revision))
}

// Combine under the peer lock, never by sampling the file before taking it.
// Readers keep immutable snapshots. In the exceptional case of many distinct
// failures without a direct write, require a verified direct update.
func (deny *orchestratorMcpDeny) including(next *orchestratorMcpDeny) *orchestratorMcpDeny {
	if deny == nil || (next != nil && !next.Known) {
		return next
	}
	if next == nil || !deny.Known || next.Revision == "" || next.Revision == deny.Revision ||
		slices.Contains(deny.other, next.Revision) {
		return deny
	}
	if len(deny.other) >= 63 {
		return &orchestratorMcpDeny{}
	}
	combined := *deny
	combined.other = append(slices.Clone(deny.other), next.Revision)
	return &combined
}

func writeOrchestratorMcpPolicy(dir string, enabled bool) error {
	return persistOrchestratorPolicy(dir, enabled, false)
}

func persistOrchestratorPolicy(dir string, enabled, unverified bool) error {
	if strings.TrimSpace(dir) == "" {
		return errors.New("missing policy directory")
	}
	// A successful re-enable can have exactly the same value as the grant
	// still on disk after a failed revoke. Older readers ignore revision.
	data, err := json.Marshal(orchestratorMcpPolicyFile{Enabled: enabled && !unverified, Unverified: unverified, Revision: rand.Text()})
	if err != nil {
		return err
	}
	_, err = writeAgentLaunchFile(dir, orchestratorMcpPolicyFileName, string(data)+"\n")
	return err
}

func isOrchestratorMcpEnabledForSocket(socket string, env []string) bool {
	return orchestratorAccessForSocket(socket, env) == nil
}

func orchestratorAccessForSocket(socket string, env []string) error {
	if !orchestratorMcpEnabled(env) {
		return errOrchestratorSessionOff
	}
	return checkOrchestratorPolicy(socket, nil, true)
}

func checkOrchestratorPolicy(socket string, deny *orchestratorMcpDeny, allowMissing bool) error {
	dir, err := orchestratorPolicyDirForSocket(socket)
	if err != nil {
		return errOrchestratorUnverified
	}
	policy, err := loadOrchestratorMcpPolicy(dir)
	// Standalone CLI workspaces without any configured policy retain their
	// legacy default. Never apply that default to a damaged or unreadable file.
	if allowMissing && deny == nil && errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil || policy.Unverified {
		return errOrchestratorUnverified
	}
	if !policy.Enabled {
		// Legacy helpers wrote the same boolean for an explicit opt-out
		// and a fallback revoke after a failed preference check.
		if policy.Revision == "" {
			return errOrchestratorUnavailable
		}
		return errOrchestratorOff
	}
	if deny.blocks(policy) {
		return errOrchestratorUnverified
	}
	return nil
}

func trimUTF8Prefix(value string, maxBytes int) string {
	if maxBytes <= 0 || len(value) <= maxBytes {
		if maxBytes <= 0 {
			return ""
		}
		return value
	}
	end := maxBytes
	for end > 0 && !utf8.RuneStart(value[end]) {
		end--
	}
	return value[:end]
}

func trimUTF8Suffix(value string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(value) <= maxBytes {
		return value
	}
	start := len(value) - maxBytes
	for start < len(value) && !utf8.RuneStart(value[start]) {
		start++
	}
	return value[start:]
}

func envLookupValue(env []string, key string) (string, bool) {
	for i := len(env) - 1; i >= 0; i-- {
		entryKey, entryVal, ok := strings.Cut(env[i], "=")
		if ok && entryKey == key {
			return entryVal, true
		}
	}
	return "", false
}

// orchestratorMcpEnabled reports whether automatic injection of the MonkeyMux
// orchestrator MCP server is enabled. Setting MONKEYMUX_ORCHESTRATOR_MCP=0
// (or false/off/no) disables auto-injection while leaving explicit `monkeymux
// mcp` invocations working.
func orchestratorMcpEnabled(env []string) bool {
	value, ok := envLookupValue(env, orchestratorMcpEnableEnvVar)
	if !ok {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "0", "false", "off", "no":
		return false
	default:
		return true
	}
}

func parseOrchestratorMcpFlag(raw string) (*bool, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" {
		return nil, nil
	}
	switch trimmed {
	case "on", "1", "true", "yes":
		v := true
		return &v, nil
	case "off", "0", "false", "no", "unverified":
		v := false
		return &v, nil
	default:
		return nil, fmt.Errorf("invalid --orchestrator-mcp value %q (expected on or off)", raw)
	}
}

func orchestratorMcpFlagValue(enabled, unverified bool) string {
	if unverified {
		return "unverified"
	}
	if enabled {
		return "on"
	}
	return "off"
}

func buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken, bridgeID string) []string {
	args := []string{orchestratorMcpSubcommand}
	if socketPath = strings.TrimSpace(socketPath); socketPath != "" {
		args = append(args, "--socket", socketPath)
	}
	if session = strings.TrimSpace(session); session != "" {
		args = append(args, "--workspace", session)
	}
	if windowID = strings.TrimSpace(windowID); windowID != "" {
		args = append(args, "--window", windowID)
	}
	if windowToken = strings.TrimSpace(windowToken); windowToken != "" {
		args = append(args, "--window-token", windowToken)
	}
	if bridgeID = strings.TrimSpace(bridgeID); bridgeID != "" {
		args = append(args, "--bridge-id", bridgeID)
	}
	return args
}

// orchestratorMcpArgsFromEnv returns the `monkeymux mcp ...` arguments for an
// agent launching inside a MonkeyMux window. Returns ok=false when outside a
// MonkeyMux workspace, when disabled via MONKEYMUX_ORCHESTRATOR_MCP=0, or when
// disabled in the host's runtime policy file.
func orchestratorMcpArgsFromEnv(env []string) ([]string, bool) {
	socketPath, _ := envLookupValue(env, orchestratorSocketEnvVar)
	session, _ := envLookupValue(env, orchestratorWorkspaceEnvVar)
	windowID, _ := envLookupValue(env, orchestratorWindowIDEnvVar)
	windowToken, _ := envLookupValue(env, orchestratorWindowTokenEnvVar)
	socketPath = strings.TrimSpace(socketPath)
	session = strings.TrimSpace(session)
	windowID = strings.TrimSpace(windowID)
	windowToken = strings.TrimSpace(windowToken)
	if socketPath == "" && session == "" {
		return nil, false
	}
	if !isOrchestratorMcpEnabledForSocket(socketPath, env) {
		return nil, false
	}
	return buildOrchestratorMcpArgs(socketPath, session, windowID, windowToken, ""), true
}

func isOrchestratorMcpCommand(command string) bool {
	command = strings.TrimSpace(command)
	if command == "" {
		return false
	}
	base := strings.ToLower(filepath.Base(command))
	if base == "monkeymux" || base == "monkeymux.exe" {
		return true
	}
	self, err := helperExecutable()
	if err != nil || self == "" {
		return false
	}
	if filepath.Clean(command) == filepath.Clean(self) {
		return true
	}
	cmdInfo, cmdErr := os.Stat(command)
	selfInfo, selfErr := os.Stat(self)
	if cmdErr == nil && selfErr == nil && os.SameFile(cmdInfo, selfInfo) {
		return true
	}
	return false
}

// isOrchestratorMcpServer reports whether an ACP mcpServers entry is
// MonkeyMux's built-in orchestrator MCP server, which the MCP UI proxy leaves
// untouched. It verifies name, transport, executable, and subcommand so
// unrelated user stdio servers whose first argument happens to be "mcp" still
// receive UI proxying.
func isOrchestratorMcpServer(fields map[string]json.RawMessage) bool {
	if rawType, ok := fields["type"]; ok {
		var serverType string
		if json.Unmarshal(rawType, &serverType) == nil && serverType != "" && serverType != "stdio" {
			return false
		}
	}
	var name string
	if json.Unmarshal(fields["name"], &name) != nil || !strings.EqualFold(strings.TrimSpace(name), orchestratorMcpServerName) {
		return false
	}
	var command string
	if json.Unmarshal(fields["command"], &command) != nil || !isOrchestratorMcpCommand(command) {
		return false
	}
	var args []string
	if json.Unmarshal(fields["args"], &args) != nil || len(args) == 0 {
		return false
	}
	return args[0] == orchestratorMcpSubcommand || args[0] == orchestratorMcpAliasSubcommand
}

func quoteTOMLBasicString(value string) string {
	escaped := strings.NewReplacer(
		"\\", "\\\\",
		"\"", "\\\"",
		"\n", "\\n",
		"\r", "\\r",
		"\t", "\\t",
		"\b", "\\b",
		"\f", "\\f",
	).Replace(value)
	return `"` + escaped + `"`
}

// codexOrchestratorMcpConfig builds a Codex `-c` TOML override that registers
// the MonkeyMux orchestrator MCP server for this launch without modifying
// ~/.codex/config.toml.
func codexOrchestratorMcpConfig(command string, args []string) string {
	quotedArgs := make([]string, len(args))
	for i, arg := range args {
		quotedArgs[i] = quoteTOMLBasicString(arg)
	}
	return "mcp_servers." + orchestratorMcpServerName + "={command=" +
		quoteTOMLBasicString(command) + ",args=[" + strings.Join(quotedArgs, ",") + "]}"
}

// withOpenCodeOrchestratorMcpEnv merges the MonkeyMux orchestrator MCP server
// into OPENCODE_CONFIG_CONTENT (accepted by both OpenCode V1 and V2) while
// preserving any existing user config and leaving an explicit user entry named
// "monkeymux" untouched. The boolean reports whether we added our server.
func withOpenCodeOrchestratorMcpEnv(env []string, command string, args []string) ([]string, bool, error) {
	config := map[string]json.RawMessage{}
	if existing, ok := envLookupValue(env, "OPENCODE_CONFIG_CONTENT"); ok && strings.TrimSpace(existing) != "" {
		if err := json.Unmarshal(normalizeOpenCodeJSONC([]byte(existing)), &config); err != nil || config == nil {
			return nil, false, fmt.Errorf("invalid OPENCODE_CONFIG_CONTENT")
		}
	}
	mcpMap := map[string]json.RawMessage{}
	if rawMcp, ok := config["mcp"]; ok && len(bytes.TrimSpace(rawMcp)) > 0 && string(bytes.TrimSpace(rawMcp)) != "null" {
		if err := json.Unmarshal(rawMcp, &mcpMap); err != nil || mcpMap == nil {
			return nil, false, fmt.Errorf("invalid OpenCode mcp config")
		}
	}
	if _, exists := mcpMap[orchestratorMcpServerName]; exists {
		return env, false, nil
	}
	fullCommand := make([]string, 0, 1+len(args))
	fullCommand = append(fullCommand, command)
	fullCommand = append(fullCommand, args...)
	entry, err := json.Marshal(map[string]any{
		"type":    "local",
		"command": fullCommand,
		"enabled": true,
	})
	if err != nil {
		return nil, false, err
	}
	// If the caller already used OpenCode V2's nested mcp.servers object, add
	// into it; otherwise add directly under mcp (which V1 reads and V2
	// automatically normalizes into mcp.servers).
	if rawServers, hasServers := mcpMap["servers"]; hasServers {
		serversMap := map[string]json.RawMessage{}
		if err := json.Unmarshal(rawServers, &serversMap); err != nil || serversMap == nil {
			return env, false, nil
		}
		if _, exists := serversMap[orchestratorMcpServerName]; exists {
			return env, false, nil
		}
		serversMap[orchestratorMcpServerName] = entry
		mcpMap["servers"], err = json.Marshal(serversMap)
		if err != nil {
			return nil, false, err
		}
	} else {
		mcpMap[orchestratorMcpServerName] = entry
	}
	config["mcp"], err = json.Marshal(mcpMap)
	if err != nil {
		return nil, false, err
	}
	encoded, err := json.Marshal(config)
	if err != nil {
		return nil, false, err
	}
	return withAgentLaunchEnvironment(env, "OPENCODE_CONFIG_CONTENT", string(encoded)), true, nil
}

func (ctx *agentLaunchContext) claudeOrchestratorMcpConfigPath() (string, bool, error) {
	mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand()
	if !ok {
		return "", false, nil
	}
	mcpPath, err := ctx.writeHashedJSON("monkeymux-claude-mcp", map[string]any{
		"mcpServers": map[string]any{
			orchestratorMcpServerName: map[string]any{
				"type":    "stdio",
				"command": mcpCmd,
				"args":    mcpArgs,
			},
		},
	})
	if err != nil {
		return "", false, err
	}
	return mcpPath, true, nil
}

func (ctx *agentLaunchContext) copilotOrchestratorMcpArgs() ([]string, bool, error) {
	mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand()
	if !ok {
		return nil, false, nil
	}
	mcpPath, err := ctx.writeHashedJSON("monkeymux-copilot-mcp", map[string]any{
		"mcpServers": map[string]any{
			orchestratorMcpServerName: map[string]any{
				"type":    "local",
				"command": mcpCmd,
				"args":    mcpArgs,
				"tools":   []string{"*"},
			},
		},
	})
	if err != nil {
		return nil, false, err
	}
	return []string{"--additional-mcp-config", "@" + mcpPath}, true, nil
}

func (ctx *agentLaunchContext) codexOrchestratorMcpArgs() ([]string, bool) {
	mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand()
	if !ok {
		return nil, false
	}
	return []string{"-c", codexOrchestratorMcpConfig(mcpCmd, mcpArgs)}, true
}

func (ctx *agentLaunchContext) cursorLaunchPluginPayload(bundle customInstructionsBundle) (plugin string, payload []byte, ruleContent string, err error) {
	mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand()
	if ok {
		payload, err = json.Marshal(map[string]any{
			"mcpServers": map[string]any{
				orchestratorMcpServerName: map[string]any{
					"command": mcpCmd,
					"args":    mcpArgs,
				},
			},
		})
		if err != nil {
			return "", nil, "", err
		}
		bundle = bundle.withTerminalTaskStatus(ctx.env)
	}
	ruleContent = cursorCustomInstructionsRuleContent(bundle)
	if payload == nil && ruleContent == "" {
		return "monkeymux-cursor-plugin", nil, "", nil
	}
	h := sha256.New()
	if payload != nil {
		_, _ = h.Write(payload)
	}
	if ruleContent != "" {
		_, _ = h.Write([]byte("\x00rules\x00"))
		_, _ = h.Write([]byte(ruleContent))
	}
	digest := h.Sum(nil)
	return fmt.Sprintf("monkeymux-cursor-plugin-%x", digest[:8]), payload, ruleContent, nil
}

// prepareWindowsOrchestratorMcpLaunch injects portable launch options on
// Windows (where Unix identity hook scripts are not used).
func prepareWindowsOrchestratorMcpLaunch(
	tool string,
	args []string,
	env []string,
	executable string,
) ([]string, []string, bool) {
	return prepareWindowsAgentLaunch(tool, args, env, executable, "")
}

// prepareWindowsAgentLaunch injects portable orchestrator MCP and MonkeyMux
// custom instructions for wrapped agent launches on Windows, sharing the
// per-tool config builders with Unix.
func prepareWindowsAgentLaunch(
	tool string,
	args []string,
	env []string,
	executable string,
	cwd string,
) ([]string, []string, bool) {
	ctx := &agentLaunchContext{
		tool:       tool,
		executable: executable,
		args:       args,
		cwd:        cwd,
		env:        env,
	}
	bundle := ctx.customInstructions()
	_, _, hasMcp := ctx.orchestratorMcpCommand()
	if !hasMcp && !bundle.HasInstructions() {
		return args, env, false
	}
	switch tool {
	case "claude":
		var mcpPath string
		if hasMcp {
			if p, ok, err := ctx.claudeOrchestratorMcpConfigPath(); err == nil && ok {
				mcpPath = p
				bundle = bundle.withTerminalTaskStatus(env)
			}
		}
		instArgs := claudeCustomInstructionsArgsForOS(bundle, args, "windows")
		if mcpPath == "" && len(instArgs) == 0 {
			return args, env, false
		}
		if mcpPath != "" && len(instArgs) > 0 {
			// Placing --append-system-prompt after --mcp-config terminates
			// Commander's variadic --mcp-config before any trailing prompt.
			prefix := append([]string{"--mcp-config", mcpPath}, instArgs...)
			return append(prefix, args...), env, true
		}
		if len(instArgs) > 0 {
			return append(instArgs, args...), env, true
		}
		// Commander's --mcp-config option is variadic: terminate it before a
		// leading positional prompt without injecting unrelated --settings.
		if len(args) == 0 || strings.HasPrefix(args[0], "-") {
			return append([]string{"--mcp-config", mcpPath}, args...), env, true
		}
		hasFlag := slices.ContainsFunc(args, func(arg string) bool { return strings.HasPrefix(arg, "-") })
		if !hasFlag {
			return append([]string{"--mcp-config", mcpPath, "--"}, args...), env, true
		}
		if sep := slices.Index(args, "--"); sep >= 0 {
			out := make([]string, 0, len(args)+2)
			out = append(out, args[:sep]...)
			out = append(out, "--mcp-config", mcpPath)
			out = append(out, args[sep:]...)
			return out, env, true
		}
		return append(append([]string(nil), args...), "--mcp-config", mcpPath), env, true
	case "copilot":
		var prefix []string
		if hasMcp {
			if mcpArgs, ok, err := ctx.copilotOrchestratorMcpArgs(); err == nil && ok {
				prefix = append(prefix, mcpArgs...)
				bundle = bundle.withTerminalTaskStatus(env)
			}
		}
		nextEnv := env
		envChanged := false
		if bundle.HasInstructions() {
			if directory, err := ctx.runtimeDir(); err == nil {
				if merged, err := withCopilotCustomInstructionsEnv(nextEnv, directory, bundle); err == nil {
					nextEnv = merged
					envChanged = true
				}
			}
		}
		if len(prefix) == 0 && !envChanged {
			return args, env, false
		}
		return append(prefix, args...), nextEnv, true
	case "codex":
		var prefix []string
		if hasMcp {
			if mcpArgs, ok := ctx.codexOrchestratorMcpArgs(); ok {
				prefix = append(prefix, mcpArgs...)
				bundle = bundle.withTerminalTaskStatus(env)
			}
		}
		if instArgs := codexCustomInstructionsArgsForOS(bundle, args, env, ctx.effectiveCwd(), "windows"); len(instArgs) > 0 {
			prefix = append(prefix, instArgs...)
		}
		if len(prefix) == 0 {
			return args, env, false
		}
		return append(prefix, args...), env, true
	case "opencode":
		nextEnv := env
		changed := false
		if mcpCmd, mcpArgs, ok := ctx.orchestratorMcpCommand(); ok {
			if merged, added, err := withOpenCodeOrchestratorMcpEnv(nextEnv, mcpCmd, mcpArgs); err == nil && added {
				bundle = bundle.withTerminalTaskStatus(env)
				nextEnv = merged
				changed = true
			}
		}
		if bundle.HasInstructions() {
			if directory, err := ctx.runtimeDir(); err == nil {
				if merged, err := withOpenCodeCustomInstructionsEnv(nextEnv, directory, bundle); err == nil {
					nextEnv = merged
					changed = true
				}
			}
		}
		if !changed {
			return args, env, false
		}
		return args, nextEnv, true
	case "cursor-agent":
		directory, err := ctx.runtimeDir()
		if err != nil {
			return args, env, false
		}
		plugin, mcpPayload, ruleContent, err := ctx.cursorLaunchPluginPayload(bundle)
		if err != nil || (mcpPayload == nil && ruleContent == "") {
			return args, env, false
		}
		if _, err := ctx.writeJSON(filepath.Join(plugin, ".cursor-plugin", "plugin.json"), map[string]string{"name": "monkeymux-identity", "version": "1.0.0"}); err != nil {
			return args, env, false
		}
		if mcpPayload != nil {
			if _, err := writeAgentLaunchFile(directory, filepath.Join(plugin, ".mcp.json"), string(mcpPayload)+"\n"); err != nil {
				return args, env, false
			}
		}
		if ruleContent != "" {
			if _, err := writeAgentLaunchFile(directory, filepath.Join(plugin, "rules", "monkeymux.mdc"), ruleContent); err != nil {
				return args, env, false
			}
		}
		return append([]string{"--plugin-dir", filepath.Join(directory, plugin)}, args...), env, true
	default:
		return args, env, false
	}
}

// --- Key sequence parser for send_keys ---

func parseOrchestratorKeySequence(keys []string) ([][]byte, error) {
	if len(keys) == 0 {
		return nil, errors.New("keys must contain at least one entry")
	}
	if len(keys) > 128 {
		return nil, errors.New("too many keys in one send_keys call (max 128)")
	}
	result := make([][]byte, 0, len(keys))
	for _, raw := range keys {
		if raw == "" {
			continue
		}
		encoded, err := parseSingleOrchestratorKey(raw)
		if err != nil {
			return nil, err
		}
		result = append(result, encoded)
	}
	if len(result) == 0 {
		return nil, errors.New("keys must contain at least one non-empty entry")
	}
	return result, nil
}

func parseSingleOrchestratorKey(key string) ([]byte, error) {
	lower := strings.ToLower(strings.TrimSpace(key))
	switch lower {
	case "enter", "return", "cr":
		return []byte{'\r'}, nil
	case "newline", "lf":
		return []byte{'\n'}, nil
	case "tab":
		return []byte{'\t'}, nil
	case "shift+tab", "shift-tab", "backtab", "btab":
		return []byte("\x1b[Z"), nil
	case "escape", "esc":
		return []byte{0x1b}, nil
	case "backspace", "bspace", "bs":
		return []byte{0x7f}, nil
	case "space":
		return []byte{' '}, nil
	case "up":
		return []byte("\x1b[A"), nil
	case "down":
		return []byte("\x1b[B"), nil
	case "right":
		return []byte("\x1b[C"), nil
	case "left":
		return []byte("\x1b[D"), nil
	case "home":
		return []byte("\x1b[H"), nil
	case "end":
		return []byte("\x1b[F"), nil
	case "insert", "ins":
		return []byte("\x1b[2~"), nil
	case "delete", "del":
		return []byte("\x1b[3~"), nil
	case "pageup", "pgup", "page_up":
		return []byte("\x1b[5~"), nil
	case "pagedown", "pgdn", "page_down":
		return []byte("\x1b[6~"), nil
	case "f1":
		return []byte("\x1bOP"), nil
	case "f2":
		return []byte("\x1bOQ"), nil
	case "f3":
		return []byte("\x1bOR"), nil
	case "f4":
		return []byte("\x1bOS"), nil
	case "f5":
		return []byte("\x1b[15~"), nil
	case "f6":
		return []byte("\x1b[17~"), nil
	case "f7":
		return []byte("\x1b[18~"), nil
	case "f8":
		return []byte("\x1b[19~"), nil
	case "f9":
		return []byte("\x1b[20~"), nil
	case "f10":
		return []byte("\x1b[21~"), nil
	case "f11":
		return []byte("\x1b[23~"), nil
	case "f12":
		return []byte("\x1b[24~"), nil
	}

	if rest, ok := cutKeyModifierPrefix(lower, "ctrl+", "ctrl-"); ok {
		return parseCtrlKey(rest)
	}
	// The short prefixes also start ordinary text, such as "c-style".
	if rest, ok := strings.CutPrefix(lower, "c-"); ok {
		if chord, err := parseCtrlKey(rest); err == nil {
			return chord, nil
		}
		return []byte(key), nil
	}
	rest, isAlt := cutKeyModifierPrefix(key, "Alt+", "alt+", "ALT+", "Alt-", "alt-", "ALT-")
	if !isAlt {
		if rest, short := cutKeyModifierPrefix(key, "M-", "m-"); short {
			inner, err := parseSingleOrchestratorKey(rest)
			if err != nil || string(inner) == rest && utf8.RuneCountInString(rest) != 1 {
				return []byte(key), nil
			}
			return append([]byte{0x1b}, inner...), nil
		}
	}
	if isAlt {
		if rest == "" {
			return nil, fmt.Errorf("invalid Alt key %q", key)
		}
		if len(rest) == 1 {
			return []byte{0x1b, rest[0]}, nil
		}
		inner, err := parseSingleOrchestratorKey(rest)
		if err != nil {
			return nil, err
		}
		return append([]byte{0x1b}, inner...), nil
	}
	return []byte(key), nil
}

func cutKeyModifierPrefix(value string, prefixes ...string) (string, bool) {
	for _, prefix := range prefixes {
		if rest, ok := strings.CutPrefix(value, prefix); ok {
			return rest, true
		}
	}
	return "", false
}

func parseCtrlKey(rest string) ([]byte, error) {
	switch rest {
	case "space", "@":
		return []byte{0x00}, nil
	case "[":
		return []byte{0x1b}, nil
	case `\`:
		return []byte{0x1c}, nil
	case "]":
		return []byte{0x1d}, nil
	case "^":
		return []byte{0x1e}, nil
	case "_":
		return []byte{0x1f}, nil
	case "?":
		return []byte{0x7f}, nil
	}
	if len(rest) == 1 {
		c := rest[0]
		if c >= 'a' && c <= 'z' {
			return []byte{c - 'a' + 1}, nil
		}
	}
	return nil, fmt.Errorf("unsupported control key %q", "Ctrl+"+rest)
}

// --- Stdio MCP server for `monkeymux mcp` ---

type orchestratorMcpTool struct {
	Name        string          `json:"name"`
	Title       string          `json:"title"`
	Description string          `json:"description"`
	InputSchema map[string]any  `json:"inputSchema"`
	Annotations map[string]bool `json:"annotations,omitempty"`
}

type orchestratorToolOutcome struct {
	Text    string
	IsError bool
}

const orchestratorDelegationGuidance = agentDelegationGuidance +
	" For delegated work, open a separate MonkeyMux window or workspace only as a last resort or when the user explicitly requests one."

const orchestratorNewSessionGuidance = "A request for a “new session” is an explicit request for a new window. " +
	"Use `create_window` with `agent` in the current workspace. " +
	"Omit `workspace`, `create_workspace`, `resume_session` and `continue_last` to start a fresh agent session. "

const orchestratorMcpInstructions = "A MonkeyMux workspace holds terminal and native chat windows. An agent session is a conversation in a window. " +
	orchestratorNewSessionGuidance + "Use `create_workspace` only for a separate group of windows. " +
	orchestratorDelegationGuidance + " " +
	"Use report_task_status when your task changes phase. Only settle as your final tool call after verifying all work is complete, merged, and needs no user action. " +
	"Use `monkeymux` to inspect workspaces and windows, see live agent progress " +
	"(working, blocked on permission/input, done, error, or idle), launch coding agents or shells in terminal or " +
	"native ACP chat windows, resume recent agent sessions, switch/rename/resize/close windows, configure ACP " +
	"models and modes, read terminal screens or native ACP transcripts (incrementally with `cursor`/`since_cursor` " +
	"or filtered with `pattern`), inject prompts or keys, broadcast prompts across windows, wait or register async " +
	"watches (`watch_windows`) for native ACP wakeups, report an active git worktree with `set_worktree` so " +
	"MonkeySSH shows working-tree diffs from that directory instead of the window's starting cwd, and alert the " +
	"user's devices with `notify_user`. " +
	"New windows persist in the user's workspace. When opening one, use `create_window` with " +
	"`kind: \"acp\"` for structured chat, model/mode control, and deterministic prompt delivery with supported " +
	"agents. Use `kind: \"terminal\"` for TUI sessions or shell commands. " +
	"Pending permission and elicitation prompts on native ACP windows are human-only: inspect them in `read_window` " +
	"and alert the user with `notify_user` if needed. " +
	"By default tools target the current MonkeyMux workspace (omit `workspace`), and `create_window` opens new windows " +
	"in the background (`background: true`) so you do not disrupt the user's active view unless you set `background: false` " +
	"or call `select_window`. Call `list_windows` first to orient yourself and see which window is yours (`isSelf: true`). " +
	"After creating a pull request or issue, immediately call `report_artifact` with its canonical HTTPS URL, title, " +
	"repository, number, and current status (`draft` or `open`). Report the same URL again when you observe a status " +
	"change (`draft`, `open`, `merged`, or `closed`). Also call `report_artifact` with `kind: \"file\"` and `path` " +
	"for durable local files you create specifically for the user to inspect (such as specs, plans, reports, or " +
	"generated images), not routine source edits. " +
	linkedArtifactOrderingGuidance + " " +
	"Do not report incidental links, repeat unchanged reports, or poll " +
	"solely to refresh artifacts. Call `remove_artifact` if you reported an artifact in error."

func orchestratorObjectSchema(required []string, properties map[string]any) map[string]any {
	if required == nil {
		required = []string{}
	}
	return map[string]any{
		"type":                 "object",
		"properties":           properties,
		"required":             required,
		"additionalProperties": false,
	}
}

// Each tool declares an object schema, including an empty properties map
// for tools with no arguments. A nil result means the tool is unknown.
func orchestratorToolProperties(name string) map[string]any {
	for _, tool := range orchestratorMcpTools {
		if tool.Name == name {
			return tool.InputSchema["properties"].(map[string]any)
		}
	}
	return nil
}

var orchestratorWorkspaceParamSchema = map[string]any{
	"type":        "string",
	"description": "Optional MonkeyMux workspace name. Omit to target the current workspace (or the sole running workspace).",
}

var orchestratorWindowParamSchema = map[string]any{
	"type": "string",
	"description": "Target window: a window ID (e.g. \"@2\"), numeric index (e.g. \"1\"), window name, " +
		"unique title/agent match, \"active\", or \"self\".",
}

var orchestratorMcpTools = []orchestratorMcpTool{
	{
		Name:  "report_task_status",
		Title: "Report this conversation's task status",
		Description: "Share your own taskStatus in the window list. Use in_progress while working, watching while monitoring checks, review or merge, and needs_input when the user must act. " +
			"Use settled only as your last tool call when the entire assignment is complete, you verified the merge landed, and neither you nor the user has any follow-up. " +
			"An idle turn, open PR or queued merge never qualifies. Inbox view folds settled windows. Eligible windows close after three days unless work resumes.",
		InputSchema: orchestratorObjectSchema([]string{"status"}, map[string]any{
			"status":       map[string]any{"type": "string", "enum": []string{"in_progress", "watching", "needs_input", "settled"}},
			"complete":     map[string]any{"type": "boolean", "description": "Required true for settled. All requested work and verification are complete."},
			"merged":       map[string]any{"type": "boolean", "description": "Required true for settled. You verified all required changes are merged."},
			"no_follow_up": map[string]any{"type": "boolean", "description": "Required true for settled. No action, decision, review or monitoring remains for anyone."},
		}),
	},
	{
		Name:        "list_workspaces",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "List MonkeyMux workspaces",
		Description: "List all running MonkeyMux workspaces on this machine with their window counts, " +
			"attached clients, active window, and which workspace is current.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"include_agents": map[string]any{
				"type":        "boolean",
				"description": "Also include which supported coding agent CLIs are installed on this machine.",
			},
		}),
	},
	{
		Name:  "create_workspace",
		Title: "Create a MonkeyMux workspace",
		Description: "Create a separate, detached group of windows only when the user wants a new workspace. " +
			"Optionally launch an agent or command in its first window. " +
			"For a new session with an agent, use `create_window` in the current workspace. " + orchestratorDelegationGuidance,
		InputSchema: orchestratorObjectSchema([]string{"workspace"}, map[string]any{
			"workspace": map[string]any{
				"type":        "string",
				"description": "Name for the new MonkeyMux workspace.",
			},
			"name": map[string]any{
				"type":        "string",
				"description": "Optional label for the initial window.",
			},
			"cwd": map[string]any{
				"type":        "string",
				"description": "Optional starting working directory (absolute, ~-prefixed, or relative to your current window's directory).",
			},
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional coding agent to launch in the initial window (e.g. \"claude\", \"codex\", \"copilot\", \"opencode\", \"antigravity\", \"cursor-agent\", \"pi\", \"hermes\", \"openclaw\", \"grok\", \"muse\").",
			},
			"agent_args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional extra CLI arguments passed when launching `agent`.",
			},
			"yolo": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, enable or disable auto-approve permissions. Omit to inherit from your current session. Cannot be combined with `read_only: true`.",
			},
			"read_only": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, restrict the window to read-only permissions (disables auto-approve, applies read-only CLI flags when supported, and defaults `orchestrator_mcp` to false). Omit to inherit from your current session. Cannot be combined with `yolo: true`.",
			},
			"resume_session": map[string]any{
				"type":        "string",
				"description": "Optional prior agent session ID (from `list_recent_sessions`) to resume when launching `agent`.",
			},
			"continue_last": map[string]any{
				"type":        "boolean",
				"description": "Resume the agent's most recent conversation in `cwd` (mutually exclusive with `resume_session`).",
			},
			"command": map[string]any{
				"type":        "string",
				"description": "Optional shell command to run in the initial window (mutually exclusive with `agent` and `args`).",
			},
			"args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional direct executable argv to run in the initial window (mutually exclusive with `agent` and `command`).",
			},
			"env": map[string]any{
				"type":                 "object",
				"additionalProperties": map[string]any{"type": "string"},
				"description":          "Optional environment variables to set in the initial window.",
			},
			"cols": map[string]any{
				"type":        "integer",
				"minimum":     40,
				"maximum":     400,
				"description": "Initial detached terminal width in columns (default 140).",
			},
			"rows": map[string]any{
				"type":        "integer",
				"minimum":     12,
				"maximum":     200,
				"description": "Initial detached terminal height in rows (default 42).",
			},
			"prompt": map[string]any{
				"type":        "string",
				"description": "Optional initial prompt or command to inject once the initial window starts.",
			},
			"boot_timeout_seconds": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     60,
				"description": "Maximum seconds to wait for a terminal window or agent TUI to settle before injecting `prompt` (default 15).",
			},
			"orchestrator_mcp": map[string]any{
				"type":        "boolean",
				"description": "Whether the launched agent receives MonkeyMux orchestrator MCP tools (default true). Set false for a leaf worker.",
			},
		}),
	},
	{
		Name:  "kill_workspace",
		Title: "Stop a MonkeyMux workspace",
		Description: "Shut down a running MonkeyMux workspace and all of its windows. Refuses to stop " +
			"your own current workspace unless `allow_self: true` is passed.",
		InputSchema: orchestratorObjectSchema([]string{"workspace"}, map[string]any{
			"workspace": map[string]any{
				"type":        "string",
				"description": "Name of the MonkeyMux workspace to stop.",
			},
			"allow_self": map[string]any{
				"type":        "boolean",
				"description": "Set true to allow stopping your own current workspace.",
			},
		}),
	},
	{
		Name:        "list_available_agents",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "List available coding agents",
		Description: "List every coding agent MonkeyMux supports, whether its terminal CLI and native ACP " +
			"provider are installed on PATH on this machine, its permission flags, whether terminal " +
			"launches auto-inject orchestrator MCP tools, and whether session discovery/resume is supported.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{}),
	},
	{
		Name:        "list_recent_sessions",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "List recent agent sessions",
		Description: "Discover recent coding agent sessions stored on this machine (Claude, Copilot, Codex, " +
			"OpenCode, Antigravity, Cursor Agent, Muse, and Pi) so you can resume one with `create_window`.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional agent ID to filter by (omit to query all agents that support session discovery).",
			},
			"cwd": map[string]any{
				"type":        "string",
				"description": "Working directory to search recent sessions for (defaults to your current window's cwd).",
			},
			"limit": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     100,
				"description": "Maximum number of sessions to return, newest first (default 20).",
			},
		}),
	},
	{
		Name:        "list_windows",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "List windows and agent progress",
		Description: "List all windows in a MonkeyMux workspace with live progress status (working, " +
			"blocked on permission/input/auth, done, error, idle, or exited), agent identity, live ACP " +
			"model/mode/subagents and pending approval details, working directory, notifications, and " +
			"optional screen/transcript previews.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"include_preview": map[string]any{
				"type":        "boolean",
				"description": "Include the last few lines of terminal output or latest ACP message for every window.",
			},
			"preview_lines": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     20,
				"description": "Number of preview lines per window when `include_preview` is true (default 5).",
			},
		}),
	},
	{
		Name:  "create_window",
		Title: "Open a window or start a fresh agent session",
		Description: orchestratorNewSessionGuidance +
			"Use a terminal window for a shell, command, or agent TUI. " + orchestratorDelegationGuidance + " " +
			"The window opens in the background by default. Set `kind: \"acp\"` with `agent` to launch a native ACP chat " +
			"window with structured UI, model/mode selection, and deterministic prompt delivery.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"create_workspace": map[string]any{
				"type":        "boolean",
				"description": "Start the named `workspace` if missing. Leave unset for a new agent session in the current workspace.",
			},
			"kind": map[string]any{
				"type":        "string",
				"enum":        []string{"terminal", "acp"},
				"description": "Window kind: \"terminal\" (default PTY window) or \"acp\" (native MonkeySSH ACP chat window; requires `agent`).",
			},
			"name": map[string]any{
				"type":        "string",
				"description": "Optional window label shown in MonkeyMux and MonkeySSH.",
			},
			"cwd": map[string]any{
				"type":        "string",
				"description": "Optional working directory (absolute, ~-prefixed, or relative to your current window's cwd; defaults to your current window's cwd).",
			},
			"agent": map[string]any{
				"type":        "string",
				"description": "Optional coding agent to launch (e.g. \"claude\", \"codex\", \"copilot\", \"opencode\", \"antigravity\", \"cursor-agent\", \"pi\", \"hermes\", \"openclaw\", \"grok\", \"muse\").",
			},
			"agent_args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional extra CLI flags passed when launching `agent`.",
			},
			"yolo": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, enable or disable auto-approve permissions (CLI flags for terminal windows, and bridge/provider permissions for `kind: \"acp\"`). Omit to inherit from your current session. Cannot be combined with `read_only: true`.",
			},
			"read_only": map[string]any{
				"type":        "boolean",
				"description": "When launching `agent`, restrict the window to read-only permissions (selects a read-only/plan mode and denies non-read permission requests for `kind: \"acp\"`, applies read-only CLI flags when supported for terminal windows, and defaults `orchestrator_mcp` to false). Omit to inherit from your current session. Cannot be combined with `yolo: true`.",
			},
			"resume_session": map[string]any{
				"type":        "string",
				"description": "Optional prior agent session ID (from `list_recent_sessions`) to resume when launching `agent`.",
			},
			"continue_last": map[string]any{
				"type":        "boolean",
				"description": "Resume the agent's most recent conversation in `cwd` on terminal launches (mutually exclusive with `resume_session`).",
			},
			"model": map[string]any{
				"type":        "string",
				"description": "For `kind: \"acp\"`, optional model ID or display name to select after session setup.",
			},
			"mode": map[string]any{
				"type":        "string",
				"description": "For `kind: \"acp\"`, optional ACP mode ID or display name (e.g. \"plan\", \"code\", \"ask\").",
			},
			"thought_level": map[string]any{
				"type":        "string",
				"description": "For `kind: \"acp\"`, optional reasoning/thinking effort level.",
			},
			"config_options": map[string]any{
				"type":        "object",
				"description": "For `kind: \"acp\"`, optional map of additional ACP session config options to string or boolean values.",
			},
			"command": map[string]any{
				"type":        "string",
				"description": "Optional shell command to run in a terminal window (mutually exclusive with `agent` and `args`).",
			},
			"args": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Optional direct executable argv to run in a terminal window (mutually exclusive with `agent` and `command`).",
			},
			"env": map[string]any{
				"type":                 "object",
				"additionalProperties": map[string]any{"type": "string"},
				"description":          "Optional environment variables to set in the new window.",
			},
			"cols": map[string]any{
				"type":        "integer",
				"minimum":     40,
				"maximum":     400,
				"description": "Initial detached workspace width in columns when `create_workspace` starts a new workspace (default 140).",
			},
			"rows": map[string]any{
				"type":        "integer",
				"minimum":     12,
				"maximum":     200,
				"description": "Initial detached workspace height in rows when `create_workspace` starts a new workspace (default 42).",
			},
			"prompt": map[string]any{
				"type":        "string",
				"description": "Optional initial prompt or command to send once the window is ready.",
			},
			"boot_timeout_seconds": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     60,
				"description": "Maximum seconds to wait for a terminal window or agent TUI to settle before injecting `prompt` (default 15).",
			},
			"background": map[string]any{
				"type":        "boolean",
				"description": "Keep the currently active window selected (default true). Pass false to switch to the new window immediately.",
			},
			"orchestrator_mcp": map[string]any{
				"type":        "boolean",
				"description": "Whether a launched agent receives MonkeyMux orchestrator MCP tools (default true). Set false for a leaf worker.",
			},
		}),
	},
	{
		Name:  "configure_window",
		Title: "Configure a native ACP window",
		Description: "Switch the model, mode, thought level, or ACP config options of a running native " +
			"ACP chat window. Call `read_window` first to inspect available options.",
		InputSchema: orchestratorObjectSchema([]string{"window"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"model": map[string]any{
				"type":        "string",
				"description": "Model ID or display name to select.",
			},
			"mode": map[string]any{
				"type":        "string",
				"description": "Mode ID or display name to select (e.g. \"plan\", \"code\", \"ask\").",
			},
			"thought_level": map[string]any{
				"type":        "string",
				"description": "Reasoning/thinking effort level to select.",
			},
			"config_options": map[string]any{
				"type":        "object",
				"description": "Map of ACP session config option IDs or names to string or boolean values.",
			},
		}),
	},
	{
		Name:  "resize_window",
		Title: "Resize a detached workspace or background window",
		Description: "Resize the PTY viewport (columns and rows) of a detached MonkeyMux workspace or " +
			"a background terminal window. Refuses to override the active window's viewport while an " +
			"interactive client is attached.",
		InputSchema: orchestratorObjectSchema([]string{"cols", "rows"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"cols": map[string]any{
				"type":        "integer",
				"minimum":     20,
				"maximum":     500,
				"description": "New width in columns (20..500).",
			},
			"rows": map[string]any{
				"type":        "integer",
				"minimum":     5,
				"maximum":     250,
				"description": "New height in rows (5..250).",
			},
		}),
	},
	{
		Name:  "select_window",
		Title: "Switch active window",
		Description: "Switch the active MonkeyMux window across all attached clients (including MonkeySSH). " +
			"Accepts a window ID (\"@2\"), index (\"1\"), name, \"next\", \"previous\", or \"last\".",
		InputSchema: orchestratorObjectSchema([]string{"window"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window": map[string]any{
				"type":        "string",
				"description": "Target window ID (\"@2\"), index (\"1\"), name, \"next\", \"previous\", or \"last\".",
			},
		}),
	},
	{
		Name:  "rename_window",
		Title: "Rename a window",
		Description: "Rename a MonkeyMux window. Updates all attached clients immediately. Defaults to " +
			"your own window if `window` is omitted.",
		InputSchema: orchestratorObjectSchema([]string{"name"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"name": map[string]any{
				"type":        "string",
				"description": "New window label.",
			},
		}),
	},
	{
		Name:  "set_worktree",
		Title: "Report active git worktree for a window",
		Description: "Notify MonkeyMux when a window is working in one or more git worktrees so MonkeySSH shows " +
			"working-tree diffs from the right location instead of the window's starting directory. By default " +
			"(`action: \"add\"`), passing `path` adds or promotes that worktree as the active primary while " +
			"keeping other active worktrees selectable in MonkeySSH. Use `action: \"replace\"` to replace the " +
			"list with one worktree, `action: \"remove\"` with `path` to unregister one worktree, or " +
			"`clear: true` / `action: \"clear\"` / `path: \"\"` to clear all reported worktrees. Defaults to " +
			"your own window if `window` is omitted.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"path": map[string]any{
				"type": "string",
				"description": "Path to the git worktree directory (absolute, ~-prefixed, or relative " +
					"to the window's current directory). Pass \"\" (or set `clear: true`) to clear all reported worktrees.",
			},
			"action": map[string]any{
				"type": "string",
				"enum": []string{"add", "replace", "remove", "clear"},
				"description": "How to update the window's active worktrees: \"add\" (default when `path` is non-empty: " +
					"add or move `path` to primary), \"replace\" (keep only `path`), \"remove\" (remove `path`), " +
					"or \"clear\" (remove all).",
			},
			"clear": map[string]any{
				"type":        "boolean",
				"description": "Shorthand for `action: \"clear\"`: clear all reported worktrees and return diffs to the window's normal directory.",
			},
		}),
	},
	{
		Name:  "close_window",
		Title: "Close a window",
		Description: "Close a MonkeyMux terminal window or stop a native ACP chat window. Refuses to " +
			"close your own window unless `allow_self: true` is set.",
		InputSchema: orchestratorObjectSchema([]string{"window"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"allow_self": map[string]any{
				"type":        "boolean",
				"description": "Set true to allow closing your own window.",
			},
		}),
	},
	{
		Name:        "read_window",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "Read window output and status",
		Description: "Read a window's current plain-text terminal screen and scrollback (or a native " +
			"ACP window's live bridge status, recent transcript, pending permission/input prompt details, " +
			"available models/modes/config options, and active subagents). Returns a `cursor` that you " +
			"can pass back as `since_cursor` for incremental polling, and supports regex filtering via `pattern`.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"lines": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"maximum":     1000,
				"description": "Maximum tail lines (or ACP transcript items) to return (default 120).",
			},
			"include_scrollback": map[string]any{
				"type":        "boolean",
				"description": "Include main-screen scrollback above the visible terminal grid (default true).",
			},
			"screen_only": map[string]any{
				"type":        "boolean",
				"description": "Return only the currently visible terminal viewport without scrollback.",
			},
			"max_chars": map[string]any{
				"type":        "integer",
				"minimum":     256,
				"maximum":     100000,
				"description": "Maximum characters of screen or transcript text to return (default 24000).",
			},
			"since_cursor": map[string]any{
				"type":        "string",
				"description": "Cursor returned by an earlier `read_window` call. When unchanged, returns `unchanged: true` with empty output; on native ACP windows, returns only new/updated transcript items.",
			},
			"pattern": map[string]any{
				"type":        "string",
				"description": "Optional Go regular expression to filter returned terminal lines or ACP transcript items.",
			},
			"context_lines": map[string]any{
				"type":        "integer",
				"minimum":     0,
				"maximum":     5,
				"description": "Number of surrounding context lines around each terminal `pattern` match (default 0).",
			},
		}),
	},
	{
		Name:  "send_prompt",
		Title: "Inject a prompt or command",
		Description: "Inject a prompt or command into a terminal window (automatically using bracketed " +
			"paste when the TUI supports it, followed by Enter when `submit` is true) or into a native " +
			"ACP chat window. Optionally wait for progress or a reply.",
		InputSchema: orchestratorObjectSchema([]string{"window", "text"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"text": map[string]any{
				"type":        "string",
				"description": "Prompt text or command to inject.",
			},
			"submit": map[string]any{
				"type":        "boolean",
				"description": "For terminal windows, press Enter after inserting `text` (default true). Native ACP windows always submit.",
			},
			"bracketed_paste": map[string]any{
				"type":        "boolean",
				"description": "Override bracketed-paste framing for terminal windows. Omit to auto-detect from the terminal's mode 2004 state.",
			},
			"wait_seconds": map[string]any{
				"type":        "integer",
				"minimum":     0,
				"maximum":     60,
				"description": "Optional seconds (0..60) to wait for a response or idle/blocked state before returning.",
			},
		}),
	},
	{
		Name:  "send_keys",
		Title: "Send keys or shortcuts",
		Description: "Send named keys, control shortcuts, or literal text to a terminal window (e.g. " +
			"\"Ctrl+C\", \"Escape\", \"Shift+Tab\", \"Up\", \"Down\", \"Enter\", \"y\"). On a native " +
			"ACP window, sending \"Ctrl+C\" or \"Escape\" cancels the active turn.",
		InputSchema: orchestratorObjectSchema([]string{"window", "keys"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"keys": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"minItems":    1,
				"maxItems":    128,
				"description": "Ordered sequence of named keys (\"Enter\", \"Tab\", \"Shift+Tab\", \"Escape\", \"Up\", \"Down\", \"Left\", \"Right\", \"Backspace\", \"Space\", \"Ctrl+C\", \"Ctrl+D\", \"Alt+x\", \"F1\"..\"F12\") or literal text.",
			},
			"delay_ms": map[string]any{
				"type":        "integer",
				"minimum":     0,
				"maximum":     2000,
				"description": "Optional delay in milliseconds between entries in `keys` (default 25).",
			},
		}),
	},
	{
		Name:  "broadcast_prompt",
		Title: "Broadcast a prompt to multiple windows",
		Description: "Send the same prompt or command to multiple windows at once. Pass `[\"*\"]` or " +
			"`[\"all\"]` in `windows` to target every window in the workspace except your own.",
		InputSchema: orchestratorObjectSchema([]string{"windows", "text"}, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"windows": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"minItems":    1,
				"description": "List of window IDs, indices, or names, or [\"*\"] / [\"all\"] for every non-self window.",
			},
			"text": map[string]any{
				"type":        "string",
				"description": "Prompt text or command to send to each target window.",
			},
			"submit": map[string]any{
				"type":        "boolean",
				"description": "Press Enter after inserting `text` on terminal windows (default true).",
			},
			"bracketed_paste": map[string]any{
				"type":        "boolean",
				"description": "Override bracketed-paste framing on terminal windows (omit for auto-detect).",
			},
		}),
	},
	{
		Name:        "wait_for_windows",
		Annotations: map[string]bool{"readOnlyHint": true},
		Title:       "Wait for windows to reach a state",
		Description: "Monitor one or more windows and return as soon as ANY (default) or ALL of them " +
			"finish working, become idle, block on a permission/question prompt, match a regex pattern, " +
			"produce new output/status changes, or close.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"workspace": orchestratorWorkspaceParamSchema,
			"windows": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Window IDs, indices, or names to watch. Omit to watch all windows except your own.",
			},
			"mode": map[string]any{
				"type":        "string",
				"enum":        []string{"any", "all"},
				"description": "Return when \"any\" (default) or \"all\" watched windows satisfy `condition`.",
			},
			"condition": map[string]any{
				"type": "string",
				"enum": []string{"idle_or_blocked", "idle", "blocked", "pattern", "changed", "closed"},
				"description": "Condition to wait for: \"idle_or_blocked\" (default: finished/idle/error/blocked/closed), " +
					"\"idle\" (finished/idle without blocking), \"blocked\" (waiting for permission/input/auth or notification), " +
					"\"pattern\" (screen/transcript matches regex `pattern`), \"changed\" (new output or status change), or \"closed\".",
			},
			"pattern": map[string]any{
				"type":        "string",
				"description": "Go regular expression to match against window output/transcript when `condition` is \"pattern\".",
			},
			"quiet_seconds": map[string]any{
				"type":        "number",
				"minimum":     0.5,
				"maximum":     30,
				"description": "Seconds of output silence after activity before a non-OSC-7501 terminal window counts as idle (default 2.0).",
			},
			"timeout_seconds": map[string]any{
				"type":        "number",
				"minimum":     1,
				"maximum":     300,
				"description": "Maximum seconds to wait before returning current window states with `timedOut: true` (default 30).",
			},
			"include_preview": map[string]any{
				"type":        "boolean",
				"description": "Include screen or transcript tail previews in the returned statuses (default true).",
			},
		}),
	},
	{
		Name:  "watch_windows",
		Title: "Register a non-blocking window watch",
		Description: "For native ACP orchestrators, register a non-blocking background watch on one or " +
			"more windows and return immediately. When the watch triggers (or times out), MonkeyMux wakes " +
			"your chat automatically with a status summary (and optionally pushes a mobile notification). " +
			"Use `action: \"list\"` or `action: \"cancel\"` to inspect or cancel active watches.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"action": map[string]any{
				"type":        "string",
				"enum":        []string{"start", "list", "cancel"},
				"description": "Watch action: \"start\" (default), \"list\", or \"cancel\".",
			},
			"watch_id": map[string]any{
				"type":        "string",
				"description": "Watch ID to cancel when `action` is \"cancel\" (or \"*\" to cancel all watches).",
			},
			"workspace": orchestratorWorkspaceParamSchema,
			"windows": map[string]any{
				"type":        "array",
				"items":       map[string]any{"type": "string"},
				"description": "Window IDs, indices, or names to watch when `action` is \"start\". Omit to watch all windows except your own.",
			},
			"mode": map[string]any{
				"type":        "string",
				"enum":        []string{"any", "all"},
				"description": "Trigger when \"any\" (default) or \"all\" watched windows satisfy `condition`.",
			},
			"condition": map[string]any{
				"type":        "string",
				"enum":        []string{"idle_or_blocked", "idle", "blocked", "pattern", "changed", "closed"},
				"description": "Condition to watch for (default \"idle_or_blocked\").",
			},
			"pattern": map[string]any{
				"type":        "string",
				"description": "Go regular expression when `condition` is \"pattern\".",
			},
			"quiet_seconds": map[string]any{
				"type":        "number",
				"minimum":     0.5,
				"maximum":     30,
				"description": "Seconds of output silence before a non-OSC-7501 terminal window counts as idle (default 2.0).",
			},
			"timeout_seconds": map[string]any{
				"type":        "number",
				"minimum":     5,
				"maximum":     3600,
				"description": "Maximum seconds to keep the watch active before waking with `timedOut: true` (default 600).",
			},
			"notify_user": map[string]any{
				"type":        "boolean",
				"description": "Also send an encrypted push notification to registered MonkeySSH devices when this watch triggers.",
			},
		}),
	},
	{
		Name:  "notify_user",
		Title: "Send a push notification to the user",
		Description: "Send an encrypted push notification through MonkeyMux to the user's registered " +
			"MonkeySSH mobile/desktop devices, linking directly to the target window or workspace. Respects " +
			"the user's registered devices, notification category preferences, active view suppression, and " +
			"hourly rate limits.",
		InputSchema: orchestratorObjectSchema([]string{"message"}, map[string]any{
			"message": map[string]any{
				"type":        "string",
				"description": "Short notification summary shown on the user's device (clipped cleanly to 64 characters).",
			},
			"kind": map[string]any{
				"type":        "string",
				"enum":        []string{"alert", "finished", "input"},
				"description": "Notification urgency/category: \"alert\" (default), \"finished\" (batch/work completed), or \"input\" (needs a decision or approval).",
			},
			"workspace": orchestratorWorkspaceParamSchema,
			"window":    orchestratorWindowParamSchema,
			"force": map[string]any{
				"type":        "boolean",
				"description": "Deliver even if a device appears to be currently viewing the target window (still obeys opt-in preferences and rate limits).",
			},
		}),
	},
	{
		Name:  "report_artifact",
		Title: "Link a PR, issue, or local file to this window",
		Description: "Attach, update, or reorder a pull request, issue, or durable local file on your own MonkeyMux " +
			"window so MonkeySSH can surface quick jump pills for the user (opening PRs/issues in the browser " +
			"and local files over SFTP in MonkeySSH's viewer). Call immediately after creating a PR or issue, " +
			"and call again with the same URL when its status changes. Upserts idempotently by canonical URL " +
			"or path and preserves omitted fields. Pinned items stick at the front ahead of unpinned items, and " +
			"newer items go first within each group. Use `pinned` and `placement` with good judgment: keep the " +
			"PR being worked on pinned first, let newer artifacts lead behind it, pass `pinned: false` for " +
			"secondary PRs, and use `placement: \"back\"` for background references.",
		InputSchema: orchestratorObjectSchema([]string{"kind"}, map[string]any{
			"kind": map[string]any{
				"type":        "string",
				"enum":        []string{"pull_request", "issue", "file"},
				"description": "Artifact category.",
			},
			"url": map[string]any{
				"type":        "string",
				"description": "Canonical HTTPS URL (required for pull_request and issue; no embedded credentials).",
			},
			"path": map[string]any{
				"type":        "string",
				"description": "Remote filesystem path on this host to open over SFTP (required for file; relative paths resolve against the window working directory).",
			},
			"title": map[string]any{
				"type":        "string",
				"description": "Short human-readable title (e.g. the pull request title or document name).",
			},
			"repo": map[string]any{
				"type":        "string",
				"description": "Optional repository identifier (e.g. \"owner/repo\"). Inferred automatically from recognized GitHub/GitLab/Bitbucket/Codeberg/Azure URLs when omitted.",
			},
			"number": map[string]any{
				"type":        "integer",
				"minimum":     1,
				"description": "Optional pull request or issue number. Inferred automatically from recognized URLs when omitted.",
			},
			"ref": map[string]any{
				"type":        "string",
				"description": "Optional short reference label when no numeric ID applies.",
			},
			"status": map[string]any{
				"type":        "string",
				"description": "Optional status for the kind: pull_request (open, draft, merged, closed), issue (open, closed), file (draft, ready).",
			},
			"pinned": map[string]any{
				"type": "boolean",
				"description": "Stick this artifact in the pinned block at the front so newer unpinned artifacts " +
					"appear behind it. Defaults to true for newly reported open or draft pull requests and false " +
					"for other artifacts. On updates, omitting `pinned` keeps the current state, except marking " +
					"an artifact `merged` or `closed` unpins it automatically unless `pinned: true` is passed.",
			},
			"placement": map[string]any{
				"type": "string",
				"enum": []string{"front", "back", "keep"},
				"description": "Where to place this artifact within its group (pinned or unpinned): \"front\" " +
					"(default for new artifacts and active updates, placing more recent work first), \"back\" " +
					"(end of the group, e.g. background reference links or a secondary pinned PR), or \"keep\" " +
					"(preserve current position on updates without reshuffling).",
			},
		}),
	},
	{
		Name:  "remove_artifact",
		Title: "Remove a linked artifact from this window",
		Description: "Unlink an artifact previously attached to your own MonkeyMux window with `report_artifact`, " +
			"such as an erroneous URL or path. Do not call this when a PR or issue merges or closes; update its status with `report_artifact` instead.",
		InputSchema: orchestratorObjectSchema(nil, map[string]any{
			"url": map[string]any{
				"type":        "string",
				"description": "Canonical HTTPS URL of the pull_request or issue artifact to remove.",
			},
			"path": map[string]any{
				"type":        "string",
				"description": "Filesystem path of the file artifact to remove.",
			},
		}),
	},
}

func resolveOrchestratorMcpClientConfig(
	explicitSocket string,
	explicitSession string,
	explicitWindow string,
	explicitToken string,
	explicitBridgeID string,
	getenv func(string) string,
) (socket, session, windowID, windowToken, bridgeID string) {
	explicitSocket = strings.TrimSpace(explicitSocket)
	explicitSession = strings.TrimSpace(explicitSession)
	explicitWindow = strings.TrimSpace(explicitWindow)
	explicitToken = strings.TrimSpace(explicitToken)
	explicitBridgeID = strings.TrimSpace(explicitBridgeID)
	envSession := strings.TrimSpace(getenv(orchestratorWorkspaceEnvVar))
	// Only inherit ambient workspace/socket/window identity from the environment
	// when --workspace was omitted or matches the caller's own workspace.
	inheritEnv := explicitSession == "" || (envSession != "" && explicitSession == envSession)
	if !inheritEnv {
		return explicitSocket, explicitSession, explicitWindow, explicitToken, explicitBridgeID
	}
	return firstNonEmptyString(explicitSocket, strings.TrimSpace(getenv(orchestratorSocketEnvVar))),
		firstNonEmptyString(explicitSession, envSession),
		firstNonEmptyString(explicitWindow, strings.TrimSpace(getenv(orchestratorWindowIDEnvVar))),
		firstNonEmptyString(explicitToken, strings.TrimSpace(getenv(orchestratorWindowTokenEnvVar))),
		explicitBridgeID
}

func orchestratorMcpCommand(args []string) {
	fs := flag.NewFlagSet(orchestratorMcpSubcommand, flag.ExitOnError)
	socket := fs.String("socket", "", "MonkeyMux workspace socket path")
	workspace := fs.String("workspace", "", "MonkeyMux workspace name")
	windowID := fs.String("window", "", "Caller window ID")
	windowToken := fs.String("window-token", "", "Caller window identity token")
	bridgeID := fs.String("bridge-id", "", "Caller native ACP bridge ID")
	sessionScope := fs.String("session-scope", "", "Caller ACP session scope token")
	_ = fs.Parse(args)
	if fs.NArg() != 0 {
		os.Exit(2)
	}
	sock, sess, win, tok, bridge := resolveOrchestratorMcpClientConfig(
		*socket,
		*workspace,
		*windowID,
		*windowToken,
		*bridgeID,
		os.Getenv,
	)
	client := newOrchestratorClient(sock, sess, win, tok)
	client.bridgeID = bridge
	client.sessionScope = strings.TrimSpace(*sessionScope)
	if err := runOrchestratorMcpServer(os.Stdin, os.Stdout, client.callTool); err != nil {
		os.Exit(1)
	}
}

func setHostOrchestratorMcpPolicy(enabled bool) error {
	return syncHostOrchestratorPolicy(enabled, false)
}

func syncHostOrchestratorPolicy(enabled, unverified bool) error {
	dir, writeErr := runtimeDirectory()
	var failed *orchestratorMcpDeny
	if !enabled {
		// Bind a possible failure before the write. A later writer can
		// succeed even before we discover the first peer.
		failed = denyOrchestratorMcp(dir)
	}
	if writeErr == nil {
		writeErr = persistOrchestratorPolicy(dir, enabled, unverified)
	}
	if writeErr != nil && enabled {
		return writeErr
	}
	if writeErr == nil {
		failed = nil
	}
	// Older peers can only persist a value. Recheck the file immediately
	// before sending a fallback revoke and never replay a grant.
	legacyDeny := func() bool {
		if enabled {
			return false
		}
		current, err := loadOrchestratorMcpPolicy(dir)
		if failed == nil {
			return err == nil && !current.Enabled
		}
		// A legacy peer would write to disk. Never send it a stale
		// persistent deny over a different, confirmed grant.
		return err != nil || !current.Enabled || current.Revision == "" ||
			(failed.Known && failed.Revision == current.Revision)
	}
	workspaceBridges := make(map[string]bool)
	if sessions, err := orchestratorListSessions(); err == nil {
		for _, info := range sessions {
			for _, window := range info.windows {
				if window.NativeAcpBridgeID != "" {
					workspaceBridges[window.NativeAcpBridgeID] = true
				}
			}
			if info.name == "" {
				continue
			}
			conn, enc, dec, _, dialErr := dialControlClient(info.name)
			if dialErr != nil {
				continue
			}
			_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
			_, err = sendControlRequest(enc, dec, controlMessage{
				ID: "reload-policy", Type: orchestratorReloadPolicyCommand,
				FailedRevoke: failed,
			}, "failed to reload orchestrator policy")
			if failed != nil && err != nil && strings.HasPrefix(err.Error(), "unsupported command") && legacyDeny() {
				_, _ = sendControlRequest(enc, dec, controlMessage{
					ID: "set-policy", Type: orchestratorSetPolicyCommand, OrchestratorMcp: &enabled,
				}, "failed to revoke orchestrator policy")
			}
			_ = conn.Close()
		}
	}
	if bridgeIDs, err := listAcpBridgeIDs(); err == nil {
		for _, id := range bridgeIDs {
			reply := notifyOrchestratorBridgePolicy(id, acpWireMessage{
				Command: orchestratorReloadPolicyCommand, FailedRevoke: failed,
			})
			// Legacy workspace bridges read the file. Asking them to persist
			// false would erase the unverified reason. Standalone bridges
			// still need a direct revoke of their in-memory grant.
			if unverified && failed == nil && workspaceBridges[id] {
				continue
			}
			if reply.Type == "error" && reply.Error == "unknown ACP bridge command" && legacyDeny() {
				notifyOrchestratorBridgePolicy(id, acpWireMessage{
					Command: orchestratorSetPolicyCommand, OrchestratorMcp: &enabled,
				})
			}
		}
	}
	return writeErr
}

func notifyOrchestratorBridgePolicy(id string, message acpWireMessage) acpWireMessage {
	conn, err := dialAcpBridge(id)
	if err != nil {
		return acpWireMessage{}
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
	message.Version = acpBridgeProtocolVersion
	message.Type = "command"
	if err := writeAcpWireFrame(conn, message); err != nil {
		return acpWireMessage{}
	}
	reply, _ := readAcpWireFrame(bufio.NewReader(conn))
	return reply
}

func setOrchestratorMcpCommand(args []string) {
	if len(args) != 1 {
		fmt.Fprintln(os.Stderr, "usage: monkeymux set-orchestrator-mcp on|off")
		os.Exit(2)
	}
	parsed, err := parseOrchestratorMcpFlag(args[0])
	if err != nil || parsed == nil {
		fmt.Fprintf(os.Stderr, "invalid orchestrator policy value %q (expected on or off)\n", args[0])
		os.Exit(2)
	}
	if err := syncHostOrchestratorPolicy(*parsed, strings.EqualFold(strings.TrimSpace(args[0]), "unverified")); err != nil {
		fmt.Fprintf(os.Stderr, "failed to update orchestrator policy: %v\n", err)
		os.Exit(1)
	}
}

// runOrchestratorMcpServer speaks MCP over newline-delimited JSON-RPC on
// stdin/stdout until input closes. Tool calls run concurrently and respect
// notifications/cancelled.
func runOrchestratorMcpServer(
	in io.Reader,
	out io.Writer,
	call func(ctx context.Context, tool string, args json.RawMessage) orchestratorToolOutcome,
) error {
	return runMcpStdioServer(in, out, mcpStdioServerConfig{
		serverName:   orchestratorMcpServerName,
		serverTitle:  "MonkeyMux orchestrator",
		instructions: orchestratorMcpInstructions,
		maxLineBytes: orchestratorMcpMaxLineBytes,
		tools:        orchestratorMcpTools,
		validTool: func(name string) bool {
			return orchestratorToolProperties(name) != nil
		},
		call: func(ctx context.Context, _ string, tool string, args json.RawMessage) (string, bool) {
			outcome := call(ctx, tool, args)
			return outcome.Text, outcome.IsError
		},
	})
}
