package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
)

var (
	startAcpBridgeForPromote           = startAcpBridgeInProcess
	claimAcpSessionStartForPromote     = claimAcpSessionStart
	waitForCodexSessionOnPromote       = waitForCodexSession
	stopNativeAcpBridgeIfIdleForDemote = requestAcpBridgeStopIfIdleAndWait
)

func promoteTargetAcpSessionID(_ string, _ string, sessionID string) string {
	return sessionID
}

// promoteWindowToAcp gracefully shuts down a live CLI agent running in a
// terminal window with a verified exact session identity, starts a persistent
// native ACP bridge, and replaces the window in-place preserving its @N ID,
// order/index, pin state, and working directory.
func (s *muxServer) promoteWindowToAcp(
	ctx context.Context,
	request controlMessage,
) (*muxWindow, string, string, string, error) {
	if err := validateAcpLaunch(request.Provider, request.Command, request.Cwd); err != nil {
		return nil, "", "", "", err
	}
	if err := validateAcpProviderID(request.ProviderID); err != nil {
		return nil, "", "", "", err
	}
	windowID := strings.TrimSpace(request.WindowID)
	if windowID == "" && request.WindowIndex != nil {
		windowID = s.windowIDForIndex(*request.WindowIndex)
	}
	if windowID == "" {
		return nil, "", "", "", errors.New("missing target window")
	}

	// Refresh live process metadata and exact session binding before gating.
	s.refreshProcessMetadataForce(windowID)
	s.refreshAgentSessionBinding(windowID)

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, "", "", "", errServerClosed
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed || window.closing || window.restarting {
		s.mu.Unlock()
		return nil, "", "", "", fmt.Errorf("window %q not found", windowID)
	}
	if window.nativeAcpBridgeID != "" {
		s.mu.Unlock()
		return nil, "", "", "", errors.New("window is already a native ACP chat")
	}
	tool := window.liveAgentToolForRestartLocked()
	if tool == "" {
		s.mu.Unlock()
		return nil, "", "", "", errors.New("no live supported coding agent detected in this window")
	}
	descriptor := agentRegistry[tool]
	if len(descriptor.identity.acpProviderIDs) == 0 {
		s.mu.Unlock()
		return nil, "", "", "", fmt.Errorf("agent %q does not support native ACP chat", tool)
	}
	if nativeAgentToolForProvider(request.ProviderID) != tool {
		s.mu.Unlock()
		return nil, "", "", "", fmt.Errorf("ACP provider %q does not match live agent %q", request.ProviderID, tool)
	}
	sessionID := strings.TrimSpace(window.agentSessionID)
	if !window.agentSessionIdentityExact || sessionID == "" {
		s.mu.Unlock()
		return nil, "", "", "", errors.New("window does not have a verified exact agent session identity")
	}

	window.restarting = true
	window.closing = true
	s.pendingWindowStarts.Add(1)
	s.pendingWindowStartCount++
	oldWindowID := window.id
	oldName := window.name
	oldCwd := firstNonEmptyString(request.Cwd, window.cwd)
	oldWorktreePaths := slices.Clone(window.worktreePaths)
	oldPinned := window.pinned
	oldOrchestratorMcpDisable := window.orchestratorMcpDisabled
	muxSession := s.session
	muxSocket := s.socketPath
	cliState := s.restoreWindowStateLocked(window)
	cliState.AgentTool = tool
	cliState.AgentToolConfirmed = true
	s.mu.Unlock()

	reservationReleased := false
	releaseReservation := func() {
		if !reservationReleased {
			reservationReleased = true
			s.releasePendingStartReservation()
		}
	}
	defer releaseReservation()

	rollbackTerminalWindow := func() {
		exited := false
		s.mu.Lock()
		if current := s.windowByIDLocked(oldWindowID); current == window && !current.closed {
			current.restarting = false
			current.closing = false
			exited = current.exitedDuringRestart
			current.exitedDuringRestart = false
		}
		s.mu.Unlock()
		if exited {
			s.markWindowClosedForWindow(window, oldWindowID)
		}
	}

	if err := preflightAcpReplacement(ctx, request.ProviderID); err != nil {
		rollbackTerminalWindow()
		return nil, "", "", "", err
	}

	// Claim the target ACP session before retiring the live terminal window so
	// another client cannot race to start a duplicate provider for the same
	// conversation while promotion is in flight.
	targetAcpSessionID := promoteTargetAcpSessionID(request.ProviderID, tool, sessionID)
	existingBridge, finishSessionClaim, claimErr := claimAcpSessionStartForPromote(
		ctx,
		request.ProviderID,
		targetAcpSessionID,
		"",
	)
	if claimErr != nil {
		rollbackTerminalWindow()
		return nil, "", "", "", claimErr
	}
	if finishSessionClaim != nil {
		defer finishSessionClaim()
	}
	if existingBridge != nil {
		rollbackTerminalWindow()
		return nil, "", "", "", errors.New("this session is already open in a native ACP chat")
	}

	s.attachMu.Lock()
	s.mu.Lock()
	if s.closed || s.windowByIDLocked(oldWindowID) != window || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil, "", "", "", fmt.Errorf("window %q not found", oldWindowID)
	}
	oldOrder := s.windowOrderLocked(window)
	wasActive := s.activeID == window.id
	foregroundGroups := shutdownForegroundGroups([]*muxWindow{window})
	var gracefulShutdown func(time.Time)
	if lifecycle := agentRegistry[tool].lifecycle; lifecycle != nil && lifecycle.gracefulShutdown != nil {
		gracefulShutdown = lifecycle.gracefulShutdown(window)
	}
	oldProc := window.proc
	oldPty := window.pty
	s.retireWindowLocked(window)
	if s.lastActiveID == oldWindowID {
		s.lastActiveID = ""
	}
	if wasActive {
		s.activeID = ""
	}
	s.mu.Unlock()
	s.attachMu.Unlock()

	// Gracefully stop the CLI TUI so session files and writer locks release
	// cleanly before the native ACP bridge opens the session.
	shutdownDeadline := time.Now().Add(windowWatcherShutdownTimeout)
	gracefulShutdownWindowForPromote(window, tool, sessionID, oldProc, oldPty, foregroundGroups, gracefulShutdown, shutdownDeadline)

	s.mu.Lock()
	serverClosed := s.closed
	s.mu.Unlock()
	if serverClosed {
		return nil, "", "", "", errServerClosed
	}
	// The CLI has stopped, so a chat that cannot start leaves the slot empty.
	// Resume the conversation in the terminal again.
	resumeCli := func() {
		_, _ = s.resumeCliInSlot(cliState, oldOrder, wasActive, request.StartInYoloMode)
	}

	disableChildOrchestrator := oldOrchestratorMcpDisable ||
		(request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp)

	// Once the live terminal window has been retired and stopped, complete the
	// replacement with a bounded context independent of the requesting control
	// client so a dropped SSH connection cannot abort bridge startup and
	// permanently remove the user's window.
	startCtx, startCancel := context.WithTimeout(context.Background(), acpBridgeStartTimeout)
	defer startCancel()
	bridge, err := startAcpBridgeForPromote(
		startCtx,
		request.ProviderID,
		request.Provider,
		request.Command,
		oldCwd,
		func(bridge *acpBridge) {
			acpBridgeForChat(targetAcpSessionID)(bridge)
			bridge.setOrchestratorContext(muxSession, muxSocket, "")
			applyInitialAcpBridgePermissionPolicy(bridge, request.PermissionPolicy, request.StartInYoloMode, request.ReadOnlyAutoApproveReads)
			if disableChildOrchestrator {
				bridge.setDisableChildOrchestratorMcp(true)
			}
		},
	)
	if err != nil {
		resumeCli()
		return nil, "", "", "", err
	}
	bridgeID := bridge.id
	s.trackInProcessAcpBridge(bridge)
	windowArgs, err := nativeAcpWindowArguments(bridgeID)
	if err != nil {
		_ = stopNativeAcpBridgeForWindow(bridgeID)
		resumeCli()
		return nil, "", "", "", errors.New("unable to create native agent window")
	}
	options := createWindowOptions{
		windowID:                   oldWindowID,
		name:                       firstNonEmptyString(oldName, request.Provider),
		pinned:                     oldPinned,
		cwd:                        oldCwd,
		worktreePaths:              oldWorktreePaths,
		args:                       windowArgs,
		nativeAcpBridgeID:          bridgeID,
		nativeAcpPreviousBridgeIDs: window.nativeAcpPreviousBridgeIDs,
		nativeAcpProviderID:        request.ProviderID,
		nativeAcpDefaultStore:      request.NativeAcpDefaultStore,
		linkedArtifacts:            rebindWindowLinkedArtifactsSession(cliState.LinkedArtifacts, targetAcpSessionID),
		replaceOrder:               oldOrder,
		activateOnlyIfNoActive:     true,
	}
	if disableChildOrchestrator {
		disabled := false
		options.orchestratorMcp = &disabled
	}
	newWindow, err := s.createWindow(options)
	if err != nil {
		_ = stopNativeAcpBridgeForWindow(bridgeID)
		resumeCli()
		return nil, "", "", "", errors.New("unable to create native agent window")
	}
	bridge.setOrchestratorContext(muxSession, muxSocket, newWindow.id)
	if initialSessionID := bridge.setOnSessionChange(func(nextSessionID string) {
		s.updateNativeAcpSessionID(newWindow.id, bridgeID, nextSessionID)
	}); initialSessionID != "" {
		s.seedNativeAcpSessionID(newWindow.id, bridgeID, initialSessionID)
	} else if validAcpSessionID(targetAcpSessionID) {
		// Publish the pending target session immediately so a client that
		// disconnects before receiving the promote response can still recover
		// the intended session on reconnect.
		s.seedNativeAcpSessionID(newWindow.id, bridgeID, targetAcpSessionID)
	}
	return newWindow, bridgeID, tool, sessionID, nil
}

func (c *controlClient) promoteWindowToAcpAsync(s *muxServer, request controlMessage) {
	if !request.Orchestrator && request.OrchestratorMcp != nil {
		if err := s.setOrchestratorPolicy(*request.OrchestratorMcp, request.McpUnverified); err != nil {
			c.sendError(request, fmt.Errorf("failed to persist orchestrator policy: %w", err))
			return
		}
	}
	s.focusAttachClientByID(request.ClientID, 0, 0, false)
	commandKey := fmt.Sprintf("%s/promote/%d", request.ID, time.Now().UnixNano())
	ctx, cancel := context.WithCancel(context.Background())
	if !c.trackCommand(commandKey, cancel) {
		cancel()
		c.sendError(request, errRunCommandClientClosed)
		return
	}
	go func() {
		defer c.untrackCommand(commandKey)
		defer cancel()
		window, bridgeID, tool, sessionID, err := s.promoteWindowToAcp(ctx, request)
		if err != nil {
			c.sendError(request, err)
			return
		}
		frame, err := json.Marshal(acpWireMessage{
			Version:  acpBridgeProtocolVersion,
			Type:     "started",
			BridgeID: bridgeID,
			WindowID: window.id,
		})
		if err != nil {
			c.sendError(request, errors.New("unable to encode ACP bridge response"))
			return
		}
		c.send(controlResponse{
			ID:             request.ID,
			Type:           "window_promoted_to_acp",
			Status:         "ok",
			Session:        s.session,
			Window:         ptrWindowSnapshot(s.snapshot(window)),
			Data:           string(frame),
			AgentTool:      tool,
			AgentSessionID: sessionID,
		})
	}()
}

// normalizeAgentToolForDemote maps a canonical wireId or handoffId (such as
// "cursor") to the agentRegistry key.
func normalizeAgentToolForDemote(raw string) string {
	trimmed := strings.TrimSpace(strings.ToLower(raw))
	if trimmed == "" {
		return ""
	}
	if _, ok := agentRegistry[trimmed]; ok {
		return trimmed
	}
	if trimmed == "cursor" {
		return "cursor-agent"
	}
	return agentToolFromCommandName(trimmed)
}

// demoteAcpWindowToTerminal stops an active native ACP bridge window and
// launches its matching CLI agent resumed to the exact session ID in-place,
// preserving the @N window ID, order/index, pin state, and working directory.
func (s *muxServer) demoteAcpWindowToTerminal(request controlMessage) (*muxWindow, error) {
	windowID := strings.TrimSpace(request.WindowID)
	if windowID == "" && request.WindowIndex != nil {
		windowID = s.windowIDForIndex(*request.WindowIndex)
	}
	if windowID == "" {
		return nil, errors.New("missing target window")
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, errServerClosed
	}
	window := s.windowByIDLocked(windowID)
	if window == nil || window.closed || window.closing || window.restarting {
		s.mu.Unlock()
		return nil, fmt.Errorf("window %q not found", windowID)
	}
	bridgeID := strings.TrimSpace(window.nativeAcpBridgeID)
	if bridgeID == "" {
		s.mu.Unlock()
		return nil, errors.New("window is not a native ACP chat")
	}
	if _, active := s.replacingBridges[bridgeID]; active {
		s.mu.Unlock()
		return nil, errors.New("bridge is already restarting")
	}
	if s.replacingBridges == nil {
		s.replacingBridges = map[string]struct{}{}
	}
	s.replacingBridges[bridgeID] = struct{}{}
	window.closing = true
	window.restarting = true
	s.pendingWindowStarts.Add(1)
	s.pendingWindowStartCount++

	oldWindowID := window.id
	oldName := window.name
	oldCwd := firstNonEmptyString(request.Cwd, window.cwd)
	oldWorktreePaths := slices.Clone(window.worktreePaths)
	oldPinned := window.pinned
	oldOrchestratorMcpDisable := window.orchestratorMcpDisabled
	providerID := strings.TrimSpace(window.nativeAcpProviderID)
	windowNativeSessionID := strings.TrimSpace(window.nativeAcpSessionID)
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		delete(s.replacingBridges, bridgeID)
		s.mu.Unlock()
	}()
	reservationReleased := false
	releaseReservation := func() {
		if !reservationReleased {
			reservationReleased = true
			s.releasePendingStartReservation()
		}
	}
	defer releaseReservation()

	rollbackWindow := func() {
		exited := false
		s.mu.Lock()
		if current := s.windowByIDLocked(oldWindowID); current == window && !current.closed {
			current.restarting = false
			current.closing = false
			exited = current.exitedDuringRestart
			current.exitedDuringRestart = false
		}
		s.mu.Unlock()
		if exited {
			s.markWindowClosedForWindow(window, oldWindowID)
		}
	}

	// Resolve target CLI tool and exact session ID before stopping the bridge
	// so invalid/non-resumable windows remain intact. Prefer the caller's
	// selected ACP session ID over the window's latest session ID so returning
	// to a parent chat on a forked bridge resumes that exact session.
	selectedAcpSessionID := strings.TrimSpace(request.AgentSessionID)
	nativeSessionID := windowNativeSessionID
	if nativeSessionID == "" {
		if info, err := acpBridgeStatusForMetadata(bridgeID); err == nil {
			nativeSessionID = strings.TrimSpace(info.SessionID)
		}
	}
	tool := nativeAgentToolForProvider(providerID)
	if tool == "" && request.AgentTool != "" {
		tool = normalizeAgentToolForDemote(request.AgentTool)
	}
	validatedBridgeSessionID := selectedAcpSessionID
	sessionID := firstNonEmptyString(selectedAcpSessionID, nativeSessionID)
	if tool == "" {
		rollbackWindow()
		return nil, errors.New("native ACP provider does not map to a resumable CLI agent")
	}
	if !agentToolResumable(tool) {
		rollbackWindow()
		return nil, fmt.Errorf("agent %q does not support resuming in a terminal", tool)
	}
	if sessionID == "" {
		rollbackWindow()
		return nil, errors.New("native ACP session does not have a resumable session ID yet")
	}
	if spec := agentRegistry[tool].sessions; spec != nil && spec.sessionIDPattern != nil && !spec.sessionIDPattern.MatchString(sessionID) {
		rollbackWindow()
		return nil, fmt.Errorf("session ID is not valid for agent %q", tool)
	}

	// Atomically verify the bridge is idle across all clients/forks/subagents
	// and that the selected session belongs to it, then confirm shutdown before
	// retiring the window or launching the CLI.
	if err := stopNativeAcpBridgeIfIdleForDemote(bridgeID, validatedBridgeSessionID); err != nil {
		rollbackWindow()
		return nil, fmt.Errorf("stop native ACP bridge: %w", err)
	}
	if tool == "codex" {
		waitForCodexSessionOnPromote(sessionID)
	}

	s.attachMu.Lock()
	s.mu.Lock()
	if s.closed || s.windowByIDLocked(oldWindowID) != window || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil, fmt.Errorf("window %q not found", oldWindowID)
	}
	oldOrder := s.windowOrderLocked(window)
	wasActive := s.activeID == window.id
	var oldLinkedArtifacts []windowLinkedArtifact
	if windowNativeSessionID == "" || sessionID == windowNativeSessionID {
		oldLinkedArtifacts = rebindWindowLinkedArtifactsSession(window.linkedArtifacts, "")
	}
	oldProc := window.proc
	oldPty := window.pty
	s.retireWindowLocked(window)
	if s.lastActiveID == oldWindowID {
		s.lastActiveID = ""
	}
	if wasActive {
		s.activeID = ""
	}
	s.mu.Unlock()
	s.attachMu.Unlock()

	if oldProc != nil {
		oldProc.Hangup()
	}
	if oldPty != nil {
		_ = window.closePty(oldPty)
	}

	// Carry the window's active worktrees only when demoting the same session
	// that owns them. Forked bridges can demote a different session (such as a
	// parent chat), which must hydrate its own worktrees from session metadata.
	var carriedWorktreePaths []string
	if windowNativeSessionID == "" || sessionID == windowNativeSessionID {
		carriedWorktreePaths = oldWorktreePaths
	}
	state := restoreWindowState{
		ID:                         oldWindowID,
		Name:                       firstNonEmptyString(oldName, tool),
		Pinned:                     oldPinned,
		NativeAcpPreviousBridgeIDs: previousNativeAcpBridgeIDs(window.nativeAcpPreviousBridgeIDs, bridgeID, ""),
		Cwd:                        oldCwd,
		WorktreePath:               primaryWorktreePath(carriedWorktreePaths),
		WorktreePaths:              carriedWorktreePaths,
		AgentTool:                  tool,
		AgentToolConfirmed:         true,
		AgentSessionID:             sessionID,
		AgentSessionIdentityExact:  true,
		OrchestratorMcpDisabled:    oldOrchestratorMcpDisable,
		LinkedArtifacts:            oldLinkedArtifacts,
	}
	return s.resumeCliInSlot(state, oldOrder, wasActive, request.StartInYoloMode)
}

// resumeCliInSlot starts the CLI described by state in the slot of the window
// it replaces, or gives the slot up when no terminal can start.
func (s *muxServer) resumeCliInSlot(
	state restoreWindowState,
	order uint64,
	wasActive bool,
	startInYoloMode bool,
) (*muxWindow, error) {
	options := createWindowOptionsForRestore(state, startInYoloMode)
	options.windowID = state.ID
	options.replaceOrder = order
	options.activateOnlyIfNoActive = true

	newWindow, err := s.createWindow(options)
	if err != nil {
		s.activateFallbackAfterFailedReplace(state.ID, wasActive)
		return nil, err
	}
	if lifecycle := agentRegistry[options.agentTool].lifecycle; lifecycle != nil && lifecycle.postRestoreWatch != nil {
		lifecycle.postRestoreWatch(s, newWindow, options)
	}
	s.mu.Lock()
	newWindowActive := s.activeID == newWindow.id
	s.mu.Unlock()
	if newWindowActive && s.windowUsesForegroundRedraw(newWindow.id) {
		s.markRestoreRedrawPending([]string{newWindow.id})
		s.scheduleRestoreRedrawFollowUps(newWindow.id)
	}
	return newWindow, nil
}

func (c *controlClient) demoteAcpWindowToTerminalAsync(s *muxServer, request controlMessage) {
	s.focusAttachClientByID(request.ClientID, 0, 0, false)
	id := request.WindowID
	if id == "" && request.WindowIndex != nil {
		id = s.windowIDForIndex(*request.WindowIndex)
	}
	if id == "" {
		c.sendError(request, errors.New("missing target window"))
		return
	}
	commandKey := fmt.Sprintf("%s/demote/%d", request.ID, time.Now().UnixNano())
	_, cancel := context.WithCancel(context.Background())
	if !c.trackCommand(commandKey, cancel) {
		cancel()
		c.sendError(request, errRunCommandClientClosed)
		return
	}
	go func() {
		defer c.untrackCommand(commandKey)
		defer cancel()
		window, err := s.demoteAcpWindowToTerminal(request)
		if err != nil {
			c.sendError(request, err)
			return
		}
		c.send(controlResponse{
			ID:      request.ID,
			Type:    "window_demoted_to_terminal",
			Status:  "ok",
			Session: s.session,
			Window:  ptrWindowSnapshot(s.snapshot(window)),
		})
	}()
}
