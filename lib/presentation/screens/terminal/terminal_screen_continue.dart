part of '../terminal_screen.dart';

extension _TerminalContinuation on _TerminalScreenState {
  // As with push focus, a newer window snapshot can arrive during a build.
  // Read the final selection after the frame, and ignore covered routes.
  void _rememberVisibleSession(SshSession? session) {
    if (session == null || _shell == null || _isConnecting) return;
    scheduleMicrotask(() {
      if (!mounted ||
          _wasBackgrounded ||
          _shell == null ||
          _isConnecting ||
          _error != null ||
          _nativeAcpLaunchState != null ||
          _pendingInitialNativeAcpSessionKey != null ||
          _pendingInitialNativeAcpBridgeId != null ||
          _pendingInitialTmuxWindowTarget != null ||
          (_openingNativeAcpWindow != null &&
              _activeNativeAcpSessionKey == null) ||
          !identical(session, _activeSession()) ||
          !(ModalRoute.of(context)?.isCurrent ?? false) ||
          !ref.read(authStateProvider.exists) ||
          !canContinue(ref.read(authStateProvider)) ||
          ref.read(activeSessionsProvider)[session.connectionId] !=
              SshConnectionState.connected) {
        return;
      }
      final host = _host;
      if (host == null) return;
      final chat = _activeNativeAcpSessionKey;
      if (chat != null &&
          _activeNativeAcpSessionState?.status != AcpConnectionStatus.ready) {
        return;
      }
      final workspace = session.activeMuxWindowSessionName;
      if (workspace != null) {
        final active = activeTmuxWindow(
          _currentTmuxWindowsSnapshot ?? const [],
        );
        if (active == null ||
            active.id != session.activeMuxWindowId ||
            active.nativeAcpBridgeId != chat?.bridgeId) {
          return;
        }
      }
      ref
          .read(lastSessionProvider.notifier)
          .remember(
            host,
            session,
            chat: chat,
            serverId:
                workspace != null &&
                    session.remoteMuxBackend == RemoteMuxBackend.monkeyMux
                ? _monkeyMuxService.windowServerId(session, workspace)
                : null,
          );
    });
  }

  // The server may have been replaced or the window closed between
  // preflight and the foreground attach. Never accept an index in its place.
  bool _matchesContinueWindow(
    ContinueTarget target,
    SshSession session,
    String workspace,
    List<TmuxWindow> windows,
  ) {
    final mux = target.window!;
    final server = mux.backend == RemoteMuxBackend.monkeyMux
        ? _monkeyMuxService.windowServerId(session, workspace)
        : null;
    return mux.workspace == workspace &&
        mux.backend == _activeMuxBackend &&
        windows.any((candidate) => target.matchesWindow(candidate, server));
  }

  void _leaveContinuation(ContinueTarget target, {bool stale = false}) {
    if (!mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        !canContinue(ref.read(authStateProvider))) {
      return;
    }
    if (stale) ref.read(lastSessionProvider.notifier).forget(target);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          stale
              ? 'That session is no longer available.'
              : 'Couldn’t reach this session. Try again from Home.',
        ),
      ),
    );
    Navigator.of(context).pop();
  }

  // Normal terminal opens may substitute the host's preferred connection or
  // create a shell after a failed reuse. Neither is safe for an exact target.
  Future<void> _continueSession(
    ContinueTarget target,
    ActiveSessionsNotifier sessions,
  ) async {
    _sessionsNotifier = sessions;
    final host = _host;
    bool current() =>
        mounted &&
        !_connectionCancelled &&
        canContinue(ref.read(authStateProvider)) &&
        ModalRoute.of(context)?.isCurrent == true;
    if (!current()) return;
    if (host == null ||
        !target.matchesHost(host) ||
        ref.read(lastSessionProvider) != target) {
      _leaveContinuation(target, stale: true);
      return;
    }

    int? created;
    try {
      final candidates = [
        for (final id in ref.read(activeSessionsProvider).keys)
          if (sessions.getSession(id) case final session?
              when session.hostId == host.id)
            session,
      ];
      var session = candidates
          .where(
            (s) =>
                sessions.getState(s.connectionId) ==
                    SshConnectionState.connected &&
                target.matchesConnection(host, s),
          )
          .firstOrNull;
      if (session == null) {
        if (target.connection != null) {
          _leaveContinuation(target, stale: true);
          return;
        }
        // A sibling shell must not be repurposed or duplicated. A new SSH
        // connection is permitted only for a durable, cold-start target.
        if (candidates.isNotEmpty ||
            sessions.getConnectionAttempt(host.id)?.isInProgress == true) {
          _leaveContinuation(target);
          return;
        }
        // Don't start automatic forwarding on an unverified workspace.
        sessions.holdAutomaticForwardingUntilStarted(host.id);
        final result = await sessions.connect(
          host.id,
          useHostThemeOverrides: ref
              .read(monetizationServiceProvider)
              .currentState
              .allowsFeature(MonetizationFeature.hostSpecificThemes),
        );
        final id = result.connectionId;
        if (!result.success || id == null) {
          _leaveContinuation(target);
          return;
        }
        if (!result.reusedConnection) created = id;
        session = sessions.getSession(id);
        if (!current()) return;
        if (session == null ||
            !matchesContinueHost(host, session) ||
            (result.reusedConnection &&
                !target.matchesConnection(host, session))) {
          _leaveContinuation(target);
          return;
        }
      }

      final window = target.window;
      if (window != null) {
        final monkey = window.backend == RemoteMuxBackend.monkeyMux;
        final windows = monkey
            ? await _monkeyMuxService.refreshWindows(session, window.workspace)
            : await _tmuxService.listWindows(
                session,
                window.workspace,
                extraFlags: host.tmuxExtraFlags,
              );
        if (!current()) return;
        final server = monkey
            ? _monkeyMuxService.windowServerId(session, window.workspace)
            : null;
        final match = windows
            .where((w) => target.matchesWindow(w, server))
            .firstOrNull;
        if (match == null) {
          _leaveContinuation(target, stale: true);
          return;
        }
        if (target.chat == null) {
          _pendingInitialTmuxWindowTarget = _InitialTmuxWindowTarget(
            sessionName: window.workspace,
            windowId: window.id,
            windowIndex: match.index,
            requiresVisibleSession: true,
            reportMissing: true,
          );
        }
        if (created != null) _monkeyMuxReconnectSessionName = window.workspace;
      }
      if (target.chat case final key?) {
        final manager = ref.read(acpSessionManagerProvider);
        final tracked = manager.state.byKeyValue(key.value);
        if (tracked?.isLive != true) {
          final bridges = await manager.listRemoteBridges(host.id);
          if (!current()) return;
          if (!isAcpAppDefinedProviderId(key.providerId) ||
              !bridges.any(
                (bridge) =>
                    bridge.id == key.bridgeId &&
                    bridge.providerId == key.providerId &&
                    bridge.sessionId == key.acpSessionId &&
                    bridge.state == MonkeyMuxAcpProviderState.running,
              )) {
            _leaveContinuation(target, stale: true);
            return;
          }
        }
        final recent = await manager.loadRecentSessions();
        if (!current()) return;
        if (!recent.any((entry) => entry.key == key) ||
            manager.state.byKeyValue(key.value)?.isOpenMuxWindow == false) {
          _leaveContinuation(target, stale: true);
          return;
        }
      }
      final saved = await ref.read(hostRepositoryProvider).getById(host.id);
      if (!current()) return;
      if (!target.matchesHost(saved) ||
          ref.read(lastSessionProvider) != target ||
          sessions.getState(session.connectionId) !=
              SshConnectionState.connected ||
          !identical(session, sessions.getSession(session.connectionId)) ||
          session.isClosing ||
          (created == null && !target.matchesConnection(host, session))) {
        _leaveContinuation(target);
        return;
      }
      _connectionId = session.connectionId;
      if (!await _openShell(session) || _error != null) {
        _leaveContinuation(target);
        return;
      }
      if (created != null && current()) {
        unawaited(sessions.releaseAutomaticForwardingHold(host.id));
      }
      created = null;
    } on Object catch (error) {
      if (error is! Exception &&
          error is! StateError &&
          !isExpectedSshOperationError(error)) {
        rethrow;
      }
      // Offline and transient probe failures leave the bookmark available.
      _leaveContinuation(target);
    } finally {
      if (created != null) await _disconnectConnection(created);
    }
  }
}
