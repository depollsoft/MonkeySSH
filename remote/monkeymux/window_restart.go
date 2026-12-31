package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"
)

// liveAgentToolForRestartLocked identifies the coding agent currently running
// live in the window, rejecting panes whose foreground process returned to a
// shell or another non-agent command while retaining stale metadata.
func (w *muxWindow) liveAgentToolForRestartLocked() string {
	if w == nil || w.closed || w.nativeAcpBridgeID != "" {
		return ""
	}
	cmd := strings.TrimSpace(w.currentCommandLocked())
	if tool := agentToolFromCommandName(cmd); tool != "" {
		return tool
	}
	if cmd != "" && !isGenericRuntimeCommandName(cmd) {
		return ""
	}
	return w.agentToolLocked()
}

func (w *muxWindow) agentResumableLocked() bool {
	if w == nil || w.closed || w.nativeAcpBridgeID != "" {
		return false
	}
	tool := w.liveAgentToolForRestartLocked()
	if tool == "" {
		return false
	}
	if len(w.programResume) > 0 && programResumeEnabled() {
		return true
	}
	if !agentToolResumable(tool) {
		return false
	}
	sessionID := strings.TrimSpace(w.agentSessionID)
	if sessionID == "" {
		return false
	}
	if !w.agentSessionAssigned || w.agentSessionIdentityExact {
		return true
	}
	return w.agentSessionPersisted && w.agentSessionPersistedKey == tool+"\x00"+sessionID
}

func (w *muxWindow) agentResumableSnapshotLocked() *bool {
	if w == nil || w.closed || w.nativeAcpBridgeID != "" {
		return nil
	}
	resumable := w.agentResumableLocked()
	return &resumable
}

func (s *muxServer) ensureWindowOrdersLocked() {
	for _, candidate := range s.windows {
		if candidate.order == 0 {
			s.nextWindowOrder++
			candidate.order = s.nextWindowOrder
		}
	}
}

func (s *muxServer) windowOrderLocked(target *muxWindow) uint64 {
	s.ensureWindowOrdersLocked()
	if target != nil && target.order != 0 {
		return target.order
	}
	s.nextWindowOrder++
	return s.nextWindowOrder
}

func (s *muxServer) restoreWindowStateLocked(window *muxWindow) restoreWindowState {
	state := restoreWindowState{
		ID:                         window.id,
		Index:                      window.index,
		Name:                       window.name,
		Pinned:                     window.pinned,
		Cwd:                        window.cwd,
		WorktreePath:               primaryWorktreePath(window.worktreePaths),
		WorktreePaths:              slices.Clone(window.worktreePaths),
		CurrentCommand:             window.currentCommandLocked(),
		LaunchCommand:              window.launchCommand,
		RestoreCommand:             window.restoreCommand,
		PanePid:                    window.metadataProcessIDLocked(),
		PaneTitle:                  window.paneTitle,
		AgentTool:                  window.agentToolLocked(),
		AgentToolConfirmed:         window.agentToolConfirmedLocked(),
		AgentReadOnly:              window.agentReadOnly,
		AgentSessionID:             window.agentSessionID,
		AgentSessionDir:            window.agentSessionDir,
		AgentSessionPath:           window.agentSessionPath,
		AgentSessionIdentityExact:  window.agentSessionIdentityExact,
		NativeAcpBridgeID:          window.nativeAcpBridgeID,
		NativeAcpPreviousBridgeIDs: window.nativeAcpPreviousBridgeIDs,
		NativeAcpProviderID:        window.nativeAcpProviderID,
		NativeAcpSessionID:         window.nativeAcpSessionID,
		NativeAcpDefaultStore:      window.nativeAcpDefaultStore,
		NativeAcpPermissionPolicy:  normalizeAcpPermissionPolicy(window.nativeAcpPermissionPolicy),
		NativeAcpMode:              window.nativeAcpMode,
		OrchestratorMcpDisabled:    window.orchestratorMcpDisabled,
		LastActivityEpochSeconds:   window.lastActivity.Unix(),
		CursorVisible:              window.cursorVisible,
		CursorVisibilityKnown:      window.cursorVisibilityKnown,
		PrivateModes:               copyPrivateModes(window.privateModes),
		TerminalProgress:           copyTerminalProgressSnapshot(window.terminalProgress),
		LinkedArtifacts:            copyWindowLinkedArtifacts(window.linkedArtifacts),
		InsertModeEnabled:          window.insertModeEnabled,
		InsertModeKnown:            window.insertModeKnown,
		ApplicationKeypadEnabled:   window.applicationKeypadEnabled,
		ApplicationKeypadKnown:     window.applicationKeypadKnown,
		Active:                     s.activeID == window.id,
	}
	if window.nativeAcpBridgeID != "" {
		state.NativeTask = window.task
		// A wake clears the visible report but still supersedes older calls.
		state.NativeTask.Input = window.taskInput
	}
	s.snapshotAgentIdentityLocked(window, &state)
	if isShellRestoreWindow(state) && len(window.history) > 0 {
		tail, historyStart := window.historyTailWithParserLocked()
		history := terminalHistoryAtGroundBoundaries(tail, historyStart)
		if len(history) > 0 {
			state.HistoryBase64 = base64.StdEncoding.EncodeToString(history)
			state.HistoryStartsAtGround = true
			skipped := advanceReplayStartToTerminalGround(tail, 0, historyStart)
			screen := window.screenLocked()
			state.HistoryGraphemeClusterOff = !screen.GraphemeClusterAt(
				screen.Written() - int64(len(tail)-skipped),
			)
		}
	}
	return state
}

func (s *muxServer) releasePendingStartReservation() {
	s.mu.Lock()
	s.pendingWindowStartCount--
	teardown := s.beginIdleShutdownLocked()
	s.mu.Unlock()
	s.pendingWindowStarts.Done()
	if teardown != nil {
		go teardown()
	}
}

func (s *muxServer) activateFallbackAfterFailedReplace(removedWindowID string, wasActive bool) {
	var replay []byte
	var imageFollowUp []byte
	var foregroundProcessGroup int
	var redrawWindow *muxWindow
	var activeChanged bool

	s.attachMu.Lock()
	s.mu.Lock()
	s.reindexWindowsLocked()
	if wasActive && (s.activeID == "" || s.activeID == removedWindowID) {
		s.activeID = ""
		if candidate := s.replacementWindowForClosedLocked(nil); candidate != nil {
			s.activeID = candidate.id
			s.clearVisibleTerminalAlertsLocked(candidate)
			s.resizeActiveLocked(s.width, s.height)
			replay, imageFollowUp = s.replayBytesWithImageFollowUpLocked(candidate, nil)
			foregroundProcessGroup = candidate.foregroundProcessGroupLocked()
			redrawWindow = candidate
			activeChanged = true
		}
	}
	s.refreshWindowVisibilityLocked()
	serverID := s.serverIDLocked()
	orderRevision := s.bumpOrderRevisionLocked()
	stateRevision := s.stateRevisionLocked()
	snapshots := s.snapshotsLocked()
	s.mu.Unlock()
	redrew := false
	if activeChanged {
		redrew = s.broadcastAttachReplayAndResizeLocked(replay, imageFollowUp, redrawWindow)
	}
	s.attachMu.Unlock()

	s.broadcast(controlResponse{
		Type:          "window_removed",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Window:        &windowSnapshot{ID: removedWindowID},
	})
	s.broadcast(controlResponse{
		Type:          "window_list",
		Session:       s.session,
		ServerID:      serverID,
		OrderRevision: orderRevision,
		StateRevision: stateRevision,
		Windows:       snapshots,
	})
	if activeChanged {
		s.broadcast(controlResponse{
			Type:          "active_window_changed",
			Session:       s.session,
			ServerID:      serverID,
			OrderRevision: orderRevision,
			StateRevision: stateRevision,
			Windows:       snapshots,
		})
		if redrew {
			signalForegroundResize(foregroundProcessGroup)
		}
	}
}

var enrichRestoreForRestart = func(restore *serverRestore) {
	enrichRestoreWithAgentSessionIDs(restore)
	enrichRestoreWithAgentCommandLines(restore)
}

// restartWindow gracefully stops a resumable terminal window's running process
// and relaunches it in the same slot using the currently installed agent binary.
func (s *muxServer) restartWindow(windowID string, startInYoloMode bool) (*muxWindow, error) {
	s.refreshProcessMetadataForce(windowID)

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
	if window.nativeAcpBridgeID != "" {
		s.mu.Unlock()
		return nil, errors.New("native ACP windows must be restarted through ACP bridge replacement")
	}
	window.restarting = true
	window.closing = true
	s.pendingWindowStarts.Add(1)
	s.pendingWindowStartCount++
	state := s.restoreWindowStateLocked(window)
	resumeCandidates := window.programResumeCandidatesLocked()
	s.mu.Unlock()

	reservationReleased := false
	releaseReservation := func() {
		if !reservationReleased {
			reservationReleased = true
			s.releasePendingStartReservation()
		}
	}
	defer releaseReservation()

	restore := &serverRestore{
		SchemaVersion:   restoreSchemaVersion,
		StartInYoloMode: startInYoloMode,
		Windows:         []restoreWindowState{state},
	}
	if len(resumeCandidates) > 0 {
		restore.Windows[0].ProgramResume = chooseProgramResume(resumeCandidates)
	}
	enrichRestoreForRestart(restore)

	target := restore.Windows[0]
	targetTool := agentToolForRestore(target)
	if cmd := strings.TrimSpace(target.CurrentCommand); cmd != "" &&
		agentToolFromCommandName(cmd) == "" &&
		!isGenericRuntimeCommandName(cmd) {
		targetTool = ""
	}
	resumable := programResumeForRestore(target, targetTool) != nil ||
		(targetTool != "" && agentToolResumable(targetTool) && strings.TrimSpace(target.AgentSessionID) != "")
	if !resumable {
		exited := false
		s.mu.Lock()
		if current := s.windowByIDLocked(windowID); current == window && !current.closed {
			current.restarting = false
			current.closing = false
			exited = current.exitedDuringRestart
			current.exitedDuringRestart = false
		}
		s.mu.Unlock()
		if exited {
			s.markWindowClosed(windowID)
		}
		return nil, errors.New("window is not resumable")
	}

	options := createWindowOptionsForRestore(target, startInYoloMode)
	if !options.agentReadOnly {
		options.agentYolo = options.agentYolo || startInYoloMode
	}

	s.attachMu.Lock()
	s.mu.Lock()
	if s.closed || s.windowByIDLocked(windowID) != window || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil, fmt.Errorf("window %q not found", windowID)
	}
	oldOrder := s.windowOrderLocked(window)
	wasActive := s.activeID == window.id
	foregroundGroups := shutdownForegroundGroups([]*muxWindow{window})
	var gracefulShutdown func(time.Time)
	if lifecycle := agentRegistry[window.agentToolLocked()].lifecycle; lifecycle != nil && lifecycle.gracefulShutdown != nil {
		gracefulShutdown = lifecycle.gracefulShutdown(window)
	}
	oldProc := window.proc
	oldPty := window.pty
	s.retireWindowLocked(window)
	if s.lastActiveID == windowID {
		s.lastActiveID = ""
	}
	if wasActive {
		s.activeID = ""
	}
	s.mu.Unlock()
	s.attachMu.Unlock()

	// Shut down the old process before launching its replacement so agent
	// session files and locks (for example Codex SQLite or Copilot locks)
	// flush and release cleanly before `--resume` starts.
	shutdownDeadline := time.Now().Add(windowWatcherShutdownTimeout)
	if gracefulShutdown != nil {
		gracefulShutdown(shutdownDeadline)
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
	} else {
		if oldProc != nil {
			oldProc.Hangup()
		}
		if oldPty != nil {
			_ = window.closePty(oldPty)
		}
		killSurvivingWindowProcesses([]*muxWindow{window}, foregroundGroups, windowHangupGrace)
	}

	options.replaceOrder = oldOrder
	options.activateOnlyIfNoActive = true
	newWindow, err := s.createWindow(options)
	if err != nil && options.programResume != nil {
		target.ProgramResume = nil
		options = createWindowOptionsForRestore(target, startInYoloMode)
		if !options.agentReadOnly {
			options.agentYolo = options.agentYolo || startInYoloMode
		}
		options.replaceOrder = oldOrder
		options.activateOnlyIfNoActive = true
		newWindow, err = s.createWindow(options)
	}
	if err != nil {
		s.activateFallbackAfterFailedReplace(windowID, wasActive)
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

func (c *controlClient) restartWindowAsync(s *muxServer, request controlMessage) {
	s.focusAttachClientByID(request.ClientID, 0, 0, false)
	id := request.WindowID
	if id == "" && request.WindowIndex != nil {
		id = s.windowIDForIndex(*request.WindowIndex)
	}
	if id == "" {
		c.sendError(request, errors.New("missing target window"))
		return
	}
	commandKey := fmt.Sprintf("%s/restart/%d", request.ID, time.Now().UnixNano())
	_, cancel := context.WithCancel(context.Background())
	if !c.trackCommand(commandKey, cancel) {
		cancel()
		c.sendError(request, errRunCommandClientClosed)
		return
	}
	go func() {
		defer c.untrackCommand(commandKey)
		defer cancel()
		window, err := s.restartWindow(id, request.StartInYoloMode)
		if err != nil {
			c.sendError(request, err)
			return
		}
		c.send(controlResponse{
			ID:      request.ID,
			Type:    "window_restarted",
			Status:  "ok",
			Session: s.session,
			Window:  ptrWindowSnapshot(s.snapshot(window)),
		})
	}()
}

var startAcpBridgeForReplace = startAcpBridgeInProcess

// replacementAcpWindowName preserves custom window names across in-place
// replacements while updating default provider labels on a cross-provider
// handoff (for example, "Claude Code" -> "Codex").
func replacementAcpWindowName(
	oldName string,
	oldProviderID string,
	oldBridgeProvider string,
	nextProvider string,
	crossProvider bool,
) string {
	trimmed := strings.TrimSpace(oldName)
	if trimmed == "" {
		return nextProvider
	}
	if !crossProvider {
		return oldName
	}
	if strings.TrimSpace(oldBridgeProvider) != "" &&
		strings.EqualFold(trimmed, strings.TrimSpace(oldBridgeProvider)) {
		return nextProvider
	}
	if tool := nativeAgentToolForProvider(oldProviderID); tool != "" &&
		agentPushTitleSuppressed(tool, strings.ToLower(trimmed)) {
		return nextProvider
	}
	return oldName
}

// replaceAcpBridgeWindow stops replaceBridgeID and starts a fresh ACP bridge
// in the same window slot without allowing zero-window idle shutdown.
func (c *controlClient) replaceAcpBridgeWindow(
	ctx context.Context,
	s *muxServer,
	request controlMessage,
) (bool, error) {
	replaceBridgeID := strings.TrimSpace(request.ReplaceBridgeID)
	if replaceBridgeID == "" {
		return false, nil
	}
	if err := validateAcpLaunch(request.Provider, request.Command, request.Cwd); err != nil {
		return true, err
	}
	if err := validateAcpProviderID(request.ProviderID); err != nil {
		return true, err
	}

	var (
		oldBridgeInfo    acpBridgeInfo
		hasOldBridgeInfo bool
	)
	if info, err := acpBridgeStatus(replaceBridgeID); err == nil {
		oldBridgeInfo = info
		hasOldBridgeInfo = true
	}

	s.mu.Lock()
	var oldWindowProviderID string
	for _, candidate := range s.windows {
		if !candidate.closed && candidate.nativeAcpBridgeID == replaceBridgeID {
			oldWindowProviderID = candidate.nativeAcpProviderID
			break
		}
	}
	s.mu.Unlock()

	// The session is held from before the old agent stops until the new one
	// answers. A client that sees its agent stop and starts another for the
	// session waits for this restart, and is given the bridge it started.
	// Never carry a session id across providers on a handoff.
	sessionID := strings.TrimSpace(request.ResumeSessionID)
	crossProvider := (oldWindowProviderID != "" && oldWindowProviderID != request.ProviderID) ||
		(hasOldBridgeInfo && oldBridgeInfo.ProviderID != "" && oldBridgeInfo.ProviderID != request.ProviderID)
	if sessionID == "" && hasOldBridgeInfo && !crossProvider {
		// A client that predates naming the session restarts the one the
		// old bridge has.
		sessionID = oldBridgeInfo.SessionID
	}
	existing, started, err := claimAcpSessionStart(ctx, request.ProviderID, sessionID, replaceBridgeID)
	if err != nil {
		return true, err
	}
	defer started()
	if existing != nil {
		// Another restart of this chat finished first, and its bridge is
		// the one to use.
		return true, c.sendAcpBridgeStarted(s, request, existing.ID, s.nativeAcpWindowID(existing.ID), true)
	}
	if err := preflightAcpReplacement(ctx, request.ProviderID); err != nil {
		return true, err
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return true, errServerClosed
	}
	if _, active := s.replacingBridges[replaceBridgeID]; active {
		s.mu.Unlock()
		return true, errors.New("bridge is already restarting")
	}
	var oldWindow *muxWindow
	for _, candidate := range s.windows {
		if candidate.closed || candidate.nativeAcpBridgeID != replaceBridgeID {
			continue
		}
		if candidate.closing || candidate.restarting {
			s.mu.Unlock()
			return true, errors.New("bridge is already restarting")
		}
		oldWindow = candidate
		break
	}
	if s.replacingBridges == nil {
		s.replacingBridges = map[string]struct{}{}
	}
	s.replacingBridges[replaceBridgeID] = struct{}{}
	var oldWindowID string
	var oldWindowName string
	var oldOrchestratorMcpDisable bool
	// A notification sent for the bridge being replaced has to keep opening
	// this chat, which gets a new bridge and a new window id.
	retiredBridgeIDs := []string{replaceBridgeID}
	reservedPendingStart := false
	muxSession := s.session
	muxSocket := s.socketPath
	if oldWindow != nil {
		if oldWindow.nativeAcpProviderID != "" {
			oldWindowProviderID = oldWindow.nativeAcpProviderID
			crossProvider = oldWindowProviderID != request.ProviderID
		}
		if !crossProvider {
			retiredBridgeIDs = previousNativeAcpBridgeIDs(oldWindow.nativeAcpPreviousBridgeIDs, replaceBridgeID, "")
		} else {
			retiredBridgeIDs = nil
		}
		oldWindow.closing = true
		oldWindow.restarting = true
		oldWindowID = oldWindow.id
		oldOrchestratorMcpDisable = oldWindow.orchestratorMcpDisabled
		oldWindowName = replacementAcpWindowName(
			oldWindow.name,
			oldWindowProviderID,
			oldBridgeInfo.Provider,
			request.Provider,
			crossProvider,
		)
		s.pendingWindowStarts.Add(1)
		s.pendingWindowStartCount++
		reservedPendingStart = true
	}
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		delete(s.replacingBridges, replaceBridgeID)
		s.mu.Unlock()
	}()
	if reservedPendingStart {
		defer s.releasePendingStartReservation()
	}

	rollbackOldWindow := func() {
		if oldWindow == nil {
			return
		}
		exited := false
		s.mu.Lock()
		if current := s.windowByIDLocked(oldWindowID); current == oldWindow && !current.closed {
			current.restarting = false
			current.closing = false
			exited = current.exitedDuringRestart
			current.exitedDuringRestart = false
		}
		s.mu.Unlock()
		if exited {
			s.markWindowClosed(oldWindowID)
		}
	}

	disableChildOrchestrator := oldOrchestratorMcpDisable ||
		(request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp)

	// On a cross-provider handoff starting a fresh session, start the target
	// provider before stopping or retiring the outgoing window so a launch
	// failure leaves the existing chat intact. Two different providers do not
	// contend on session files or locks. Confirm outgoing bridge shutdown
	// before retiring the outgoing window so a failed stop also leaves the
	// existing window retryable and never orphans a running provider.
	freshHandoff := crossProvider && sessionID == "" && oldWindow != nil

	var (
		bridge             *acpBridge
		bridgeID           string
		windowArgs         []string
		hasOldWindow       bool
		oldOrder           uint64
		oldPinned          bool
		oldLinkedArtifacts []windowLinkedArtifact
		wasActive          bool
		oldProc            muxProcess
		oldPty             muxPty
	)

	if freshHandoff {
		startCtx, startCancel := context.WithTimeout(ctx, acpBridgeStartTimeout)
		defer startCancel()
		bridge, err = startAcpBridgeForReplace(
			startCtx,
			request.ProviderID,
			request.Provider,
			request.Command,
			request.Cwd,
			func(bridge *acpBridge) {
				acpBridgeForChat(sessionID)(bridge)
				bridge.setOrchestratorContext(muxSession, muxSocket, "")
				applyInitialAcpBridgePermissionPolicy(bridge, request.PermissionPolicy, request.StartInYoloMode, request.ReadOnlyAutoApproveReads)
				if disableChildOrchestrator {
					bridge.setDisableChildOrchestratorMcp(true)
				}
			},
		)
		if err != nil {
			rollbackOldWindow()
			return true, err
		}
		bridgeID = bridge.id
		s.trackInProcessAcpBridge(bridge)
		windowArgs, err = nativeAcpWindowArguments(bridgeID)
		if err != nil {
			_ = stopNativeAcpBridgeForWindow(bridgeID)
			rollbackOldWindow()
			return true, errors.New("unable to create native agent window")
		}
		if err := stopNativeAcpBridgeForWindow(replaceBridgeID); err != nil {
			_ = stopNativeAcpBridgeForWindow(bridgeID)
			rollbackOldWindow()
			return true, fmt.Errorf("stop native ACP bridge: %w", err)
		}
	} else {
		// Confirm the old bridge has stopped before retiring its window or starting
		// a replacement, so two provider processes never contend for session files
		// or locks and a failed stop leaves the existing window retryable.
		if err := stopNativeAcpBridgeForWindow(replaceBridgeID); err != nil {
			rollbackOldWindow()
			return true, fmt.Errorf("stop native ACP bridge: %w", err)
		}
	}

	if oldWindow != nil {
		s.attachMu.Lock()
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			s.attachMu.Unlock()
			if bridgeID != "" {
				_ = stopNativeAcpBridgeForWindow(bridgeID)
			}
			return true, errServerClosed
		}
		if current := s.windowByIDLocked(oldWindowID); current == oldWindow && !current.closed {
			hasOldWindow = true
			oldOrder = s.windowOrderLocked(current)
			oldPinned = current.pinned
			switch {
			case freshHandoff:
				// Keep the conversation's links, but let the new provider's
				// first session claim them. An explicit resume is a different chat.
				oldLinkedArtifacts = rebindWindowLinkedArtifactsSession(current.linkedArtifacts, "")
			case !crossProvider && strings.TrimSpace(current.nativeAcpSessionID) == sessionID:
				oldLinkedArtifacts = copyWindowLinkedArtifacts(current.linkedArtifacts)
			}
			oldOrchestratorMcpDisable = current.orchestratorMcpDisabled
			wasActive = s.activeID == current.id
			oldWindowName = replacementAcpWindowName(
				current.name,
				oldWindowProviderID,
				oldBridgeInfo.Provider,
				request.Provider,
				crossProvider,
			)
			oldProc = current.proc
			oldPty = current.pty
			s.retireWindowLocked(current)
			if s.lastActiveID == oldWindowID {
				s.lastActiveID = ""
			}
			if wasActive {
				s.activeID = ""
			}
		}
		s.mu.Unlock()
		s.attachMu.Unlock()

		if oldProc != nil {
			oldProc.Hangup()
		}
		if oldPty != nil {
			_ = oldWindow.closePty(oldPty)
		}
	}

	disableChildOrchestrator = oldOrchestratorMcpDisable ||
		(request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp)

	if bridge == nil {
		// Once the old agent has stopped, finish the restart even if the requesting
		// client disconnects. Otherwise the chat would lose its window.
		startCtx, startCancel := context.WithTimeout(context.Background(), acpBridgeStartTimeout)
		defer startCancel()
		bridge, err = startAcpBridgeForReplace(
			startCtx,
			request.ProviderID,
			request.Provider,
			request.Command,
			request.Cwd,
			func(bridge *acpBridge) {
				acpBridgeForChat(sessionID)(bridge)
				bridge.setOrchestratorContext(muxSession, muxSocket, "")
				applyInitialAcpBridgePermissionPolicy(bridge, request.PermissionPolicy, request.StartInYoloMode, request.ReadOnlyAutoApproveReads)
				if disableChildOrchestrator {
					bridge.setDisableChildOrchestratorMcp(true)
				}
			},
		)
		if err != nil {
			if hasOldWindow {
				s.activateFallbackAfterFailedReplace(oldWindowID, wasActive)
			}
			return true, err
		}
		bridgeID = bridge.id
		s.trackInProcessAcpBridge(bridge)
		windowArgs, err = nativeAcpWindowArguments(bridgeID)
		if err != nil {
			_ = stopNativeAcpBridgeForWindow(bridgeID)
			if hasOldWindow {
				s.activateFallbackAfterFailedReplace(oldWindowID, wasActive)
			}
			return true, errors.New("unable to create native agent window")
		}
	} else if disableChildOrchestrator {
		bridge.setDisableChildOrchestratorMcp(true)
	}
	options := createWindowOptions{
		name:                  firstNonEmptyString(oldWindowName, request.Provider),
		background:            request.Background,
		pinned:                oldPinned,
		cwd:                   request.Cwd,
		args:                  windowArgs,
		nativeAcpBridgeID:     bridgeID,
		nativeAcpProviderID:   request.ProviderID,
		nativeAcpDefaultStore: request.NativeAcpDefaultStore,
	}
	if disableChildOrchestrator {
		disabled := false
		options.orchestratorMcp = &disabled
	}
	if hasOldWindow {
		options.nativeAcpPreviousBridgeIDs = retiredBridgeIDs
		options.linkedArtifacts = oldLinkedArtifacts
		options.replaceOrder = oldOrder
		options.activateOnlyIfNoActive = true
	}
	window, err := s.createWindow(options)
	if err != nil {
		_ = stopNativeAcpBridgeForWindow(bridgeID)
		if hasOldWindow {
			s.activateFallbackAfterFailedReplace(oldWindowID, wasActive)
		}
		return true, errors.New("unable to create native agent window")
	}
	bridge.setOrchestratorContext(muxSession, muxSocket, window.id)
	if initialSessionID := bridge.setOnSessionChange(func(sessionID string) {
		s.updateNativeAcpSessionID(window.id, bridgeID, sessionID)
	}); initialSessionID != "" {
		s.seedNativeAcpSessionID(window.id, bridgeID, initialSessionID)
	} else if validAcpSessionID(sessionID) {
		// The client that asked loads the session. When it has gone, others
		// find here which conversation the window holds.
		s.seedNativeAcpSessionID(window.id, bridgeID, sessionID)
	}
	return true, c.sendAcpBridgeStarted(s, request, bridgeID, window.id, false)
}
