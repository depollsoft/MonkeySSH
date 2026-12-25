package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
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
	return target.order
}

func (s *muxServer) restoreWindowStateLocked(window *muxWindow) restoreWindowState {
	state := restoreWindowState{
		ID:                         window.id,
		Index:                      window.index,
		Name:                       window.name,
		Pinned:                     window.pinned,
		Cwd:                        window.cwd,
		CurrentCommand:             window.currentCommandLocked(),
		LaunchCommand:              window.launchCommand,
		RestoreCommand:             window.restoreCommand,
		PanePid:                    window.metadataProcessIDLocked(),
		PaneTitle:                  window.paneTitle,
		AgentTool:                  window.agentToolLocked(),
		AgentToolConfirmed:         window.agentToolConfirmedLocked(),
		AgentSessionID:             window.agentSessionID,
		AgentSessionDir:            window.agentSessionDir,
		AgentSessionPath:           window.agentSessionPath,
		AgentSessionIdentityExact:  window.agentSessionIdentityExact,
		NativeAcpBridgeID:          window.nativeAcpBridgeID,
		NativeAcpPreviousBridgeIDs: window.nativeAcpPreviousBridgeIDs,
		NativeAcpProviderID:        window.nativeAcpProviderID,
		NativeAcpSessionID:         window.nativeAcpSessionID,
		NativeAcpDefaultStore:      window.nativeAcpDefaultStore,
		OrchestratorMcpDisabled:    window.orchestratorMcpDisabled,
		LastActivityEpochSeconds:   window.lastActivity.Unix(),
		CursorVisible:              window.cursorVisible,
		CursorVisibilityKnown:      window.cursorVisibilityKnown,
		PrivateModes:               copyPrivateModes(window.privateModes),
		TerminalProgress:           copyTerminalProgressSnapshot(window.terminalProgress),
		InsertModeEnabled:          window.insertModeEnabled,
		InsertModeKnown:            window.insertModeKnown,
		ApplicationKeypadEnabled:   window.applicationKeypadEnabled,
		ApplicationKeypadKnown:     window.applicationKeypadKnown,
		Active:                     s.activeID == window.id,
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
		s.cancelWindowReplacement(window, windowID)
		return nil, errors.New("window is not resumable")
	}

	options := createWindowOptionsForRestore(target, startInYoloMode)

	s.attachMu.Lock()
	s.mu.Lock()
	if s.closed || s.windowByIDLocked(windowID) != window || window.closed {
		s.mu.Unlock()
		s.attachMu.Unlock()
		return nil, fmt.Errorf("window %q not found", windowID)
	}
	foregroundGroups := shutdownForegroundGroups([]*muxWindow{window})
	var gracefulShutdown func(time.Time)
	if lifecycle := agentRegistry[window.agentToolLocked()].lifecycle; lifecycle != nil && lifecycle.gracefulShutdown != nil {
		gracefulShutdown = lifecycle.gracefulShutdown(window)
	}
	oldProc := window.proc
	oldPty := window.pty
	oldOrder, wasActive := s.retireReplacedWindowLocked(window)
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
		options.replaceOrder = oldOrder
		options.activateOnlyIfNoActive = true
		newWindow, err = s.createWindow(options)
	}
	if err != nil {
		s.activateFallbackAfterFailedReplace(windowID, wasActive)
		return nil, err
	}
	s.watchResumedWindow(newWindow, options)
	return newWindow, nil
}

// cancelWindowReplacement makes window usable again after a replacement that
// failed before it was retired, or closes it if its process exited meanwhile.
func (s *muxServer) cancelWindowReplacement(window *muxWindow, windowID string) {
	exited := false
	s.mu.Lock()
	if s.windowByIDLocked(windowID) == window && !window.closed {
		window.restarting = false
		window.closing = false
		exited = window.exitedDuringRestart
		window.exitedDuringRestart = false
	}
	s.mu.Unlock()
	if exited {
		s.markWindowClosedForWindow(window, windowID)
	}
}

// retireReplacedWindowLocked retires a window about to be replaced, and returns
// its place in the order and whether it was the active one.
func (s *muxServer) retireReplacedWindowLocked(window *muxWindow) (order uint64, wasActive bool) {
	order = s.windowOrderLocked(window)
	wasActive = s.activeID == window.id
	s.retireWindowLocked(window)
	if s.lastActiveID == window.id {
		s.lastActiveID = ""
	}
	if wasActive {
		s.activeID = ""
	}
	return order, wasActive
}

// watchResumedWindow follows up on a CLI resumed in a new window, whose screen
// may need redraws.
func (s *muxServer) watchResumedWindow(window *muxWindow, options createWindowOptions) {
	if lifecycle := agentRegistry[options.agentTool].lifecycle; lifecycle != nil && lifecycle.postRestoreWatch != nil {
		lifecycle.postRestoreWatch(s, window, options)
	}
	s.mu.Lock()
	active := s.activeID == window.id
	s.mu.Unlock()
	if active && s.windowUsesForegroundRedraw(window.id) {
		s.markRestoreRedrawPending([]string{window.id})
		s.scheduleRestoreRedrawFollowUps(window.id)
	}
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

	// The session is held from before the old agent stops until the new one
	// answers. A client that sees its agent stop and starts another for the
	// session waits for this restart, and is given the bridge it started.
	sessionID := strings.TrimSpace(request.ResumeSessionID)
	if sessionID == "" {
		// A client that predates naming the session restarts the one the
		// old bridge has.
		if info, err := acpBridgeStatus(replaceBridgeID); err == nil {
			sessionID = info.SessionID
		}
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
	// A notification sent for the bridge being replaced has to keep opening
	// this chat, which gets a new bridge and a new window id.
	retiredBridgeIDs := []string{replaceBridgeID}
	reservedPendingStart := false
	if oldWindow != nil {
		retiredBridgeIDs = previousNativeAcpBridgeIDs(oldWindow.nativeAcpPreviousBridgeIDs, replaceBridgeID, "")
		oldWindow.closing = true
		oldWindow.restarting = true
		oldWindowID = oldWindow.id
		oldWindowName = firstNonEmptyString(oldWindow.name, request.Provider)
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

	// Confirm the old bridge has stopped before retiring its window or starting
	// a replacement, so two provider processes never contend for session files
	// or locks and a failed stop leaves the existing window retryable.
	if err := stopNativeAcpBridgeForWindow(replaceBridgeID); err != nil {
		if oldWindow != nil {
			s.cancelWindowReplacement(oldWindow, oldWindowID)
		}
		return true, fmt.Errorf("stop native ACP bridge: %w", err)
	}

	var (
		hasOldWindow              bool
		oldOrder                  uint64
		oldPinned                 bool
		oldOrchestratorMcpDisable bool
		wasActive                 bool
		oldProc                   muxProcess
		oldPty                    muxPty
	)
	if oldWindow != nil {
		s.attachMu.Lock()
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			s.attachMu.Unlock()
			return true, errServerClosed
		}
		if current := s.windowByIDLocked(oldWindowID); current == oldWindow && !current.closed {
			hasOldWindow = true
			oldPinned = current.pinned
			oldOrchestratorMcpDisable = current.orchestratorMcpDisabled
			oldWindowName = firstNonEmptyString(current.name, request.Provider)
			oldProc = current.proc
			oldPty = current.pty
			oldOrder, wasActive = s.retireReplacedWindowLocked(current)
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

	s.mu.Lock()
	muxSession := s.session
	muxSocket := s.socketPath
	s.mu.Unlock()
	disableChildOrchestrator := oldOrchestratorMcpDisable ||
		(request.WindowOrchestratorMcp != nil && !*request.WindowOrchestratorMcp)

	// The old agent has stopped, so finish even if the client that asked has
	// gone: giving up now would remove the chat's window for good.
	startCtx, startCancel := context.WithTimeout(context.Background(), acpBridgeStartTimeout)
	defer startCancel()
	bridge, err := startAcpBridgeForReplace(
		startCtx,
		request.ProviderID,
		request.Provider,
		request.Command,
		request.Cwd,
		func(bridge *acpBridge) {
			acpBridgeForChat(sessionID)(bridge)
			bridge.setOrchestratorContext(muxSession, muxSocket, "")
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
	bridgeID := bridge.id
	s.trackInProcessAcpBridge(bridge)
	windowArgs, err := nativeAcpWindowArguments(bridgeID)
	if err != nil {
		_ = stopNativeAcpBridgeForWindow(bridgeID)
		if hasOldWindow {
			s.activateFallbackAfterFailedReplace(oldWindowID, wasActive)
		}
		return true, errors.New("unable to create native agent window")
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
