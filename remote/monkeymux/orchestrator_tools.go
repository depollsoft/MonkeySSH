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
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	orchestratorDefaultColumns       = 140
	orchestratorDefaultRows          = 42
	orchestratorDefaultMaxChars      = 24000
	orchestratorMinMaxChars          = 256
	orchestratorMaxMaxChars          = 100000
	orchestratorDefaultPreviewLines  = 5
	orchestratorMaxPreviewLines      = 20
	orchestratorMaxBroadcastTargets  = 32
	orchestratorMaxPromptTextBytes   = 256 * 1024
	orchestratorMaxPatternBytes      = 256
	orchestratorWaitPollInterval     = 200 * time.Millisecond
	orchestratorInitialPromptBootMax = 15 * time.Second
	orchestratorInitialPromptSettle  = 800 * time.Millisecond
	orchestratorShellPromptSettle    = 300 * time.Millisecond
	orchestratorPasteSubmitDelay     = 60 * time.Millisecond
)

var (
	orchestratorDialTimeout           = 2 * time.Second
	orchestratorCallTimeout           = 15 * time.Second
	orchestratorPasteDelay            = orchestratorPasteSubmitDelay
	orchestratorWaitPoll              = orchestratorWaitPollInterval
	orchestratorBootWaitMax           = orchestratorInitialPromptBootMax
	orchestratorBootSettle            = orchestratorInitialPromptSettle
	orchestratorShellSettle           = orchestratorShellPromptSettle
	orchestratorNow                   = time.Now
	orchestratorLookPath              = exec.LookPath
	orchestratorListSessions          = listRunningSessions
	orchestratorRecentSessionsForTool = recentSessionsProvider
)

type orchestratorClient struct {
	defaultSocket  string
	defaultSession string
	windowID       string
	windowToken    string
	bridgeID       string
	sessionScope   string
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
	var taskToken string
	if tool == "report_task_status" && c.bridgeID == "" {
		taskToken = c.windowToken
	}
	taskInput, err := c.checkHomeOrchestrator(ctx, taskToken)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	properties := orchestratorToolProperties(tool)
	if properties == nil {
		return orchestratorErrorOutcome("unknown tool %q", tool)
	}
	// Enforce additionalProperties: false before dispatch. Ignoring an
	// unrecognized selector could run a command in the current workspace.
	if len(rawArgs) > 0 {
		var args map[string]json.RawMessage
		if json.Unmarshal(rawArgs, &args) != nil {
			return orchestratorErrorOutcome("invalid arguments")
		}
		for key := range args {
			if _, ok := properties[key]; !ok {
				return orchestratorErrorOutcome("unknown argument %q for %s", key, tool)
			}
		}
	}
	switch tool {
	case "list_workspaces":
		return c.toolListWorkspaces(ctx, rawArgs)
	case "create_workspace":
		return c.toolCreateWorkspace(ctx, rawArgs)
	case "kill_workspace":
		return c.toolKillWorkspace(ctx, rawArgs)
	case "list_available_agents":
		return c.toolListAvailableAgents(ctx)
	case "list_recent_sessions":
		return c.toolListRecentSessions(ctx, rawArgs)
	case "report_task_status":
		return c.toolReportTaskStatus(ctx, rawArgs, taskInput)
	case "list_windows":
		return c.toolListWindows(ctx, rawArgs)
	case "create_window":
		return c.toolCreateWindow(ctx, rawArgs)
	case "configure_window":
		return c.toolConfigureWindow(ctx, rawArgs)
	case "resize_window":
		return c.toolResizeWindow(ctx, rawArgs)
	case "select_window":
		return c.toolSelectWindow(ctx, rawArgs)
	case "rename_window":
		return c.toolRenameWindow(ctx, rawArgs)
	case "set_worktree":
		return c.toolSetWorktree(ctx, rawArgs)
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
	case "watch_windows":
		return c.toolWatchWindows(ctx, rawArgs)
	case "notify_user":
		return c.toolNotifyUser(ctx, rawArgs)
	case "report_artifact":
		return c.toolReportArtifact(ctx, rawArgs)
	case "remove_artifact":
		return c.toolRemoveArtifact(ctx, rawArgs)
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
		return "", "", errors.New("no MonkeyMux workspaces are running; call create_workspace first")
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
	return "", "", fmt.Errorf("multiple MonkeyMux workspaces are running (%s); pass the `workspace` parameter", strings.Join(names, ", "))
}

// For a terminal task report, capture the input generation on the existing
// policy check. Keep it local to this call because MCP calls can overlap.
func (c *orchestratorClient) checkHomeOrchestrator(ctx context.Context, taskToken string) (uint64, error) {
	if c.defaultSocket == "" && c.defaultSession == "" {
		return 0, orchestratorAccessForSocket("", osEnvironSlice())
	}
	_, socket, err := c.resolveTargetSession("")
	if err != nil {
		return 0, err
	}
	if socket == "" {
		return 0, errors.New("MonkeyMux home workspace socket is unavailable")
	}
	if err := orchestratorAccessForSocket(socket, osEnvironSlice()); err != nil {
		return 0, err
	}
	resp, err := c.controlRoundTripSocket(ctx, socket, c.defaultSession, controlMessage{
		Type: "orchestrator_status", WindowToken: taskToken,
	})
	return resp.TaskInput, err
}

func (c *orchestratorClient) controlRoundTrip(
	ctx context.Context,
	requestedSession string,
	request controlMessage,
) (controlResponse, error) {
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
			return controlResponse{}, fmt.Errorf("MonkeyMux workspace %q is not reachable: %w", sessionName, err)
		}
		return controlResponse{}, fmt.Errorf("MonkeyMux workspace is not reachable: %w", err)
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()

	deadline := time.Now().Add(orchestratorCallTimeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}
	_ = conn.SetDeadline(deadline)

	encoder := json.NewEncoder(conn)
	if err := encoder.Encode(controlMessage{Role: "control"}); err != nil {
		return controlResponse{}, err
	}

	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 0, 64*1024), controlMaxFrameBytes)

	// Require the target daemon's hello handshake to advertise
	// orchestrator-mcp-v1 BEFORE transmitting any command, so an older daemon
	// that ignores the orchestrator policy flag cannot execute mutations.
	var hello controlResponse
	sawHello := false
	for scanner.Scan() {
		var resp controlResponse
		if err := json.Unmarshal(scanner.Bytes(), &resp); err != nil {
			continue
		}
		if resp.Type == "hello" {
			hello = resp
			sawHello = true
			break
		}
		if resp.Status == "error" || resp.Type == "error" {
			return resp, errors.New(firstNonEmptyString(resp.Error, "MonkeyMux control error"))
		}
	}
	if !sawHello {
		if ctx.Err() != nil {
			return controlResponse{}, ctx.Err()
		}
		if err := scanner.Err(); err != nil {
			return controlResponse{}, err
		}
		return controlResponse{}, errors.New("MonkeyMux closed the control connection before handshake")
	}
	if !slices.Contains(hello.Capabilities, orchestratorMcpCapability) {
		if sessionName != "" {
			return controlResponse{}, fmt.Errorf("MonkeyMux workspace %q does not support workspace orchestration; upgrade MonkeyMux", sessionName)
		}
		return controlResponse{}, errors.New("MonkeyMux workspace does not support workspace orchestration; upgrade MonkeyMux")
	}

	reqID := fmt.Sprintf("orch-%d", c.nextReqID.Add(1))
	request.ID = reqID
	request.Orchestrator = true
	if err := encoder.Encode(request); err != nil {
		return controlResponse{}, err
	}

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

// --- Workspace & Window state models ---

type orchestratorWorkspaceSummary struct {
	Workspace    string `json:"workspace"`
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
	ID                     string   `json:"id"`
	Installed              bool     `json:"installed"`
	Executable             string   `json:"executable,omitempty"`
	Aliases                []string `json:"aliases,omitempty"`
	PermissionFlags        string   `json:"permissionFlags,omitempty"`
	SupportsYolo           bool     `json:"supportsYolo"`
	AutoInjectsMCP         bool     `json:"autoInjectsMcp"`
	SupportsNativeAcp      bool     `json:"supportsNativeAcp"`
	SupportsNativeAcpYolo  bool     `json:"supportsNativeAcpYolo"`
	AcpProviderID          string   `json:"acpProviderId,omitempty"`
	AcpInstalled           bool     `json:"acpInstalled"`
	SupportsResume         bool     `json:"supportsResume"`
	SupportsContinue       bool     `json:"supportsContinue"`
	SupportsRecentSessions bool     `json:"supportsRecentSessions"`
}

type orchestratorAcpSummary struct {
	BridgeID          string                          `json:"bridgeId"`
	ProviderID        string                          `json:"providerId,omitempty"`
	Provider          string                          `json:"provider,omitempty"`
	SessionID         string                          `json:"sessionId,omitempty"`
	SessionTitle      string                          `json:"sessionTitle,omitempty"`
	State             string                          `json:"state"`
	Model             string                          `json:"model,omitempty"`
	Mode              string                          `json:"mode,omitempty"`
	ThoughtLevel      string                          `json:"thoughtLevel,omitempty"`
	InFlightTurns     int                             `json:"inFlightTurns"`
	ActiveSubagents   int                             `json:"activeSubagents,omitempty"`
	Subagents         []orchestratorAcpSubagentInfo   `json:"subagents,omitempty"`
	PendingPermission int                             `json:"pendingPermissions,omitempty"`
	PendingInput      int                             `json:"pendingInputs,omitempty"`
	PendingRequests   []orchestratorAcpPendingRequest `json:"pendingRequests,omitempty"`
	CompletedTurns    uint64                          `json:"completedTurns,omitempty"`
	ClientCount       int                             `json:"attachedClients"`
}

type orchestratorWindowInfo struct {
	TaskStatus         string                  `json:"taskStatus,omitempty"`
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
	WorktreePath       string                  `json:"worktreePath,omitempty"`
	WorktreePaths      []string                `json:"worktreePaths,omitempty"`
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
	LinkedArtifacts    []windowLinkedArtifact  `json:"linkedArtifacts,omitempty"`
	Acp                *orchestratorAcpSummary `json:"acp,omitempty"`
	Preview            string                  `json:"preview,omitempty"`
}

func (c *orchestratorClient) isHomeSession(requestedSession string) bool {
	trimmed := strings.TrimSpace(requestedSession)
	return trimmed == "" || trimmed == c.defaultSession
}

func (c *orchestratorClient) resolveCallerWindowID(
	requestedSession string,
	windows []windowSnapshot,
	serverCallerID string,
) string {
	if !c.isHomeSession(requestedSession) {
		return ""
	}
	// Native ACP callers identify themselves by stable bridge ID so helper
	// upgrades that renumber windows still resolve `self` accurately.
	if c.bridgeID != "" {
		for _, w := range windows {
			if w.NativeAcpBridgeID == c.bridgeID {
				return w.ID
			}
		}
		return ""
	}
	if serverCallerID != "" {
		return serverCallerID
	}
	return c.windowID
}

func (c *orchestratorClient) fetchWindows(
	ctx context.Context,
	requestedSession string,
) (session string, windows []windowSnapshot, callerWindowID string, err error) {
	sessionName, socket, err := c.resolveTargetSession(requestedSession)
	if err != nil {
		return "", nil, "", err
	}
	return c.fetchWindowsAtSocket(ctx, requestedSession, sessionName, socket)
}

func (c *orchestratorClient) fetchWindowsAtSocket(
	ctx context.Context,
	requestedSession string,
	sessionName string,
	socket string,
) (session string, windows []windowSnapshot, callerWindowID string, err error) {
	req := controlMessage{Type: "list_windows"}
	// Only send WindowToken when querying the caller's own workspace.
	if c.isHomeSession(requestedSession) {
		req.WindowToken = c.windowToken
	}
	resp, err := c.controlRoundTripSocket(ctx, socket, sessionName, req)
	if err != nil {
		return "", nil, "", err
	}
	caller := c.resolveCallerWindowID(requestedSession, resp.Windows, resp.CallerWindowID)
	return resp.Session, resp.Windows, caller, nil
}

func classifyOrchestratorWindowLive(
	ctx context.Context,
	w windowSnapshot,
	callerWindowID string,
	now time.Time,
) orchestratorWindowInfo {
	var acpInfo *acpBridgeInfo
	var acpMeta *acpOrchestratorTranscriptResponse
	if w.NativeAcpBridgeID != "" {
		if meta, err := acpBridgeTranscriptWithRequest(ctx, w.NativeAcpBridgeID, acpOrchestratorTranscriptRequest{
			MetadataOnly: true,
		}); err == nil {
			acpMeta = &meta
			acpInfo = &meta.Bridge
		} else if status, err := acpBridgeStatusContext(ctx, w.NativeAcpBridgeID); err == nil {
			acpInfo = &status
		}
	}
	return classifyOrchestratorWindowWithMeta(w, acpInfo, acpMeta, callerWindowID, now)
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
			info := classifyOrchestratorWindowLive(ctx, snap, callerWindowID, now)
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
	return classifyOrchestratorWindowWithMeta(w, acpInfo, nil, callerWindowID, now)
}

func classifyOrchestratorWindowWithMeta(
	w windowSnapshot,
	acpInfo *acpBridgeInfo,
	acpMeta *acpOrchestratorTranscriptResponse,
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
		TaskStatus:         w.TaskStatus,
		ID:                 w.ID,
		Index:              w.Index,
		Name:               w.Name,
		Active:             w.Active,
		IsSelf:             callerWindowID != "" && w.ID == callerWindowID,
		Kind:               kind,
		Cwd:                w.CurrentPath,
		WorktreePath:       w.WorktreePath,
		WorktreePaths:      slices.Clone(w.WorktreePaths),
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
		LinkedArtifacts:    copyWindowLinkedArtifacts(w.LinkedArtifacts),
	}

	if w.NativeAcpBridgeID != "" {
		if acpInfo == nil {
			info.Status = "exited"
			info.StatusDetail = "bridge_unreachable"
		} else {
			summary := &orchestratorAcpSummary{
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
			if acpMeta != nil {
				if acpMeta.Options != nil {
					summary.Model = acpMeta.Options.Model
					summary.Mode = acpMeta.Options.Mode
					summary.ThoughtLevel = acpMeta.Options.ThoughtLevel
				}
				if len(acpMeta.PendingRequests) > 0 {
					summary.PendingRequests = acpMeta.PendingRequests
				}
				if len(acpMeta.Subagents) > 0 {
					summary.Subagents = acpMeta.Subagents
				}
			}
			info.Acp = summary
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
		return windowSnapshot{}, errors.New("workspace has no open windows")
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
		acpProviderID, acpInstalled := isOrchestratorBuiltinAcpInstalled(tool)
		supportsRecent := desc.sessions != nil && desc.sessions.recentSessionsProvider != nil
		supportsResume := desc.launch.resumeArgument != "" || desc.launch.customResumeCommand != nil
		supportsContinue := desc.launch.continueArgs != "" || desc.launch.relaunchContinueArg != ""
		agents = append(agents, orchestratorAgentInfo{
			ID:                     tool,
			Installed:              resolved != "",
			Executable:             resolved,
			Aliases:                slices.Clone(desc.identity.commandNames),
			PermissionFlags:        desc.launch.permissionFlags,
			SupportsYolo:           desc.launch.permissionFlags != "" || desc.launch.yoloEnvKey != "",
			AutoInjectsMCP:         desc.launch.wrappedLaunch,
			SupportsNativeAcp:      acpProviderID != "",
			SupportsNativeAcpYolo:  acpProviderID != "",
			AcpProviderID:          acpProviderID,
			AcpInstalled:           acpInstalled,
			SupportsResume:         supportsResume,
			SupportsContinue:       supportsContinue,
			SupportsRecentSessions: supportsRecent,
		})
	}
	return agents
}

func buildOrchestratorAgentLaunch(
	rawAgent string,
	agentArgs []string,
	yolo bool,
	resumeSession string,
	continueLast bool,
	orchestratorMCP *bool,
) (command string, extraEnv []string, defaultName string, warnings []string, err error) {
	return buildOrchestratorAgentLaunchWithReadOnly(
		rawAgent,
		agentArgs,
		yolo,
		false,
		resumeSession,
		continueLast,
		orchestratorMCP,
	)
}

func buildOrchestratorAgentLaunchWithReadOnly(
	rawAgent string,
	agentArgs []string,
	yolo bool,
	readOnly bool,
	resumeSession string,
	continueLast bool,
	orchestratorMCP *bool,
) (command string, extraEnv []string, defaultName string, warnings []string, err error) {
	tool, ok := resolveOrchestratorAgentTool(rawAgent)
	if !ok {
		return "", nil, "", nil, fmt.Errorf("unknown coding agent %q; call list_available_agents to see supported agents", rawAgent)
	}
	if readOnly && yolo {
		return "", nil, "", nil, errors.New("cannot combine `read_only: true` with `yolo: true`")
	}
	if readOnly && hasReadOnlyLaunchConflict(tool, agentArgs, nil) {
		return "", nil, "", nil, fmt.Errorf("cannot pass permissive or writable `agent_args` for %q with `read_only: true`", tool)
	}
	resumeSession = strings.TrimSpace(resumeSession)
	if resumeSession != "" && continueLast {
		return "", nil, "", nil, errors.New("`resume_session` and `continue_last` are mutually exclusive")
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
		return "", nil, "", nil, fmt.Errorf("agent %q is not installed on PATH on this machine", tool)
	}
	if yolo && desc.launch.permissionFlags == "" && desc.launch.yoloEnvKey == "" {
		warnings = append(warnings, fmt.Sprintf("agent %q has no CLI auto-approve flag; launched with default permissions", tool))
	}
	var readOnlyArgs []string
	if readOnly {
		switch tool {
		case "claude":
			if !isCommandLineReadOnlyForAgent(tool, "", agentArgs, nil) {
				readOnlyArgs = []string{"--permission-mode", "plan"}
			}
		case "codex":
			if !isCommandLineReadOnlyForAgent(tool, "", agentArgs, nil) {
				readOnlyArgs = []string{"--sandbox", "read-only"}
			}
		default:
			return "", nil, "", nil, fmt.Errorf("agent %q does not support enforced read-only permissions in terminal mode; use kind=\"acp\" for read-only launches", tool)
		}
	}
	if (orchestratorMCP == nil || *orchestratorMCP) && !desc.launch.wrappedLaunch {
		msg := fmt.Sprintf("terminal launch of %q does not auto-inject the monkeymux MCP server", tool)
		if _, acpInstalled := isOrchestratorBuiltinAcpInstalled(tool); acpInstalled {
			msg += "; use kind=\"acp\" for automatic MCP injection"
		}
		warnings = append(warnings, msg)
	}
	// Reuse agentLaunchCommand/agentResumeCommand and agentLaunchEnvironment so
	// Unix YOLO variables like OPENCODE_PERMISSION stay scoped to the agent
	// command instead of leaking into holdAgentWindowCommand's fallback shell.
	var base string
	switch {
	case resumeSession != "":
		if desc.launch.resumeArgument == "" && desc.launch.customResumeCommand == nil {
			return "", nil, "", nil, fmt.Errorf("agent %q does not support resuming a specific session ID in terminal mode", tool)
		}
		base = agentResumeCommand(tool, resumeSession, yolo, chosen)
		if base == "" {
			return "", nil, "", nil, fmt.Errorf("invalid session ID %q for agent %q", resumeSession, tool)
		}
	case continueLast:
		switch {
		case desc.launch.continueArgs != "":
			base = agentResumeCommand(tool, "_continue", yolo, chosen)
		case desc.launch.relaunchContinueArg != "":
			launch := agentLaunchCommand(tool, yolo, chosen)
			if launch != "" {
				base = launch + " " + desc.launch.relaunchContinueArg
			}
		default:
			return "", nil, "", nil, fmt.Errorf("agent %q does not support `continue_last` in terminal mode", tool)
		}
	default:
		base = agentLaunchCommand(tool, yolo, chosen)
	}
	if base == "" {
		return "", nil, "", nil, fmt.Errorf("unable to build launch command for agent %q", tool)
	}
	extraEnv = agentLaunchEnvironment(tool, yolo)
	parts := []string{base}
	for _, arg := range append(readOnlyArgs, agentArgs...) {
		if strings.ContainsRune(arg, 0) {
			return "", nil, "", nil, errors.New("agent_args must not contain NUL bytes")
		}
		quoted, ok := shellArgument(arg)
		if !ok {
			return "", nil, "", nil, fmt.Errorf("agent argument %q cannot be safely shell-quoted", arg)
		}
		parts = append(parts, quoted)
	}
	return strings.Join(parts, " "), extraEnv, tool, warnings, nil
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

func (c *orchestratorClient) toolListWorkspaces(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		IncludeAgents bool `json:"include_agents"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	sessions, err := orchestratorListSessions()
	if err != nil {
		return orchestratorErrorOutcome("failed to list MonkeyMux workspaces: %v", err)
	}
	slices.SortFunc(sessions, func(a, b runningSessionInfo) int {
		return cmp.Compare(a.name, b.name)
	})
	now := orchestratorNow()
	summaries := make([]orchestratorWorkspaceSummary, 0, len(sessions))
	for _, s := range sessions {
		// Authorize each target workspace through the orchestrator control path
		// so older daemons or workspaces with orchestration disabled are never
		// exposed in discovery.
		_, windows, _, err := c.fetchWindows(ctx, s.name)
		if err != nil {
			continue
		}
		activeLabel := ""
		blockedCount := 0
		workingCount := 0
		lastActive := s.lastActive
		for _, w := range windows {
			if w.LastActivityEpochSeconds > lastActive {
				lastActive = w.LastActivityEpochSeconds
			}
			if w.Active {
				activeLabel = fmt.Sprintf("%s (%s)", w.ID, firstNonEmptyString(w.Name, w.PaneTitle, w.CurrentCommand))
			}
			info := classifyOrchestratorWindowLive(ctx, w, "", now)
			if info.LastActivityUnix > lastActive {
				lastActive = info.LastActivityUnix
			}
			switch info.Status {
			case "blocked":
				blockedCount++
			case "working":
				workingCount++
			}
		}
		var idleSec int64
		if lastActive > 0 {
			idleSec = max(now.Unix()-lastActive, 0)
		}
		summaries = append(summaries, orchestratorWorkspaceSummary{
			Workspace:    s.name,
			Current:      c.defaultSession != "" && s.name == c.defaultSession,
			WindowCount:  len(windows),
			AttachCount:  s.attachCount,
			ActiveWindow: activeLabel,
			LastActivity: lastActive,
			IdleSeconds:  idleSec,
			BlockedCount: blockedCount,
			WorkingCount: workingCount,
		})
	}
	payload := map[string]any{
		"currentWorkspace": c.defaultSession,
		"workspaces":       summaries,
	}
	if args.IncludeAgents {
		payload["availableAgents"] = listAvailableOrchestratorAgents()
	}
	return orchestratorJSONOutcome(payload)
}

type orchestratorLaunchRequest struct {
	Name            string
	Cwd             string
	Agent           string
	AgentArgs       []string
	Yolo            bool
	ReadOnly        bool
	ResumeSession   string
	ContinueLast    bool
	Command         string
	Args            []string
	Env             map[string]string
	Prompt          string
	OrchestratorMCP *bool
}

type preparedOrchestratorLaunch struct {
	windowName        string
	command           string
	args              []string
	envList           []string
	expectedAgentTool string
	agentYolo         bool
	agentReadOnly     bool
	warnings          []string
}

func resolveOrchestratorViewportSize(cols, rows int) (int, int) {
	if cols <= 0 {
		cols = orchestratorDefaultColumns
	}
	if cols < 40 {
		cols = 40
	}
	if cols > 400 {
		cols = 400
	}
	if rows <= 0 {
		rows = orchestratorDefaultRows
	}
	if rows < 12 {
		rows = 12
	}
	if rows > 200 {
		rows = 200
	}
	return cols, rows
}

func resolveOrchestratorBootTimeout(bootTimeoutSeconds int) time.Duration {
	if bootTimeoutSeconds <= 0 {
		return orchestratorBootWaitMax
	}
	if bootTimeoutSeconds > 60 {
		bootTimeoutSeconds = 60
	}
	return time.Duration(bootTimeoutSeconds) * time.Second
}

func prepareOrchestratorLaunchSpec(req orchestratorLaunchRequest) (preparedOrchestratorLaunch, error) {
	modes := 0
	if strings.TrimSpace(req.Agent) != "" {
		modes++
	}
	if strings.TrimSpace(req.Command) != "" {
		modes++
	}
	if len(req.Args) > 0 {
		modes++
	}
	if modes > 1 {
		return preparedOrchestratorLaunch{}, errors.New("specify at most one of `agent`, `command`, or `args`")
	}
	if strings.TrimSpace(req.Agent) == "" && (strings.TrimSpace(req.ResumeSession) != "" || req.ContinueLast) {
		return preparedOrchestratorLaunch{}, errors.New("`resume_session` and `continue_last` require `agent`")
	}
	if strings.TrimSpace(req.Agent) == "" && req.ReadOnly {
		return preparedOrchestratorLaunch{}, errors.New("`read_only` requires `agent`")
	}
	if len(req.Prompt) > orchestratorMaxPromptTextBytes {
		return preparedOrchestratorLaunch{}, errors.New("prompt exceeds size limit")
	}

	spec := preparedOrchestratorLaunch{
		windowName: strings.TrimSpace(req.Name),
		command:    strings.TrimSpace(req.Command),
		args:       req.Args,
	}
	var extraEnv []string
	if strings.TrimSpace(req.Agent) != "" {
		var err error
		spec.command, extraEnv, spec.expectedAgentTool, spec.warnings, err = buildOrchestratorAgentLaunchWithReadOnly(
			req.Agent,
			req.AgentArgs,
			req.Yolo,
			req.ReadOnly,
			req.ResumeSession,
			req.ContinueLast,
			req.OrchestratorMCP,
		)
		if err != nil {
			return preparedOrchestratorLaunch{}, err
		}
		spec.agentYolo = req.Yolo
		spec.agentReadOnly = req.ReadOnly
		if spec.windowName == "" {
			spec.windowName = spec.expectedAgentTool
		}
	}
	envList, err := buildOrchestratorEnvList(req.Env, req.OrchestratorMCP, extraEnv)
	if err != nil {
		return preparedOrchestratorLaunch{}, err
	}
	if req.ReadOnly && spec.expectedAgentTool != "" && hasReadOnlyLaunchConflict(spec.expectedAgentTool, nil, envList) {
		return preparedOrchestratorLaunch{}, fmt.Errorf("cannot pass permissive `env` for %q with `read_only: true`", spec.expectedAgentTool)
	}
	spec.envList = envList
	return spec, nil
}

// createSessionWithInitialWindow atomically creates a new MonkeyMux workspace
// under the workspace lock, returning created=false with errSessionAlreadyExists
// if another caller already created the workspace.
func (c *orchestratorClient) createSessionWithInitialWindow(
	ctx context.Context,
	session string,
	rawCwd string,
	spec preparedOrchestratorLaunch,
	cols int,
	rows int,
) (created bool, resolvedSession string, windows []windowSnapshot, err error) {
	if err := validateSessionName(session); err != nil {
		return false, "", nil, err
	}
	cwd, err := resolveOrchestratorCwd(rawCwd, c.callerFallbackCwd(ctx, ""))
	if err != nil {
		return false, "", nil, err
	}
	width, height := resolveOrchestratorViewportSize(cols, rows)
	created, err = ensureServerCreateOnly(
		session,
		createWindowOptions{
			name:          spec.windowName,
			cwd:           cwd,
			command:       spec.command,
			args:          spec.args,
			env:           spec.envList,
			agentYolo:     spec.agentYolo,
			agentReadOnly: spec.agentReadOnly,
		},
		width,
		height,
	)
	if err != nil {
		return false, "", nil, err
	}
	resolvedSession, windows, _, err = c.fetchWindows(ctx, session)
	if err != nil {
		return created, session, nil, err
	}
	return created, resolvedSession, windows, nil
}

func (c *orchestratorClient) callerParentPermissionPolicy(ctx context.Context) (string, bool, error) {
	if c.bridgeID != "" {
		meta, err := acpBridgeTranscriptWithRequest(ctx, c.bridgeID, acpOrchestratorTranscriptRequest{
			MetadataOnly: true,
			SessionScope: c.sessionScope,
		})
		if err != nil {
			return "", false, fmt.Errorf("failed to resolve caller ACP session permissions: %w", err)
		}
		bridgePolicy := normalizeAcpPermissionPolicy(meta.Bridge.PermissionPolicy)
		policy := effectiveOrchestratorPermissionPolicy(bridgePolicy, meta.Options)
		return policy, policy == acpPermissionPolicyYolo, nil
	}
	if c.windowID == "" && c.windowToken == "" {
		return acpPermissionPolicyAsk, false, nil
	}
	_, windows, callerID, err := c.fetchWindows(ctx, "")
	if err != nil {
		return "", false, fmt.Errorf("failed to resolve caller window permissions: %w", err)
	}
	if callerID == "" {
		return "", false, errors.New("failed to resolve caller window for permission inheritance")
	}
	for _, w := range windows {
		if w.ID != callerID {
			continue
		}
		if w.NativeAcpBridgeID != "" {
			meta, err := acpBridgeTranscriptWithRequest(ctx, w.NativeAcpBridgeID, acpOrchestratorTranscriptRequest{
				MetadataOnly: true,
				SessionScope: c.sessionScope,
			})
			if err != nil {
				return "", false, fmt.Errorf("failed to resolve caller ACP session permissions: %w", err)
			}
			bridgePolicy := normalizeAcpPermissionPolicy(meta.Bridge.PermissionPolicy)
			policy := effectiveOrchestratorPermissionPolicy(bridgePolicy, meta.Options)
			return policy, policy == acpPermissionPolicyYolo, nil
		}
		if w.AgentReadOnly {
			return acpPermissionPolicyReadOnly, false, nil
		}
		if w.AgentYolo {
			return acpPermissionPolicyYolo, true, nil
		}
		if w.PanePid > 0 {
			tool := firstNonEmptyString(w.AgentTool, agentToolFromCommandName(w.CurrentCommand))
			if tool != "" {
				argv := processCommandLine(w.PanePid)
				if isCommandLineYoloForAgent(tool, "", argv, nil) {
					return acpPermissionPolicyYolo, true, nil
				}
				if isCommandLineReadOnlyForAgent(tool, "", argv, nil) {
					return acpPermissionPolicyReadOnly, false, nil
				}
			}
		}
		return acpPermissionPolicyAsk, false, nil
	}
	return "", false, errors.New("failed to resolve caller window for permission inheritance")
}

type orchestratorResolvedPermissions struct {
	policy                   string
	yolo                     bool
	readOnly                 bool
	readOnlyAutoApproveReads bool
	orchestratorMCP          *bool
}

func (c *orchestratorClient) resolveChildLaunchPermissions(
	ctx context.Context,
	hasAgent bool,
	isACP bool,
	requestedYolo *bool,
	requestedReadOnly *bool,
	requestedOrchestratorMCP *bool,
) (orchestratorResolvedPermissions, error) {
	if requestedReadOnly != nil && *requestedReadOnly && requestedYolo != nil && *requestedYolo {
		return orchestratorResolvedPermissions{}, errors.New("cannot combine `read_only: true` with `yolo: true`")
	}
	parentPolicy, parentYolo, err := c.callerParentPermissionPolicy(ctx)
	if err != nil {
		return orchestratorResolvedPermissions{}, err
	}
	if parentPolicy == acpPermissionPolicyReadOnly {
		if !hasAgent {
			return orchestratorResolvedPermissions{}, errors.New("cannot open a shell or arbitrary command window from a read-only session")
		}
		if requestedYolo != nil && *requestedYolo {
			return orchestratorResolvedPermissions{}, errors.New("cannot enable `yolo` from a read-only session")
		}
		if requestedReadOnly != nil && !*requestedReadOnly {
			return orchestratorResolvedPermissions{}, errors.New("cannot disable `read_only` from a read-only session")
		}
		orchMCP := requestedOrchestratorMCP
		if orchMCP == nil {
			disabled := false
			orchMCP = &disabled
		}
		return orchestratorResolvedPermissions{
			policy:          acpPermissionPolicyReadOnly,
			readOnly:        true,
			orchestratorMCP: orchMCP,
		}, nil
	}
	if requestedReadOnly != nil && *requestedReadOnly {
		if !hasAgent && !isACP {
			return orchestratorResolvedPermissions{}, errors.New("`read_only` requires `agent`")
		}
		orchMCP := requestedOrchestratorMCP
		if orchMCP == nil {
			disabled := false
			orchMCP = &disabled
		}
		allowReadAutoApprove := parentPolicy == acpPermissionPolicyYolo && (requestedYolo == nil || *requestedYolo)
		return orchestratorResolvedPermissions{
			policy:                   acpPermissionPolicyReadOnly,
			readOnly:                 true,
			readOnlyAutoApproveReads: allowReadAutoApprove,
			orchestratorMCP:          orchMCP,
		}, nil
	}
	if requestedYolo != nil {
		policy := acpPermissionPolicyAsk
		if *requestedYolo {
			policy = acpPermissionPolicyYolo
		}
		return orchestratorResolvedPermissions{
			policy:          policy,
			yolo:            *requestedYolo,
			orchestratorMCP: requestedOrchestratorMCP,
		}, nil
	}
	if isACP || hasAgent {
		return orchestratorResolvedPermissions{
			policy:          parentPolicy,
			yolo:            parentYolo,
			orchestratorMCP: requestedOrchestratorMCP,
		}, nil
	}
	return orchestratorResolvedPermissions{
		orchestratorMCP: requestedOrchestratorMCP,
	}, nil
}

func (c *orchestratorClient) toolCreateWorkspace(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace          string            `json:"workspace"`
		Name               string            `json:"name"`
		Cwd                string            `json:"cwd"`
		Agent              string            `json:"agent"`
		AgentArgs          []string          `json:"agent_args"`
		Yolo               *bool             `json:"yolo"`
		ReadOnly           *bool             `json:"read_only"`
		ResumeSession      string            `json:"resume_session"`
		ContinueLast       bool              `json:"continue_last"`
		Command            string            `json:"command"`
		Args               []string          `json:"args"`
		Env                map[string]string `json:"env"`
		Cols               int               `json:"cols"`
		Rows               int               `json:"rows"`
		Prompt             string            `json:"prompt"`
		BootTimeoutSeconds int               `json:"boot_timeout_seconds"`
		OrchestratorMCP    *bool             `json:"orchestrator_mcp"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	resolvedPerms, err := c.resolveChildLaunchPermissions(
		ctx,
		strings.TrimSpace(args.Agent) != "",
		false,
		args.Yolo,
		args.ReadOnly,
		args.OrchestratorMCP,
	)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	session := strings.TrimSpace(args.Workspace)
	spec, err := prepareOrchestratorLaunchSpec(orchestratorLaunchRequest{
		Name:            args.Name,
		Cwd:             args.Cwd,
		Agent:           args.Agent,
		AgentArgs:       args.AgentArgs,
		Yolo:            resolvedPerms.yolo,
		ReadOnly:        resolvedPerms.readOnly,
		ResumeSession:   args.ResumeSession,
		ContinueLast:    args.ContinueLast,
		Command:         args.Command,
		Args:            args.Args,
		Env:             args.Env,
		Prompt:          args.Prompt,
		OrchestratorMCP: resolvedPerms.orchestratorMCP,
	})
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	width, height := resolveOrchestratorViewportSize(args.Cols, args.Rows)
	_, resolvedSession, windows, err := c.createSessionWithInitialWindow(ctx, session, args.Cwd, spec, width, height)
	if err != nil {
		if errors.Is(err, errSessionAlreadyExists) {
			return orchestratorErrorOutcome("workspace %q already exists", session)
		}
		return orchestratorErrorOutcome("failed to create workspace %q: %v", session, err)
	}
	result := map[string]any{
		"created":   true,
		"workspace": firstNonEmptyString(resolvedSession, session),
		"cols":      width,
		"rows":      height,
		"windows":   c.buildWindowInfos(ctx, windows, "", false, 0, session),
	}
	if len(spec.warnings) > 0 {
		result["warnings"] = spec.warnings
	}
	if args.Prompt != "" && len(windows) > 0 {
		bootTimeout := resolveOrchestratorBootTimeout(args.BootTimeoutSeconds)
		if err := c.deliverInitialPromptWithTimeout(ctx, session, windows[0].ID, spec.expectedAgentTool, args.Prompt, bootTimeout); err != nil {
			result["promptSent"] = false
			result["promptError"] = err.Error()
		} else {
			result["promptSent"] = true
		}
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolKillWorkspace(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string `json:"workspace"`
		AllowSelf bool   `json:"allow_self"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	session := strings.TrimSpace(args.Workspace)
	if err := validateSessionName(session); err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if c.defaultSession != "" && session == c.defaultSession && !args.AllowSelf {
		return orchestratorErrorOutcome("refusing to kill your own workspace %q without `allow_self: true`", session)
	}
	if _, err := c.controlRoundTrip(ctx, session, controlMessage{Type: "shutdown"}); err != nil {
		return orchestratorErrorOutcome("failed to stop workspace %q: %v", session, err)
	}
	stopped := false
	if _, sock, err := c.resolveTargetSession(session); err == nil && sock != "" {
		stopped = waitForSocketExit(sock, serverExitWaitTimeout)
	} else {
		stopped = waitForServerExit(session, serverExitWaitTimeout)
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace": session,
		"stopped":   stopped,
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
	return orchestratorJSONOutcome(map[string]any{
		"agents": listAvailableOrchestratorAgents(),
	})
}

func (c *orchestratorClient) toolListWindows(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace      string `json:"workspace"`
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
	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	infos := c.buildWindowInfos(ctx, windows, callerID, args.IncludePreview, previewLines, args.Workspace)
	return orchestratorJSONOutcome(map[string]any{
		"workspace":      session,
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
		Workspace          string                     `json:"workspace"`
		CreateWorkspace    bool                       `json:"create_workspace"`
		Kind               string                     `json:"kind"`
		Name               string                     `json:"name"`
		Cwd                string                     `json:"cwd"`
		Agent              string                     `json:"agent"`
		AgentArgs          []string                   `json:"agent_args"`
		Yolo               *bool                      `json:"yolo"`
		ReadOnly           *bool                      `json:"read_only"`
		ResumeSession      string                     `json:"resume_session"`
		ContinueLast       bool                       `json:"continue_last"`
		Model              string                     `json:"model"`
		Mode               string                     `json:"mode"`
		ThoughtLevel       string                     `json:"thought_level"`
		ConfigOptions      map[string]json.RawMessage `json:"config_options"`
		Command            string                     `json:"command"`
		Args               []string                   `json:"args"`
		Env                map[string]string          `json:"env"`
		Cols               int                        `json:"cols"`
		Rows               int                        `json:"rows"`
		Prompt             string                     `json:"prompt"`
		BootTimeoutSeconds int                        `json:"boot_timeout_seconds"`
		Background         *bool                      `json:"background"`
		OrchestratorMCP    *bool                      `json:"orchestrator_mcp"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}

	kind := strings.ToLower(strings.TrimSpace(args.Kind))
	if kind == "" {
		kind = "terminal"
	}
	if kind != "terminal" && kind != "acp" {
		return orchestratorErrorOutcome("`kind` must be \"terminal\" or \"acp\"")
	}

	background := true
	if args.Background != nil {
		background = *args.Background
	}

	resolvedPerms, err := c.resolveChildLaunchPermissions(
		ctx,
		strings.TrimSpace(args.Agent) != "",
		kind == "acp",
		args.Yolo,
		args.ReadOnly,
		args.OrchestratorMCP,
	)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	targetWorkspace := strings.TrimSpace(args.Workspace)
	if kind == "acp" {
		return c.toolCreateNativeAcpWindow(ctx, createNativeAcpWindowArgs{
			Workspace:                targetWorkspace,
			CreateWorkspace:          args.CreateWorkspace,
			Name:                     args.Name,
			Cwd:                      args.Cwd,
			Agent:                    args.Agent,
			AgentArgs:                args.AgentArgs,
			Yolo:                     resolvedPerms.yolo,
			ReadOnly:                 resolvedPerms.readOnly,
			PermissionPolicy:         resolvedPerms.policy,
			ReadOnlyAutoApproveReads: resolvedPerms.readOnlyAutoApproveReads,
			ResumeSession:            args.ResumeSession,
			ContinueLast:             args.ContinueLast,
			Model:                    args.Model,
			Mode:                     args.Mode,
			ThoughtLevel:             args.ThoughtLevel,
			ConfigOptions:            args.ConfigOptions,
			Command:                  args.Command,
			Args:                     args.Args,
			Env:                      args.Env,
			Cols:                     args.Cols,
			Rows:                     args.Rows,
			Prompt:                   args.Prompt,
			Background:               background,
			OrchestratorMCP:          resolvedPerms.orchestratorMCP,
		})
	}

	if args.Model != "" || args.Mode != "" || args.ThoughtLevel != "" || len(args.ConfigOptions) > 0 {
		return orchestratorErrorOutcome("`model`, `mode`, `thought_level`, and `config_options` are only supported with `kind: \"acp\"`")
	}

	spec, err := prepareOrchestratorLaunchSpec(orchestratorLaunchRequest{
		Name:            args.Name,
		Cwd:             args.Cwd,
		Agent:           args.Agent,
		AgentArgs:       args.AgentArgs,
		Yolo:            resolvedPerms.yolo,
		ReadOnly:        resolvedPerms.readOnly,
		ResumeSession:   args.ResumeSession,
		ContinueLast:    args.ContinueLast,
		Command:         args.Command,
		Args:            args.Args,
		Env:             args.Env,
		Prompt:          args.Prompt,
		OrchestratorMCP: resolvedPerms.orchestratorMCP,
	})
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	bootTimeout := resolveOrchestratorBootTimeout(args.BootTimeoutSeconds)

	// Optionally bootstrap a missing target workspace when create_workspace is set.
	// If another caller already created the workspace concurrently, fall through
	// and open a fresh window in that workspace instead of hijacking windows[0].
	if args.CreateWorkspace && targetWorkspace != "" {
		created, session, windows, createErr := c.createSessionWithInitialWindow(ctx, targetWorkspace, args.Cwd, spec, args.Cols, args.Rows)
		switch {
		case createErr == nil && created:
			if len(windows) == 0 {
				return orchestratorErrorOutcome("created workspace %q, but server reported no initial window", targetWorkspace)
			}
			initial := windows[0]
			result := map[string]any{
				"workspace":        session,
				"workspaceCreated": true,
				"window":           classifyOrchestratorWindowLive(ctx, initial, "", orchestratorNow()),
			}
			if len(spec.warnings) > 0 {
				result["warnings"] = spec.warnings
			}
			if args.Prompt != "" {
				if sendErr := c.deliverInitialPromptWithTimeout(ctx, targetWorkspace, initial.ID, spec.expectedAgentTool, args.Prompt, bootTimeout); sendErr != nil {
					result["promptSent"] = false
					result["promptError"] = sendErr.Error()
				} else {
					result["promptSent"] = true
				}
			}
			return orchestratorJSONOutcome(result)
		case errors.Is(createErr, errSessionAlreadyExists):
			// Workspace already exists; proceed to create a new window inside it.
		default:
			return orchestratorErrorOutcome("failed to start workspace %q: %v", targetWorkspace, createErr)
		}
	}

	fallbackCwd := c.callerFallbackCwd(ctx, targetWorkspace)
	cwd, err := resolveOrchestratorCwd(args.Cwd, fallbackCwd)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resp, err := c.controlRoundTrip(ctx, targetWorkspace, controlMessage{
		Type:                "create_window",
		Name:                spec.windowName,
		Cwd:                 cwd,
		Command:             spec.command,
		Args:                spec.args,
		Env:                 spec.envList,
		StartInYoloMode:     spec.agentYolo,
		StartInReadOnlyMode: spec.agentReadOnly,
		Background:          background,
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
		if err := c.deliverInitialPromptWithTimeout(ctx, targetWorkspace, resp.Window.ID, spec.expectedAgentTool, args.Prompt, bootTimeout); err != nil {
			promptErr = err.Error()
		} else {
			promptSent = true
		}
	}
	result := map[string]any{
		"workspace": resp.Session,
		"window":    classifyOrchestratorWindowLive(ctx, *resp.Window, "", orchestratorNow()),
	}
	if len(spec.warnings) > 0 {
		result["warnings"] = spec.warnings
	}
	if args.Prompt != "" {
		result["promptSent"] = promptSent
		if promptErr != "" {
			result["promptError"] = promptErr
		}
	}
	return orchestratorJSONOutcome(result)
}

type createNativeAcpWindowArgs struct {
	Workspace                string
	CreateWorkspace          bool
	Name                     string
	Cwd                      string
	Agent                    string
	AgentArgs                []string
	Yolo                     bool
	ReadOnly                 bool
	PermissionPolicy         string
	ReadOnlyAutoApproveReads bool
	ResumeSession            string
	ContinueLast             bool
	Model                    string
	Mode                     string
	ThoughtLevel             string
	ConfigOptions            map[string]json.RawMessage
	Command                  string
	Args                     []string
	Env                      map[string]string
	Cols                     int
	Rows                     int
	Prompt                   string
	Background               bool
	OrchestratorMCP          *bool
}

func (c *orchestratorClient) toolCreateNativeAcpWindow(ctx context.Context, args createNativeAcpWindowArgs) orchestratorToolOutcome {
	if strings.TrimSpace(args.Agent) == "" {
		return orchestratorErrorOutcome("`agent` is required when `kind` is \"acp\"")
	}
	if strings.TrimSpace(args.Command) != "" || len(args.Args) > 0 {
		return orchestratorErrorOutcome("`command` and `args` cannot be used with `kind: \"acp\"`")
	}
	if args.ContinueLast {
		return orchestratorErrorOutcome("`continue_last` is only supported for terminal windows; use `list_recent_sessions` with `resume_session` for native ACP windows")
	}
	if len(args.Prompt) > orchestratorMaxPromptTextBytes {
		return orchestratorErrorOutcome("prompt exceeds size limit")
	}
	if _, problem := parseHandoffTurnOptions(args.Model, args.ThoughtLevel, args.Mode, args.ConfigOptions, nil); problem != "" {
		return orchestratorErrorOutcome("%s", problem)
	}
	if args.ReadOnly {
		if tool, ok := resolveOrchestratorAgentTool(args.Agent); ok {
			envList := make([]string, 0, len(args.Env))
			for k, v := range args.Env {
				envList = append(envList, k+"="+v)
			}
			if hasReadOnlyLaunchConflict(tool, args.AgentArgs, envList) {
				return orchestratorErrorOutcome("cannot pass permissive or writable `agent_args`/`env` for %q with `read_only: true`", tool)
			}
		}
	}
	_, providerID, providerLabel, command, warnings, err := resolveOrchestratorBuiltinAcpLaunch(
		args.Agent,
		args.Yolo,
		args.AgentArgs,
		args.Env,
	)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	workspaceCreated := false
	if args.CreateWorkspace && args.Workspace != "" {
		if args.ReadOnly {
			return orchestratorErrorOutcome("cannot use `create_workspace: true` with a read-only ACP launch because creating a new workspace starts a writable shell")
		}
		created, _, _, createErr := c.createSessionWithInitialWindow(
			ctx,
			args.Workspace,
			args.Cwd,
			preparedOrchestratorLaunch{},
			args.Cols,
			args.Rows,
		)
		if createErr != nil && !errors.Is(createErr, errSessionAlreadyExists) {
			return orchestratorErrorOutcome("failed to start workspace %q: %v", args.Workspace, createErr)
		}
		workspaceCreated = created
	}

	fallbackCwd := c.callerFallbackCwd(ctx, args.Workspace)
	cwd, err := resolveOrchestratorCwd(args.Cwd, fallbackCwd)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if cwd == "" {
		if wd, wdErr := os.Getwd(); wdErr == nil {
			cwd = wd
		}
	}

	windowName := strings.TrimSpace(args.Name)
	if windowName == "" {
		windowName = providerLabel
	}
	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:                     "start_acp_bridge",
		NativeAcpDefaultStore:    len(args.Env) == 0 && len(args.AgentArgs) == 0,
		Name:                     windowName,
		ProviderID:               providerID,
		Provider:                 providerLabel,
		Command:                  command,
		Cwd:                      cwd,
		StartInYoloMode:          args.Yolo,
		PermissionPolicy:         args.PermissionPolicy,
		ReadOnlyAutoApproveReads: args.ReadOnlyAutoApproveReads,
		Background:               args.Background,
		WindowOrchestratorMcp:    args.OrchestratorMCP,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to start native ACP window: %v", err)
	}
	var started acpWireMessage
	if err := json.Unmarshal([]byte(resp.Data), &started); err != nil || started.BridgeID == "" || started.WindowID == "" {
		return orchestratorErrorOutcome("server returned invalid native ACP bridge metadata")
	}

	initResp, initErr := acpBridgeInitSession(ctx, started.BridgeID, acpOrchestratorInitSessionRequest{
		Cwd:                      cwd,
		ResumeSessionID:          strings.TrimSpace(args.ResumeSession),
		Model:                    args.Model,
		ThoughtLevel:             args.ThoughtLevel,
		Mode:                     args.Mode,
		ConfigOptions:            args.ConfigOptions,
		PermissionPolicy:         args.PermissionPolicy,
		ReadOnlyAutoApproveReads: args.ReadOnlyAutoApproveReads,
	})
	if initErr != nil {
		_, _ = c.controlRoundTrip(ctx, args.Workspace, controlMessage{
			Type:     "close_window",
			WindowID: started.WindowID,
		})
		return orchestratorErrorOutcome("failed to initialize native ACP session: %v", initErr)
	}

	promptSent := false
	promptErr := ""
	promptStatus := ""
	if args.Prompt != "" {
		promptResp, pErr := acpBridgePrompt(ctx, started.BridgeID, initResp.SessionID, args.Prompt, 0)
		if pErr != nil {
			promptErr = pErr.Error()
		} else {
			promptSent = true
			promptStatus = promptResp.Status
		}
	}

	sessionName, windows, callerID, listErr := c.fetchWindows(ctx, args.Workspace)
	var windowInfo orchestratorWindowInfo
	if listErr == nil {
		for _, w := range windows {
			if w.ID == started.WindowID {
				windowInfo = classifyOrchestratorWindowLive(ctx, w, callerID, orchestratorNow())
				break
			}
		}
	}
	if windowInfo.ID == "" {
		windowInfo = classifyOrchestratorWindow(windowSnapshot{
			ID:                  started.WindowID,
			Name:                windowName,
			CurrentPath:         cwd,
			NativeAcpBridgeID:   started.BridgeID,
			NativeAcpProviderID: providerID,
		}, &initResp.Bridge, "", orchestratorNow())
	}

	result := map[string]any{
		"workspace": cmp.Or(sessionName, resp.Session),
		"window":    windowInfo,
		"sessionId": initResp.SessionID,
	}
	if workspaceCreated {
		result["workspaceCreated"] = true
	}
	if initResp.Options != nil {
		result["options"] = initResp.Options
	}
	if len(warnings) > 0 {
		result["warnings"] = warnings
	}
	if args.Prompt != "" {
		result["promptSent"] = promptSent
		if promptStatus != "" {
			result["promptStatus"] = promptStatus
		}
		if promptErr != "" {
			result["promptError"] = promptErr
		}
	}
	return orchestratorJSONOutcome(result)
}

const agentWindowExitNoticePrefix = "[MonkeySSH] Agent exited ("

func windowShowsAgentExitFallback(lines []string) bool {
	for _, line := range lines {
		if strings.Contains(line, agentWindowExitNoticePrefix) {
			return true
		}
	}
	return false
}

// agentMayReadPrompt reports whether an agent that owns its new window can be
// expected to read. On Windows the first output is the console's own, which
// puts no text on the screen, so the window can go quiet before the agent has
// drawn anything. Text and bracketed paste together show that it reads. Some
// turn on bracketed paste seconds before they draw, or never; they get the time
// that the lookup of their name used to take.
func agentMayReadPrompt(content *windowContentSnapshot, waited time.Duration) bool {
	return runtime.GOOS != "windows" || content.BracketedPaste && len(content.Lines) > 0 ||
		waited >= processCommandRecheckInterval
}

// deliverInitialPrompt waits briefly for a newly created window to emit its
// first output and settle before injecting an initial prompt, so shells and
// TUIs do not drop early bytes during startup. For explicit `agent` launches,
// it verifies the intended agent (not MonkeyMux's recovery shell) owns the
// window before submitting input.
func (c *orchestratorClient) deliverInitialPrompt(
	ctx context.Context,
	session string,
	windowID string,
	expectedAgentTool string,
	text string,
) error {
	return c.deliverInitialPromptWithTimeout(ctx, session, windowID, expectedAgentTool, text, orchestratorBootWaitMax)
}

func (c *orchestratorClient) deliverInitialPromptWithTimeout(
	ctx context.Context,
	session string,
	windowID string,
	expectedAgentTool string,
	text string,
	bootTimeout time.Duration,
) error {
	if bootTimeout <= 0 {
		bootTimeout = orchestratorBootWaitMax
	}
	settle := orchestratorShellSettle
	if expectedAgentTool != "" {
		settle = orchestratorBootSettle
	}
	started := time.Now()
	deadline := started.Add(bootTimeout)
	var lastWritten int64
	var sawOutputAt time.Time
	ready := false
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
		if expectedAgentTool != "" && resp.WindowContent != nil && windowShowsAgentExitFallback(resp.WindowContent.Lines) {
			return fmt.Errorf("agent %q exited during startup; window left open without sending initial prompt", expectedAgentTool)
		}
		if resp.Window != nil && resp.Window.ProgramStatusReporter &&
			resp.Window.ProgramStatus != nil && resp.Window.ProgramStatus.State == "idle" {
			ready = true
			break
		}
		if resp.WindowContent != nil {
			if resp.WindowContent.WrittenBytes != lastWritten {
				lastWritten = resp.WindowContent.WrittenBytes
				if lastWritten > 0 {
					sawOutputAt = time.Now()
				}
			} else if lastWritten > 0 && time.Since(sawOutputAt) >= settle {
				if expectedAgentTool == "" {
					ready = true
					break
				}
				// Confirm a non-shell process owns the pane before injecting an
				// agent prompt so a failed launch that fell back to an
				// interactive shell never executes the prompt as shell input.
				if resp.Window != nil && resp.Window.CurrentCommand != "" && !isShellCommandName(resp.Window.CurrentCommand) &&
					agentMayReadPrompt(resp.WindowContent, time.Since(started)) {
					ready = true
					break
				}
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
		}
	}
	if expectedAgentTool != "" && !ready {
		return fmt.Errorf("agent %q did not become ready before timeout; window left open without sending initial prompt", expectedAgentTool)
	}
	_, err := c.injectTerminalPrompt(ctx, session, windowID, text, true, nil)
	return err
}

func (c *orchestratorClient) toolSelectWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string `json:"workspace"`
		Window    string `json:"window"`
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
		_, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		resolved, err := resolveWindowTarget(windows, callerID, target)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		req.WindowID = resolved.ID
	}
	if _, err := c.controlRoundTrip(ctx, args.Workspace, req); err != nil {
		return orchestratorErrorOutcome("failed to select window: %v", err)
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
	if err != nil {
		return orchestratorJSONOutcome(map[string]any{"selected": true})
	}
	var active *orchestratorWindowInfo
	for _, w := range windows {
		if w.Active {
			info := classifyOrchestratorWindowLive(ctx, w, callerID, orchestratorNow())
			active = &info
			break
		}
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace":    session,
		"activeWindow": active,
	})
}

func (c *orchestratorClient) toolRenameWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string `json:"workspace"`
		Window    string `json:"window"`
		Name      string `json:"name"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Name) == "" {
		return orchestratorErrorOutcome("`name` is required")
	}
	_, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:     "rename_window",
		WindowID: resolved.ID,
		Name:     args.Name,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to rename window: %v", err)
	}
	var info *orchestratorWindowInfo
	if resp.Window != nil {
		classified := classifyOrchestratorWindowLive(ctx, *resp.Window, callerID, orchestratorNow())
		info = &classified
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace": resp.Session,
		"window":    info,
	})
}

func (c *orchestratorClient) toolSetWorktree(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string  `json:"workspace"`
		Window    string  `json:"window"`
		Path      *string `json:"path"`
		Action    string  `json:"action"`
		Clear     bool    `json:"clear"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	hasPath := args.Path != nil && strings.TrimSpace(*args.Path) != ""
	action := strings.ToLower(strings.TrimSpace(args.Action))
	if args.Clear {
		if action != "" && action != "clear" {
			return orchestratorErrorOutcome("cannot combine `clear: true` with `action: %q`", args.Action)
		}
		if hasPath {
			return orchestratorErrorOutcome("pass either `path` or `clear: true`, not both")
		}
		action = "clear"
	}
	switch action {
	case "":
		if args.Path == nil {
			return orchestratorErrorOutcome("`path` or `clear: true` is required")
		}
		if hasPath {
			action = "add"
		} else {
			action = "clear"
		}
	case "clear":
		if hasPath {
			return orchestratorErrorOutcome("`action: \"clear\"` cannot be combined with a non-empty `path`")
		}
	case "add", "replace", "remove":
		if !hasPath {
			return orchestratorErrorOutcome("`path` is required for `action: %q`", action)
		}
	default:
		return orchestratorErrorOutcome("invalid `action` %q (expected add, replace, remove, or clear)", args.Action)
	}
	_, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
	worktreePath := ""
	if action != "clear" {
		fallbackCwd := firstNonEmptyString(resolved.CurrentPath, c.callerFallbackCwd(ctx, args.Workspace))
		worktreePath, err = resolveWorktreePath(*args.Path, fallbackCwd, action != "remove")
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
	}
	sessionScope := ""
	if resolved.ID == callerID && c.bridgeID != "" && c.sessionScope != "" {
		sessionScope = c.sessionScope
	}
	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:           "set_window_worktree",
		WindowID:       resolved.ID,
		WorktreePath:   worktreePath,
		WorktreeAction: action,
		SessionScope:   sessionScope,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to update window worktree: %v", err)
	}
	var info *orchestratorWindowInfo
	reportedPath := resp.WorktreePath
	reportedPaths := slices.Clone(resp.WorktreePaths)
	if resp.Window != nil {
		if reportedPath == "" && len(reportedPaths) == 0 && sessionScope == "" {
			reportedPath = resp.Window.WorktreePath
			reportedPaths = slices.Clone(resp.Window.WorktreePaths)
		}
		classified := classifyOrchestratorWindowLive(ctx, *resp.Window, callerID, orchestratorNow())
		info = &classified
	}
	if reportedPaths == nil {
		reportedPaths = []string{}
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace":     resp.Session,
		"worktreePath":  reportedPath,
		"worktreePaths": reportedPaths,
		"window":        info,
	})
}

func (c *orchestratorClient) toolCloseWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string `json:"workspace"`
		Window    string `json:"window"`
		AllowSelf bool   `json:"allow_self"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Window) == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
	if _, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:     "close_window",
		WindowID: resolved.ID,
	}); err != nil {
		return orchestratorErrorOutcome("failed to close window %s: %v", resolved.ID, err)
	}
	result := map[string]any{
		"workspace":    session,
		"closedWindow": resolved.ID,
		"closedName":   resolved.Name,
	}
	if _, remaining, _, listErr := c.fetchWindows(ctx, args.Workspace); listErr == nil {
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

func parseOrchestratorTerminalCursor(cursor string) (int64, bool) {
	trimmed := strings.TrimSpace(cursor)
	if !strings.HasPrefix(trimmed, "term:") {
		return 0, false
	}
	val, err := strconv.ParseInt(strings.TrimPrefix(trimmed, "term:"), 10, 64)
	if err != nil || val < 0 {
		return 0, false
	}
	return val, true
}

func parseOrchestratorAcpCursor(cursor string) (seq uint64, serial uint64, ok bool) {
	trimmed := strings.TrimSpace(cursor)
	if !strings.HasPrefix(trimmed, "acp:") {
		return 0, 0, false
	}
	rest := strings.TrimPrefix(trimmed, "acp:")
	seqPart, serialPart, hasColon := strings.Cut(rest, ":")
	s, err := strconv.ParseUint(seqPart, 10, 64)
	if err != nil {
		return 0, 0, false
	}
	if !hasColon {
		return s, 0, true
	}
	ser, err := strconv.ParseUint(serialPart, 10, 64)
	if err != nil {
		return 0, 0, false
	}
	return s, ser, true
}

func filterTerminalLinesByPattern(lines []string, re *regexp.Regexp, contextLines int) ([]string, int) {
	if re == nil {
		return lines, 0
	}
	matched := make([]bool, len(lines))
	included := make([]bool, len(lines))
	matchCount := 0
	for i, line := range lines {
		if re.MatchString(line) {
			matched[i] = true
			matchCount++
			start := max(0, i-contextLines)
			end := min(len(lines)-1, i+contextLines)
			for j := start; j <= end; j++ {
				included[j] = true
			}
		}
	}
	out := make([]string, 0, matchCount)
	lastIncluded := -2
	for i, line := range lines {
		if !included[i] {
			continue
		}
		if lastIncluded >= 0 && i > lastIncluded+1 {
			out = append(out, "--")
		}
		out = append(out, line)
		lastIncluded = i
	}
	return out, matchCount
}

func (c *orchestratorClient) toolReadWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace         string `json:"workspace"`
		Window            string `json:"window"`
		Lines             int    `json:"lines"`
		IncludeScrollback *bool  `json:"include_scrollback"`
		ScreenOnly        bool   `json:"screen_only"`
		MaxChars          int    `json:"max_chars"`
		SinceCursor       string `json:"since_cursor"`
		Pattern           string `json:"pattern"`
		ContextLines      int    `json:"context_lines"`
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
	var compiled *regexp.Regexp
	if strings.TrimSpace(args.Pattern) != "" {
		if len(args.Pattern) > orchestratorMaxPatternBytes {
			return orchestratorErrorOutcome("`pattern` is too long (max %d bytes)", orchestratorMaxPatternBytes)
		}
		var err error
		compiled, err = regexp.Compile(args.Pattern)
		if err != nil {
			return orchestratorErrorOutcome("invalid `pattern`: %v", err)
		}
	}
	contextLines := min(max(args.ContextLines, 0), 5)

	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}

	if resolved.NativeAcpBridgeID != "" {
		req := acpOrchestratorTranscriptRequest{
			MaxEntries: lines,
			MaxChars:   maxChars,
		}
		if strings.TrimSpace(args.SinceCursor) != "" {
			sinceSeq, sinceSerial, ok := parseOrchestratorAcpCursor(args.SinceCursor)
			if !ok {
				return orchestratorErrorOutcome("invalid `since_cursor` %q for native ACP window", args.SinceCursor)
			}
			req.SinceSeq = sinceSeq
			req.SinceSerial = sinceSerial
			req.HasSince = true
		}
		tr, err := acpBridgeTranscriptWithRequest(ctx, resolved.NativeAcpBridgeID, req)
		if err != nil {
			return orchestratorErrorOutcome("failed to read native ACP window %s: %v", resolved.ID, err)
		}
		items := tr.Items
		matchCount := 0
		if compiled != nil {
			filtered := make([]acpOrchestratorTranscriptItem, 0, len(items))
			for _, item := range items {
				if compiled.MatchString(item.Text) || compiled.MatchString(item.Title) {
					filtered = append(filtered, item)
					matchCount++
				}
			}
			items = filtered
		}
		info := classifyOrchestratorWindowWithMeta(resolved, &tr.Bridge, &tr, callerID, orchestratorNow())
		cursor := fmt.Sprintf("acp:%d:%d", tr.LastSeq, tr.LastSerial)
		unchanged := req.HasSince && len(tr.Items) == 0 && tr.LastSeq == req.SinceSeq && tr.LastSerial == req.SinceSerial
		result := map[string]any{
			"workspace":  session,
			"window":     info,
			"transcript": items,
			"truncated":  tr.Truncated,
			"cursor":     cursor,
			"unchanged":  unchanged,
		}
		if compiled != nil {
			result["matchCount"] = matchCount
		}
		if len(tr.PendingRequests) > 0 {
			result["pendingRequests"] = tr.PendingRequests
		}
		if tr.Options != nil {
			result["options"] = tr.Options
		}
		if len(tr.Subagents) > 0 {
			result["subagents"] = tr.Subagents
		}
		return orchestratorJSONOutcome(result)
	}

	hasSince := false
	var sinceBytes int64
	if strings.TrimSpace(args.SinceCursor) != "" {
		var ok bool
		sinceBytes, ok = parseOrchestratorTerminalCursor(args.SinceCursor)
		if !ok {
			return orchestratorErrorOutcome("invalid `since_cursor` %q for terminal window", args.SinceCursor)
		}
		hasSince = true
	}

	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:       "read_window",
		WindowID:   resolved.ID,
		Lines:      lines,
		ScreenOnly: !includeScrollback,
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
	cursor := fmt.Sprintf("term:%d", content.WrittenBytes)
	if hasSince && content.WrittenBytes == sinceBytes && compiled == nil {
		return orchestratorJSONOutcome(map[string]any{
			"workspace":       session,
			"window":          info,
			"cursor":          cursor,
			"writtenBytes":    content.WrittenBytes,
			"unchanged":       true,
			"screen":          "",
			"lineCount":       0,
			"totalLines":      content.TotalLines,
			"width":           content.Width,
			"height":          content.Height,
			"cursorRow":       content.CursorRow,
			"cursorCol":       content.CursorCol,
			"alternateScreen": content.AlternateScreen,
			"bracketedPaste":  content.BracketedPaste,
		})
	}

	outLines := content.Lines
	matchCount := 0
	if compiled != nil {
		outLines, matchCount = filterTerminalLinesByPattern(outLines, compiled, contextLines)
	}
	text := strings.Join(outLines, "\n")
	truncated := content.Truncated
	if len(text) > maxChars {
		text = trimUTF8Suffix(text, maxChars)
		truncated = true
	}
	result := map[string]any{
		"workspace":       session,
		"window":          info,
		"screen":          text,
		"cursor":          cursor,
		"writtenBytes":    content.WrittenBytes,
		"unchanged":       hasSince && content.WrittenBytes == sinceBytes,
		"lineCount":       len(outLines),
		"totalLines":      content.TotalLines,
		"truncated":       truncated,
		"width":           content.Width,
		"height":          content.Height,
		"cursorRow":       content.CursorRow,
		"cursorCol":       content.CursorCol,
		"alternateScreen": content.AlternateScreen,
		"bracketedPaste":  content.BracketedPaste,
	}
	if hasSince && content.WrittenBytes > sinceBytes {
		result["newBytes"] = content.WrittenBytes - sinceBytes
	}
	if compiled != nil {
		result["matchCount"] = matchCount
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolConfigureWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace     string                     `json:"workspace"`
		Window        string                     `json:"window"`
		Model         string                     `json:"model"`
		Mode          string                     `json:"mode"`
		ThoughtLevel  string                     `json:"thought_level"`
		ConfigOptions map[string]json.RawMessage `json:"config_options"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if strings.TrimSpace(args.Window) == "" {
		return orchestratorErrorOutcome("`window` is required")
	}
	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	resolved, err := resolveWindowTarget(windows, callerID, args.Window)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if resolved.NativeAcpBridgeID == "" {
		return orchestratorErrorOutcome("window %s is a terminal window; `configure_window` only applies to native ACP windows", resolved.ID)
	}
	resp, err := acpBridgeConfigure(ctx, resolved.NativeAcpBridgeID, acpOrchestratorConfigureRequest{
		Model:         args.Model,
		Mode:          args.Mode,
		ThoughtLevel:  args.ThoughtLevel,
		ConfigOptions: args.ConfigOptions,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to configure window %s: %v", resolved.ID, err)
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace": session,
		"windowId":  resolved.ID,
		"sessionId": resp.SessionID,
		"options":   resp.Options,
	})
}

func (c *orchestratorClient) toolResizeWindow(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string `json:"workspace"`
		Window    string `json:"window"`
		Cols      int    `json:"cols"`
		Rows      int    `json:"rows"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	if args.Cols < 20 || args.Cols > 500 || args.Rows < 5 || args.Rows > 250 {
		return orchestratorErrorOutcome("`cols` must be 20..500 and `rows` must be 5..250")
	}
	targetWindowID := ""
	if strings.TrimSpace(args.Window) != "" {
		_, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		resolved, err := resolveWindowTarget(windows, callerID, args.Window)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		targetWindowID = resolved.ID
	}
	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:     "resize_window",
		WindowID: targetWindowID,
		Width:    args.Cols,
		Height:   args.Rows,
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to resize: %v", err)
	}
	result := map[string]any{
		"workspace": resp.Session,
		"cols":      args.Cols,
		"rows":      args.Rows,
	}
	if resp.Window != nil {
		result["window"] = classifyOrchestratorWindowLive(ctx, *resp.Window, "", orchestratorNow())
	}
	return orchestratorJSONOutcome(result)
}

type orchestratorRecentSessionItem struct {
	Agent         string `json:"agent"`
	SessionID     string `json:"sessionId"`
	Cwd           string `json:"cwd,omitempty"`
	UpdatedAtUnix int64  `json:"updatedAtUnix,omitempty"`
}

func (c *orchestratorClient) toolListRecentSessions(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Agent string `json:"agent"`
		Cwd   string `json:"cwd"`
		Limit int    `json:"limit"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = 20
	}
	if limit > 100 {
		limit = 100
	}

	var tools []string
	if strings.TrimSpace(args.Agent) != "" {
		tool, ok := resolveOrchestratorAgentTool(args.Agent)
		if !ok {
			return orchestratorErrorOutcome("unknown coding agent %q; call list_available_agents to see supported agents", args.Agent)
		}
		tools = []string{tool}
	} else {
		tools = agentTools
	}

	fallbackCwd := c.callerFallbackCwd(ctx, "")
	cwd, err := resolveOrchestratorCwd(args.Cwd, fallbackCwd)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	if cwd == "" {
		if wd, wdErr := os.Getwd(); wdErr == nil {
			cwd = wd
		}
	}

	items := make([]orchestratorRecentSessionItem, 0, limit)
	for _, tool := range tools {
		lookup := orchestratorRecentSessionsForTool(tool)
		if lookup == nil {
			continue
		}
		for _, entry := range lookup(cwd) {
			if strings.TrimSpace(entry.id) == "" {
				continue
			}
			var updatedUnix int64
			if !entry.updatedAt.IsZero() {
				updatedUnix = entry.updatedAt.Unix()
			}
			items = append(items, orchestratorRecentSessionItem{
				Agent:         tool,
				SessionID:     entry.id,
				Cwd:           cmp.Or(entry.directory, cwd),
				UpdatedAtUnix: updatedUnix,
			})
		}
	}
	slices.SortFunc(items, func(a, b orchestratorRecentSessionItem) int {
		if c := cmp.Compare(b.UpdatedAtUnix, a.UpdatedAtUnix); c != 0 {
			return c
		}
		if c := cmp.Compare(a.Agent, b.Agent); c != 0 {
			return c
		}
		return cmp.Compare(a.SessionID, b.SessionID)
	})
	truncated := false
	if len(items) > limit {
		items = items[:limit]
		truncated = true
	}
	return orchestratorJSONOutcome(map[string]any{
		"cwd":       cwd,
		"sessions":  items,
		"truncated": truncated,
	})
}

// The private bridge protocol still calls the workspace "session". Keep
// sessionId for the agent conversation that receives the wakeup.
func orchestratorWatchOutcome(resp acpOrchestratorWatchResponse) orchestratorToolOutcome {
	if w := resp.Watch; w != nil {
		w.Workspace, w.Session = w.Session, ""
	}
	for i := range resp.Watches {
		w := &resp.Watches[i]
		w.Workspace, w.Session = w.Session, ""
	}
	return orchestratorJSONOutcome(resp)
}

func (c *orchestratorClient) toolWatchWindows(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	if c.bridgeID == "" {
		return orchestratorErrorOutcome("`watch_windows` async wakeup is supported for native ACP orchestrators; in a terminal window use `wait_for_windows`")
	}
	var args struct {
		Action         string   `json:"action"`
		WatchID        string   `json:"watch_id"`
		Workspace      string   `json:"workspace"`
		Windows        []string `json:"windows"`
		Mode           string   `json:"mode"`
		Condition      string   `json:"condition"`
		Pattern        string   `json:"pattern"`
		QuietSeconds   *float64 `json:"quiet_seconds"`
		TimeoutSeconds *float64 `json:"timeout_seconds"`
		NotifyUser     bool     `json:"notify_user"`
	}
	if len(rawArgs) > 0 && json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	action := strings.ToLower(strings.TrimSpace(args.Action))
	if action == "" {
		action = "start"
	}
	switch action {
	case "list":
		resp, err := acpBridgeWatch(ctx, c.bridgeID, acpOrchestratorWatchRequest{
			Action:       "list",
			SessionScope: c.sessionScope,
		})
		if err != nil {
			return orchestratorErrorOutcome("failed to list watches: %v", err)
		}
		return orchestratorWatchOutcome(resp)
	case "cancel":
		if strings.TrimSpace(args.WatchID) == "" {
			return orchestratorErrorOutcome("`watch_id` is required when `action` is \"cancel\"")
		}
		resp, err := acpBridgeWatch(ctx, c.bridgeID, acpOrchestratorWatchRequest{
			Action:       "cancel",
			WatchID:      strings.TrimSpace(args.WatchID),
			SessionScope: c.sessionScope,
		})
		if err != nil {
			return orchestratorErrorOutcome("failed to cancel watch: %v", err)
		}
		return orchestratorWatchOutcome(resp)
	case "start":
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
		if condition == "pattern" {
			if strings.TrimSpace(args.Pattern) == "" {
				return orchestratorErrorOutcome("`pattern` is required when `condition` is \"pattern\"")
			}
			if len(args.Pattern) > orchestratorMaxPatternBytes {
				return orchestratorErrorOutcome("`pattern` is too long (max %d bytes)", orchestratorMaxPatternBytes)
			}
			if _, err := regexp.Compile(args.Pattern); err != nil {
				return orchestratorErrorOutcome("invalid pattern: %v", err)
			}
		}
		quietSec := 2.0
		if args.QuietSeconds != nil {
			quietSec = min(max(*args.QuietSeconds, 0.5), 30)
		}
		timeoutSec := orchestratorDefaultWatchTimeout
		if args.TimeoutSeconds != nil {
			timeoutSec = min(max(*args.TimeoutSeconds, 5), orchestratorMaxWatchTimeout)
		}
		session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
		resp, err := acpBridgeWatch(ctx, c.bridgeID, acpOrchestratorWatchRequest{
			Action:         "start",
			SessionScope:   c.sessionScope,
			Session:        session,
			WindowIDs:      ids,
			Mode:           mode,
			Condition:      condition,
			Pattern:        args.Pattern,
			QuietSeconds:   quietSec,
			TimeoutSeconds: timeoutSec,
			NotifyUser:     args.NotifyUser,
		})
		if err != nil {
			return orchestratorErrorOutcome("failed to start watch: %v", err)
		}
		return orchestratorWatchOutcome(resp)
	default:
		return orchestratorErrorOutcome("`action` must be \"start\", \"list\", or \"cancel\"")
	}
}

func (c *orchestratorClient) toolNotifyUser(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Message   string `json:"message"`
		Kind      string `json:"kind"`
		Workspace string `json:"workspace"`
		Window    string `json:"window"`
		Force     bool   `json:"force"`
	}
	if len(rawArgs) == 0 || json.Unmarshal(rawArgs, &args) != nil {
		return orchestratorErrorOutcome("invalid arguments")
	}
	msg := strings.TrimSpace(args.Message)
	if msg == "" {
		return orchestratorErrorOutcome("`message` is required")
	}
	kind := strings.ToLower(strings.TrimSpace(args.Kind))
	if kind == "" {
		kind = pushKindAlert
	}
	switch kind {
	case pushKindAlert, pushKindFinished, pushKindInput:
	default:
		return orchestratorErrorOutcome("`kind` must be \"alert\", \"finished\", or \"input\"")
	}

	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
	if err != nil {
		return orchestratorErrorOutcome("%v", err)
	}
	targetWindowID := ""
	target := strings.TrimSpace(args.Window)
	if target == "" {
		if callerID != "" {
			targetWindowID = callerID
		} else {
			for _, w := range windows {
				if w.Active {
					targetWindowID = w.ID
					break
				}
			}
		}
	} else {
		resolved, err := resolveWindowTarget(windows, callerID, target)
		if err != nil {
			return orchestratorErrorOutcome("%v", err)
		}
		targetWindowID = resolved.ID
	}

	resp, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
		Type:     "push_orchestrator_notify",
		WindowID: targetWindowID,
		Push: &pushControlRequest{
			Kind:    kind,
			Message: msg,
			Force:   args.Force,
		},
	})
	if err != nil {
		return orchestratorErrorOutcome("failed to notify user: %v", err)
	}
	pushRes := resp.Push
	if pushRes == nil {
		pushRes = &pushControlResult{}
	}
	return orchestratorJSONOutcome(map[string]any{
		"workspace":         cmp.Or(resp.Session, session),
		"windowId":          targetWindowID,
		"kind":              kind,
		"message":           cleanOrchestratorPushMessage(msg),
		"status":            pushRes.Result,
		"registeredDevices": pushRes.RegisteredDevices,
		"deliveredDevices":  pushRes.DeliveredDevices,
		"skippedAttending":  pushRes.SkippedAttending,
		"skippedPreference": pushRes.SkippedPreference,
		"rateLimited":       pushRes.RateLimited,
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
	if payload == "" && !submit {
		return usePaste, nil
	}
	delayMs := 0
	if submit && usePaste && orchestratorPasteDelay > 0 {
		delayMs = max(int(orchestratorPasteDelay/time.Millisecond), 1)
	}
	// Send payload, paste delay, and Enter as one server-serialized inject_input
	// transaction so concurrent send_prompt calls from any process cannot
	// interleave payloads before submission.
	if _, err := c.controlRoundTrip(ctx, session, controlMessage{
		Type:           "inject_input",
		WindowID:       windowID,
		Data:           payload,
		BracketedPaste: usePaste,
		Submit:         submit,
		SubmitDelayMs:  delayMs,
	}); err != nil {
		return usePaste, err
	}
	return usePaste, nil
}

func (c *orchestratorClient) toolSendPrompt(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace      string `json:"workspace"`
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

	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
			"workspace":  session,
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
		if resp, readErr := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
			Type:       "read_window",
			WindowID:   resolved.ID,
			Lines:      1,
			ScreenOnly: true,
		}); readErr == nil && resp.WindowContent != nil {
			w := resp.WindowContent.WrittenBytes
			preInputWritten = &w
		}
	}
	usedPaste, err := c.injectTerminalPrompt(ctx, args.Workspace, resolved.ID, args.Text, submit, args.BracketedPaste)
	if err != nil {
		return orchestratorErrorOutcome("failed to inject prompt into window %s: %v", resolved.ID, err)
	}
	result := map[string]any{
		"workspace":      session,
		"windowId":       resolved.ID,
		"kind":           "terminal",
		"sent":           true,
		"submitted":      submit,
		"bracketedPaste": usedPaste,
	}
	if waitSeconds > 0 {
		waitRes := c.waitForWindowsInternal(ctx, args.Workspace, []string{resolved.ID}, "any", "idle_or_blocked", "", 1.0, float64(waitSeconds), true, true, preInputWritten)
		result["wait"] = waitRes
	}
	return orchestratorJSONOutcome(result)
}

func (c *orchestratorClient) toolSendKeys(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace string   `json:"workspace"`
		Window    string   `json:"window"`
		Keys      []string `json:"keys"`
		DelayMs   *int     `json:"delay_ms"`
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

	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
			"workspace": session,
			"windowId":  resolved.ID,
			"kind":      "native_acp",
			"status":    cancelResp.Status,
			"sessionId": cancelResp.SessionID,
		})
	}

	for i, seq := range parsed {
		if _, err := c.controlRoundTrip(ctx, args.Workspace, controlMessage{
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
		"workspace": session,
		"windowId":  resolved.ID,
		"keysSent":  len(parsed),
	})
}

func (c *orchestratorClient) toolBroadcastPrompt(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace      string   `json:"workspace"`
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

	session, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
				if _, err := c.injectTerminalPrompt(ctx, args.Workspace, w.ID, args.Text, submit, args.BracketedPaste); err != nil {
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
		"workspace": session,
		"results":   results,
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
	Workspace string                  `json:"workspace"`
	Condition string                  `json:"condition"`
	Mode      string                  `json:"mode"`
	TimedOut  bool                    `json:"timedOut"`
	ElapsedMs int64                   `json:"elapsedMs"`
	Windows   []orchestratorWaitMatch `json:"windows"`
}

func (c *orchestratorClient) toolWaitForWindows(ctx context.Context, rawArgs json.RawMessage) orchestratorToolOutcome {
	var args struct {
		Workspace      string   `json:"workspace"`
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

	_, windows, callerID, err := c.fetchWindows(ctx, args.Workspace)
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
	res := c.waitForWindowsInternal(ctx, args.Workspace, ids, mode, condition, args.Pattern, quietSec, timeoutSec, includePreview, false, nil)
	return orchestratorJSONOutcome(res)
}

func isConfirmedSessionTermination(socket string, err error) bool {
	if err == nil || strings.TrimSpace(socket) == "" {
		return false
	}
	if errors.Is(err, os.ErrNotExist) || isStaleUnixSocketError(err) {
		return true
	}
	if _, statErr := os.Lstat(socket); errors.Is(statErr, os.ErrNotExist) {
		return true
	}
	return false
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
	deadline := start.Add(time.Duration(timeoutSec * float64(time.Second)))
	waitCtx, cancelWait := context.WithDeadline(ctx, deadline)
	defer cancelWait()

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
		window         *orchestratorWindowInfo
	}
	baselines := make(map[string]*windowBaseline, len(targetIDs))
	sessionName, resolvedSocket, resolveErr := c.resolveTargetSession(requestedSession)
	if sessionName == "" {
		sessionName = strings.TrimSpace(requestedSession)
	}

	closedMatches := func() ([]orchestratorWaitMatch, bool) {
		matches := make([]orchestratorWaitMatch, 0, len(targetIDs))
		matchedCount := 0
		for _, id := range targetIDs {
			name := ""
			if base := baselines[id]; base != nil {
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
		}
		done := (mode == "any" && matchedCount > 0) || (mode == "all" && matchedCount == len(targetIDs))
		return matches, done
	}

	// ok is false when the window could not be read this time, which says
	// nothing about what it is doing. A bridge that has ended is read as nil.
	readWindowMeta := func(id string, snap windowSnapshot) (written int64, text string, acpInfo *acpBridgeInfo, ok bool) {
		if snap.NativeAcpBridgeID != "" {
			var readErr error
			if condition == "pattern" {
				tr, err := acpBridgeTranscript(waitCtx, snap.NativeAcpBridgeID, 40, 16000)
				readErr = err
				if err == nil {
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
			} else {
				st, err := acpBridgeStatusContext(waitCtx, snap.NativeAcpBridgeID)
				readErr = err
				if err == nil {
					acpInfo = &st
				}
			}
			if acpInfo != nil {
				written = int64(acpInfo.NextSequence)
			}
			return written, text, acpInfo, readErr == nil || acpBridgeConfirmedGone(snap.NativeAcpBridgeID, readErr)
		}
		needText := condition == "pattern"
		lines := 1
		if needText {
			lines = 200
		}
		if resolvedSocket != "" {
			if resp, err := c.controlRoundTripSocket(waitCtx, resolvedSocket, sessionName, controlMessage{
				Type:       "read_window",
				WindowID:   id,
				Lines:      lines,
				ScreenOnly: !needText,
			}); err == nil && resp.WindowContent != nil {
				written = resp.WindowContent.WrittenBytes
				if needText {
					text = strings.Join(resp.WindowContent.Lines, "\n")
				}
				ok = true
			}
		}
		return written, text, nil, ok
	}

	evaluate := func(initPass bool) ([]orchestratorWaitMatch, bool) {
		if resolveErr != nil || resolvedSocket == "" {
			return nil, false
		}
		sess, windows, callerID, err := c.fetchWindowsAtSocket(waitCtx, requestedSession, sessionName, resolvedSocket)
		if err != nil {
			if isConfirmedSessionTermination(resolvedSocket, err) {
				return closedMatches()
			}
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

			written, text, acpInfo, ok := readWindowMeta(id, snap)
			if !ok {
				match := orchestratorWaitMatch{WindowID: id, Name: snap.Name}
				if base != nil {
					match.Window = base.window
				}
				matches = append(matches, match)
				continue
			}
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
			base.window = &infoCopy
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

	matches, done := evaluate(true)
	timedOut := false

	if !done {
		ticker := time.NewTicker(orchestratorWaitPoll)
		defer ticker.Stop()
		for !done {
			if waitCtx.Err() != nil {
				timedOut = true
				break
			}
			select {
			case <-waitCtx.Done():
				timedOut = true
				done = true
			case <-ticker.C:
				nextMatches, nextDone := evaluate(false)
				if nextMatches != nil {
					matches = nextMatches
				}
				done = nextDone
			}
		}
	}

	if includePreview && waitCtx.Err() == nil {
		for i := range matches {
			if matches[i].Window == nil || waitCtx.Err() != nil {
				continue
			}
			w := windowSnapshot{
				ID:                matches[i].Window.ID,
				NativeAcpBridgeID: "",
			}
			if matches[i].Window.Acp != nil {
				w.NativeAcpBridgeID = matches[i].Window.Acp.BridgeID
			}
			matches[i].Window.Preview = c.fetchWindowPreview(waitCtx, requestedSession, w, orchestratorDefaultPreviewLines)
		}
	}

	return orchestratorWaitResult{
		Workspace: sessionName,
		Condition: condition,
		Mode:      mode,
		TimedOut:  timedOut,
		ElapsedMs: time.Since(start).Milliseconds(),
		Windows:   matches,
	}
}
