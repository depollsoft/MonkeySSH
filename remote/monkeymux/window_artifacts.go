package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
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
	maxArtifactTitleBytes    = 256
	maxArtifactRepoBytes     = 160
	maxArtifactRefBytes      = 64
)

// windowLinkedArtifact is a durable external artifact (such as a pull request,
// issue, CI run, preview, deployment, or document) reported by an agent for a
// MonkeyMux window.
type windowLinkedArtifact struct {
	Kind      string `json:"kind"`
	URL       string `json:"url"`
	Title     string `json:"title,omitempty"`
	Repo      string `json:"repo,omitempty"`
	Number    int    `json:"number,omitempty"`
	Ref       string `json:"ref,omitempty"`
	Status    string `json:"status,omitempty"`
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
	"ci_run":       {"queued", "running", "passed", "failed", "cancelled"},
	"preview":      {"building", "ready", "failed"},
	"deployment":   {"pending", "running", "ready", "failed"},
	"document":     {"draft", "ready", "archived"},
	"link":         {"ready", "archived"},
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
	if len(u.Path) > 1 {
		u.Path = strings.TrimRight(u.Path, "/")
	}
	normalized = u.String()
	keyURL := *u
	keyURL.Fragment = ""
	canonicalKey = keyURL.String()
	return normalized, canonicalKey, u, nil
}

func canonicalArtifactURLKey(raw string) string {
	_, key, _, err := normalizeArtifactURL(raw)
	if err != nil {
		return strings.TrimSpace(raw)
	}
	return key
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
		// /<owner>/<repo>/pull/<n> | /issues/<n> | /actions/runs/<n>
		if len(segments) >= 4 && segments[0] != "" && segments[1] != "" {
			if (kind == "pull_request" && (segments[2] == "pull" || segments[2] == "pulls")) ||
				(kind == "issue" && segments[2] == "issues") {
				if n := parsePositive(segments[3]); n > 0 {
					return segments[0] + "/" + segments[1], n
				}
			}
			if kind == "ci_run" && len(segments) >= 5 && segments[2] == "actions" && segments[3] == "runs" {
				if n := parsePositive(segments[4]); n > 0 {
					return segments[0] + "/" + segments[1], n
				}
			}
		}
	case "gitlab.com":
		// /<group...>/<project>/-/merge_requests/<n> | /-/issues/<n> | /-/pipelines/<n>
		dashIdx := slices.Index(segments, "-")
		if dashIdx >= 2 && dashIdx+2 < len(segments) {
			repoPath := strings.Join(segments[:dashIdx], "/")
			section := segments[dashIdx+1]
			n := parsePositive(segments[dashIdx+2])
			if n > 0 && ((kind == "pull_request" && section == "merge_requests") ||
				(kind == "issue" && section == "issues") ||
				(kind == "ci_run" && section == "pipelines")) {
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

func normalizeWindowLinkedArtifact(raw windowLinkedArtifact) (windowLinkedArtifact, string, error) {
	kind := strings.ToLower(strings.TrimSpace(raw.Kind))
	if !isValidArtifactKind(kind) {
		return windowLinkedArtifact{}, "", errors.New("kind must be pull_request, issue, ci_run, preview, deployment, document, or link")
	}
	normalizedURL, canonicalKey, parsedURL, err := normalizeArtifactURL(raw.URL)
	if err != nil {
		return windowLinkedArtifact{}, "", err
	}
	if raw.Number < 0 {
		return windowLinkedArtifact{}, "", errors.New("number must be a positive integer")
	}
	status := strings.ToLower(strings.TrimSpace(raw.Status))
	if status != "" {
		allowed := validArtifactStatusesByKind[kind]
		if !slices.Contains(allowed, status) {
			return windowLinkedArtifact{}, "", fmt.Errorf("invalid status %q for %s (allowed: %s)", status, kind, strings.Join(allowed, ", "))
		}
	}

	inferredRepo, inferredNumber := inferArtifactRepoAndNumber(kind, parsedURL)
	repo := cleanBoundedArtifactText(raw.Repo, maxArtifactRepoBytes)
	if repo == "" {
		repo = cleanBoundedArtifactText(inferredRepo, maxArtifactRepoBytes)
	}
	number := raw.Number
	if number == 0 {
		number = inferredNumber
	}

	return windowLinkedArtifact{
		Kind:      kind,
		URL:       normalizedURL,
		Title:     cleanBoundedArtifactText(raw.Title, maxArtifactTitleBytes),
		Repo:      repo,
		Number:    number,
		Ref:       cleanBoundedArtifactText(raw.Ref, maxArtifactRefBytes),
		Status:    status,
		CreatedAt: raw.CreatedAt,
		UpdatedAt: raw.UpdatedAt,
		SessionID: strings.TrimSpace(raw.SessionID),
	}, canonicalKey, nil
}

func sanitizeRestoredLinkedArtifacts(in []windowLinkedArtifact) []windowLinkedArtifact {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(in))
	out := make([]windowLinkedArtifact, 0, min(len(in), maxWindowLinkedArtifacts))
	for _, raw := range in {
		normalized, key, err := normalizeWindowLinkedArtifact(raw)
		if err != nil {
			continue
		}
		if _, dup := seen[key]; dup {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, normalized)
		if len(out) >= maxWindowLinkedArtifacts {
			break
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func isActivePullRequestArtifact(a windowLinkedArtifact) bool {
	if a.Kind != "pull_request" {
		return false
	}
	return a.Status == "" || a.Status == "open" || a.Status == "draft"
}

func evictOneWindowArtifact(artifacts []windowLinkedArtifact) []windowLinkedArtifact {
	if len(artifacts) == 0 {
		return artifacts
	}
	evictIdx := -1
	// Prefer evicting the oldest non-active-PR artifact first.
	for i, a := range artifacts {
		if isActivePullRequestArtifact(a) {
			continue
		}
		if evictIdx < 0 || a.UpdatedAt < artifacts[evictIdx].UpdatedAt {
			evictIdx = i
		}
	}
	if evictIdx < 0 {
		evictIdx = 0
		for i, a := range artifacts {
			if a.UpdatedAt < artifacts[evictIdx].UpdatedAt {
				evictIdx = i
			}
		}
	}
	return slices.Delete(artifacts, evictIdx, evictIdx+1)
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

func (s *muxServer) reportWindowArtifact(request controlMessage) (windowSnapshot, windowLinkedArtifact, bool, error) {
	if request.Artifact == nil {
		return windowSnapshot{}, windowLinkedArtifact{}, false, errors.New("artifact payload is required")
	}
	incoming, key, err := normalizeWindowLinkedArtifact(*request.Artifact)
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
	if window.nativeAcpBridgeID != "" {
		if sessionID != "" && window.nativeAcpSessionID != "" && window.nativeAcpSessionID != sessionID {
			s.mu.Unlock()
			return windowSnapshot{}, windowLinkedArtifact{}, false, errors.New("artifact report does not match the window's active session")
		}
		incoming.SessionID = firstNonEmptyString(sessionID, window.nativeAcpSessionID)
	} else {
		incoming.SessionID = ""
	}

	changed := false
	var result windowLinkedArtifact
	matchedIdx := -1
	for i, existing := range window.linkedArtifacts {
		if canonicalArtifactURLKey(existing.URL) == key {
			matchedIdx = i
			break
		}
	}
	if matchedIdx >= 0 {
		merged := window.linkedArtifacts[matchedIdx]
		if incoming.Kind != merged.Kind {
			merged.Kind = incoming.Kind
			changed = true
		}
		if incoming.URL != merged.URL {
			merged.URL = incoming.URL
			changed = true
		}
		if incoming.Title != "" && incoming.Title != merged.Title {
			merged.Title = incoming.Title
			changed = true
		}
		if incoming.Repo != "" && incoming.Repo != merged.Repo {
			merged.Repo = incoming.Repo
			changed = true
		}
		if incoming.Number > 0 && incoming.Number != merged.Number {
			merged.Number = incoming.Number
			changed = true
		}
		if incoming.Ref != "" && incoming.Ref != merged.Ref {
			merged.Ref = incoming.Ref
			changed = true
		}
		if incoming.Status != "" && incoming.Status != merged.Status {
			merged.Status = incoming.Status
			changed = true
		}
		if incoming.SessionID != "" && incoming.SessionID != merged.SessionID {
			merged.SessionID = incoming.SessionID
			changed = true
		}
		if changed {
			merged.UpdatedAt = now
			window.linkedArtifacts[matchedIdx] = merged
		}
		result = merged
	} else {
		if incoming.CreatedAt <= 0 {
			incoming.CreatedAt = now
		}
		if incoming.UpdatedAt <= 0 {
			incoming.UpdatedAt = now
		}
		if len(window.linkedArtifacts) >= maxWindowLinkedArtifacts {
			window.linkedArtifacts = evictOneWindowArtifact(window.linkedArtifacts)
		}
		window.linkedArtifacts = append(window.linkedArtifacts, incoming)
		result = incoming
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
	s.mu.Unlock()

	s.broadcast(controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        ptrWindowSnapshot(snapshot),
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	return snapshot, result, true, nil
}

func (s *muxServer) removeWindowArtifact(request controlMessage) (windowSnapshot, bool, error) {
	_, key, _, err := normalizeArtifactURL(request.ArtifactURL)
	if err != nil {
		return windowSnapshot{}, false, err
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
	if window.nativeAcpBridgeID != "" && sessionID != "" && window.nativeAcpSessionID != "" && window.nativeAcpSessionID != sessionID {
		s.mu.Unlock()
		return windowSnapshot{}, false, errors.New("artifact removal does not match the window's active session")
	}

	removedIdx := -1
	for i, existing := range window.linkedArtifacts {
		if canonicalArtifactURLKey(existing.URL) == key {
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
	}
	snapshot := s.snapshotLocked(window)
	serverID := s.serverIDLocked()
	orderRevision := s.orderRevisionLocked()
	stateRevision := s.bumpStateRevisionLocked()
	snapshots := s.snapshotsLocked()
	window.lastBroadcast = time.Now()
	s.mu.Unlock()

	s.broadcast(controlResponse{
		Type:          "window_updated",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        ptrWindowSnapshot(snapshot),
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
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
		Kind   string `json:"kind"`
		URL    string `json:"url"`
		Title  string `json:"title"`
		Repo   string `json:"repo"`
		Number int    `json:"number"`
		Ref    string `json:"ref"`
		Status string `json:"status"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	artifact, _, err := normalizeWindowLinkedArtifact(windowLinkedArtifact{
		Kind:   args.Kind,
		URL:    args.URL,
		Title:  args.Title,
		Repo:   args.Repo,
		Number: args.Number,
		Ref:    args.Ref,
		Status: args.Status,
	})
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	bridgeID, windowToken, sessionID, err := c.resolveCallerArtifactScope(ctx)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, "", controlMessage{
		Type:           "report_artifact",
		BridgeID:       bridgeID,
		WindowToken:    windowToken,
		AgentSessionID: sessionID,
		Artifact:       &artifact,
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
		URL string `json:"url"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	normalizedURL, _, _, err := normalizeArtifactURL(args.URL)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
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
	return orchestratorJSONOutcome(map[string]any{
		"workspace":     resp.Session,
		"window":        windowID,
		"url":           normalizedURL,
		"removed":       resp.ArtifactRemoved,
		"artifactCount": count,
	})
}
