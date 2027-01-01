package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	posixpath "path"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	windowArtifactsCapability          = "window-artifacts-v1"
	acpOrchestratorSessionScopeCommand = "orchestrator_session_scope"

	maxWindowLinkedArtifacts = 24
	maxArtifactURLBytes      = 2048
	maxArtifactPathBytes     = 2048
	maxArtifactTitleBytes    = 256
	maxArtifactRepoBytes     = 160
	maxArtifactRefBytes      = 64

	artifactPlacementFront = "front"
	artifactPlacementBack  = "back"
	artifactPlacementKeep  = "keep"
)

// windowLinkedArtifact is a durable artifact (pull request, issue, or remote
// file on disk) reported by an agent for a MonkeyMux window.
type windowLinkedArtifact struct {
	Kind      string `json:"kind"`
	URL       string `json:"url,omitempty"`
	Path      string `json:"path,omitempty"`
	Title     string `json:"title,omitempty"`
	Repo      string `json:"repo,omitempty"`
	Number    int    `json:"number,omitempty"`
	Ref       string `json:"ref,omitempty"`
	Status    string `json:"status,omitempty"`
	Pinned    bool   `json:"pinned,omitempty"`
	Order     int    `json:"order,omitempty"`
	CreatedAt int64  `json:"createdAt,omitempty"`
	UpdatedAt int64  `json:"updatedAt,omitempty"`
	SessionID string `json:"sessionId,omitempty"`
}

type acpOrchestratorSessionScopeRequest struct {
	Scope string `json:"scope,omitempty"`
}

type acpOrchestratorSessionScopeResponse struct {
	SessionID       string `json:"sessionId,omitempty"`
	ActiveSessionID string `json:"activeSessionId,omitempty"`
}

var validArtifactStatusesByKind = map[string][]string{
	"pull_request": {"open", "draft", "merged", "closed"},
	"issue":        {"open", "closed"},
	"file":         {"draft", "ready"},
}

func isValidArtifactKind(kind string) bool {
	_, ok := validArtifactStatusesByKind[kind]
	return ok
}

func copyWindowLinkedArtifacts(in []windowLinkedArtifact) []windowLinkedArtifact {
	if len(in) == 0 {
		return nil
	}
	out := make([]windowLinkedArtifact, len(in))
	copy(out, in)
	return out
}

func rebindWindowLinkedArtifactsSession(in []windowLinkedArtifact, sessionID string) []windowLinkedArtifact {
	if len(in) == 0 {
		return nil
	}
	sessionID = strings.TrimSpace(sessionID)
	out := copyWindowLinkedArtifacts(in)
	for i := range out {
		out[i].SessionID = sessionID
	}
	return out
}

func normalizeArtifactURL(raw string) (normalized string, canonicalKey string, parsed *url.URL, err error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", "", nil, errors.New("url is required")
	}
	if len(trimmed) > maxArtifactURLBytes {
		return "", "", nil, fmt.Errorf("url exceeds %d bytes", maxArtifactURLBytes)
	}
	for i := 0; i < len(trimmed); i++ {
		if trimmed[i] < 0x20 || trimmed[i] == 0x7f || trimmed[i] == ' ' || trimmed[i] == '\t' || trimmed[i] == '\n' || trimmed[i] == '\r' {
			return "", "", nil, errors.New("url must not contain whitespace or control characters")
		}
	}
	u, err := url.Parse(trimmed)
	if err != nil || !u.IsAbs() {
		return "", "", nil, errors.New("url must be a valid absolute https URL")
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return "", "", nil, errors.New("url must use https")
	}
	if u.User != nil {
		return "", "", nil, errors.New("url must not contain embedded credentials")
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "" {
		return "", "", nil, errors.New("url must include a host")
	}
	port := u.Port()
	u.Scheme = "https"
	if port != "" && port != "443" {
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]:" + port
		} else {
			u.Host = host + ":" + port
		}
	} else {
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]"
		} else {
			u.Host = host
		}
	}
	escaped := u.EscapedPath()
	if len(escaped) > 1 && strings.HasSuffix(escaped, "/") {
		trimmedEscaped := strings.TrimRight(escaped, "/")
		if trimmedEscaped == "" {
			trimmedEscaped = "/"
		}
		if decoded, decodeErr := url.PathUnescape(trimmedEscaped); decodeErr == nil {
			u.Path = decoded
			if u.RawPath != "" || trimmedEscaped != u.EscapedPath() {
				u.RawPath = trimmedEscaped
			} else {
				u.RawPath = ""
			}
		}
	}
	normalized = u.String()
	keyURL := *u
	keyURL.Fragment = ""
	canonicalKey = keyURL.String()
	return normalized, canonicalKey, u, nil
}

func isWindowsDrivePath(p string) bool {
	if len(p) < 3 {
		return false
	}
	ch := p[0]
	isLetter := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
	return isLetter && p[1] == ':' && (p[2] == '\\' || p[2] == '/')
}

func isWindowsUNCPath(p string) bool {
	return strings.HasPrefix(p, `\\`) && len(p) > 2
}

func cleanWindowsPath(p string) string {
	if isWindowsUNCPath(p) {
		rest := strings.ReplaceAll(strings.TrimPrefix(p, `\\`), `\`, `/`)
		rest = strings.TrimLeft(rest, "/")
		parts := strings.SplitN(rest, "/", 3)
		if len(parts) < 2 || parts[0] == "" || parts[1] == "" {
			return ""
		}
		server, share := parts[0], parts[1]
		if server == "." || server == ".." || share == "." || share == ".." {
			return ""
		}
		tail := ""
		if len(parts) == 3 {
			cleanedTail := posixpath.Clean("/" + parts[2])
			tail = strings.TrimPrefix(cleanedTail, "/")
		}
		if tail == "" || tail == "." {
			return `\\` + server + `\` + share
		}
		return `\\` + server + `\` + share + `\` + strings.ReplaceAll(tail, `/`, `\`)
	}
	drive := strings.ToUpper(p[:2])
	rest := strings.ReplaceAll(p[2:], `\`, `/`)
	cleaned := posixpath.Clean("/" + rest)
	if cleaned == "/" {
		return drive + `\`
	}
	return drive + strings.ReplaceAll(cleaned, `/`, `\`)
}

func validateArtifactPathShape(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("path is required for file artifacts")
	}
	if len(trimmed) > maxArtifactPathBytes {
		return "", fmt.Errorf("path exceeds %d bytes", maxArtifactPathBytes)
	}
	for i := 0; i < len(trimmed); i++ {
		if trimmed[i] < 0x20 || trimmed[i] == 0x7f {
			return "", errors.New("path must not contain control characters")
		}
	}
	if strings.Contains(trimmed, "://") {
		return "", errors.New("file path must be a filesystem path, not a URL")
	}
	if trimmed == "/" || trimmed == "~" || trimmed == "." || trimmed == ".." {
		return "", errors.New("path must point to a file")
	}
	if len(trimmed) == 3 && isWindowsDrivePath(trimmed) {
		return "", errors.New("path must point to a file")
	}
	return trimmed, nil
}

func normalizeArtifactPath(raw string, cwd string) (normalized string, canonicalKey string, err error) {
	trimmed, err := validateArtifactPathShape(raw)
	if err != nil {
		return "", "", err
	}

	cwd = strings.TrimSpace(cwd)
	isWin := isWindowsDrivePath(trimmed) || isWindowsUNCPath(trimmed)
	if !isWin && !strings.HasPrefix(trimmed, "/") && !strings.HasPrefix(trimmed, "~") &&
		(isWindowsDrivePath(cwd) || isWindowsUNCPath(cwd)) {
		isWin = true
		trimmed = strings.TrimRight(cwd, `\/`) + `\` + trimmed
	}

	if isWin {
		cleaned := cleanWindowsPath(trimmed)
		if cleaned == "" ||
			(len(cleaned) == 3 && cleaned[1] == ':' && cleaned[2] == '\\') ||
			(isWindowsUNCPath(cleaned) && strings.Count(strings.TrimPrefix(cleaned, `\\`), `\`) < 2) {
			return "", "", errors.New("path must point to a file")
		}
		if len(cleaned) > maxArtifactPathBytes {
			return "", "", fmt.Errorf("path exceeds %d bytes", maxArtifactPathBytes)
		}
		return cleaned, "file:" + strings.ToLower(cleaned), nil
	}

	candidate := trimmed
	if strings.HasPrefix(candidate, "~/") {
		rest := posixpath.Clean(strings.TrimPrefix(candidate, "~/"))
		if rest == "." || rest == "" || rest == ".." || strings.HasPrefix(rest, "../") {
			return "", "", errors.New("path must point to a file")
		}
		candidate = "~/" + rest
	} else if candidate == "~" {
		return "", "", errors.New("path must point to a file")
	} else if strings.HasPrefix(candidate, "/") {
		candidate = posixpath.Clean(candidate)
		if candidate == "/" || candidate == "." {
			return "", "", errors.New("path must point to a file")
		}
	} else {
		if cwd != "" && (strings.HasPrefix(cwd, "/") || strings.HasPrefix(cwd, "~/")) {
			if strings.HasPrefix(cwd, "~/") {
				joined := posixpath.Clean(strings.TrimPrefix(cwd, "~/") + "/" + candidate)
				if joined == "." || joined == "" || joined == ".." || strings.HasPrefix(joined, "../") {
					return "", "", errors.New("path must point to a file")
				}
				candidate = "~/" + joined
			} else {
				candidate = posixpath.Clean(cwd + "/" + candidate)
				if candidate == "/" || candidate == "." {
					return "", "", errors.New("path must point to a file")
				}
			}
		} else {
			candidate = posixpath.Clean(candidate)
			if candidate == "." || candidate == ".." || candidate == "" {
				return "", "", errors.New("path must point to a file")
			}
		}
	}
	if len(candidate) > maxArtifactPathBytes {
		return "", "", fmt.Errorf("path exceeds %d bytes", maxArtifactPathBytes)
	}
	return candidate, "file:" + candidate, nil
}

func canonicalArtifactURLKey(raw string) string {
	_, key, _, err := normalizeArtifactURL(raw)
	if err != nil {
		return strings.TrimSpace(raw)
	}
	return key
}

func canonicalArtifactPathKey(raw string, cwd string) string {
	_, key, err := normalizeArtifactPath(raw, cwd)
	if err != nil {
		return "file:" + strings.TrimSpace(raw)
	}
	return key
}

func canonicalArtifactKey(a windowLinkedArtifact, cwd string) string {
	if a.Kind == "file" || (strings.TrimSpace(a.Path) != "" && strings.TrimSpace(a.URL) == "") {
		return canonicalArtifactPathKey(a.Path, cwd)
	}
	return canonicalArtifactURLKey(a.URL)
}

func inferArtifactRepoAndNumber(kind string, u *url.URL) (repo string, number int) {
	if u == nil {
		return "", 0
	}
	host := strings.ToLower(u.Hostname())
	host = strings.TrimPrefix(host, "www.")
	segments := strings.Split(strings.Trim(u.Path, "/"), "/")
	parsePositive := func(raw string) int {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			return 0
		}
		return n
	}

	switch host {
	case "github.com":
		// /<owner>/<repo>/pull/<n> | /issues/<n>
		if len(segments) >= 4 && segments[0] != "" && segments[1] != "" {
			if (kind == "pull_request" && (segments[2] == "pull" || segments[2] == "pulls")) ||
				(kind == "issue" && segments[2] == "issues") {
				if n := parsePositive(segments[3]); n > 0 {
					return segments[0] + "/" + segments[1], n
				}
			}
		}
	case "gitlab.com":
		// /<group...>/<project>/-/merge_requests/<n> | /-/issues/<n>
		dashIdx := slices.Index(segments, "-")
		if dashIdx >= 2 && dashIdx+2 < len(segments) {
			repoPath := strings.Join(segments[:dashIdx], "/")
			section := segments[dashIdx+1]
			n := parsePositive(segments[dashIdx+2])
			if n > 0 && ((kind == "pull_request" && section == "merge_requests") ||
				(kind == "issue" && section == "issues")) {
				return repoPath, n
			}
		}
	case "bitbucket.org":
		// /<workspace>/<repo>/pull-requests/<n> | /issues/<n>
		if len(segments) >= 4 && segments[0] != "" && segments[1] != "" {
			if (kind == "pull_request" && segments[2] == "pull-requests") ||
				(kind == "issue" && segments[2] == "issues") {
				if n := parsePositive(segments[3]); n > 0 {
					return segments[0] + "/" + segments[1], n
				}
			}
		}
	case "codeberg.org":
		// /<owner>/<repo>/pulls/<n> | /issues/<n>
		if len(segments) >= 4 && segments[0] != "" && segments[1] != "" {
			if (kind == "pull_request" && segments[2] == "pulls") ||
				(kind == "issue" && segments[2] == "issues") {
				if n := parsePositive(segments[3]); n > 0 {
					return segments[0] + "/" + segments[1], n
				}
			}
		}
	case "dev.azure.com":
		// /<org>/<project>/_git/<repo>/pullrequest/<n>
		if kind == "pull_request" && len(segments) >= 6 && segments[2] == "_git" && segments[4] == "pullrequest" {
			if n := parsePositive(segments[5]); n > 0 && segments[1] != "" && segments[3] != "" {
				return segments[1] + "/" + segments[3], n
			}
		}
	}
	return "", 0
}

func cleanBoundedArtifactText(raw string, maxBytes int) string {
	cleaned := strings.TrimSpace(safeDisplayText(raw))
	if len(cleaned) > maxBytes {
		cleaned = strings.TrimSpace(trimUTF8Prefix(cleaned, maxBytes))
	}
	return cleaned
}

func normalizeWindowLinkedArtifactParts(
	raw windowLinkedArtifact,
	cwd string,
) (windowLinkedArtifact, string, string, int, error) {
	kind := strings.ToLower(strings.TrimSpace(raw.Kind))
	if !isValidArtifactKind(kind) {
		return windowLinkedArtifact{}, "", "", 0, errors.New("kind must be pull_request, issue, or file")
	}
	if raw.Number < 0 {
		return windowLinkedArtifact{}, "", "", 0, errors.New("number must be a positive integer")
	}
	status := strings.ToLower(strings.TrimSpace(raw.Status))
	if status != "" {
		allowed := validArtifactStatusesByKind[kind]
		if !slices.Contains(allowed, status) {
			return windowLinkedArtifact{}, "", "", 0, fmt.Errorf("invalid status %q for %s (allowed: %s)", status, kind, strings.Join(allowed, ", "))
		}
	}

	if kind == "file" {
		if strings.TrimSpace(raw.URL) != "" {
			return windowLinkedArtifact{}, "", "", 0, errors.New("file artifacts use path, not url")
		}
		normalizedPath, canonicalKey, err := normalizeArtifactPath(raw.Path, cwd)
		if err != nil {
			return windowLinkedArtifact{}, "", "", 0, err
		}
		return windowLinkedArtifact{
			Kind:      kind,
			Path:      normalizedPath,
			Title:     cleanBoundedArtifactText(raw.Title, maxArtifactTitleBytes),
			Ref:       cleanBoundedArtifactText(raw.Ref, maxArtifactRefBytes),
			Status:    status,
			Pinned:    raw.Pinned,
			Order:     max(raw.Order, 0),
			CreatedAt: raw.CreatedAt,
			UpdatedAt: raw.UpdatedAt,
			SessionID: strings.TrimSpace(raw.SessionID),
		}, canonicalKey, "", 0, nil
	}

	if strings.TrimSpace(raw.Path) != "" {
		return windowLinkedArtifact{}, "", "", 0, fmt.Errorf("%s artifacts use url, not path", kind)
	}
	normalizedURL, canonicalKey, parsedURL, err := normalizeArtifactURL(raw.URL)
	if err != nil {
		return windowLinkedArtifact{}, "", "", 0, err
	}
	rawInferredRepo, inferredNumber := inferArtifactRepoAndNumber(kind, parsedURL)
	inferredRepo := cleanBoundedArtifactText(rawInferredRepo, maxArtifactRepoBytes)
	repo := cleanBoundedArtifactText(raw.Repo, maxArtifactRepoBytes)

	return windowLinkedArtifact{
		Kind:      kind,
		URL:       normalizedURL,
		Title:     cleanBoundedArtifactText(raw.Title, maxArtifactTitleBytes),
		Repo:      repo,
		Number:    raw.Number,
		Ref:       cleanBoundedArtifactText(raw.Ref, maxArtifactRefBytes),
		Status:    status,
		Pinned:    raw.Pinned,
		Order:     max(raw.Order, 0),
		CreatedAt: raw.CreatedAt,
		UpdatedAt: raw.UpdatedAt,
		SessionID: strings.TrimSpace(raw.SessionID),
	}, canonicalKey, inferredRepo, inferredNumber, nil
}

func normalizeWindowLinkedArtifact(raw windowLinkedArtifact, cwd string) (windowLinkedArtifact, string, error) {
	artifact, canonicalKey, inferredRepo, inferredNumber, err := normalizeWindowLinkedArtifactParts(raw, cwd)
	if err != nil {
		return windowLinkedArtifact{}, "", err
	}
	if artifact.Repo == "" {
		artifact.Repo = inferredRepo
	}
	if artifact.Number == 0 {
		artifact.Number = inferredNumber
	}
	return artifact, canonicalKey, nil
}

func normalizeArtifactPlacement(raw string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "":
		return "", nil
	case artifactPlacementFront:
		return artifactPlacementFront, nil
	case artifactPlacementBack:
		return artifactPlacementBack, nil
	case artifactPlacementKeep:
		return artifactPlacementKeep, nil
	default:
		return "", fmt.Errorf("invalid placement %q (allowed: front, back, keep)", raw)
	}
}

func isTerminalArtifactStatus(status string) bool {
	return status == "merged" || status == "closed"
}

func reindexWindowLinkedArtifacts(artifacts []windowLinkedArtifact) {
	for i := range artifacts {
		artifacts[i].Order = i + 1
	}
}

func partitionWindowLinkedArtifacts(artifacts []windowLinkedArtifact) []windowLinkedArtifact {
	if len(artifacts) == 0 {
		return nil
	}
	pinned := make([]windowLinkedArtifact, 0, len(artifacts))
	unpinned := make([]windowLinkedArtifact, 0, len(artifacts))
	for _, a := range artifacts {
		if a.Pinned {
			pinned = append(pinned, a)
		} else {
			unpinned = append(unpinned, a)
		}
	}
	out := make([]windowLinkedArtifact, 0, len(artifacts))
	out = append(out, pinned...)
	out = append(out, unpinned...)
	reindexWindowLinkedArtifacts(out)
	return out
}

func artifactRecencyTimestamp(a windowLinkedArtifact) int64 {
	if a.UpdatedAt > 0 {
		return a.UpdatedAt
	}
	return a.CreatedAt
}

func sanitizeRestoredLinkedArtifacts(in []windowLinkedArtifact) []windowLinkedArtifact {
	if len(in) == 0 {
		return nil
	}
	type restoredEntry struct {
		artifact windowLinkedArtifact
		idx      int
	}
	seen := make(map[string]struct{}, len(in))
	entries := make([]restoredEntry, 0, min(len(in), maxWindowLinkedArtifacts))
	hasExplicitOrder := false
	for i, raw := range in {
		normalized, key, err := normalizeWindowLinkedArtifact(raw, "")
		if err != nil {
			continue
		}
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		if normalized.Order > 0 {
			hasExplicitOrder = true
		}
		entries = append(entries, restoredEntry{artifact: normalized, idx: i})
		if len(entries) >= maxWindowLinkedArtifacts {
			break
		}
	}
	if len(entries) == 0 {
		return nil
	}
	if hasExplicitOrder {
		slices.SortStableFunc(entries, func(a, b restoredEntry) int {
			if a.artifact.Order > 0 && b.artifact.Order > 0 {
				if c := cmp.Compare(a.artifact.Order, b.artifact.Order); c != 0 {
					return c
				}
			} else if a.artifact.Order > 0 {
				return -1
			} else if b.artifact.Order > 0 {
				return 1
			}
			return cmp.Compare(a.idx, b.idx)
		})
	} else {
		// Upgrade legacy checkpoints (which stored artifacts in oldest-first
		// append order without order/pinned metadata) to active PRs pinned
		// first and remaining artifacts newest-first.
		for i := range entries {
			if !entries[i].artifact.Pinned && isActivePullRequestArtifact(entries[i].artifact) {
				entries[i].artifact.Pinned = true
			}
		}
		slices.SortStableFunc(entries, func(a, b restoredEntry) int {
			if a.artifact.Pinned != b.artifact.Pinned {
				if a.artifact.Pinned {
					return -1
				}
				return 1
			}
			if c := cmp.Compare(artifactRecencyTimestamp(b.artifact), artifactRecencyTimestamp(a.artifact)); c != 0 {
				return c
			}
			if c := cmp.Compare(b.artifact.CreatedAt, a.artifact.CreatedAt); c != 0 {
				return c
			}
			// Legacy append order stored newer items at higher indices.
			return cmp.Compare(b.idx, a.idx)
		})
	}
	out := make([]windowLinkedArtifact, len(entries))
	for i, entry := range entries {
		out[i] = entry.artifact
	}
	return partitionWindowLinkedArtifacts(out)
}

func isActivePullRequestArtifact(a windowLinkedArtifact) bool {
	if a.Kind != "pull_request" {
		return false
	}
	return a.Status == "" || a.Status == "open" || a.Status == "draft"
}

func artifactEvictionTier(a windowLinkedArtifact) int {
	if a.Pinned {
		return 2
	}
	if isActivePullRequestArtifact(a) {
		return 1
	}
	return 0
}

func minArtifactEvictionTier(artifacts []windowLinkedArtifact) int {
	if len(artifacts) == 0 {
		return 0
	}
	lowest := artifactEvictionTier(artifacts[0])
	for _, a := range artifacts[1:] {
		if tier := artifactEvictionTier(a); tier < lowest {
			lowest = tier
		}
	}
	return lowest
}

func evictOneWindowArtifact(artifacts []windowLinkedArtifact) []windowLinkedArtifact {
	if len(artifacts) == 0 {
		return artifacts
	}
	hasOrder := false
	for _, a := range artifacts {
		if a.Order > 0 {
			hasOrder = true
			break
		}
	}
	evictIdx := 0
	evictTier := artifactEvictionTier(artifacts[0])
	for i := 1; i < len(artifacts); i++ {
		a := artifacts[i]
		tier := artifactEvictionTier(a)
		if tier < evictTier {
			evictIdx = i
			evictTier = tier
			continue
		}
		if tier > evictTier {
			continue
		}
		if hasOrder {
			if a.Order > artifacts[evictIdx].Order ||
				(a.Order == artifacts[evictIdx].Order && i > evictIdx) {
				evictIdx = i
			}
		} else if a.UpdatedAt < artifacts[evictIdx].UpdatedAt {
			evictIdx = i
		}
	}
	out := slices.Delete(artifacts, evictIdx, evictIdx+1)
	if hasOrder {
		reindexWindowLinkedArtifacts(out)
	}
	return out
}

func (s *muxServer) resolveArtifactTargetWindowLocked(
	windowID string,
	windowIndex *int,
	bridgeID string,
	windowToken string,
	orchestrator bool,
) (*muxWindow, error) {
	bridgeID = strings.TrimSpace(bridgeID)
	windowToken = strings.TrimSpace(windowToken)
	if orchestrator {
		if bridgeID != "" {
			for _, w := range s.windows {
				if !w.closed && !w.closing && w.nativeAcpBridgeID == bridgeID {
					return w, nil
				}
			}
			return nil, errors.New("caller native ACP window not found")
		}
		if windowToken != "" {
			for _, w := range s.windows {
				if !w.closed && !w.closing && w.nativeAcpBridgeID == "" && w.envToken == windowToken {
					return w, nil
				}
			}
			return nil, errors.New("caller terminal window not found")
		}
		return nil, errors.New("artifact reporting requires a MonkeyMux agent window")
	}

	// Non-orchestrator control clients (such as MonkeySSH's artifact sheet)
	// address a window explicitly by ID, index, or bridge ID.
	if bridgeID != "" {
		for _, w := range s.windows {
			if !w.closed && !w.closing && w.nativeAcpBridgeID == bridgeID {
				return w, nil
			}
		}
	}
	id := strings.TrimSpace(windowID)
	if id == "" && windowIndex != nil {
		for _, w := range s.windows {
			if !w.closed && !w.closing && w.index == *windowIndex {
				id = w.id
				break
			}
		}
	}
	if id == "" {
		return nil, errors.New("missing target window")
	}
	w := s.windowByIDLocked(id)
	if w == nil || w.closed || w.closing {
		return nil, fmt.Errorf("window %q not found", id)
	}
	return w, nil
}

func artifactSessionMatchesWindowLocked(window *muxWindow, sessionID string) bool {
	if sessionID == "" {
		return true
	}
	if window.nativeAcpBridgeID != "" {
		return window.nativeAcpSessionID == "" || window.nativeAcpSessionID == sessionID
	}
	return strings.TrimSpace(window.agentSessionID) == sessionID
}

func (s *muxServer) reportWindowArtifact(request controlMessage) (windowSnapshot, windowLinkedArtifact, bool, error) {
	if request.Artifact == nil {
		return windowSnapshot{}, windowLinkedArtifact{}, false, errors.New("artifact payload is required")
	}
	placement, err := normalizeArtifactPlacement(request.ArtifactPlacement)
	if err != nil {
		return windowSnapshot{}, windowLinkedArtifact{}, false, err
	}
	sessionID := strings.TrimSpace(request.AgentSessionID)
	now := orchestratorNow().Unix()

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return windowSnapshot{}, windowLinkedArtifact{}, false, errServerClosed
	}
	window, err := s.resolveArtifactTargetWindowLocked(
		request.WindowID,
		request.WindowIndex,
		request.BridgeID,
		request.WindowToken,
		request.Orchestrator,
	)
	if err != nil {
		s.mu.Unlock()
		return windowSnapshot{}, windowLinkedArtifact{}, false, err
	}
	windowCwd := strings.TrimSpace(window.cwd)
	incoming, key, inferredRepo, inferredNumber, err := normalizeWindowLinkedArtifactParts(*request.Artifact, windowCwd)
	if err != nil {
		s.mu.Unlock()
		return windowSnapshot{}, windowLinkedArtifact{}, false, err
	}
	if !artifactSessionMatchesWindowLocked(window, sessionID) {
		s.mu.Unlock()
		return windowSnapshot{}, windowLinkedArtifact{}, false, errors.New("artifact report does not match the window's active session")
	}
	if window.nativeAcpBridgeID != "" {
		incoming.SessionID = firstNonEmptyString(sessionID, window.nativeAcpSessionID)
	} else {
		incoming.SessionID = ""
	}

	explicitPinned := false
	requestedPinned := false
	switch {
	case request.ArtifactPinned != nil:
		explicitPinned = true
		requestedPinned = *request.ArtifactPinned
	case !request.Orchestrator && request.Artifact.Order > 0:
		explicitPinned = true
		requestedPinned = request.Artifact.Pinned
	case request.Artifact.Pinned:
		explicitPinned = true
		requestedPinned = true
	}

	changed := false
	var result windowLinkedArtifact
	matchedIdx := -1
	for i, existing := range window.linkedArtifacts {
		if canonicalArtifactKey(existing, windowCwd) == key {
			matchedIdx = i
			break
		}
	}
	if matchedIdx >= 0 {
		merged := window.linkedArtifacts[matchedIdx]
		wasPinned := merged.Pinned
		fieldsChanged := false
		if incoming.Kind != merged.Kind {
			merged.Kind = incoming.Kind
			if merged.Status != "" && !slices.Contains(validArtifactStatusesByKind[incoming.Kind], merged.Status) {
				merged.Status = ""
			}
			fieldsChanged = true
		}
		if incoming.URL != merged.URL {
			merged.URL = incoming.URL
			fieldsChanged = true
		}
		if incoming.Path != merged.Path {
			merged.Path = incoming.Path
			fieldsChanged = true
		}
		if incoming.Title != "" && incoming.Title != merged.Title {
			merged.Title = incoming.Title
			fieldsChanged = true
		}
		if incoming.Repo != "" {
			if incoming.Repo != merged.Repo {
				merged.Repo = incoming.Repo
				fieldsChanged = true
			}
		} else if merged.Repo == "" && inferredRepo != "" {
			merged.Repo = inferredRepo
			fieldsChanged = true
		}
		if incoming.Number > 0 {
			if incoming.Number != merged.Number {
				merged.Number = incoming.Number
				fieldsChanged = true
			}
		} else if merged.Number == 0 && inferredNumber > 0 {
			merged.Number = inferredNumber
			fieldsChanged = true
		}
		if incoming.Ref != "" && incoming.Ref != merged.Ref {
			merged.Ref = incoming.Ref
			fieldsChanged = true
		}
		statusChanged := false
		if incoming.Status != "" && incoming.Status != merged.Status {
			merged.Status = incoming.Status
			statusChanged = true
			fieldsChanged = true
		}
		if incoming.SessionID != "" && incoming.SessionID != merged.SessionID {
			merged.SessionID = incoming.SessionID
			fieldsChanged = true
		}

		nextPinned := wasPinned
		if explicitPinned {
			nextPinned = requestedPinned
		} else if statusChanged && isTerminalArtifactStatus(merged.Status) {
			nextPinned = false
		}
		pinnedChanged := nextPinned != wasPinned
		if pinnedChanged {
			merged.Pinned = nextPinned
			fieldsChanged = true
		}

		effectivePlacement := placement
		if effectivePlacement == "" {
			switch {
			case pinnedChanged:
				effectivePlacement = artifactPlacementFront
			case fieldsChanged && !isTerminalArtifactStatus(merged.Status):
				effectivePlacement = artifactPlacementFront
			default:
				effectivePlacement = artifactPlacementKeep
			}
		}

		pinned := make([]windowLinkedArtifact, 0, len(window.linkedArtifacts))
		unpinned := make([]windowLinkedArtifact, 0, len(window.linkedArtifacts))
		keepRelIdx := 0
		for i, existing := range window.linkedArtifacts {
			if i == matchedIdx {
				continue
			}
			if existing.Pinned {
				if i < matchedIdx && merged.Pinned {
					keepRelIdx++
				}
				pinned = append(pinned, existing)
			} else {
				if i < matchedIdx && !merged.Pinned {
					keepRelIdx++
				}
				unpinned = append(unpinned, existing)
			}
		}

		insertInto := func(group []windowLinkedArtifact) ([]windowLinkedArtifact, int) {
			switch effectivePlacement {
			case artifactPlacementBack:
				return append(group, merged), len(group)
			case artifactPlacementKeep:
				if !pinnedChanged {
					idx := min(max(keepRelIdx, 0), len(group))
					return slices.Insert(group, idx, merged), idx
				}
				return slices.Insert(group, 0, merged), 0
			default:
				return slices.Insert(group, 0, merged), 0
			}
		}

		var targetIdx int
		if merged.Pinned {
			pinned, targetIdx = insertInto(pinned)
		} else {
			var relIdx int
			unpinned, relIdx = insertInto(unpinned)
			targetIdx = len(pinned) + relIdx
		}
		next := make([]windowLinkedArtifact, 0, len(pinned)+len(unpinned))
		next = append(next, pinned...)
		next = append(next, unpinned...)
		reindexWindowLinkedArtifacts(next)

		orderChanged := len(next) != len(window.linkedArtifacts)
		if !orderChanged {
			for i := range next {
				if canonicalArtifactKey(next[i], windowCwd) != canonicalArtifactKey(window.linkedArtifacts[i], windowCwd) ||
					next[i].Pinned != window.linkedArtifacts[i].Pinned {
					orderChanged = true
					break
				}
			}
		}

		if fieldsChanged || orderChanged {
			next[targetIdx].UpdatedAt = now
			window.linkedArtifacts = next
			result = next[targetIdx]
			changed = true
		} else {
			result = window.linkedArtifacts[matchedIdx]
		}
	} else {
		if incoming.Repo == "" {
			incoming.Repo = inferredRepo
		}
		if incoming.Number == 0 {
			incoming.Number = inferredNumber
		}
		if incoming.CreatedAt <= 0 {
			incoming.CreatedAt = now
		}
		if incoming.UpdatedAt <= 0 {
			incoming.UpdatedAt = now
		}
		if explicitPinned {
			incoming.Pinned = requestedPinned
		} else {
			incoming.Pinned = isActivePullRequestArtifact(incoming)
		}
		if len(window.linkedArtifacts) >= maxWindowLinkedArtifacts {
			minExistingTier := minArtifactEvictionTier(window.linkedArtifacts)
			if minExistingTier > artifactEvictionTier(incoming) {
				s.mu.Unlock()
				if minExistingTier >= 2 {
					return windowSnapshot{}, windowLinkedArtifact{}, false, fmt.Errorf(
						"window already has %d pinned artifacts; unpin or remove one before adding an unpinned artifact",
						maxWindowLinkedArtifacts,
					)
				}
				return windowSnapshot{}, windowLinkedArtifact{}, false, fmt.Errorf(
					"window already has %d active pull request artifacts; remove one before adding a lower-priority artifact",
					maxWindowLinkedArtifacts,
				)
			}
			window.linkedArtifacts = evictOneWindowArtifact(window.linkedArtifacts)
		}

		pinned := make([]windowLinkedArtifact, 0, len(window.linkedArtifacts)+1)
		unpinned := make([]windowLinkedArtifact, 0, len(window.linkedArtifacts)+1)
		for _, existing := range window.linkedArtifacts {
			if existing.Pinned {
				pinned = append(pinned, existing)
			} else {
				unpinned = append(unpinned, existing)
			}
		}

		var targetIdx int
		if !request.Orchestrator && placement == "" && request.Artifact.Order > 0 {
			desiredIdx := request.Artifact.Order - 1
			if incoming.Pinned {
				idx := min(max(desiredIdx, 0), len(pinned))
				pinned = slices.Insert(pinned, idx, incoming)
				targetIdx = idx
			} else {
				relIdx := min(max(desiredIdx-len(pinned), 0), len(unpinned))
				unpinned = slices.Insert(unpinned, relIdx, incoming)
				targetIdx = len(pinned) + relIdx
			}
		} else if placement == artifactPlacementBack {
			if incoming.Pinned {
				pinned = append(pinned, incoming)
				targetIdx = len(pinned) - 1
			} else {
				unpinned = append(unpinned, incoming)
				targetIdx = len(pinned) + len(unpinned) - 1
			}
		} else {
			if incoming.Pinned {
				pinned = slices.Insert(pinned, 0, incoming)
				targetIdx = 0
			} else {
				unpinned = slices.Insert(unpinned, 0, incoming)
				targetIdx = len(pinned)
			}
		}

		next := make([]windowLinkedArtifact, 0, len(pinned)+len(unpinned))
		next = append(next, pinned...)
		next = append(next, unpinned...)
		reindexWindowLinkedArtifacts(next)
		window.linkedArtifacts = next
		result = next[targetIdx]
		changed = true
	}

	snapshot := s.snapshotLocked(window)
	if !changed {
		s.mu.Unlock()
		return snapshot, result, false, nil
	}

	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.bumpStateRevisionLocked()
	snapshots := s.snapshotsLocked()
	window.lastBroadcast = time.Now()

	s.broadcastLocked(controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        ptrWindowSnapshot(snapshot),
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
	return snapshot, result, true, nil
}

func (s *muxServer) removeWindowArtifact(request controlMessage) (windowSnapshot, bool, error) {
	rawURL := strings.TrimSpace(request.ArtifactURL)
	rawPath := strings.TrimSpace(request.ArtifactPath)
	if rawURL == "" && rawPath == "" {
		return windowSnapshot{}, false, errors.New("url or path is required")
	}
	if rawURL != "" && rawPath != "" {
		return windowSnapshot{}, false, errors.New("specify either url or path, not both")
	}
	sessionID := strings.TrimSpace(request.AgentSessionID)

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return windowSnapshot{}, false, errServerClosed
	}
	window, err := s.resolveArtifactTargetWindowLocked(
		request.WindowID,
		request.WindowIndex,
		request.BridgeID,
		request.WindowToken,
		request.Orchestrator,
	)
	if err != nil {
		s.mu.Unlock()
		return windowSnapshot{}, false, err
	}
	if !artifactSessionMatchesWindowLocked(window, sessionID) {
		s.mu.Unlock()
		return windowSnapshot{}, false, errors.New("artifact removal does not match the window's active session")
	}
	windowCwd := strings.TrimSpace(window.cwd)
	var key string
	if rawPath != "" {
		_, key, err = normalizeArtifactPath(rawPath, windowCwd)
		if err != nil {
			s.mu.Unlock()
			return windowSnapshot{}, false, err
		}
	} else {
		_, key, _, err = normalizeArtifactURL(rawURL)
		if err != nil {
			s.mu.Unlock()
			return windowSnapshot{}, false, err
		}
	}

	removedIdx := -1
	for i, existing := range window.linkedArtifacts {
		if canonicalArtifactKey(existing, windowCwd) == key {
			removedIdx = i
			break
		}
	}
	if removedIdx < 0 {
		snapshot := s.snapshotLocked(window)
		s.mu.Unlock()
		return snapshot, false, nil
	}
	window.linkedArtifacts = slices.Delete(window.linkedArtifacts, removedIdx, removedIdx+1)
	if len(window.linkedArtifacts) == 0 {
		window.linkedArtifacts = nil
	} else {
		reindexWindowLinkedArtifacts(window.linkedArtifacts)
	}
	snapshot := s.snapshotLocked(window)
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.bumpStateRevisionLocked()
	snapshots := s.snapshotsLocked()
	window.lastBroadcast = time.Now()

	s.broadcastLocked(controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        ptrWindowSnapshot(snapshot),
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
	return snapshot, true, nil
}

func (b *acpBridge) handleOrchestratorSessionScopeCommand(conn net.Conn, message acpWireMessage) {
	if err := b.orchestratorAccess(); err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   err.Error(),
		})
		return
	}
	var req acpOrchestratorSessionScopeRequest
	if len(message.Data) > 0 && json.Unmarshal(message.Data, &req) != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "invalid session scope request",
		})
		return
	}
	b.mu.Lock()
	activeSessionID := strings.TrimSpace(b.sessionID)
	b.mu.Unlock()
	sessionID := activeSessionID
	if strings.TrimSpace(req.Scope) != "" {
		scoped, ok := b.orchestratorScopeSessionID(req.Scope)
		if !ok || scoped == "" {
			_ = writeAcpWireFrame(conn, acpWireMessage{
				Version: acpBridgeProtocolVersion,
				Type:    "error",
				Error:   "unknown or unbound ACP session scope",
			})
			return
		}
		sessionID = scoped
	}
	encoded, err := json.Marshal(acpOrchestratorSessionScopeResponse{
		SessionID:       sessionID,
		ActiveSessionID: activeSessionID,
	})
	if err != nil {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   "failed to encode session scope response",
		})
		return
	}
	_ = writeAcpWireFrame(conn, acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     acpOrchestratorSessionScopeCommand,
		BridgeID: b.id,
		Data:     encoded,
	})
}

func (c *orchestratorClient) resolveCallerArtifactScope(ctx context.Context) (bridgeID, windowToken, sessionID string, err error) {
	if c.bridgeID != "" {
		raw, err := acpBridgeOrchestratorCall(
			ctx,
			c.bridgeID,
			acpOrchestratorSessionScopeCommand,
			acpOrchestratorSessionScopeRequest{Scope: c.sessionScope},
			5*time.Second,
		)
		if err != nil {
			return "", "", "", err
		}
		var resp acpOrchestratorSessionScopeResponse
		if json.Unmarshal(raw, &resp) != nil {
			return "", "", "", errors.New("invalid ACP session scope response")
		}
		if c.sessionScope != "" && resp.SessionID == "" {
			return "", "", "", errors.New("missing ACP session scope")
		}
		if resp.SessionID != "" && resp.ActiveSessionID != "" && resp.SessionID != resp.ActiveSessionID {
			return "", "", "", errors.New("artifact report does not match the window's active session")
		}
		return c.bridgeID, "", resp.SessionID, nil
	}
	if c.windowToken != "" {
		return "", c.windowToken, "", nil
	}
	return "", "", "", errors.New("artifact reporting requires a MonkeyMux agent window")
}

func (c *orchestratorClient) toolReportArtifact(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Kind      string `json:"kind"`
		URL       string `json:"url"`
		Path      string `json:"path"`
		Title     string `json:"title"`
		Repo      string `json:"repo"`
		Number    int    `json:"number"`
		Ref       string `json:"ref"`
		Status    string `json:"status"`
		Pinned    *bool  `json:"pinned"`
		Placement string `json:"placement"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	placement, err := normalizeArtifactPlacement(args.Placement)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	// Pre-validate shape before round-tripping; keep raw file paths intact
	// so the server normalizes relative paths with the owning window's cwd
	// and OS path style (POSIX vs Windows).
	kind := strings.ToLower(strings.TrimSpace(args.Kind))
	if !isValidArtifactKind(kind) {
		return orchestratorErrorOutcome("kind must be pull_request, issue, or file")
	}
	var artifact windowLinkedArtifact
	if kind == "file" {
		if strings.TrimSpace(args.URL) != "" {
			return orchestratorErrorOutcome("file artifacts use path, not url")
		}
		validatedPath, err := validateArtifactPathShape(args.Path)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		if args.Number < 0 {
			return orchestratorErrorOutcome("number must be a positive integer")
		}
		status := strings.ToLower(strings.TrimSpace(args.Status))
		if status != "" && !slices.Contains(validArtifactStatusesByKind[kind], status) {
			return orchestratorErrorOutcome("invalid status %q for %s (allowed: %s)", status, kind, strings.Join(validArtifactStatusesByKind[kind], ", "))
		}
		artifact = windowLinkedArtifact{
			Kind:   kind,
			Path:   validatedPath,
			Title:  cleanBoundedArtifactText(args.Title, maxArtifactTitleBytes),
			Ref:    cleanBoundedArtifactText(args.Ref, maxArtifactRefBytes),
			Status: status,
		}
	} else {
		var err error
		artifact, _, _, _, err = normalizeWindowLinkedArtifactParts(windowLinkedArtifact{
			Kind:   args.Kind,
			URL:    args.URL,
			Path:   args.Path,
			Title:  args.Title,
			Repo:   args.Repo,
			Number: args.Number,
			Ref:    args.Ref,
			Status: args.Status,
		}, "")
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
	}
	bridgeID, windowToken, sessionID, err := c.resolveCallerArtifactScope(ctx)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, "", controlMessage{
		Type:              "report_artifact",
		BridgeID:          bridgeID,
		WindowToken:       windowToken,
		AgentSessionID:    sessionID,
		Artifact:          &artifact,
		ArtifactPinned:    args.Pinned,
		ArtifactPlacement: placement,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to report artifact: %v", err)
	}
	var windowID string
	var count int
	if resp.Window != nil {
		windowID = resp.Window.ID
		count = len(resp.Window.LinkedArtifacts)
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace":     resp.Session,
		"window":        windowID,
		"artifact":      resp.Artifact,
		"artifactCount": count,
	})
}

func (c *orchestratorClient) toolRemoveArtifact(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		URL  string `json:"url"`
		Path string `json:"path"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	rawURL := strings.TrimSpace(args.URL)
	rawPath := strings.TrimSpace(args.Path)
	if rawURL == "" && rawPath == "" {
		return orchestratorErrorOutcome("url or path is required")
	}
	if rawURL != "" && rawPath != "" {
		return orchestratorErrorOutcome("specify either url or path, not both")
	}
	var normalizedURL, validatedPath string
	if rawPath != "" {
		var err error
		validatedPath, err = validateArtifactPathShape(rawPath)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
	} else {
		var err error
		normalizedURL, _, _, err = normalizeArtifactURL(rawURL)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
	}
	bridgeID, windowToken, sessionID, err := c.resolveCallerArtifactScope(ctx)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, "", controlMessage{
		Type:           "remove_artifact",
		BridgeID:       bridgeID,
		WindowToken:    windowToken,
		AgentSessionID: sessionID,
		ArtifactURL:    normalizedURL,
		ArtifactPath:   validatedPath,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to remove artifact: %v", err)
	}
	var windowID string
	var count int
	if resp.Window != nil {
		windowID = resp.Window.ID
		count = len(resp.Window.LinkedArtifacts)
	}
	out := map[string]any{
		"workspace":     resp.Session,
		"window":        windowID,
		"removed":       resp.ArtifactRemoved,
		"artifactCount": count,
	}
	if validatedPath != "" {
		out["path"] = validatedPath
	} else {
		out["url"] = normalizedURL
	}
	return orchestratorJSONOutcome(out)
}
