import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/host_repository.dart';
import '../models/acp_client_capabilities.dart' show acpHostRequestId;
import '../models/acp_protocol.dart';
import '../models/acp_provider.dart';
import '../models/acp_session_activity.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_session_state.dart';
import '../models/host_notifications.dart';
import 'acp_session_manager.dart';
import 'auth_service.dart';
import 'diagnostics_log_service.dart';
import 'host_notification_prefs_reader.dart';
import 'local_notification_service.dart';
import 'monkeymux_service.dart';
import 'ssh_service.dart';

/// Generic, privacy-safe display label used for any provider id this
/// coordinator does not recognize.
const acpGenericAgentLabel = 'Coding agent';

/// Resolves a safe, allowlisted display label for [session].
///
/// Built-in providers use their fixed, known-safe label. The session's own
/// [AcpSessionState.providerLabel] is never used here: it can carry
/// caller-supplied text that must never appear in an OS notification
/// (visible on a lock screen, in notification history, and to any other app
/// that can read notifications).
String acpSafeAgentDisplayLabel(AcpSessionState session) =>
    acpAppDefinedProviderLabel(session.key.providerId) ?? acpGenericAgentLabel;

/// Coordinates ACP session behavior with app foreground/background state,
/// auth lock, and SSH host disconnects.
///
/// This never talks to a remote bridge directly. Healthy attachments remain
/// live in the background; only auth lock or loss of the host's SSH path asks
/// [AcpSessionManager.detachSession] for an idempotent local detach.
///
/// No push notification is ever possible while the phone has no network path
/// to the SSH host: local notifications here are best-effort, in-app-only
/// signals shown while this process is still running in the background.
class AcpLifecycleService {
  /// Creates an ACP lifecycle coordinator.
  AcpLifecycleService({
    required AcpSessionManager sessionManager,
    required bool Function(int hostId) hasActiveSshSession,
    required LocalNotificationService notificationService,
    Future<String?> Function(int hostId)? resolveHostLabel,
    Future<HostNotificationPrefs> Function(int hostId)?
    resolveNotificationPrefs,
    ({String sessionName, String windowId})? Function(
      int hostId,
      String bridgeId,
    )?
    resolveMuxWindow,
    Stream<MonkeyMuxSessionWindowState>? windowStates,
    void Function(AcpBridgeKey bridge)? clearWindowFocus,
    DiagnosticsLogger? diagnostics,
  }) : _sessionManager = sessionManager,
       _hasActiveSshSession = hasActiveSshSession,
       _notificationService = notificationService,
       _resolveHostLabel = resolveHostLabel,
       _resolveNotificationPrefs = resolveNotificationPrefs,
       _resolveMuxWindow = resolveMuxWindow,
       _windowStates = windowStates,
       _clearWindowFocus = clearWindowFocus,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  final AcpSessionManager _sessionManager;
  final bool Function(int hostId) _hasActiveSshSession;

  /// Looks up the user-facing label of a host for notification subtitles.
  final Future<String?> Function(int hostId)? _resolveHostLabel;

  /// Looks up which notifications the host allows; null allows everything.
  final Future<HostNotificationPrefs> Function(int hostId)?
  _resolveNotificationPrefs;

  /// Looks up the MonkeyMux session and window id owning a native bridge so
  /// reconnect sweeps can remove stale ACP notifications after the app restarts.
  final ({String sessionName, String windowId})? Function(
    int hostId,
    String bridgeId,
  )?
  _resolveMuxWindow;
  final Stream<MonkeyMuxSessionWindowState>? _windowStates;
  final void Function(AcpBridgeKey bridge)? _clearWindowFocus;

  // The connection's window cache goes away on disconnect, but its chats
  // stay detached. Keep only bridge identities across that gap, by workspace.
  final _windowBridges = <(int, String), Set<String>>{};
  final LocalNotificationService _notificationService;

  final DiagnosticsLogger _diagnostics;

  StreamSubscription<AcpSessionManagerState>? _stateSubscription;
  StreamSubscription<MonkeyMuxSessionWindowState>? _windowStateSubscription;
  final List<_PendingAcpNotification> _pendingNotifications =
      <_PendingAcpNotification>[];
  bool _isForeground = true;
  bool _locked = false;
  bool _started = false;
  bool _disposed = false;

  // Lightweight transition state only; never retain timeline/content snapshots.
  final Map<String, _AcpNotificationSnapshot> _lastKnownStates =
      <String, _AcpNotificationSnapshot>{};

  /// Starts observing session-manager state for notification gating.
  ///
  /// Safe to call more than once; only the first call attaches a listener.
  void start() {
    if (_started) return;
    _started = true;
    _stateSubscription = _sessionManager.states.listen(_onManagerStateChanged);
    _windowStateSubscription = _windowStates?.listen(_onWindowStateChanged);
  }

  /// Releases this coordinator's state subscription.
  ///
  /// Never touches remote bridges or healthy local attachments.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _stateSubscription?.cancel();
    _stateSubscription = null;
    await _windowStateSubscription?.cancel();
    _windowStateSubscription = null;
    _cancelPending((_) => true);
  }

  void _cancelPending(bool Function(_PendingAcpNotification) matches) {
    _pendingNotifications.removeWhere((pending) {
      if (!matches(pending)) return false;
      pending.invalidated = true;
      pending.retry?.cancel();
      return true;
    });
  }

  void _onWindowStateChanged(MonkeyMuxSessionWindowState state) {
    if (_disposed) return;
    final closed = {...state.closedBridgeIds};
    final retained = state.retainedBridgeIds;
    if (retained != null) {
      final workspace = (state.hostId, state.sessionName);
      final previous = _windowBridges.remove(workspace);
      final tracked = {...retained};
      if (previous != null) {
        for (final id in previous) {
          if (retained.contains(id) || closed.contains(id)) continue;
          // A second connection may still show the old window. Recheck
          // that bridge when its next snapshot arrives, even if the window
          // number was reused and neither connection reports a close.
          if (_resolveMuxWindow?.call(state.hostId, id) != null) {
            tracked.add(id);
          } else {
            closed.add(id);
          }
        }
      }
      if (tracked.isNotEmpty) _windowBridges[workspace] = tracked;
    }
    _cancelPending(
      (pending) =>
          pending.key.hostId == state.hostId &&
          (closed.contains(pending.key.bridgeId) ||
              (pending.sessionName == state.sessionName &&
                  pending.windowId != null &&
                  state.isWindowClosed(pending.windowId!))),
    );
    for (final id in closed) {
      final bridge = AcpBridgeKey(host: AcpHostKey(state.hostId), bridgeId: id);
      // A restart or a failed launch owns its own recovery.
      if (_sessionManager.state.sessions.any(
        (session) =>
            session.key.bridge == bridge &&
            (session.key.acpSessionId.isEmpty ||
                _sessionManager.isReplacingBridge(session.key) ||
                _sessionManager.setupFailure(session.key) != null),
      )) {
        continue;
      }
      // Home can release the chat before the close is confirmed. Its
      // connection still needs to forget which chat it was showing.
      _clearWindowFocus?.call(bridge);
      if (!_sessionManager.isClosingMuxWindow(bridge)) {
        unawaited(_releaseClosedWindow(bridge));
      }
    }
  }

  Future<void> _releaseClosedWindow(AcpBridgeKey bridge) async {
    try {
      await _sessionManager.releaseSessionsForClosingMuxWindow(
        hostId: bridge.hostId,
        bridgeId: bridge.bridgeId,
      );
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.lifecycle',
        'window_release_failed',
        fields: {'hostId': bridge.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  /// Call when the app returns to the foreground. Healthy attachments remain
  /// live across ordinary app backgrounding, so this never performs a bulk
  /// reconnect sweep, but any session currently waiting in reconnect backoff is
  /// nudged to retry right away.
  Future<void> handleForeground() async {
    _isForeground = true;
    // Opening an unrelated page doesn't answer a muted approval. Keep
    // only the reminder metadata. The live session can still withdraw it.
    _cancelPending((pending) => pending.kind == AcpNotificationKind.completion);
    for (final pending in _pendingNotifications) {
      pending.retry?.cancel();
      pending.retry = null;
    }
    for (final session in _sessionManager.state.sessions) {
      if (session.status == AcpConnectionStatus.reconnecting) {
        _sessionManager.retryReconnect(session.key);
      }
    }
  }

  /// Call when the app enters the background.
  ///
  /// Keep healthy ACP attachments alive so running agents can complete, request
  /// permission, and notify the user without paying a multi-session reconnect
  /// and history-load cost on every app switch. Auth lock, SSH disconnect,
  /// explicit detach/close, and terminal transport failure remain teardown
  /// boundaries.
  Future<void> handleBackground() async {
    if (!_isForeground) return;
    _isForeground = false;
    // Re-read preferences rather than reviving an old deadline. The user
    // may have shortened, extended or removed the mute in Settings.
    _resumeReminders(_sessionManager.state);
  }

  /// Call when the app locks (auto-lock or explicit lock).
  ///
  /// Detaches every live session locally without touching remote bridges, so
  /// a locked app never keeps a live client attached to a session the user
  /// can no longer see. Foreground lifecycle events never auto-reconnect an
  /// auth-detached session; the user must unlock and open it explicitly.
  Future<void> handleAuthLocked() async {
    // Also covers a background attach the list below misses because it
    // isn't live yet.
    _cancelPending((_) => true);
    _locked = true;
    _sessionManager.setAppLocked(locked: true);
    final live = _sessionManager.state.sessions
        .where((session) => session.isLive)
        .toList(growable: false);
    // Each detach waits for its own session's setup, if any; none waits for
    // another's.
    await Future.wait([
      for (final session in live)
        _detachSafely(session.key, reason: AcpDetachReason.authLock),
    ]);
  }

  /// Call when the app unlocks.
  ///
  /// A lock detach still waiting for a session's load then does nothing, and
  /// background attaches may run again. Sessions the lock detached stay
  /// detached until the user opens them.
  void handleAuthUnlocked() {
    _locked = false;
    _sessionManager.setAppLocked(locked: false);
  }

  /// Call whenever the set of currently connected SSH hosts may have
  /// changed (for example after [SshService] active-session changes).
  ///
  /// Detaches every live ACP session whose host no longer has an active SSH
  /// session, isolating each host's cleanup from every other host's.
  Future<void> handleSshConnectivityChanged() async {
    _resumeReminders(_sessionManager.state);
    final affected = _sessionManager.state.sessions
        .where(
          (session) =>
              session.isLive ||
              (session.status == AcpConnectionStatus.failed &&
                  _sessionManager.setupFailure(session.key) == null &&
                  (session.error?.kind == AcpSessionErrorKind.transport ||
                      session.error?.kind == AcpSessionErrorKind.timeout)),
        )
        .toList(growable: false);
    await Future.wait([
      for (final session in affected)
        if (!_hasActiveSshSession(session.key.hostId))
          _detachSafely(session.key, reason: AcpDetachReason.connectionLost),
    ]);
  }

  Future<bool> _detachSafely(
    AcpSessionKey key, {
    required AcpDetachReason reason,
  }) async {
    try {
      await _sessionManager.detachSession(key, reason: reason);
      _diagnostics.info(
        'acp.lifecycle',
        'auto_detached',
        fields: {'hostId': key.hostId, 'reason': _diagnosticsReason(reason)},
      );
      return true;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.lifecycle',
        'auto_detach_failed',
        fields: {
          'hostId': key.hostId,
          'reason': _diagnosticsReason(reason),
          'errorType': error.runtimeType,
        },
      );
      return false;
    }
  }

  static String _diagnosticsReason(AcpDetachReason reason) => switch (reason) {
    AcpDetachReason.authLock => 'auth_locked',
    AcpDetachReason.connectionLost => 'ssh_disconnected',
    AcpDetachReason.user => 'user',
  };

  void _resumeReminders(AcpSessionManagerState state) {
    if (_disposed || _isForeground || _locked) return;
    for (final pending in _pendingNotifications.toList()) {
      if (pending.deferred &&
          pending.retry == null &&
          pending.stillWaiting(state) &&
          state.byKeyValue(pending.key.value)?.status ==
              AcpConnectionStatus.ready &&
          _hasActiveSshSession(pending.key.hostId)) {
        _retryAtExpiry(pending, Duration.zero);
      }
    }
  }

  void _onManagerStateChanged(AcpSessionManagerState state) {
    _cancelPending(
      (pending) =>
          pending.kind != AcpNotificationKind.completion &&
          !pending.stillWaiting(state),
    );
    _resumeReminders(state);
    final currentKeyValues = <String>{};
    for (final session in state.sessions) {
      currentKeyValues.add(session.key.value);
      final previous = _lastKnownStates[session.key.value];
      _maybeNotifyNewPermission(session, previous);
      _maybeNotifyNewWrite(session, previous);
      _maybeNotifyNewElicitation(session, previous);
      _maybeNotifyCompletion(session, previous);
      _lastKnownStates[session.key.value] =
          _AcpNotificationSnapshot.fromSession(session);
    }
    _lastKnownStates.removeWhere(
      (keyValue, _) => !currentKeyValues.contains(keyValue),
    );
  }

  void _maybeNotifyNewPermission(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final previousCount = previous?.pendingPermissionCount ?? 0;
    if (session.pendingPermissions.length <= previousCount) return;
    if (_locked || !_hasActiveSshSession(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.permission,
        title: '${acpSafeAgentDisplayLabel(session)} needs your permission',
        body: 'Open the app to review and respond.',
      ),
    );
  }

  void _maybeNotifyNewWrite(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final previousCount = previous?.pendingWriteCount ?? 0;
    if (session.pendingWrites.length <= previousCount) return;
    if (_locked || !_hasActiveSshSession(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.writeApproval,
        title: '${acpSafeAgentDisplayLabel(session)} needs write approval',
        body: 'Open the app to review and respond.',
      ),
    );
  }

  void _maybeNotifyNewElicitation(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final previousCount = previous?.pendingElicitationCount ?? 0;
    if (session.pendingElicitations.length <= previousCount) return;
    if (_locked || !_hasActiveSshSession(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.input,
        title: '${acpSafeAgentDisplayLabel(session)} needs your input',
        body: 'Open the app to review and respond.',
      ),
    );
  }

  void _maybeNotifyCompletion(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final wasWorking = switch (previous?.promptStatus) {
      AcpPromptStatus.sending || AcpPromptStatus.streaming => true,
      // The turn ended while its subagents worked; it finishes when they
      // report they stopped, not when the connection drops and forgets
      // them, and not after the user cancelled it.
      AcpPromptStatus.idle =>
        previous!.activeWork &&
            session.attached &&
            session.status == AcpConnectionStatus.ready &&
            session.lastStopReason != AcpStopReason.cancelled,
      _ => false,
    };
    if (!wasWorking) return;
    if (session.hasActiveWork) return;
    if (session.lastStopReason == null) return;
    if (!_canNotify(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.completion,
        title: '${acpSafeAgentDisplayLabel(session)} finished',
        body: 'Open the app to see the result.',
      ),
    );
  }

  /// Shows one ACP notification with a subtitle naming the host and the
  /// agent-reported session title, so the user can tell which chat a tap
  /// opens. The working directory is deliberately left out: paths never
  /// appear in OS notifications.
  ///
  /// The host lookup is asynchronous, so [_canNotify] is re-checked after it
  /// resolves: the app may have come back to the foreground, the host's SSH
  /// path may have dropped, or this service may have been disposed while
  /// the lookup was pending, and a notification for stale state must not
  /// be shown.
  Future<void> _notify(
    AcpSessionState session,
    AcpNotificationKind kind, {
    required String title,
    required String body,
  }) async {
    // Capture the MonkeyMux window association before async lookups so a
    // window close during the await invalidates this notification instead of
    // posting a stale notification without window identity.
    final muxWindow = _resolveMuxWindow?.call(
      session.key.hostId,
      session.key.bridgeId,
    );
    // Coalesce requests in the same slot while a mute is active.
    var wasDeferred = false;
    _cancelPending((other) {
      if (!other.deferred || other.key != session.key || other.kind != kind) {
        return false;
      }
      wasDeferred = true;
      return true;
    });
    final pending = _PendingAcpNotification(
      key: session.key,
      kind: kind,
      sessionName: muxWindow?.sessionName,
      windowId: muxWindow?.windowId,
    );
    _pendingNotifications.add(pending);
    try {
      // A request may first arrive while Settings is visible. Only retain
      // reminder metadata if it was muted. Never post a foreground arrival
      // just because the app backgrounded during the preferences read.
      final foregroundArrival = _isForeground;
      final hostLabel = foregroundArrival
          ? null
          : await _hostLabelFor(session.key.hostId);
      final prefs = await _hostPrefs(session.key.hostId);
      if (_disposed || _locked || pending.invalidated) return;
      final attention = kind != AcpNotificationKind.completion;
      final now = clock.now();
      if (prefs.isMuted(now: now)) {
        // Keep the request slot even if the category is currently off.
        // Check the latest choice when the mute expires, like the bridge
        // poll. Never replay an old completion or retain the
        // session, its transcript or the host label in the timer.
        if (attention) {
          _retryAtExpiry(
            pending,
            Duration(
              milliseconds: prefs.mutedUntilMs! - now.millisecondsSinceEpoch,
            ),
          );
        }
        return;
      }
      if (attention ? !prefs.agentAttention : !prefs.agentFinished) return;
      if (_isForeground ||
          foregroundArrival ||
          !_hasActiveSshSession(session.key.hostId) ||
          (wasDeferred &&
              _sessionManager.state.byKeyValue(session.key.value)?.status !=
                  AcpConnectionStatus.ready)) {
        pending.deferred = wasDeferred;
        return;
      }
      final payload = _payload(session, kind, muxWindow: muxWindow);
      await _notificationService.showAcpNotification(
        notificationId: acpNotificationIdFor(payload),
        title: title,
        subtitle: buildNotificationSubtitle(<String?>[
          hostLabel,
          session.title,
        ], title: title),
        body: body,
        payload: payload,
        requestIds: [
          for (final key in switch (kind) {
            AcpNotificationKind.permission => session.pendingPermissions.map(
              (request) => request.requestKey,
            ),
            AcpNotificationKind.input => session.pendingElicitations.map(
              (request) => request.requestKey,
            ),
            _ => const <String>[],
          })
            ?acpHostRequestId(key),
        ],
      );
    } finally {
      if (!pending.deferred) _pendingNotifications.remove(pending);
    }
  }

  void _retryAtExpiry(_PendingAcpNotification pending, Duration delay) {
    _cancelPending(
      (other) =>
          !identical(other, pending) &&
          other.key == pending.key &&
          other.kind == pending.kind,
    );
    pending.deferred = true;
    pending.retry?.cancel();
    pending.retry = null;
    if (_isForeground) return;
    pending.retry = Timer(delay, () {
      pending.retry = null;
      if (_disposed || pending.invalidated || !_canNotify(pending.key.hostId)) {
        return;
      }
      final state = _sessionManager.state;
      if (!pending.stillWaiting(state)) {
        _pendingNotifications.remove(pending);
        return;
      }
      final session = state.byKeyValue(pending.key.value)!;
      if (session.status != AcpConnectionStatus.ready) return;
      // Re-run the normal preferences and lifecycle checks, including any
      // change to the deadline or enabled kinds since the request arrived.
      switch (pending.kind) {
        case AcpNotificationKind.permission:
          _maybeNotifyNewPermission(session, null);
        case AcpNotificationKind.writeApproval:
          _maybeNotifyNewWrite(session, null);
        case AcpNotificationKind.input:
          _maybeNotifyNewElicitation(session, null);
        case AcpNotificationKind.completion:
          return;
      }
    });
  }

  Future<HostNotificationPrefs> _hostPrefs(int hostId) async {
    try {
      return await _resolveNotificationPrefs?.call(hostId) ??
          const HostNotificationPrefs();
    } on Object {
      return const HostNotificationPrefs();
    }
  }

  Future<String?> _hostLabelFor(int hostId) async {
    final resolve = _resolveHostLabel;
    if (resolve == null) return null;
    try {
      return await resolve(hostId);
    } on Object {
      return null;
    }
  }

  /// A local notification is only ever safe/useful while the app is
  /// backgrounded (so the user wouldn't otherwise see it) and there is a live
  /// SSH path to the host (so the state that triggered it is not already
  /// stale). There is no push path when disconnected, so this coordinator
  /// never attempts to notify in that case.
  bool _canNotify(int hostId) {
    if (_isForeground || _locked) return false;
    return _hasActiveSshSession(hostId);
  }

  AcpNotificationPayload _payload(
    AcpSessionState session,
    AcpNotificationKind kind, {
    ({String sessionName, String windowId})? muxWindow,
  }) => AcpNotificationPayload(
    kind: kind,
    hostId: session.key.hostId,
    providerId: session.key.providerId,
    bridgeId: session.key.bridgeId,
    acpSessionId: session.key.acpSessionId,
    tmuxSessionName: muxWindow?.sessionName,
    tmuxWindowId: muxWindow?.windowId,
  );
}

final class _PendingAcpNotification {
  _PendingAcpNotification({
    required this.key,
    required this.kind,
    this.sessionName,
    this.windowId,
  });

  final AcpSessionKey key;
  final AcpNotificationKind kind;
  final String? sessionName;
  final String? windowId;
  bool invalidated = false;
  Timer? retry;
  bool deferred = false;

  bool stillWaiting(AcpSessionManagerState state) {
    final session = state.byKeyValue(key.value);
    if (session == null) return false;
    // Losing SSH keeps the remote request and its pending count. Keep
    // the reminder until the same session is ready again, unless the user
    // detaches it, the window closes or the app locks.
    final lostConnection =
        session.status == AcpConnectionStatus.detached &&
        session.detachReason == AcpDetachReason.connectionLost;
    if (!session.isLive && !lostConnection) return false;
    return switch (kind) {
      AcpNotificationKind.permission => session.pendingPermissions.isNotEmpty,
      AcpNotificationKind.writeApproval => session.pendingWrites.isNotEmpty,
      AcpNotificationKind.input => session.pendingElicitations.isNotEmpty,
      AcpNotificationKind.completion => false,
    };
  }
}

final class _AcpNotificationSnapshot {
  const _AcpNotificationSnapshot({
    required this.pendingPermissionCount,
    required this.pendingWriteCount,
    required this.pendingElicitationCount,
    required this.promptStatus,
    required this.activeWork,
  });

  factory _AcpNotificationSnapshot.fromSession(AcpSessionState session) =>
      _AcpNotificationSnapshot(
        pendingPermissionCount: session.pendingPermissions.length,
        pendingWriteCount: session.pendingWrites.length,
        pendingElicitationCount: session.pendingElicitations.length,
        promptStatus: session.promptStatus,
        activeWork: session.hasActiveWork,
      );

  final int pendingPermissionCount;
  final int pendingWriteCount;
  final int pendingElicitationCount;
  final AcpPromptStatus promptStatus;
  final bool activeWork;
}

/// Provider for [AcpLifecycleService].
final acpLifecycleServiceProvider = Provider<AcpLifecycleService>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final hostRepository = ref.watch(hostRepositoryProvider);
  final service = AcpLifecycleService(
    sessionManager: ref.watch(acpSessionManagerProvider),
    hasActiveSshSession: (hostId) =>
        sshService.getSessionsForHost(hostId).isNotEmpty,
    notificationService: ref.watch(localNotificationServiceProvider),
    resolveHostLabel: (hostId) async =>
        (await hostRepository.getById(hostId))?.label,
    resolveNotificationPrefs: ref.watch(hostNotificationPrefsReaderProvider),
    resolveMuxWindow: (hostId, bridgeId) =>
        MonkeyMuxService.cachedWindowForAcpBridge(
          sshService
              .getSessionsForHost(hostId)
              .map((session) => session.connectionId),
          bridgeId,
        ),
    windowStates: ref.watch(monkeyMuxSessionWindowStatesProvider),
    clearWindowFocus: (bridge) {
      // A connection on Home has no terminal screen to dismiss its chat.
      for (final session in sshService.getSessionsForHost(bridge.hostId)) {
        if (session.activeNativeAcpSessionKey?.bridge == bridge) {
          ref
              .read(activeSessionsProvider.notifier)
              .updateSessionNativeAcpFocus(session.connectionId, key: null);
        }
      }
    },
  )..start();
  ref.onDispose(() => unawaited(service.dispose()));
  return service;
});

/// Reacts to SSH active-session changes by detaching any ACP session whose
/// host lost its last active SSH session.
///
/// Kept as its own provider (rather than inline in
/// [acpLifecycleServiceProvider]) so tests can construct
/// [AcpLifecycleService] directly without pulling in the full Riverpod
/// SSH-session graph.
final acpSshConnectivityWatcherProvider = Provider<void>((ref) {
  final service = ref.watch(acpLifecycleServiceProvider);
  ref.listen<Map<int, SshConnectionState>>(activeSessionsProvider, (
    previous,
    next,
  ) {
    unawaited(service.handleSshConnectivityChanged());
  });
});

/// Reacts to auth-state transitions into `locked` by detaching every live
/// ACP session locally, and tells the lifecycle when the app unlocks.
///
/// Kept as its own provider for the same reason as
/// [acpSshConnectivityWatcherProvider].
final acpAuthLockWatcherProvider = Provider<void>((ref) {
  final service = ref.watch(acpLifecycleServiceProvider);
  ref.listen<AuthState>(authStateProvider, (previous, next) {
    if (next == AuthState.locked && previous != AuthState.locked) {
      unawaited(service.handleAuthLocked());
    } else if (previous == AuthState.locked && next != AuthState.locked) {
      service.handleAuthUnlocked();
    }
  });
});
