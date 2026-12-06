package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	orchestratorDefaultMaxChars      = 24000
	orchestratorMinMaxChars          = 256
	orchestratorMaxMaxChars          = 100000
	orchestratorDefaultPreviewLines  = 5
	orchestratorMaxPreviewLines      = 20
	orchestratorMaxBroadcastTargets  = 32
	orchestratorMaxPromptTextBytes   = 256 * 1024
	orchestratorWaitPollInterval     = 200 * time.Millisecond
	orchestratorInitialPromptBootMax = 6 * time.Second
	orchestratorInitialPromptSettle  = 500 * time.Millisecond
	orchestratorPasteSubmitDelay     = 60 * time.Millisecond
)

var (
	orchestratorDialTimeout  = 2 * time.Second
	orchestratorCallTimeout  = 15 * time.Second
	orchestratorPasteDelay   = orchestratorPasteSubmitDelay
	orchestratorWaitPoll     = orchestratorWaitPollInterval
	orchestratorBootWaitMax  = orchestratorInitialPromptBootMax
	orchestratorBootSettle   = orchestratorInitialPromptSettle
	orchestratorNow          = time.Now
	orchestratorLookPath     = exec.LookPath
	orchestratorListSessions = listRunningSessions
)

type orchestratorClient struct {
	defaultSocket  string
	defaultSession string
	windowID       string
	windowToken    string
	nextReqID      atomic.Uint64
}

func newOrchestratorClient(socket, session, windowID, windowToken string) *orchestratorClient {
	return &orchestratorClient{
		defaultSocket:  strings.TrimSpace(socket),
		defaultSession: strings.TrimSpace(session),
		windowID:       strings.TrimSpace(windowID),
		windowToken:    strings.TrimSpace(windowToken),
	}
}

func orchestratorJSONOutcome(value any) orchestratorToolOutcome {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return orchestratorErrorOutcome("failed to encode tool response: %v", err)
	}
	return orchestratorToolOutcome{Text: string(data)}
}

func orchestratorErrorOutcome(format string, args ...any) orchestratorToolOutcome {
	return orchestratorToolOutcome{
		Text:    fmt.Sprintf(format, args...),
		IsError: true,
	}
}

func (c *orchestratorClient) callTool(
	ctx context.Context,
	tool string,
	rawArgs json.RawMessage,
) orchestratorToolOutcome {
	switch tool {
	case "list_sessions":
		return c.toolListSessions(ctx, rawArgs)
	case "create_session":
		return c.toolCreateSession(ctx, rawArgs)
	case "kill_session":
		return c.toolKillSession(ctx, rawArgs)
	case "list_available_agents":
		return c.toolListAvailableAgents(ctx)
	case "list_windows":
		return c.toolListWindows(ctx, rawArgs)
	case "create_window":
		return c.toolCreateWindow(ctx, rawArgs)
	case "select_window":
		return c.toolSelectWindow(ctx, rawArgs)
	case "rename_window":
		return c.toolRenameWindow(ctx, rawArgs)
	case "close_window":
		return c.toolCloseWindow(ctx, rawArgs)
	case "read_window":
		return c.toolReadWindow(ctx, rawArgs)
	case "send_prompt":
		return c.toolSendPrompt(ctx, rawArgs)
	case "send_keys":
		return c.toolSendKeys(ctx, rawArgs)
	case "broadcast_prompt":
		return c.toolBroadcastPrompt(ctx, rawArgs)
	case "wait_for_windows":
		return c.toolWaitForWindows(ctx, rawArgs)
	default:
		return orchestratorErrorOutcome("unknown tool %q", tool)
	}
}

// --- Control socket transport ---

func (c *orchestratorClient) resolveTargetSession(requested string) (sessionName string, socket string, err error) {
	requested = strings.TrimSpace(requested)
	if requested != "" {
		if err := validateSessionName(requested); err != nil {
			return "", "", err
		}
		if c.defaultSocket != "" && requested == c.defaultSession {
			return requested, c.defaultSocket, nil
		}
		path, err := socketPath(requested)
		if err != nil {
			return "", "", err
		}
		return requested, path, nil
	}
	if c.defaultSocket != "" {
		return c.defaultSession, c.defaultSocket, nil
	}
	if c.defaultSession != "" {
		path, err := socketPath(c.defaultSession)
		if err != nil {
			return "", "", err
		}
		return c.defaultSession, path, nil
	}
	sessions, err := orchestratorListSessions()
	if err != nil {
		return "", "", err
	}
	if len(sessions) == 0 {
		return "", "", errors.New("no MonkeyMux sessions are running; call create_session first")
	}
	if len(sessions) == 1 {
		path, err := socketPath(sessions[0].name)
		if err != nil {
			return "", "", err
		}
		return sessions[0].name, path, nil
	}
	names := make([]string, len(sessions))
	for i, s := range sessions {
		names[i] = s.name
	}
	slices.Sort(names)
	return "", "", fmt.Errorf("multiple MonkeyMux sessions are running (%s); pass the `session` parameter", strings.Join(names, ", "))
}

func (c *orchestratorClient) ensureHomeSessionOrchestratorEnabled(ctx context.Context) error {
	if c.defaultSocket == "" && c.defaultSession == "" {
		return nil
	}
	_, socket, err := c.resolveTargetSession("")
	if err != nil || socket == "" {
		return nil
	}
	if _, err := c.controlRoundTripSocket(ctx, socket, c.defaultSession, controlMessage{
		Type: "orchestrator_status",
	}); err != nil && strings.Contains(err.Error(), orchestratorMcpDisabledErrMsg) {
		return err
	}
	return nil
}

func (c *orchestratorClient) controlRoundTrip(
	ctx context.Context,
	requestedSession string,
	request controlMessage,
) (controlResponse, error) {
	if trimmed := strings.TrimSpace(requestedSession); trimmed != "" && trimmed != c.defaultSession {
		if err := c.ensureHomeSessionOrchestratorEnabled(ctx); err != nil {
			return controlResponse{}, err
		}
	}
	sessionName, socket, err := c.resolveTargetSession(requestedSession)
	if err != nil {
		return controlResponse{}, err
	}
	return c.controlRoundTripSocket(ctx, socket, sessionName, request)
}

func (c *orchestratorClient) controlRoundTripSocket(
	ctx context.Context,
	socket string,
	sessionName string,
	request controlMessage,
) (controlResponse, error) {
	dialer := net.Dialer{Timeout: orchestratorDialTimeout}
	conn, err := dialer.DialContext(ctx, "unix", socket)
	if err != nil {
		if sessionName != "" {
			return controlResponse{}, fmt.Errorf("MonkeyMux session %q is not reachable: %w", sessionName, err)
		}
		return controlResponse{}, fmt.Errorf("MonkeyMux session is not reachable: %w", err)
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()

	deadline := time.Now().Add(orchestratorCallTimeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}
	_ = conn.SetDeadline(deadline)

	reqID := fmt.Sprintf("orch-%d", c.nextReqID.Add(1))
	request.ID = reqID
	request.Orchestrator = true
	encoder := json.NewEncoder(conn)
	if err := encoder.Encode(controlMessage{Role: "control"}); err != nil {
		return controlResponse{}, err
	}
	if err := encoder.Encode(request); err != nil {
		return controlResponse{}, err
	}

	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 0, 64*1024), controlMaxFrameBytes)
	for scanner.Scan() {
		var resp controlResponse
		if err := json.Unmarshal(scanner.Bytes(), &resp); err != nil {
			continue
		}
		if resp.ID != reqID {
			continue
		}
		if resp.Status == "error" || resp.Type == "error" {
			return resp, errors.New(firstNonEmptyString(resp.Error, "MonkeyMux control error"))
		}
		return resp, nil
	}
	if ctx.Err() != nil {
		return controlResponse{}, ctx.Err()
	}
	if err := scanner.Err(); err != nil {
		return controlResponse{}, err
	}
	return controlResponse{}, errors.New("MonkeyMux closed the control connection before answering")
}

// --- Session & Window state models ---

type orchestratorSessionSummary struct {
	Session      string `json:"session"`
	Current      bool   `json:"current,omitempty"`
	WindowCount  int    `json:"windowCount"`
	AttachCount  int    `json:"attachedClients"`
	ActiveWindow string `json:"activeWindow,omitempty"`
	LastActivity int64  `json:"lastActivityUnix,omitempty"`
	IdleSeconds  int64  `json:"idleSeconds,omitempty"`
	BlockedCount int    `json:"blockedWindows,omitempty"`
	WorkingCount int    `json:"workingWindows,omitempty"`
}

type orchestratorAgentInfo struct {
	ID              string   `json:"id"`
	Installed       bool     `json:"installed"`
	Executable      string   `json:"executable,omitempty"`
	Aliases         []string `json:"aliases,omitempty"`
	PermissionFlags string   `json:"permissionFlags,omitempty"`
	AutoInjectsMCP  bool     `json:"autoInjectsMcp"`
}

type orchestratorAcpSummary struct {
	BridgeID          string `json:"bridgeId"`
	ProviderID        string `json:"providerId,omitempty"`
	Provider          string `json:"provider,omitempty"`
	SessionID         string `json:"sessionId,omitempty"`
	SessionTitle      string `json:"sessionTitle,omitempty"`
	State             string `json:"state"`
	InFlightTurns     int    `json:"inFlightTurns"`
	ActiveSubagents   int    `json:"activeSubagents,omitempty"`
	PendingPermission int    `json:"pendingPermissions,omitempty"`
	PendingInput      int    `json:"pendingInputs,omitempty"`
	CompletedTurns    uint64 `json:"completedTurns,omitempty"`
	ClientCount       int    `json:"attachedClients"`
}

type orchestratorWindowInfo struct {
	ID                 string                  `json:"id"`
	Index              int                     `json:"index"`
	Name               string                  `json:"name"`
	Active             bool                    `json:"active"`
	IsSelf             bool                    `json:"isSelf,omitempty"`
	Kind               string                  `json:"kind"`
	Status             string                  `json:"status"`
	StatusDetail       string                  `json:"statusDetail,omitempty"`
	StatusMessage      string                  `json:"statusMessage,omitempty"`
	Progress           *int                    `json:"progress,omitempty"`
	Cwd                string                  `json:"cwd,omitempty"`
	CurrentCommand     string                  `json:"currentCommand,omitempty"`
	PaneTitle          string                  `json:"paneTitle,omitempty"`
	PanePid            int                     `json:"panePid,omitempty"`
	AgentTool          string                  `json:"agentTool,omitempty"`
	AgentSessionID     string                  `json:"agentSessionId,omitempty"`
	AgentSessionTitle  string                  `json:"agentSessionTitle,omitempty"`
	AgentModelProvider string                  `json:"agentModelProvider,omitempty"`
	LastActivityUnix   int64                   `json:"lastActivityUnix,omitempty"`
	IdleSeconds        int64                   `json:"idleSeconds,omitempty"`
	Notifications      []string                `json:"notifications,omitempty"`
	Acp                *orchestratorAcpSummary `json:"acp,omitempty"`
	Preview            string                  `json:"preview,omitempty"`
}

func (c *orchestratorClient) fetchWindows(
	ctx context.Context,
	requestedSession string,
) (session string, windows []windowSnapshot, callerWindowID string, err error) {
	req := controlMessage{Type: "list_windows"}
	// Only send WindowToken when querying the caller's own session.
	if requestedSession == "" || requestedSession == c.defaultSession {
		req.WindowToken = c.windowToken
	}
	resp, err := c.controlRoundTrip(ctx, requestedSession, req)
	if err != nil {
		return "", nil, "", err
	}
	caller := resp.CallerWindowID
	if caller == "" && (requestedSession == "" || requestedSession == c.defaultSession) {
		caller = c.windowID
	}
	return resp.Session, resp.Windows, caller, nil
}

func (c *orchestratorClient) buildWindowInfos(
	ctx context.Context,
	windows []windowSnapshot,
	callerWindowID string,
	includePreview bool,
	previewLines int,
	session string,
) []orchestratorWindowInfo {
	now := orchestratorNow()
	infos := make([]orchestratorWindowInfo, len(windows))
	var wg sync.WaitGroup
	for i, w := range windows {
		wg.Add(1)
		go func(idx int, snap windowSnapshot) {
			defer wg.Done()
			var acpInfo *acpBridgeInfo
			if snap.NativeAcpBridgeID != "" {
				if status, err := acpBridgeStatus(snap.NativeAcpBridgeID); err == nil {
					acpInfo = &status
				}
			}
			info := classifyOrchestratorWindow(snap, acpInfo, callerWindowID, now)
			if includePreview {
				info.Preview = c.fetchWindowPreview(ctx, session, snap, previewLines)
			}
			infos[idx] = info
		}(i, w)
	}
	wg.Wait()
	return infos
}

func classifyOrchestratorWindow(
	w windowSnapshot,
	acpInfo *acpBridgeInfo,
	callerWindowID string,
	now time.Time,
) orchestratorWindowInfo {
	kind := "terminal"
	if w.NativeAcpBridgeID != "" {
		kind = "native_acp"
	}
	lastActivity := w.LastActivityEpochSeconds
	if acpInfo != nil && acpInfo.LastActivity > lastActivity {
		lastActivity = acpInfo.LastActivity
	}
	var idleSeconds int64
	if lastActivity > 0 {
		idleSeconds = max(now.Unix()-lastActivity, 0)
	}
	notifications := decodeWindowNotifications(w.Notifications)

	info := orchestratorWindowInfo{
		ID:                 w.ID,
		Index:              w.Index,
		Name:               w.Name,
		Active:             w.Active,
		IsSelf:             callerWindowID != "" && w.ID == callerWindowID,
		Kind:               kind,
		Cwd:                w.CurrentPath,
		CurrentCommand:     w.CurrentCommand,
		PaneTitle:          w.PaneTitle,
		PanePid:            w.PanePid,
		AgentTool:          w.AgentTool,
		AgentSessionID:     w.AgentSessionID,
		AgentSessionTitle:  w.AgentSessionTitle,
		AgentModelProvider: w.AgentModelProvider,
		LastActivityUnix:   lastActivity,
		IdleSeconds:        idleSeconds,
		Notifications:      notifications,
	}

	if w.NativeAcpBridgeID != "" {
		if acpInfo == nil {
			info.Status = "exited"
			info.StatusDetail = "bridge_unreachable"
		} else {
			info.Acp = &orchestratorAcpSummary{
				BridgeID:          acpInfo.ID,
				ProviderID:        firstNonEmptyString(acpInfo.ProviderID, w.NativeAcpProviderID),
				Provider:          acpInfo.Provider,
				SessionID:         acpInfo.SessionID,
				SessionTitle:      acpInfo.SessionTitle,
				State:             acpInfo.State,
				InFlightTurns:     acpInfo.InFlightTurn,
				ActiveSubagents:   acpInfo.ActiveChildren,
				PendingPermission: acpInfo.PendingPermission,
				PendingInput:      acpInfo.PendingInput,
				CompletedTurns:    acpInfo.CompletedTurns,
				ClientCount:       acpInfo.ClientCount,
			}
			if acpInfo.SessionTitle != "" && info.AgentSessionTitle == "" {
				info.AgentSessionTitle = acpInfo.SessionTitle
			}
			if acpInfo.SessionID != "" && info.AgentSessionID == "" {
				info.AgentSessionID = acpInfo.SessionID
			}
			switch {
			case acpInfo.State == "exited" || acpInfo.State == "stopped" || acpInfo.State == "protocol_error":
				info.Status = "exited"
				info.StatusDetail = acpInfo.State
			case acpInfo.PendingPermission > 0:
				info.Status = "blocked"
				info.StatusDetail = "permission"
			case acpInfo.PendingInput > 0:
				info.Status = "blocked"
				info.StatusDetail = "question"
			case acpInfo.InFlightTurn > 0 || acpInfo.ActiveChildren > 0:
				info.Status = "working"
				if acpInfo.ActiveChildren > 0 && acpInfo.InFlightTurn == 0 {
					info.StatusDetail = "subagents"
				}
			default:
				info.Status = "idle"
			}
		}
		return info
	}

	// Terminal window classification: OSC 7501 Program Status takes precedence
	// when present, followed by OSC 9;4 terminal progress and recent activity.
	if ps := w.ProgramStatus; ps != nil && ps.State != "" {
		info.Status = ps.State
		info.StatusDetail = ps.Kind
		info.StatusMessage = firstNonEmptyString(ps.Message, ps.Title)
		info.Progress = ps.Progress
		return info
	}
	if tp := w.TerminalProgress; tp != nil {
		info.Progress = tp.Percentage
		switch tp.State {
		case 1, 3:
			info.Status = "working"
			return info
		case 2:
			info.Status = "error"
			return info
		case 4:
			info.Status = "blocked"
			info.StatusDetail = "paused"
			return info
		}
	}
	if len(notifications) > 0 {
		info.Status = "idle"
		info.StatusDetail = "notification"
		info.StatusMessage = notifications[len(notifications)-1]
		return info
	}
	if !w.ProgramStatusReporter && lastActivity > 0 && idleSeconds < 2 {
		info.Status = "working"
		return info
	}
	info.Status = "idle"
	return info
}

func decodeWindowNotifications(raw []pendingWindowOscNotification) []string {
	if len(raw) == 0 {
		return nil
	}
	out := make([]string, 0, len(raw))
	for _, item := range raw {
		decoded, err := base64.StdEncoding.DecodeString(item.Payload)
		if err != nil || len(decoded) == 0 {
			continue
		}
		text := formatOscNotificationPayload(string(decoded))
		if text != "" {
			out = append(out, text)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func formatOscNotificationPayload(payload string) string {
	switch {
	case strings.HasPrefix(payload, "9;"):
		body := strings.TrimPrefix(payload, "9;")
		if strings.HasPrefix(body, "4;") {
			return ""
		}
		return strings.TrimSpace(safeDisplayText(body))
	case strings.HasPrefix(payload, "777;notify;"):
		rest := strings.TrimPrefix(payload, "777;notify;")
		title, body, _ := strings.Cut(rest, ";")
		title = strings.TrimSpace(safeDisplayText(title))
		body = strings.TrimSpace(safeDisplayText(body))
		if title != "" && body != "" {
			return title + ": " + body
		}
		return firstNonEmptyString(title, body)
	case strings.HasPrefix(payload, "99;"):
		_, body, ok := strings.Cut(strings.TrimPrefix(payload, "99;"), ";")
		if !ok {
			return ""
		}
		return strings.TrimSpace(safeDisplayText(body))
	default:
		return strings.TrimSpace(safeDisplayText(payload))
	}
}

func (c *orchestratorClient) fetchWindowPreview(
	ctx context.Context,
	session string,
	snap windowSnapshot,
	previewLines int,
) string {
	if previewLines <= 0 {
		previewLines = orchestratorDefaultPreviewLines
	}
	if snap.NativeAcpBridgeID != "" {
		tr, err := acpBridgeTranscript(ctx, snap.NativeAcpBridgeID, 6, 2000)
		if err != nil || len(tr.Items) == 0 {
			return ""
		}
		last := tr.Items[len(tr.Items)-1]
		label := last.Role
		if last.Title != "" {
			label += " (" + last.Title + ")"
		}
		body := strings.TrimSpace(firstNonEmptyString(last.Text, last.Status))
		if len(body) > 400 {
			body = "..." + trimUTF8Suffix(body, 400)
		}
		if body == "" {
			return label
		}
		return label + ": " + body
	}
	resp, err := c.controlRoundTrip(ctx, session, controlMessage{
		Type:       "read_window",
		WindowID:   snap.ID,
		Lines:      previewLines,
		ScreenOnly: true,
	})
	if err != nil || resp.WindowContent == nil || len(resp.WindowContent.Lines) == 0 {
		return ""
	}
	nonEmpty := make([]string, 0, len(resp.WindowContent.Lines))
	for _, line := range resp.WindowContent.Lines {
		if strings.TrimSpace(line) != "" {
			nonEmpty = append(nonEmpty, line)
		}
	}
	if len(nonEmpty) > previewLines {
		nonEmpty = nonEmpty[len(nonEmpty)-previewLines:]
	}
	joined := strings.Join(nonEmpty, "\n")
	if len(joined) > 600 {
		joined = "..." + trimUTF8Suffix(joined, 600)
	}
	return joined
}

// --- Window resolution ---

func resolveWindowTarget(
	windows []windowSnapshot,
	callerWindowID string,
	target string,
) (windowSnapshot, error) {
	if len(windows) == 0 {
		return windowSnapshot{}, errors.New("session has no open windows")
	}
	trimmed := strings.TrimSpace(target)
	lower := strings.ToLower(trimmed)
	switch lower {
	case "", "active":
		for _, w := range windows {
			if w.Active {
				return w, nil
			}
		}
		return windows[0], nil
	case "self":
		if callerWindowID == "" {
			return windowSnapshot{}, errors.New("caller window is unknown; specify a window ID or name")
		}
		for _, w := range windows {
			if w.ID == callerWindowID {
				return w, nil
			}
		}
		return windowSnapshot{}, fmt.Errorf("caller window %q is no longer open", callerWindowID)
	}
	// Exact ID match.
	for _, w := range windows {
		if w.ID == trimmed {
			return w, nil
		}
	}
	// Exact numeric index match.
	if idx, err := strconv.Atoi(trimmed); err == nil {
		for _, w := range windows {
			if w.Index == idx {
				return w, nil
			}
		}
	}
	// Exact case-insensitive name match.
	var exactMatches []windowSnapshot
	for _, w := range windows {
		if strings.EqualFold(strings.TrimSpace(w.Name), trimmed) {
			exactMatches = append(exactMatches, w)
		}
	}
	if len(exactMatches) == 1 {
		return exactMatches[0], nil
	}
	if len(exactMatches) > 1 {
		return windowSnapshot{}, ambiguousWindowError(trimmed, exactMatches)
	}
	// Unique substring match across name, agentTool, agentSessionTitle, paneTitle.
	var partialMatches []windowSnapshot
	for _, w := range windows {
		if strings.Contains(strings.ToLower(w.Name), lower) ||
			strings.Contains(strings.ToLower(w.AgentTool), lower) ||
			strings.Contains(strings.ToLower(w.AgentSessionTitle), lower) ||
			strings.Contains(strings.ToLower(w.PaneTitle), lower) {
			partialMatches = append(partialMatches, w)
		}
	}
	if len(partialMatches) == 1 {
		return partialMatches[0], nil
	}
	if len(partialMatches) > 1 {
		return windowSnapshot{}, ambiguousWindowError(trimmed, partialMatches)
	}
	return windowSnapshot{}, fmt.Errorf("window %q not found", target)
}

func ambiguousWindowError(target string, matches []windowSnapshot) error {
	labels := make([]string, len(matches))
	for i, w := range matches {
		labels[i] = fmt.Sprintf("%s (%q)", w.ID, w.Name)
	}
	return fmt.Errorf("window %q is ambiguous; matches %s — pass an exact window ID", target, strings.Join(labels, ", "))
}

// --- Agent launch resolution ---

func resolveOrchestratorAgentTool(raw string) (string, bool) {
	normalized := strings.ToLower(strings.TrimSpace(raw))
	if normalized == "" {
		return "", false
	}
	if _, ok := agentRegistry[normalized]; ok {
		return normalized, true
	}
	// Support friendly aliases such as "cursor", "agy", "claude-code", "grok-build", "muse-code".
	if normalized == "cursor" {
		return "cursor-agent", true
	}
	if tool, ok := agentToolByCommandName[normalized]; ok {
		return tool, true
	}
	if tool, ok := agentToolByProvider[strings.TrimPrefix(normalized, "builtin:")]; ok {
		return tool, true
	}
	for _, tool := range agentTools {
		for _, title := range agentRegistry[tool].identity.titles {
			if strings.EqualFold(title, normalized) {
				return tool, true
			}
		}
	}
	return "", false
}

func listAvailableOrchestratorAgents() []orchestratorAgentInfo {
	agents := make([]orchestratorAgentInfo, 0, len(agentTools))
	for _, tool := range agentTools {
		desc := agentRegistry[tool]
		searchOrder := desc.launch.executableSearchOrder
		if len(searchOrder) == 0 {
			searchOrder = desc.identity.commandNames
		}
		resolved := ""
		for _, candidate := range searchOrder {
			if path, err := orchestratorLookPath(candidate); err == nil {
				resolved = path
				break
			}
		}
		agents = append(agents, orchestratorAgentInfo{
			ID:              tool,
			Installed:       resolved != "",
			Executable:      resolved,
			Aliases:         slices.Clone(desc.identity.commandNames),
			PermissionFlags: desc.launch.permissionFlags,
			AutoInjectsMCP:  desc.launch.wrappedLaunch,
		})
	}
	return agents
}

func buildOrchestratorAgentLaunch(
	rawAgent string,
	agentArgs []string,
	yolo bool,
) (command string, extraEnv []string, defaultName string, err error) {
	tool, ok := resolveOrchestratorAgentTool(rawAgent)
	if !ok {
		return "", nil, "", fmt.Errorf("unknown coding agent %q; call list_available_agents to see supported agents", rawAgent)
	}
	desc := agentRegistry[tool]
	searchOrder := desc.launch.executableSearchOrder
	if len(searchOrder) == 0 {
		searchOrder = desc.identity.commandNames
	}
	chosen := ""
	for _, candidate := range searchOrder {
		if _, lookErr := orchestratorLookPath(candidate); lookErr == nil {
			chosen = candidate
			break
		}
	}
	if chosen == "" {
		return "", nil, "", fmt.Errorf("agent %q is not installed on PATH on this machine", tool)
	}
	parts := []string{chosen}
	if yolo && desc.launch.permissionFlags != "" {
		parts = append(parts, desc.launch.permissionFlags)
	}
	if yolo && desc.launch.yoloEnvKey != "" && desc.launch.yoloEnvValue != "" {
		extraEnv = append(extraEnv, desc.launch.yoloEnvKey+"="+desc.launch.yoloEnvValue)
	}
	for _, arg := range agentArgs {
		if strings.ContainsRune(arg, 0) {
			return "", nil, "", errors.New("agent_args must not contain NUL bytes")
		}
		quoted, ok := shellArgument(arg)
		if !ok {
			return "", nil, "", fmt.Errorf("agent argument %q cannot be safely shell-quoted", arg)
		}
		parts = append(parts, quoted)
	}
	return strings.Join(parts, " "), extraEnv, tool, nil
}

func buildOrchestratorEnvList(envMap map[string]string, orchestratorMCP *bool, extra []string) ([]string, error) {
	out := append([]string(nil), extra...)
	if len(envMap) > 64 {
		return nil, errors.New("too many environment variables (max 64)")
	}
	for key, val := range envMap {
		if key == "" || strings.ContainsAny(key, "=\x00") || strings.ContainsRune(val, 0) {
			return nil, fmt.Errorf("invalid environment variable %q", key)
		}
		out = append(out, key+"="+val)
	}
	if orchestratorMCP != nil && !*orchestratorMCP {
		out = append(out, orchestratorMcpEnableEnvVar+"=0")
	}
	return out, nil
}

func resolveOrchestratorCwd(rawCwd, fallbackCwd string) (string, error) {
	rawCwd = strings.TrimSpace(rawCwd)
	if rawCwd == "" {
		return fallbackCwd, nil
	}
	if strings.ContainsRune(rawCwd, 0) {
		return "", errors.New("cwd contains NUL byte")
	}
	expanded, err := expandHomePath(rawCwd)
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
	if !directoryExists(cleaned) {
		return "", fmt.Errorf("working directory %q does not exist", cleaned)
	}
	return cleaned, nil
}

// --- Tool implementations ---

func (c *orchestratorClient) toolListSessions(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		IncludeAgents bool `json:"include_agents"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if err := c.ensureHomeSessionOrchestratorEnabled(ctx); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	sessions, err := orchestratorListSessions()
	if err != nil {
		return orchestratorErrorOutcome("failed to list MonkeyMux sessions: %v", err)
	}
	slices.SortFunc(sessions, func(a, b runningSessionInfo) int {
		return cmp.Compare(a.name, b.name)
	})
	now := orchestratorNow()
	summaries := make([]orchestratorSessionSummary, 0, len(sessions))
	for _, s := range sessions {
		activeLabel := ""
		blockedCount := 0
		workingCount := 0
		for _, w := range s.windows {
			if w.Active {
				activeLabel = fmt.Sprintf("%s (%s)", w.ID, firstNonEmptyString(w.Name, w.PaneTitle, w.CurrentCommand))
			}
			info := classifyOrchestratorWindow(w, nil, "", now)
			switch info.Status {
			case "blocked":
				blockedCount++
			case "working":
				workingCount++
			}
		}
		var idleSec int64
		if s.lastActive > 0 {
			idleSec = max(now.Unix()-s.lastActive, 0)
		}
		summaries = append(summaries, orchestratorSessionSummary{
			Session:      s.name,
			Current:      c.defaultSession != "" && s.name == c.defaultSession,
			WindowCount:  len(s.windows),
			AttachCount:  s.attachCount,
			ActiveWindow: activeLabel,
			LastActivity: s.lastActive,
			IdleSeconds:  idleSec,
			BlockedCount: blockedCount,
			WorkingCount: workingCount,
		})
	}
	payload := map[string]any{
		"currentSession": c.defaultSession,
		"sessions":       summaries,
	}
	if args.IncludeAgents {
		payload["availableAgents"] = listAvailableOrchestratorAgents()
	}
	return orchestratorJSONOutcome(payload)
}

func (c *orchestratorClient) toolCreateSession(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session         string            `json:"session"`
		Name            string            `json:"name"`
		Cwd             string            `json:"cwd"`
		Agent           string            `json:"agent"`
		AgentArgs       []string          `json:"agent_args"`
		Yolo            bool              `json:"yolo"`
		Command         string            `json:"command"`
		Args            []string          `json:"args"`
		Env             map[string]string `json:"env"`
		Prompt          string            `json:"prompt"`
		OrchestratorMCP *bool             `json:"orchestrator_mcp"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if err := c.ensureHomeSessionOrchestratorEnabled(ctx); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	session := strings.TrimSpace(args.Session)
	if err := validateSessionName(session); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if _, err := queryRunningServerStatus(session); err == nil {
		return orchestratorErrorOutcome("session %q already exists", session)
	}
	modes := 0
	if strings.TrimSpace(args.Agent) != "" {
		modes++
	}
	if strings.TrimSpace(args.Command) != "" {
		modes++
	}
	if len(args.Args) > 0 {
		modes++
	}
	if modes > 1 {
		return orchestratorErrorOutcome("specify at most one of `agent`, `command`, or `args`")
	}
	if len(args.Prompt) > orchestratorMaxPromptTextBytes {
		return orchestratorErrorOutcome("prompt exceeds size limit")
	}

	command := strings.TrimSpace(args.Command)
	windowName := strings.TrimSpace(args.Name)
	var extraEnv []string
	if strings.TrimSpace(args.Agent) != "" {
		var defaultName string
		var err error
		command, extraEnv, defaultName, err = buildOrchestratorAgentLaunch(args.Agent, args.AgentArgs, args.Yolo)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		if windowName == "" {
			windowName = defaultName
		}
	}
	envList, err := buildOrchestratorEnvList(args.Env, args.OrchestratorMCP, extraEnv)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	fallbackCwd := c.callerFallbackCwd(ctx, "")
	cwd, err := resolveOrchestratorCwd(args.Cwd, fallbackCwd)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	if err := ensureServer(
		session,
		createWindowOptions{
			name:    windowName,
			cwd:     cwd,
			command: command,
			args:    args.Args,
			env:     envList,
		},
		serverUpdatePolicyNever,
		false,
		defaultColumns,
		defaultRows,
		false,
	); err != nil {
		return orchestratorErrorOutcome("failed to create session %q: %v", session, err)
	}
	_, windows, _, _ := c.fetchWindows(ctx, session)
	result := map[string]any{
		"created": true,
		"session": session,
		"windows": c.buildWindowInfos(ctx, windows, "", false, 0, session),
	}
	if args.Prompt != "" && len(windows) > 0 {
		if err := c.deliverInitialPrompt(ctx, session, windows[0].ID, args.Prompt); err != nil {
			result["promptSent"] = false
			result["promptError"] = err.Error()
		} else {
			result["promptSent"] = true
		}
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolKillSession(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session   string `json:"session"`
		AllowSelf bool   `json:"allow_self"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if err := c.ensureHomeSessionOrchestratorEnabled(ctx); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	session := strings.TrimSpace(args.Session)
	if err := validateSessionName(session); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if c.defaultSession != "" && session == c.defaultSession && !args.AllowSelf {
		return orchestratorErrorOutcome("refusing to kill your own session %q without `allow_self: true`", session)
	}
	if _, err := c.controlRoundTrip(ctx, session, controlMessage{Type: "shutdown"}); err != nil {
		return orchestratorErrorOutcome("failed to stop session %q: %v", session, err)
	}
	stopped := false
	if _, sock, err := c.resolveTargetSession(session); err == nil && sock != "" {
		stopped = waitForSocketExit(sock, serverExitWaitTimeout)
	} else {
		stopped = waitForServerExit(session, serverExitWaitTimeout)
	}
	return orchestratorJSONOutcome(map[string]any{
		"session": session,
		"stopped": stopped,
	})
}

func waitForSocketExit(socket string, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("unix", socket, 50*time.Millisecond)
		if err != nil {
			return true
		}
		_ = conn.Close()
		time.Sleep(25 * time.Millisecond)
	}
	return false
}

func (c *orchestratorClient) toolListAvailableAgents(ctx context.Context) orchestratorToolOutcome {
	if err := c.ensureHomeSessionOrchestratorEnabled(ctx); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	return orchestratorJSONOutcome(map[string]any{
		"agents": listAvailableOrchestratorAgents(),
	})
}

func (c *orchestratorClient) toolListWindows(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session        string `json:"session"`
		IncludePreview bool   `json:"include_preview"`
		PreviewLines   int    `json:"preview_lines"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	previewLines := args.PreviewLines
	if previewLines <= 0 {
		previewLines = orchestratorDefaultPreviewLines
	}
	if previewLines > orchestratorMaxPreviewLines {
		previewLines = orchestratorMaxPreviewLines
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	infos := c.buildWindowInfos(ctx, windows, callerID, args.IncludePreview, previewLines, args.Session)
	return orchestratorJSONOutcome(map[string]any{
		"session":        session,
		"callerWindowId": callerID,
		"windows":        infos,
	})
}

func (c *orchestratorClient) callerFallbackCwd(ctx context.Context, session string) string {
	_, windows, callerID, err := c.fetchWindows(ctx, session)
	if err != nil {
		return ""
	}
	if callerID != "" {
		for _, w := range windows {
			if w.ID == callerID && w.CurrentPath != "" {
				return w.CurrentPath
			}
		}
	}
	for _, w := range windows {
		if w.Active && w.CurrentPath != "" {
			return w.CurrentPath
		}
	}
	return ""
}

func (c *orchestratorClient) toolCreateWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session         string            `json:"session"`
		CreateSession   bool              `json:"create_session"`
		Name            string            `json:"name"`
		Cwd             string            `json:"cwd"`
		Agent           string            `json:"agent"`
		AgentArgs       []string          `json:"agent_args"`
		Yolo            bool              `json:"yolo"`
		Command         string            `json:"command"`
		Args            []string          `json:"args"`
		Env             map[string]string `json:"env"`
		Prompt          string            `json:"prompt"`
		Background      *bool             `json:"background"`
		OrchestratorMCP *bool             `json:"orchestrator_mcp"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	modes := 0
	if strings.TrimSpace(args.Agent) != "" {
		modes++
	}
	if strings.TrimSpace(args.Command) != "" {
		modes++
	}
	if len(args.Args) > 0 {
		modes++
	}
	if modes > 1 {
		return orchestratorErrorOutcome("specify at most one of `agent`, `command`, or `args`")
	}
	if len(args.Prompt) > orchestratorMaxPromptTextBytes {
		return orchestratorErrorOutcome("prompt exceeds size limit")
	}

	command := strings.TrimSpace(args.Command)
	windowName := strings.TrimSpace(args.Name)
	var extraEnv []string
	if strings.TrimSpace(args.Agent) != "" {
		var defaultName string
		var err error
		command, extraEnv, defaultName, err = buildOrchestratorAgentLaunch(args.Agent, args.AgentArgs, args.Yolo)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		if windowName == "" {
			windowName = defaultName
		}
	}
	envList, err := buildOrchestratorEnvList(args.Env, args.OrchestratorMCP, extraEnv)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	background := true
	if args.Background != nil {
		background = *args.Background
	}

	// Optionally bootstrap a missing target session when create_session is set.
	targetSession := strings.TrimSpace(args.Session)
	if args.CreateSession && targetSession != "" {
		if err := validateSessionName(targetSession); err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		if _, err := queryRunningServerStatus(targetSession); err != nil {
			cwd, cwdErr := resolveOrchestratorCwd(args.Cwd, c.callerFallbackCwd(ctx, ""))
			if cwdErr != nil {
				return orchestratorErrorOutcome("%v", cwdErr)
			}
			if err := ensureServer(
				targetSession,
				createWindowOptions{
					name:    windowName,
					cwd:     cwd,
					command: command,
					args:    args.Args,
					env:     envList,
				},
				serverUpdatePolicyNever,
				false,
				defaultColumns,
				defaultRows,
				false,
			); err != nil {
				return orchestratorErrorOutcome("failed to start session %q: %v", targetSession, err)
			}
			session, windows, _, err := c.fetchWindows(ctx, targetSession)
			if err != nil || len(windows) == 0 {
				return orchestratorErrorOutcome("created session %q, but failed to read initial window: %v", targetSession, err)
			}
			created := windows[0]
			result := map[string]any{
				"session":        session,
				"sessionCreated": true,
				"window":         classifyOrchestratorWindow(created, nil, "", orchestratorNow()),
			}
			if args.Prompt != "" {
				if sendErr := c.deliverInitialPrompt(ctx, targetSession, created.ID, args.Prompt); sendErr != nil {
					result["promptSent"] = false
					result["promptError"] = sendErr.Error()
				} else {
					result["promptSent"] = true
				}
			}
			return orchestratorJSONOutcome(result)
		}
	}

	fallbackCwd := c.callerFallbackCwd(ctx, targetSession)
	cwd, err := resolveOrchestratorCwd(args.Cwd, fallbackCwd)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, targetSession, controlMessage{
		Type:       "create_window",
		Name:       windowName,
		Cwd:        cwd,
		Command:    command,
		Args:       args.Args,
		Env:        envList,
		Background: background,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to create window: %v", err)
	}
	if resp.Window == nil {
		return orchestratorErrorOutcome("server returned no window snapshot")
	}
	promptSent := false
	promptErr := ""
	if args.Prompt != "" {
		if err := c.deliverInitialPrompt(ctx, targetSession, resp.Window.ID, args.Prompt); err != nil {
			promptErr = err.Error()
		} else {
			promptSent = true
		}
	}
	result := map[string]any{
		"session": resp.Session,
		"window":  classifyOrchestratorWindow(*resp.Window, nil, "", orchestratorNow()),
	}
	if args.Prompt != "" {
		result["promptSent"] = promptSent
		if promptErr != "" {
			result["promptError"] = promptErr
		}
	}
	return orchestratorJSONOutcome(result)
}

// deliverInitialPrompt waits briefly for a newly created window to emit its
// first output and settle before injecting an initial prompt, so shells and
// TUIs do not drop early bytes during startup.
func (c *orchestratorClient) deliverInitialPrompt(
	ctx context.Context,
	session string,
	windowID string,
	text string,
) error {
	deadline := time.Now().Add(orchestratorBootWaitMax)
	var lastWritten int64
	var sawOutputAt time.Time
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for time.Now().Before(deadline) {
		resp, err := c.controlRoundTrip(ctx, session, controlMessage{
			Type:       "read_window",
			WindowID:   windowID,
			Lines:      20,
			ScreenOnly: true,
		})
		if err != nil {
			return err
		}
		if resp.Window != nil && resp.Window.ProgramStatusReporter &&
			resp.Window.ProgramStatus != nil && resp.Window.ProgramStatus.State == "idle" {
			break
		}
		if resp.WindowContent != nil {
			if resp.WindowContent.WrittenBytes != lastWritten {
				lastWritten = resp.WindowContent.WrittenBytes
				if lastWritten > 0 {
					sawOutputAt = time.Now()
				}
			} else if lastWritten > 0 && time.Since(sawOutputAt) >= orchestratorBootSettle {
				break
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
		}
	}
	_, err := c.injectTerminalPrompt(ctx, session, windowID, text, true, nil)
	return err
}

func (c *orchestratorClient) toolSelectWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session string `json:"session"`
		Window  string `json:"window"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	target := strings.TrimSpace(args.Window)
	if target == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	lower := strings.ToLower(target)
	req := controlMessage{Type: "select_window"}
	if lower == "next" || lower == "previous" || lower == "prev" || lower == "last" {
		req.WindowID = lower
	} else {
		_, windows, callerID, err := c.fetchWindows(ctx, args.Session)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		resolved, err := resolveWindowTarget(windows, callerID, target)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		req.WindowID = resolved.ID
	}
	if _, err := c.controlRoundTrip(ctx, args.Session, req); err != nil {
		return orchestratorErrorOutcome("failed to select window: %v", err)
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorJSONOutcome(map[string]any{"selected": true})
	}
	var active *orchestratorWindowInfo
	for _, w := range windows {
		if w.Active {
			info := classifyOrchestratorWindow(w, nil, callerID, orchestratorNow())
			active = &info
			break
		}
	}
	return orchestratorJSONOutcome(map[string]any{
		"session":      session,
		"activeWindow": active,
	})
}

func (c *orchestratorClient) toolRenameWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session string `json:"session"`
		Window  string `json:"window"`
		Name    string `json:"name"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Name) == "" {
		return orchestratorErrorOutcome("`name` is required")
	}
	_, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	target := strings.TrimSpace(args.Window)
	if target == "" && callerID != "" {
		target = "self"
	}
	resolved, err := resolveWindowTarget(windows, callerID, target)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, args.Session, controlMessage{
		Type:     "rename_window",
		WindowID: resolved.ID,
		Name:     args.Name,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to rename window: %v", err)
	}
	var info *orchestratorWindowInfo
	if resp.Window != nil {
		classified := classifyOrchestratorWindow(*resp.Window, nil, callerID, orchestratorNow())
		info = &classified
	}
	return orchestratorJSONOutcome(map[string]any{
		"session": resp.Session,
		"window":  info,
	})
}

func (c *orchestratorClient) toolCloseWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session   string `json:"session"`
		Window    string `json:"window"`
		AllowSelf bool   `json:"allow_self"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Window) == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if callerID != "" && resolved.ID == callerID && !args.AllowSelf {
		return orchestratorErrorOutcome("refusing to close your own window %s without `allow_self: true`", resolved.ID)
	}
	if _, err := c.controlRoundTrip(ctx, args.Session, controlMessage{
		Type:     "close_window",
		WindowID: resolved.ID,
	}); err != nil {
		return orchestratorErrorOutcome("failed to close window %s: %v", resolved.ID, err)
	}
	result := map[string]any{
		"session":      session,
		"closedWindow": resolved.ID,
		"closedName":   resolved.Name,
	}
	if _, remaining, _, listErr := c.fetchWindows(ctx, args.Session); listErr == nil {
		result["remainingWindows"] = len(remaining)
		for _, w := range remaining {
			if w.Active {
				result["activeWindowId"] = w.ID
				break
			}
		}
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolReadWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session           string `json:"session"`
		Window            string `json:"window"`
		Lines             int    `json:"lines"`
		IncludeScrollback *bool  `json:"include_scrollback"`
		ScreenOnly        bool   `json:"screen_only"`
		MaxChars          int    `json:"max_chars"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	lines := args.Lines
	if lines <= 0 {
		lines = orchestratorDefaultLines
	}
	if lines > orchestratorMaxReadLines {
		lines = orchestratorMaxReadLines
	}
	maxChars := args.MaxChars
	if maxChars <= 0 {
		maxChars = orchestratorDefaultMaxChars
	}
	if maxChars < orchestratorMinMaxChars {
		maxChars = orchestratorMinMaxChars
	}
	if maxChars > orchestratorMaxMaxChars {
		maxChars = orchestratorMaxMaxChars
	}
	includeScrollback := !args.ScreenOnly
	if args.IncludeScrollback != nil {
		includeScrollback = *args.IncludeScrollback && !args.ScreenOnly
	}

	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	if resolved.NativeAcpBridgeID != "" {
		tr, err := acpBridgeTranscript(ctx, resolved.NativeAcpBridgeID, lines, maxChars)
		if err != nil {
			return orchestratorErrorOutcome("failed to read native ACP window %s: %v", resolved.ID, err)
		}
		info := classifyOrchestratorWindow(resolved, &tr.Bridge, callerID, orchestratorNow())
		return orchestratorJSONOutcome(map[string]any{
			"session":    session,
			"window":     info,
			"transcript": tr.Items,
			"truncated":  tr.Truncated,
		})
	}

	resp, err := c.controlRoundTrip(ctx, args.Session, controlMessage{
		Type:              "read_window",
		WindowID:          resolved.ID,
		Lines:             lines,
		IncludeScrollback: &includeScrollback,
		ScreenOnly:        args.ScreenOnly,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to read window %s: %v", resolved.ID, err)
	}
	snap := resolved
	if resp.Window != nil {
		snap = *resp.Window
	}
	info := classifyOrchestratorWindow(snap, nil, callerID, orchestratorNow())
	content := resp.WindowContent
	if content == nil {
		content = &windowContentSnapshot{}
	}
	text := strings.Join(content.Lines, "\n")
	truncated := content.Truncated
	if len(text) > maxChars {
		text = trimUTF8Suffix(text, maxChars)
		truncated = true
	}
	return orchestratorJSONOutcome(map[string]any{
		"session":         session,
		"window":          info,
		"screen":          text,
		"lineCount":       len(content.Lines),
		"totalLines":      content.TotalLines,
		"truncated":       truncated,
		"width":           content.Width,
		"height":          content.Height,
		"cursorRow":       content.CursorRow,
		"cursorCol":       content.CursorCol,
		"alternateScreen": content.AlternateScreen,
		"bracketedPaste":  content.BracketedPaste,
	})
}

func (c *orchestratorClient) injectTerminalPrompt(
	ctx context.Context,
	session string,
	windowID string,
	text string,
	submit bool,
	bracketedPasteOverride *bool,
) (usedBracketedPaste bool, err error) {
	usePaste := false
	if bracketedPasteOverride != nil {
		usePaste = *bracketedPasteOverride
	} else {
		// Auto-detect bracketed paste from the window's live DEC mode 2004.
		if resp, readErr := c.controlRoundTrip(ctx, session, controlMessage{
			Type:       "read_window",
			WindowID:   windowID,
			Lines:      1,
			ScreenOnly: true,
		}); readErr == nil && resp.WindowContent != nil {
			usePaste = resp.WindowContent.BracketedPaste
		}
	}

	payload := text
	if usePaste {
		// Prevent literal paste-end sequences inside payload from terminating
		// bracketed paste framing prematurely.
		sanitized := strings.ReplaceAll(text, "\x1b[201~", "")
		sanitized = strings.ReplaceAll(sanitized, "\x9b201~", "")
		payload = "\x1b[200~" + sanitized + "\x1b[201~"
	}
	if payload != "" {
		if _, err := c.controlRoundTrip(ctx, session, controlMessage{
			Type:           "inject_input",
			WindowID:       windowID,
			Data:           payload,
			BracketedPaste: usePaste,
		}); err != nil {
			return usePaste, err
		}
	}
	if submit {
		if usePaste && orchestratorPasteDelay > 0 {
			timer := time.NewTimer(orchestratorPasteDelay)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				return usePaste, ctx.Err()
			}
		}
		if _, err := c.controlRoundTrip(ctx, session, controlMessage{
			Type:     "inject_input",
			WindowID: windowID,
			Data:     "\r",
		}); err != nil {
			return usePaste, err
		}
	}
	return usePaste, nil
}

func (c *orchestratorClient) toolSendPrompt(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session        string `json:"session"`
		Window         string `json:"window"`
		Text           string `json:"text"`
		Submit         *bool  `json:"submit"`
		BracketedPaste *bool  `json:"bracketed_paste"`
		WaitSeconds    int    `json:"wait_seconds"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Window) == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	if args.Text == "" || len(args.Text) > orchestratorMaxPromptTextBytes {
		return orchestratorErrorOutcome("`text` is required and must be within size limits")
	}
	submit := true
	if args.Submit != nil {
		submit = *args.Submit
	}
	waitSeconds := min(max(args.WaitSeconds, 0), orchestratorAcpMaxPromptWaitSeconds)

	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	if resolved.NativeAcpBridgeID != "" {
		acpResp, err := acpBridgePrompt(ctx, resolved.NativeAcpBridgeID, resolved.AgentSessionID, args.Text, waitSeconds)
		if err != nil {
			return orchestratorErrorOutcome("failed to prompt native ACP window %s: %v", resolved.ID, err)
		}
		return orchestratorJSONOutcome(map[string]any{
			"session":    session,
			"windowId":   resolved.ID,
			"kind":       "native_acp",
			"status":     acpResp.Status,
			"sessionId":  acpResp.SessionID,
			"stopReason": acpResp.StopReason,
			"message":    acpResp.Message,
			"error":      acpResp.Error,
		})
	}

	var preInputWritten *int64
	if waitSeconds > 0 {
		if resp, readErr := c.controlRoundTrip(ctx, args.Session, controlMessage{
			Type:       "read_window",
			WindowID:   resolved.ID,
			Lines:      1,
			ScreenOnly: true,
		}); readErr == nil && resp.WindowContent != nil {
			w := resp.WindowContent.WrittenBytes
			preInputWritten = &w
		}
	}
	usedPaste, err := c.injectTerminalPrompt(ctx, args.Session, resolved.ID, args.Text, submit, args.BracketedPaste)
	if err != nil {
		return orchestratorErrorOutcome("failed to inject prompt into window %s: %v", resolved.ID, err)
	}
	result := map[string]any{
		"session":        session,
		"windowId":       resolved.ID,
		"kind":           "terminal",
		"sent":           true,
		"submitted":      submit,
		"bracketedPaste": usedPaste,
	}
	if waitSeconds > 0 {
		waitRes := c.waitForWindowsInternal(ctx, args.Session, []string{resolved.ID}, "any", "idle_or_blocked", "", 1.0, float64(waitSeconds), true, true, preInputWritten)
		result["wait"] = waitRes
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolSendKeys(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session string   `json:"session"`
		Window  string   `json:"window"`
		Keys    []string `json:"keys"`
		DelayMs *int     `json:"delay_ms"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Window) == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	parsed, err := parseOrchestratorKeySequence(args.Keys)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	delayMs := 25
	if args.DelayMs != nil {
		delayMs = min(max(*args.DelayMs, 0), 2000)
	}

	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	if resolved.NativeAcpBridgeID != "" {
		wantsCancel := false
		for _, seq := range parsed {
			if len(seq) == 1 && (seq[0] == 0x03 || seq[0] == 0x1b) {
				wantsCancel = true
				break
			}
		}
		if !wantsCancel {
			return orchestratorErrorOutcome("window %s is a native ACP chat; use send_prompt for text or send_keys with \"Ctrl+C\"/\"Escape\" to cancel a turn", resolved.ID)
		}
		cancelResp, err := acpBridgeCancel(ctx, resolved.NativeAcpBridgeID, resolved.AgentSessionID)
		if err != nil {
			return orchestratorErrorOutcome("failed to cancel native ACP window %s: %v", resolved.ID, err)
		}
		return orchestratorJSONOutcome(map[string]any{
			"session":   session,
			"windowId":  resolved.ID,
			"kind":      "native_acp",
			"status":    cancelResp.Status,
			"sessionId": cancelResp.SessionID,
		})
	}

	for i, seq := range parsed {
		if _, err := c.controlRoundTrip(ctx, args.Session, controlMessage{
			Type:     "inject_input",
			WindowID: resolved.ID,
			Data:     string(seq),
		}); err != nil {
			return orchestratorErrorOutcome("failed to send key %d to window %s: %v", i, resolved.ID, err)
		}
		if delayMs > 0 && i+1 < len(parsed) {
			timer := time.NewTimer(time.Duration(delayMs) * time.Millisecond)
			select {
			case <-timer.C:
			case <-ctx.Done():
				timer.Stop()
				return orchestratorErrorOutcome("cancelled")
			}
		}
	}
	return orchestratorJSONOutcome(map[string]any{
		"session":  session,
		"windowId": resolved.ID,
		"keysSent": len(parsed),
	})
}

func (c *orchestratorClient) toolBroadcastPrompt(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session        string   `json:"session"`
		Windows        []string `json:"windows"`
		Text           string   `json:"text"`
		Submit         *bool    `json:"submit"`
		BracketedPaste *bool    `json:"bracketed_paste"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if len(args.Windows) == 0 {
		return orchestratorErrorOutcome("`windows` must contain at least one target")
	}
	if args.Text == "" || len(args.Text) > orchestratorMaxPromptTextBytes {
		return orchestratorErrorOutcome("`text` is required and must be within size limits")
	}
	submit := true
	if args.Submit != nil {
		submit = *args.Submit
	}

	session, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	targets, err := resolveWindowTargetList(windows, callerID, args.Windows)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if len(targets) == 0 {
		return orchestratorErrorOutcome("no target windows matched")
	}
	if len(targets) > orchestratorMaxBroadcastTargets {
		return orchestratorErrorOutcome("too many broadcast targets (%d, max %d)", len(targets), orchestratorMaxBroadcastTargets)
	}

	type delivery struct {
		WindowID string `json:"windowId"`
		Name     string `json:"name"`
		Kind     string `json:"kind"`
		OK       bool   `json:"ok"`
		Error    string `json:"error,omitempty"`
	}
	results := make([]delivery, len(targets))
	var wg sync.WaitGroup
	for i, target := range targets {
		wg.Add(1)
		go func(idx int, w windowSnapshot) {
			defer wg.Done()
			d := delivery{WindowID: w.ID, Name: w.Name, Kind: "terminal"}
			if w.NativeAcpBridgeID != "" {
				d.Kind = "native_acp"
				if _, err := acpBridgePrompt(ctx, w.NativeAcpBridgeID, w.AgentSessionID, args.Text, 0); err != nil {
					d.Error = err.Error()
				} else {
					d.OK = true
				}
			} else {
				if _, err := c.injectTerminalPrompt(ctx, args.Session, w.ID, args.Text, submit, args.BracketedPaste); err != nil {
					d.Error = err.Error()
				} else {
					d.OK = true
				}
			}
			results[idx] = d
		}(i, target)
	}
	wg.Wait()
	return orchestratorJSONOutcome(map[string]any{
		"session": session,
		"results": results,
	})
}

func resolveWindowTargetList(
	windows []windowSnapshot,
	callerWindowID string,
	specs []string,
) ([]windowSnapshot, error) {
	seen := map[string]bool{}
	out := make([]windowSnapshot, 0, len(specs))
	add := func(w windowSnapshot) {
		if !seen[w.ID] {
			seen[w.ID] = true
			out = append(out, w)
		}
	}
	if len(specs) == 0 {
		for _, w := range windows {
			if callerWindowID != "" && w.ID == callerWindowID {
				continue
			}
			add(w)
		}
		return out, nil
	}
	for _, spec := range specs {
		trimmed := strings.ToLower(strings.TrimSpace(spec))
		if trimmed == "*" || trimmed == "all" {
			for _, w := range windows {
				if callerWindowID != "" && w.ID == callerWindowID {
					continue
				}
				add(w)
			}
			continue
		}
		resolved, err := resolveWindowTarget(windows, callerWindowID, spec)
		if err != nil {
			return nil, err
		}
		add(resolved)
	}
	return out, nil
}

type orchestratorWaitMatch struct {
	WindowID string                  `json:"windowId"`
	Name     string                  `json:"name,omitempty"`
	Matched  bool                    `json:"matched"`
	Reason   string                  `json:"reason,omitempty"`
	Window   *orchestratorWindowInfo `json:"window,omitempty"`
}

type orchestratorWaitResult struct {
	Session   string                  `json:"session"`
	Condition string                  `json:"condition"`
	Mode      string                  `json:"mode"`
	TimedOut  bool                    `json:"timedOut"`
	ElapsedMs int64                   `json:"elapsedMs"`
	Windows   []orchestratorWaitMatch `json:"windows"`
}

func (c *orchestratorClient) toolWaitForWindows(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Session        string   `json:"session"`
		Windows        []string `json:"windows"`
		Mode           string   `json:"mode"`
		Condition      string   `json:"condition"`
		Pattern        string   `json:"pattern"`
		QuietSeconds   *float64 `json:"quiet_seconds"`
		TimeoutSeconds *float64 `json:"timeout_seconds"`
		IncludePreview *bool    `json:"include_preview"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	mode := strings.ToLower(strings.TrimSpace(args.Mode))
	if mode == "" {
		mode = "any"
	}
	if mode != "any" && mode != "all" {
		return orchestratorErrorOutcome("`mode` must be \"any\" or \"all\"")
	}
	condition := strings.ToLower(strings.TrimSpace(args.Condition))
	if condition == "" {
		condition = "idle_or_blocked"
	}
	switch condition {
	case "idle_or_blocked", "idle", "blocked", "pattern", "changed", "closed":
	default:
		return orchestratorErrorOutcome("unsupported condition %q", condition)
	}
	if condition == "pattern" && strings.TrimSpace(args.Pattern) == "" {
		return orchestratorErrorOutcome("`pattern` is required when `condition` is \"pattern\"")
	}
	if condition == "pattern" {
		if _, err := regexp.Compile(args.Pattern); err != nil {
			return orchestratorErrorOutcome("invalid pattern: %v", err)
		}
	}
	quietSec := 2.0
	if args.QuietSeconds != nil {
		quietSec = min(max(*args.QuietSeconds, 0.5), 30)
	}
	timeoutSec := 30.0
	if args.TimeoutSeconds != nil {
		timeoutSec = min(max(*args.TimeoutSeconds, 1), 300)
	}
	includePreview := true
	if args.IncludePreview != nil {
		includePreview = *args.IncludePreview
	}

	_, windows, callerID, err := c.fetchWindows(ctx, args.Session)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	targets, err := resolveWindowTargetList(windows, callerID, args.Windows)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if len(targets) == 0 {
		return orchestratorErrorOutcome("no windows to watch")
	}
	ids := make([]string, len(targets))
	for i, t := range targets {
		ids[i] = t.ID
	}
	res := c.waitForWindowsInternal(ctx, args.Session, ids, mode, condition, args.Pattern, quietSec, timeoutSec, includePreview, false, nil)
	return orchestratorJSONOutcome(res)
}

func (c *orchestratorClient) waitForWindowsInternal(
	ctx context.Context,
	requestedSession string,
	targetIDs []string,
	mode string,
	condition string,
	pattern string,
	quietSec float64,
	timeoutSec float64,
	includePreview bool,
	requireFreshQuiet bool,
	initialWritten *int64,
) orchestratorWaitResult {
	start := time.Now()
	var compiled *regexp.Regexp
	if condition == "pattern" && pattern != "" {
		compiled, _ = regexp.Compile(pattern)
	}

	type windowBaseline struct {
		name           string
		writtenBytes   int64
		lastChange     time.Time
		sawActivity    bool
		status         string
		statusDetail   string
		completedTurns uint64
		notifCount     int
	}
	baselines := make(map[string]*windowBaseline, len(targetIDs))
	sessionName := requestedSession

	readWindowMeta := func(id string, snap windowSnapshot) (written int64, text string, acpInfo *acpBridgeInfo) {
		if snap.NativeAcpBridgeID != "" {
			if condition == "pattern" {
				if tr, err := acpBridgeTranscript(ctx, snap.NativeAcpBridgeID, 40, 16000); err == nil {
					acpInfo = &tr.Bridge
					var b strings.Builder
					for _, item := range tr.Items {
						if item.Text != "" {
							b.WriteString(item.Text)
							b.WriteByte('\n')
						}
					}
					text = b.String()
				}
			} else if st, err := acpBridgeStatus(snap.NativeAcpBridgeID); err == nil {
				acpInfo = &st
			}
			return 0, text, acpInfo
		}
		needText := condition == "pattern"
		lines := 1
		if needText {
			lines = 200
		}
		if resp, err := c.controlRoundTrip(ctx, requestedSession, controlMessage{
			Type:       "read_window",
			WindowID:   id,
			Lines:      lines,
			ScreenOnly: !needText,
		}); err == nil && resp.WindowContent != nil {
			written = resp.WindowContent.WrittenBytes
			if needText {
				text = strings.Join(resp.WindowContent.Lines, "\n")
			}
		}
		return written, text, nil
	}

	evaluate := func(initPass bool) ([]orchestratorWaitMatch, bool) {
		sess, windows, callerID, err := c.fetchWindows(ctx, requestedSession)
		if err != nil {
			return nil, false
		}
		if sess != "" {
			sessionName = sess
		}
		byID := make(map[string]windowSnapshot, len(windows))
		for _, w := range windows {
			byID[w.ID] = w
		}
		now := orchestratorNow()
		matches := make([]orchestratorWaitMatch, 0, len(targetIDs))
		matchedCount := 0

		for _, id := range targetIDs {
			snap, open := byID[id]
			base := baselines[id]
			if !open {
				name := ""
				if base != nil {
					name = base.name
				}
				matched := condition == "closed" || condition == "idle_or_blocked" || condition == "changed"
				reason := ""
				if matched {
					reason = "closed"
					matchedCount++
				}
				matches = append(matches, orchestratorWaitMatch{
					WindowID: id,
					Name:     name,
					Matched:  matched,
					Reason:   reason,
				})
				continue
			}

			written, text, acpInfo := readWindowMeta(id, snap)
			info := classifyOrchestratorWindow(snap, acpInfo, callerID, now)

			if base == nil {
				var completed uint64
				if acpInfo != nil {
					completed = acpInfo.CompletedTurns
				}
				baseWritten := written
				sawInitialActivity := false
				if initialWritten != nil && len(targetIDs) == 1 {
					baseWritten = *initialWritten
					if written != baseWritten {
						baseWritten = written
						sawInitialActivity = true
					}
				}
				base = &windowBaseline{
					name:           snap.Name,
					writtenBytes:   baseWritten,
					lastChange:     start,
					sawActivity:    sawInitialActivity,
					status:         info.Status,
					statusDetail:   info.StatusDetail,
					completedTurns: completed,
					notifCount:     len(snap.Notifications),
				}
				baselines[id] = base
			} else {
				base.name = snap.Name
				if written != base.writtenBytes {
					base.writtenBytes = written
					base.lastChange = time.Now()
					base.sawActivity = true
				}
			}

			matched := false
			reason := ""
			switch condition {
			case "closed":
				// Handled above when !open.
			case "pattern":
				if compiled != nil && compiled.MatchString(text) {
					matched = true
					reason = "pattern_matched"
				}
			case "changed":
				if !initPass {
					var completed uint64
					if acpInfo != nil {
						completed = acpInfo.CompletedTurns
					}
					if base.sawActivity || info.Status != base.status || info.StatusDetail != base.statusDetail ||
						completed != base.completedTurns || len(snap.Notifications) > base.notifCount {
						matched = true
						reason = "changed"
					}
				}
			case "blocked":
				if info.Status == "blocked" || len(snap.Notifications) > base.notifCount {
					matched = true
					reason = firstNonEmptyString(info.StatusDetail, "blocked")
				}
			case "idle", "idle_or_blocked":
				if condition == "idle_or_blocked" && info.Status == "blocked" {
					matched = true
					reason = firstNonEmptyString(info.StatusDetail, "blocked")
				} else if snap.NativeAcpBridgeID != "" {
					if info.Status == "idle" || info.Status == "exited" {
						matched = true
						reason = info.Status
					}
				} else if snap.ProgramStatusReporter && snap.ProgramStatus != nil {
					if !requireFreshQuiet || time.Since(start) >= 350*time.Millisecond {
						switch snap.ProgramStatus.State {
						case "done", "idle", "error":
							matched = true
							reason = snap.ProgramStatus.State
						}
					}
				} else if info.Status != "working" && info.Status != "blocked" {
					quietFor := time.Since(base.lastChange).Seconds()
					// Wait at least quietSec after the last observed byte change;
					// only treat an already-idle window as settled immediately when
					// we did not just inject input into it.
					if quietFor >= quietSec || (!requireFreshQuiet && !base.sawActivity && info.IdleSeconds >= int64(quietSec)) {
						matched = true
						reason = info.Status
					}
				}
			}

			if matched {
				matchedCount++
			}
			infoCopy := info
			matches = append(matches, orchestratorWaitMatch{
				WindowID: id,
				Name:     snap.Name,
				Matched:  matched,
				Reason:   reason,
				Window:   &infoCopy,
			})
		}

		done := (mode == "any" && matchedCount > 0) || (mode == "all" && matchedCount == len(targetIDs))
		return matches, done
	}

	deadline := start.Add(time.Duration(timeoutSec * float64(time.Second)))
	matches, done := evaluate(true)
	timedOut := false

	if !done {
		ticker := time.NewTicker(orchestratorWaitPoll)
		defer ticker.Stop()
		for !done {
			if time.Now().After(deadline) {
				timedOut = true
				break
			}
			select {
			case <-ctx.Done():
				timedOut = true
				done = true
			case <-ticker.C:
				matches, done = evaluate(false)
			}
		}
	}

	if includePreview {
		for i := range matches {
			if matches[i].Window == nil {
				continue
			}
			w := windowSnapshot{
				ID:                matches[i].Window.ID,
				NativeAcpBridgeID: "",
			}
			if matches[i].Window.Acp != nil {
				w.NativeAcpBridgeID = matches[i].Window.Acp.BridgeID
			}
			matches[i].Window.Preview = c.fetchWindowPreview(ctx, requestedSession, w, orchestratorDefaultPreviewLines)
		}
	}

	return orchestratorWaitResult{
		Session:   sessionName,
		Condition: condition,
		Mode:      mode,
		TimedOut:  timedOut,
		ElapsedMs: time.Since(start).Milliseconds(),
		Windows:   matches,
	}
}
