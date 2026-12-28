part of '../terminal_screen.dart';

extension _TerminalContinuation on _TerminalScreenState {
  // As with push focus, a newer window snapshot can arrive during a build.
  // Read the final selection after the frame, and ignore covered routes.
  void _rememberVisibleSession(SshSession? session) {
    if (session == null || _shell == null || _isConnecting) return;
    scheduleMicrotask(() {
      if (!mounted ||
          _continuationTarget != null ||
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
      final chatState = _activeNativeAcpSessionState;
      if (chat != null &&
          (chatState?.status != AcpConnectionStatus.ready ||
              chatState?.isLive != true)) {
        return;
      }
      final workspace = session.remoteMuxSessionName;
      if (chat != null &&
          workspace != null &&
          (!_tmuxOwnershipConfirmed || _tmuxSessionName != workspace)) {
        return;
      }
      if (chat == null && workspace != null) {
        final active = activeTmuxWindow(
          _currentTmuxWindowsSnapshot ?? const [],
        );
        if (active == null ||
            active.id != session.activeMuxWindowId ||
            active.nativeAcpBridgeId != null) {
          return;
        }
      }
      _rememberLastViewedWindow(session, chat);
      ref
          .read(lastSessionProvider.notifier)
          .remember(
            host,
            session,
            chat: chat,
            presetWorkspace:
                (_autoConnectAgentPreset?.usesMonkeyMuxSession ?? false)
                ? _autoConnectAgentPreset?.tmuxSessionName
                : null,
            serverId:
                workspace != null &&
                    session.remoteMuxBackend == RemoteMuxBackend.monkeyMux
                ? _monkeyMuxService.windowServerId(session, workspace)
                : null,
          );
    });
  }

  // Continue keeps one destination for the whole app. This is the window each
  // workspace reopens on a plain connection. A chat that failed to open leaves
  // the terminal or the active chat on screen instead. Neither was chosen, so
  // neither replaces it.
  void _rememberLastViewedWindow(SshSession session, AcpSessionKey? chat) {
    final workspace = session.remoteMuxSessionName;
    if (workspace == null ||
        session.remoteMuxBackend != RemoteMuxBackend.monkeyMux) {
      return;
    }
    final terminalId = session.hasExplicitTerminalSelection
        ? session.activeMuxWindowId
        : null;
    final window = chat != null
        ? LastViewedChat.of(chat)
        : terminalId != null
        ? LastViewedTerminal(terminalId)
        : null;
    if (window == null) return;
    ref
        .read(lastViewedWindowStoreProvider)
        .save(
          session.hostId,
          workspace,
          window,
          standIn:
              chat != null &&
              _standInNavigationGeneration == _nativeAcpNavigationGeneration,
        );
  }

  bool get _continuationCurrent =>
      mounted &&
      !_connectionCancelled &&
      !_wasBackgrounded &&
      canContinue(ref.read(authStateProvider)) &&
      ModalRoute.of(context)?.isCurrent == true;

  void _leaveContinuation() {
    if (!mounted || _connectionCancelled) return;
    if (!_continuationCurrent) {
      // Do not pop an unrelated route covering the terminal. Finish leaving
      // when it is visible again. The router itself clears locked history.
      _leaveContinueWhenVisible = true;
      return;
    }
    _leaveContinueWhenVisible = false;
    final kind = widget.continueTarget?.chat != null ? 'chat' : 'terminal';
    final message = ref.read(lastSessionProvider) == null
        ? 'That $kind is no longer available.'
        : 'Couldn’t reconnect to the $kind. Try Continue again.';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
    Navigator.of(context).pop();
  }

  void _resumePendingLeave() {
    if (!_leaveContinueWhenVisible) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_leaveContinueWhenVisible) _leaveContinuation();
    });
  }

  Future<TmuxWindow?> _findContinueWindow(
    ContinueTarget target,
    SshSession session,
  ) async {
    final mux = target.window!;
    final monkey = mux.backend == RemoteMuxBackend.monkeyMux;
    final List<TmuxWindow> windows;
    try {
      if (monkey) {
        final refreshed = await _monkeyMuxService.refreshWindows(
          session,
          mux.workspace,
        );
        if (target.chat == null) {
          windows = refreshed;
        } else {
          // refreshWindows may return the displayed projection. Only the
          // server-confirmed snapshot can establish that a chat still exists.
          final confirmed = _monkeyMuxService.confirmedWindowSnapshot(
            session,
            mux.workspace,
          );
          if (confirmed == null) return null;
          windows = confirmed.windows;
        }
      } else {
        windows = await _tmuxService.freshWindows(
          session,
          mux.workspace,
          extraFlags: _host?.tmuxExtraFlags,
        );
      }
    } on MonkeyMuxSessionMissingException {
      if (_continuationCurrent) {
        ref.read(lastSessionProvider.notifier).forget(target);
      }
      return null;
    }
    if (!_continuationCurrent) return null;
    final server = monkey
        ? _monkeyMuxService.windowServerId(session, mux.workspace)
        : null;
    final match = windows
        .where((w) => target.matchesWindow(w, server))
        .firstOrNull;
    if (match == null && (!monkey || server != null)) {
      ref.read(lastSessionProvider.notifier).forget(target);
    }
    return match;
  }

  // A normal foreground chat reconnect may recreate an expired bridge.
  // Continue only adopts a live session or attaches to its existing bridge.
  Future<bool> _continueChat(
    ContinueTarget target,
    AcpSessionKey key,
    SshSession session,
  ) async {
    final manager = ref.read(acpSessionManagerProvider);
    final recent = (await manager.loadRecentSessions())
        .where((entry) => entry.key == key)
        .firstOrNull;
    if (!_continuationCurrent) return false;
    final tracked = manager.state.byKeyValue(key.value);
    if (recent == null || !canContinueChat(tracked)) {
      ref.read(lastSessionProvider.notifier).forget(target);
      return false;
    }
    var verified = false;
    if (tracked?.isLive != true) {
      if (!isAcpAppDefinedProviderId(key.providerId)) return false;
      // Detached bridge discovery resolves a host-wide SSH client. Don't
      // probe through a sibling login when there is more than one choice.
      final connections = ref
          .read(activeSessionsProvider.notifier)
          .getConnectionsForHost(key.hostId);
      if (connections.length != 1 || connections.single != _connectionId) {
        return false;
      }
      final bridges = await manager.listRemoteBridges(key.hostId);
      if (!_continuationCurrent) return false;
      final bridge = bridges
          .where(
            (candidate) =>
                candidate.id == key.bridgeId &&
                candidate.providerId == key.providerId &&
                candidate.state != MonkeyMuxAcpProviderState.exited &&
                candidate.state != MonkeyMuxAcpProviderState.stopped,
          )
          .singleOrNull;
      if (bridge == null) {
        ref.read(lastSessionProvider.notifier).forget(target);
        return false;
      }
      if (!mounted || bridge.state != MonkeyMuxAcpProviderState.running) {
        return false;
      }
      final result = await runAcpLaunchWithConcurrencyResolution(
        context,
        ref,
        launch: (replace) => manager.reconnectSession(
          hostId: key.hostId,
          connectionId: session.connectionId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: tracked?.cwd ?? recent.cwd ?? '~',
          workspace: recent.workspace,
          permissionPolicy: tracked?.permissionPolicy,
          // A concurrency decision may have waited on a dialog. Re-read
          // the bridge before stopping any other session.
          knownRemoteBridge: replace.isEmpty ? bridge : null,
          selectOnSuccess: false,
          onResumeReady: (finish) => _finishContinueDispatch = finish,
          verifyResume: () async {
            if (!_continuationCurrent) return false;
            final found =
                target.window == null ||
                await _findContinueWindow(target, session) != null;
            return verified =
                found &&
                _continuationCurrent &&
                identical(_shell, session.resumableShell?.channel);
          },
          stillWanted: () =>
              _continuationCurrent && ref.read(lastSessionProvider) == target,
          replace: replace,
        ),
        isCurrent: () => _continuationCurrent,
      );
      if (!_continuationCurrent) return false;
      if (result is AcpSessionLaunchFailed &&
          !result.error.retryable &&
          const {
            AcpSessionErrorKind.bridgeExpired,
            AcpSessionErrorKind.providerExited,
            AcpSessionErrorKind.unsupportedCapability,
          }.contains(result.error.kind)) {
        ref.read(lastSessionProvider.notifier).forget(target);
      }
      if (result is! AcpSessionLaunchStarted || result.key != key) return false;
    }
    final lease = manager.liveSessionLease(key);
    if (lease == null) return false;
    // A bridge can close or move while its history loads. Recheck the
    // original id, daemon and chat key without selecting the placeholder.
    if (!verified &&
        target.window != null &&
        await _findContinueWindow(target, session) == null) {
      return false;
    }
    _continuationChatLease = lease;
    if (!_continuationCurrent ||
        ref.read(lastSessionProvider) != target ||
        !_ownsChatLease(key)) {
      return false;
    }
    if (target.window != null) {
      manager.bindWindowConnection(key, session.connectionId);
    }
    return true;
  }

  bool _ownsChatLease(AcpSessionKey key) =>
      _continuationChatLease != null &&
      identical(
        _continuationChatLease,
        ref.read(acpSessionManagerProvider).liveSessionLease(key),
      );

  // Resume in the frame that will mount the chat. A failure after the last
  // async theme read but before this frame must still leave the bookmark on Home.
  Future<void> _waitForChatFrame() {
    final frame = Completer<void>();
    WidgetsBinding.instance.scheduleFrameCallback((_) => frame.complete());
    return _continuationToken.guard(frame.future);
  }

  // Keep the connecting screen up through the actual window switch and
  // native handoff. Only a successful selection may enable input, clipboard
  // sync or forwarding. This also keeps the new socket owned by the attempt.
  Future<bool> _selectContinuation(SshSession session) async {
    final target = _continuationTarget!;
    if (!_continuationCurrent || ref.read(lastSessionProvider) != target) {
      return false;
    }
    final window = target.window;
    if (window != null) {
      if (!await _detectTmux(
            session,
            isReopeningExistingTerminal: target.connection != null,
          ) ||
          !_continuationCurrent ||
          _activeMuxBackend != window.backend ||
          _tmuxSessionName != window.workspace) {
        return false;
      }
      final match = await _findContinueWindow(target, session);
      if (match == null || !_continuationCurrent) return false;
      if (target.chat == null) {
        await _switchTmuxWindow(session, match.index, windowId: window.id);
        // Check the resulting selection after the last theme read. Another
        // client can switch the shared terminal while that read is pending.
      }
    } else if (target.chat == null && !session.remoteIsWindows) {
      // A mux started by hand since the last visit is a different target.
      final foreground = await _tmuxService.foregroundSessionNameOrThrow(
        session,
        extraFlags: _host?.tmuxExtraFlags,
      );
      if (!_continuationCurrent) return false;
      if (foreground != null) {
        ref.read(lastSessionProvider.notifier).forget(target);
        return false;
      }
    }
    if (target.chat case final key?) {
      if (!await _continueChat(target, key, session)) return false;
    }
    return _continuationCurrent &&
        ref.read(lastSessionProvider) == target &&
        identical(_shell, session.resumableShell?.channel);
  }

  Future<void> _continueSession(
    ContinueTarget requested,
    ActiveSessionsNotifier sessions,
  ) async {
    _sessionsNotifier = sessions;
    final host = _host;
    int? created;
    SshSession? adoptedSession;
    var touchedAdoptedTerminal = false;
    var opened = false;
    try {
      if (!_continuationCurrent) return;
      // A failed resume probe can discard just the transport. Revalidate the
      // same durable target without substituting an unrelated live shell.
      final target = ref.read(lastSessionProvider);
      if (target == null ||
          (target != requested && target != requested.detached)) {
        return;
      }
      _continuationTarget = target;
      if (host == null || !target.matchesHost(host)) {
        ref.read(lastSessionProvider.notifier).forget(target);
        return;
      }
      if (target.chat case final key?) {
        // The tile can retain its layout during a recent-list refresh. Check
        // the authoritative key again before opening any transport.
        final recents = await ref
            .read(acpSessionManagerProvider)
            .loadRecentSessions();
        if (!_continuationCurrent || ref.read(lastSessionProvider) != target) {
          return;
        }
        if (!recents.any((entry) => entry.key == key)) {
          ref.read(lastSessionProvider.notifier).forget(target);
          return;
        }
      }
      final candidates = [
        for (final id in ref.read(activeSessionsProvider).keys)
          if (sessions.getSession(id) case final session?
              when session.hostId == host.id)
            session,
      ];
      final connected = candidates.where(
        (s) =>
            sessions.getState(s.connectionId) == SshConnectionState.connected,
      );
      final matches = connected.where((s) => target.matchesConnection(host, s));
      var session = matches.singleOrNull;
      if (matches.isEmpty &&
          sessions.getConnectionAttempt(host.id)?.isInProgress != true) {
        final available = connected
            .where((s) => target.canAdoptRestoredConnection(host, s))
            .singleOrNull;
        if (available != null &&
            (candidates.length == 1 || available.project != null)) {
          adoptedSession = session = available;
        }
      }
      if (session == null) {
        if (target.connection != null ||
            candidates.isNotEmpty ||
            sessions.getConnectionAttempt(host.id)?.isInProgress == true) {
          return;
        }
        final result = await sessions.connectForContinuation(
          host.id,
          cancellationToken: _continuationToken,
          useHostThemeOverrides: ref
              .read(monetizationServiceProvider)
              .currentState
              .allowsFeature(MonetizationFeature.hostSpecificThemes),
        );
        final id = result.connectionId;
        if (!result.success || id == null) return;
        if (!result.reusedConnection) created = id;
        session = sessions.getSession(id);
        if (!_continuationCurrent ||
            session == null ||
            !matchesContinueHost(host, session) ||
            (result.reusedConnection &&
                !target.matchesConnection(host, session))) {
          return;
        }
      }

      final adopted = adoptedSession != null;
      // Reused terminals retain their opt-ins. Block clipboard access before
      // _openShell resumes parsing or a window probe can replay output.
      // On cancellation stay suspended until the next explicit open.
      session.clipboardAccessSuspended = true;
      if (target.window != null && (created != null || adopted)) {
        if (await _findContinueWindow(target, session) == null) return;
        _monkeyMuxReconnectSessionName = target.window!.workspace;
      }
      final saved = await ref.read(hostRepositoryProvider).getById(host.id);
      if (!_continuationCurrent ||
          saved == null ||
          !target.matchesHost(saved) ||
          ref.read(lastSessionProvider) != target ||
          sessions.getState(session.connectionId) !=
              SshConnectionState.connected ||
          !identical(session, sessions.getSession(session.connectionId)) ||
          session.isClosing ||
          (adopted && !target.canAdoptRestoredConnection(saved, session)) ||
          (created == null &&
              !adopted &&
              !target.matchesConnection(host, session))) {
        return;
      }
      if (adopted && session.isUnclaimedRestore) {
        final project = target.projectFor(saved);
        if (project == null && target.projectFor(host) != null) return;
        if (project != null &&
            !sessions.claimRestoredProject(
              session,
              saved,
              project,
              useHostThemeOverrides: ref
                  .read(monetizationServiceProvider)
                  .currentState
                  .allowsFeature(MonetizationFeature.hostSpecificThemes),
            )) {
          return;
        }
      }
      _connectionId = session.connectionId;
      final reusedTerminal = session.terminal != null;
      if (adopted) touchedAdoptedTerminal = true;
      if (!await _openShell(session) || !_continuationCurrent) return;
      final chat = target.chat;
      if (chat != null) {
        if (!_ownsChatLease(chat)) return;
        await _waitForChatFrame();
      }
      if (!_continuationCurrent ||
          _error != null ||
          session.isClosing ||
          sessions.getState(session.connectionId) !=
              SshConnectionState.connected ||
          _shell == null ||
          !identical(_shell, session.resumableShell?.channel) ||
          !identical(session, _activeSession()) ||
          ref.read(lastSessionProvider) != target) {
        return;
      }
      if (chat != null) {
        // A retryable error deliberately retains the bookmark. Only the
        // attachment verified before theme restoration authorizes handoff.
        if (!_ownsChatLease(chat)) return;
        _pendingInitialNativeAcpSessionKey = null;
        _openNativeAcpSession(chat, allowWithoutMux: target.window == null);
        if (_activeNativeAcpSessionKey != chat) return;
        _showOpenedShell(session, reusedTerminal: reusedTerminal);
        unawaited(ref.read(acpSessionManagerProvider).selectSession(chat));
      }
      opened = true;
      // Keep the verified assignment after the live session disappears.
      _selectedProject = _resumedProject(session);
      _updateState(() => _continuationTarget = null);
      // _openShell initialized these preferences. Honor changes made during
      // verification instead of restoring the previous screen's permissions.
      session.clipboardAccessSuspended = false;
      unawaited(
        _applySharedClipboardSetting(
          enabled: ref.read(sharedClipboardNotifierProvider),
          allowLocalClipboardRead: ref.read(
            sharedClipboardLocalReadNotifierProvider,
          ),
          session: session,
          waitForInitialSync: false,
        ),
      );
      if (created != null) {
        unawaited(sessions.releaseAutomaticForwardingHold(host.id));
        unawaited(_startPortForwards(session));
      } else if (adoptedSession != null) {
        unawaited(_startPortForwards(session));
      }
    } on Object catch (error) {
      if (error is! Exception &&
          error is! StateError &&
          !isExpectedSshOperationError(error)) {
        rethrow;
      }
    } finally {
      final finish = _finishContinueDispatch;
      _finishContinueDispatch = null;
      try {
        if (finish != null) await finish(committed: opened);
      } finally {
        if (!opened) {
          _leaveContinuation();
          if (created != null) {
            await _disconnectConnection(created);
          } else if (adoptedSession != null &&
              touchedAdoptedTerminal &&
              _connectionId == adoptedSession.connectionId &&
              identical(
                sessions.getSession(adoptedSession.connectionId),
                adoptedSession,
              )) {
            // Once _openShell started allocating terminal state on an adopted
            // connection, leaving it connected without a resumable shell would
            // block subsequent Continue attempts. Disconnect only while this
            // screen still owns the session.
            await _disconnectConnection(adoptedSession.connectionId);
          }
        }
      }
    }
  }
}
