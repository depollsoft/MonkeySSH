import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../data/repositories/host_repository.dart';
import '../models/acp_protocol.dart';
import '../models/acp_provider.dart';
import '../models/acp_session_activity.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_session_state.dart';
import '../models/host_notifications.dart';
import 'acp_notification_actions.dart';
import 'acp_notification_buttons.dart';
import 'acp_session_manager.dart';
import 'agent_notification_privacy.dart';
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
/// Local notifications are best-effort while this process is running in
/// the background. Push events lack a live request identity and only open
/// the target chat or window.
class AcpLifecycleService {
  /// Creates an ACP lifecycle coordinator.
  AcpLifecycleService({
    required AcpSessionManager sessionManager,
    required bool Function(int hostId) hasActiveSshSession,
    required LocalNotificationService notificationService,
    Future<AgentAlertOptions> Function()? readOptions,
    int Function()? privacyRevision,
    AgentAlertPreferences? privacy,
    Future<HostNotificationPrefs?> Function(int hostId)? strictPreferences,
    Future<bool> Function()? isAuthEnabled,
    bool Function()? isAuthUnconfigured,
    Future<String?> Function(int hostId)? resolveHostLabel,
    Future<HostNotificationPrefs> Function(int hostId)?
    resolveNotificationPrefs,
    AcpNotificationWindow? Function(int hostId, String bridgeId)?
    resolveMuxWindow,
    Stream<MonkeyMuxSessionWindowState>? windowStates,
    DiagnosticsLogger? diagnostics,
  }) : _sessionManager = sessionManager,
       _hasActiveSshSession = hasActiveSshSession,
       _notificationService = notificationService,
       _readOptions = readOptions,
       _privacyRevision = privacyRevision,
       _privacy = privacy,
       _strictPreferences = strictPreferences,
       _isAuthEnabled = isAuthEnabled,
       _isAuthUnconfigured = isAuthUnconfigured,
       _resolveHostLabel = resolveHostLabel,
       _resolveNotificationPrefs = resolveNotificationPrefs,
       _resolveMuxWindow = resolveMuxWindow,
       _windowStates = windowStates,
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
  final AcpNotificationWindow? Function(int hostId, String bridgeId)?
  _resolveMuxWindow;
  final Stream<MonkeyMuxSessionWindowState>? _windowStates;
  final LocalNotificationService _notificationService;

  final DiagnosticsLogger _diagnostics;
  final Future<AgentAlertOptions> Function()? _readOptions;
  final int Function()? _privacyRevision;
  final Future<HostNotificationPrefs?> Function(int)? _strictPreferences;
  final AgentAlertPreferences? _privacy;
  int _revision(int id) =>
      _privacy?.revisionFor(id) ?? _privacyRevision?.call() ?? 0;
  final Future<bool> Function()? _isAuthEnabled;
  final bool Function()? _isAuthUnconfigured;
  final _decisions = <String, AcpNotificationDecision>{};

  /// Resolve a tap to the exact card, even among multiple pending requests.
  /// After process death only the stable session/window route survives.
  String? takeNotificationCard(AcpSessionKey key, String reference) {
    final decision = _decisions[reference];
    if (decision == null ||
        decision.key != key ||
        _notificationService.isAcpRequestResolved(decision.payload)) {
      return null;
    }
    return decision.takeCard();
  }

  Future<bool> _canAnswer() async {
    try {
      return _isAuthUnconfigured?.call() == true &&
          await _isAuthEnabled?.call() == false &&
          _isAuthUnconfigured?.call() == true;
    } on Object {
      return false;
    }
  }

  /// Host preferences are freshly read for every release of question text or
  /// answer. Best-effort cached preferences only control private notices.
  Future<AgentAlertOptions> _consent(int hostId) async {
    const off = AgentAlertOptions();
    try {
      final revision = _revision(hostId);
      final options =
          await (_privacy?.read(hostId) ?? _readOptions?.call()) ?? off;
      if (!options.previews || !await _canAnswer()) return off;
      final prefs = await _strictPreferences?.call(hostId);
      return prefs?.agentAttention == true &&
              !_disposed &&
              revision == _revision(hostId) &&
              _isAuthUnconfigured?.call() == true
          ? options
          : off;
    } on Object {
      return off;
    }
  }

  /// Revoke visible previews and pending callbacks when policy changes.
  void privacyChanged([AgentAlertOptions? next]) {
    for (final decision in _decisions.values) {
      if (next?.forHost(decision.payload.hostId).encoded !=
          decision.options.encoded) {
        _requireReview(decision);
      }
    }
  }

  // Even a complete question may belong to one of several chats with
  // the same safe label. Never use a host or chat title to disambiguate.
  static bool _distinguishable(
    AcpSessionManagerState state,
    AcpNotificationDecision decision,
  ) {
    final session = state.byKeyValue(decision.key.value);
    if (session == null) return false;
    final label = acpSafeAgentDisplayLabel(session);
    if (state.sessions.any(
      (other) =>
          other.key != session.key &&
          other.isOpenMuxWindow &&
          acpSafeAgentDisplayLabel(other) == label,
    )) {
      return false;
    }
    final requestKey = decision.requestKey;
    if (decision.payload.kind == AcpNotificationKind.input) {
      return session.pendingElicitations.singleOrNull?.requestKey == requestKey;
    }
    final permission = session.pendingPermissions
        .where((p) => p.requestKey == requestKey)
        .firstOrNull;
    return permission != null &&
        !session.pendingPermissions.any(
          (p) =>
              p.requestKey != requestKey && p.toolKind == permission.toolKind,
        );
  }

  Future<bool> _answer(
    AcpNotificationPayload payload,
    AcpNotificationAction action,
    String? input,
  ) async {
    final reference = payload.requestRef;
    if (reference == null) return false;
    if (_notificationService.isAcpRequestResolved(payload)) return true;
    final decision = _decisions[reference];
    if (decision == null || decision.payload != payload) return false;
    try {
      if (!decision.isActionable ||
          action != AcpNotificationAction.reply ||
          !decision.options.quickReply ||
          decision.revision != _revision(payload.hostId) ||
          !await _notificationService.isDeviceUnlocked(reference) ||
          (await _consent(payload.hostId)).encoded !=
              decision.options.encoded ||
          !await _notificationService.isDeviceUnlocked(reference) ||
          decision.revision != _revision(payload.hostId) ||
          _disposed ||
          _isAuthUnconfigured?.call() != true ||
          !_hasActiveSshSession(payload.hostId)) {
        decision.disarm();
        return false;
      }
      if (_notificationService.isAcpRequestResolved(payload)) return true;
      if (!identical(_decisions[reference], decision)) return false;
      if (!_distinguishable(_sessionManager.state, decision)) {
        decision.disarm();
        return false;
      }
      // A gateway edit may still be discovering which hosts use it. Do
      // not await anything between this guard and the live write.
      if (_privacy?.blocksReply(payload.hostId, decision.window?.route) ==
          true) {
        decision.disarm();
        return false;
      }
      return decision.answer(_sessionManager, action, input);
    } on Object {
      // Never retry a response after an ambiguous write or log user input.
      decision.disarm();
      return false;
    }
  }

  StreamSubscription<AcpSessionManagerState>? _stateSubscription;
  StreamSubscription<MonkeyMuxSessionWindowState>? _windowStateSubscription;
  final List<_PendingAcpNotification> _pendingNotifications =
      <_PendingAcpNotification>[];
  bool _isForeground = true;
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
    _notificationService.onAcpAction = _answer;
    _stateSubscription = _sessionManager.states.listen(_onManagerStateChanged);
    _windowStateSubscription = _windowStates?.listen(_onWindowStateChanged);
  }

  /// Releases this coordinator's state subscription.
  ///
  /// Never touches remote bridges or healthy local attachments.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_notificationService.onAcpAction == _answer) {
      _notificationService.onAcpAction = null;
    }
    _decisions.clear();
    await _stateSubscription?.cancel();
    _stateSubscription = null;
    await _windowStateSubscription?.cancel();
    _windowStateSubscription = null;
    _pendingNotifications.clear();
  }

  void _requireReview(AcpNotificationDecision decision) {
    if (decision.disarm()) {
      unawaited(_notificationService.requireAcpReview(decision.payload));
    }
  }

  void _onWindowStateChanged(MonkeyMuxSessionWindowState state) {
    bool closes(int hostId, String bridgeId, AcpNotificationWindow? window) =>
        hostId == state.hostId &&
        state.matchesRoute(window?.route) &&
        (state.closedBridgeIds.contains(bridgeId) ||
            (window != null &&
                window.sessionName == state.sessionName &&
                state.isWindowClosed(window.windowId)));

    for (final decision in _decisions.values) {
      final payload = decision.payload;
      if (closes(payload.hostId, payload.bridgeId, decision.window)) {
        decision.disarm();
        unawaited(_notificationService.retireAcpRequest(payload));
      }
    }
    for (final pending in _pendingNotifications) {
      if (closes(pending.hostId, pending.bridgeId, pending.window)) {
        pending.invalidated = true;
      }
    }
  }

  /// Lets a notification-center sweep use the same local owner check. A cold
  /// launch has no in-memory owner and keeps the legacy cleanup behavior.
  NotificationRoute? routeForRequest(String reference) {
    final decision = _decisions[reference];
    if (decision != null) return decision.window?.route;
    for (final pending in _pendingNotifications) {
      if (pending.reference == reference) return pending.window?.route;
    }
    return null;
  }

  /// Call when the app returns to the foreground. Healthy attachments remain
  /// live across ordinary app backgrounding, so this never performs a bulk
  /// reconnect sweep, but any session currently waiting in reconnect backoff is
  /// nudged to retry right away.
  Future<void> handleForeground() async {
    _isForeground = true;
    unawaited(_notificationService.checkForAcpActivityTap());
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
    _isForeground = false;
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
    for (final decision in _decisions.values) {
      _requireReview(decision);
    }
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
  void handleAuthUnlocked() => _sessionManager.setAppLocked(locked: false);

  /// Call whenever the set of currently connected SSH hosts may have
  /// changed (for example after [SshService] active-session changes).
  ///
  /// Detaches every live ACP session whose host no longer has an active SSH
  /// session, isolating each host's cleanup from every other host's.
  Future<void> handleSshConnectivityChanged() async {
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

  void _onManagerStateChanged(AcpSessionManagerState state) {
    _decisions.removeWhere((_, decision) {
      final session = state.byKeyValue(decision.key.value);
      if (session == null) {
        _requireReview(decision);
        return true;
      }
      final pending = _containsRequest(session, decision.requestKey);
      if (!session.attached || session.status != AcpConnectionStatus.ready) {
        _requireReview(decision);
      } else if (!pending &&
          _sessionManager.notificationDecisionEnded(
            decision.key,
            decision.requestKey,
          )) {
        unawaited(_notificationService.retireAcpRequest(decision.payload));
      } else if (!pending ||
          (decision.isActionable && !_distinguishable(state, decision))) {
        _requireReview(decision);
      }
      return !pending;
    });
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

  static bool _containsRequest(AcpSessionState session, String key) =>
      session.pendingPermissions.any((p) => p.requestKey == key) ||
      session.pendingWrites.any((w) => w.requestKey == key) ||
      session.pendingElicitations.any((e) => e.requestKey == key);

  void _maybeNotifyNewPermission(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final permission = session.pendingPermissions.lastOrNull;
    if (permission == null ||
        previous?.permissionKey == permission.requestKey) {
      return;
    }
    final kind = acpNotificationToolLabel(permission.toolKind);
    if (!_canNotify(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.permission,
        title: '${acpSafeAgentDisplayLabel(session)} needs your permission',
        body: kind ?? 'Open the app to review and respond.',
        requestKey: permission.requestKey,
        cardKey: 'session:${permission.sessionId}:${permission.requestKey}',
      ),
    );
  }

  void _maybeNotifyNewWrite(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final write = session.pendingWrites.lastOrNull;
    if (write == null || write.requestKey == previous?.writeKey) return;
    if (!_canNotify(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.writeApproval,
        requestKey: write.requestKey,
        cardKey: 'write:${write.sessionId}:${write.requestKey}',
        title: '${acpSafeAgentDisplayLabel(session)} needs write approval',
        body: 'Open the app to review and respond.',
      ),
    );
  }

  void _maybeNotifyNewElicitation(
    AcpSessionState session,
    _AcpNotificationSnapshot? previous,
  ) {
    final question = session.pendingElicitations.lastOrNull;
    if (question == null || previous?.questionKey == question.requestKey) {
      return;
    }
    if (!_canNotify(session.key.hostId)) return;
    unawaited(
      _notify(
        session,
        AcpNotificationKind.input,
        title: '${acpSafeAgentDisplayLabel(session)} needs your input',
        requestKey: question.requestKey,
        cardKey: 'elicitation:${question.requestKey}',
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
  /// Request alerts omit this subtitle. Recheck [_canNotify] after the
  /// async lookups. The app may have returned to the foreground, the host's SSH
  /// path may have dropped, or this service may have been disposed while
  /// the lookup was pending, and a notification for stale state must not
  /// be shown.
  Future<void> _notify(
    AcpSessionState session,
    AcpNotificationKind kind, {
    required String title,
    required String body,
    String? requestKey,
    String? cardKey,
  }) async {
    // Capture the MonkeyMux window association before async lookups so a
    // window close during the await invalidates this notification instead of
    // posting a stale notification without window identity.
    final muxWindow = _resolveMuxWindow?.call(
      session.key.hostId,
      session.key.bridgeId,
    );
    final pending = _PendingAcpNotification(
      hostId: session.key.hostId,
      bridgeId: session.key.bridgeId,
      window: muxWindow,
    );
    _pendingNotifications.add(pending);
    try {
      // A request notification never shows a host or an agent-supplied
      // session title. The title may itself contain the command or question.
      final hostLabel = kind == AcpNotificationKind.completion
          ? await _hostLabelFor(session.key.hostId)
          : null;
      if (!await _hostAllows(session.key.hostId, kind)) return;
      final revision = _revision(session.key.hostId);
      final options = kind == AcpNotificationKind.input
          ? await _consent(session.key.hostId)
          : const AgentAlertOptions();
      if (_disposed || pending.invalidated || !_canNotify(session.key.hostId)) {
        return;
      }
      final payload = _payload(
        session,
        kind,
        muxWindow: muxWindow,
        requestRef: requestKey == null ? null : const Uuid().v4(),
        requestSequence: requestKey == null
            ? null
            : _sessionManager.notificationSequence(session.key, requestKey),
      );
      pending.reference = payload.requestRef;
      final id = acpNotificationIdFor(payload);
      AcpNotificationDecision? decision;
      if (requestKey != null && cardKey != null) {
        final current = _sessionManager.state.byKeyValue(session.key.value);
        if (current == null ||
            switch (kind) {
                  AcpNotificationKind.permission =>
                    current.pendingPermissions.lastOrNull?.requestKey,
                  AcpNotificationKind.writeApproval =>
                    current.pendingWrites.lastOrNull?.requestKey,
                  _ => current.pendingElicitations.lastOrNull?.requestKey,
                } !=
                requestKey) {
          return;
        }
        decision = AcpNotificationDecision(
          payload: payload,
          window: muxWindow,
          key: session.key,
          requestKey: requestKey,
          cardKey: cardKey,
          options: options,
          revision: revision,
          pending: options.previews
              ? _sessionManager.liveNotificationRequest(session.key, requestKey)
              : null,
        );
      }
      var buttons = decision?.buttons;
      if (decision != null &&
          !_distinguishable(_sessionManager.state, decision)) {
        decision.disarm();
        buttons = AcpNotificationButtons.review;
      }
      final question = decision?.preview(_sessionManager);
      if (question == null && buttons != null) {
        buttons = AcpNotificationButtons.review;
      }
      final shown = await _notificationService.showAcpNotification(
        notificationId: id,
        buttons: buttons,
        title: title,
        subtitle: kind != AcpNotificationKind.completion
            ? null
            : buildNotificationSubtitle(<String?>[
                hostLabel,
                session.title,
              ], title: title),
        body: body,
        preview: question,
        canPreview: question == null || decision == null
            ? null
            : () async =>
                  (await _consent(session.key.hostId)).encoded ==
                      options.encoded &&
                  revision == _revision(session.key.hostId) &&
                  !pending.invalidated &&
                  _canNotify(session.key.hostId) &&
                  _distinguishable(_sessionManager.state, decision!) &&
                  decision.preview(_sessionManager) == question,
        payload: payload,
      );
      if (!shown || decision == null || _disposed) return;
      // Retire the previous buttons only after a successful replacement.
      // An Open tap in flight can still focus its original pending card.
      _decisions.removeWhere((_, previous) {
        if (acpNotificationIdFor(previous.payload) != id) return false;
        previous.disarm();
        return previous.requestKey == requestKey;
      });
      final current = _sessionManager.state.byKeyValue(session.key.value);
      if (pending.invalidated) {
        await _notificationService.retireAcpRequest(payload);
        return;
      }
      if (current == null || !_containsRequest(current, decision.requestKey)) {
        if (_sessionManager.notificationDecisionEnded(
          session.key,
          decision.requestKey,
        )) {
          await _notificationService.retireAcpRequest(payload);
        } else {
          _requireReview(decision);
        }
        return;
      }
      if (!current.attached ||
          current.status != AcpConnectionStatus.ready ||
          !_canNotify(session.key.hostId) ||
          revision != _revision(session.key.hostId) ||
          _isAuthUnconfigured?.call() != true ||
          !_distinguishable(_sessionManager.state, decision)) {
        _requireReview(decision);
      }
      _decisions[payload.requestRef!] = decision;
    } finally {
      _pendingNotifications.remove(pending);
    }
  }

  /// Whether the host's notification preferences allow [kind]: completion
  /// is "agent finished", everything else is "agent needs you".
  Future<bool> _hostAllows(
    int hostId,
    AcpNotificationKind kind, {
    bool onError = true,
  }) async {
    final resolve = _resolveNotificationPrefs;
    if (resolve == null) return true;
    final HostNotificationPrefs prefs;
    try {
      prefs = await resolve(hostId);
    } on Object {
      return onError;
    }
    return prefs.allows(switch (kind) {
      AcpNotificationKind.completion => HostNotificationKind.agentFinished,
      AcpNotificationKind.permission ||
      AcpNotificationKind.writeApproval ||
      AcpNotificationKind.input => HostNotificationKind.agentAttention,
    });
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
  /// stale). Push delivery when disconnected is independent.
  bool _canNotify(int hostId) {
    if (_isForeground) return false;
    return _hasActiveSshSession(hostId);
  }

  AcpNotificationPayload _payload(
    AcpSessionState session,
    AcpNotificationKind kind, {
    AcpNotificationWindow? muxWindow,
    String? requestRef,
    int? requestSequence,
  }) => AcpNotificationPayload(
    kind: kind,
    requestRef: requestRef,
    requestSequence: requestSequence,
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
    required this.hostId,
    required this.bridgeId,
    this.window,
  });

  final int hostId;
  final String bridgeId;
  final AcpNotificationWindow? window;
  String? reference;
  bool invalidated = false;
}

final class _AcpNotificationSnapshot {
  const _AcpNotificationSnapshot({
    required this.permissionKey,
    required this.questionKey,
    required this.writeKey,
    required this.promptStatus,
    required this.activeWork,
  });

  factory _AcpNotificationSnapshot.fromSession(AcpSessionState session) =>
      _AcpNotificationSnapshot(
        permissionKey: session.pendingPermissions.lastOrNull?.requestKey,
        questionKey: session.pendingElicitations.lastOrNull?.requestKey,
        writeKey: session.pendingWrites.lastOrNull?.requestKey,
        promptStatus: session.promptStatus,
        activeWork: session.hasActiveWork,
      );

  // When the top request goes away, notify for the next one still waiting.
  final String? permissionKey;
  final String? questionKey;
  final String? writeKey;
  final AcpPromptStatus promptStatus;
  final bool activeWork;
}

/// Provider for [AcpLifecycleService].
final acpLifecycleServiceProvider = Provider<AcpLifecycleService>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final hostRepository = ref.watch(hostRepositoryProvider);
  final privacy = ref.watch(agentAlertOptionsProvider.notifier);
  final service = AcpLifecycleService(
    privacy: privacy,
    strictPreferences: hostRepository.getNotificationPrefs,
    sessionManager: ref.watch(acpSessionManagerProvider),
    isAuthEnabled: ref.watch(authServiceProvider).isAuthEnabled,
    isAuthUnconfigured: () =>
        ref.read(authStateProvider) == AuthState.notConfigured &&
        !ref.read(authServiceProvider).configuringPin,
    hasActiveSshSession: (hostId) =>
        sshService.getSessionsForHost(hostId).isNotEmpty,
    notificationService: ref.watch(localNotificationServiceProvider),
    resolveHostLabel: (hostId) async =>
        (await hostRepository.getById(hostId))?.label,
    resolveNotificationPrefs: ref.watch(hostNotificationPrefsReaderProvider),
    resolveMuxWindow: (hostId, bridgeId) {
      AcpNotificationWindow? owner;
      for (final session in sshService.getSessionsForHost(hostId)) {
        final window = MonkeyMuxService.cachedWindowForAcpBridge([
          session.connectionId,
        ], bridgeId);
        if (window == null) continue;
        final candidate = (
          sessionName: window.sessionName,
          windowId: window.windowId,
          route: session.config.notificationRoute,
        );
        // Never pick an arbitrary route for a duplicated bridge.
        if (owner != null && owner != candidate) return null;
        owner = candidate;
      }
      return owner;
    },
    windowStates: MonkeyMuxService.sessionWindowStates,
  )..start();
  ref
    ..listen(agentAlertOptionsProvider, (previous, next) {
      if (!next.previews || previous?.encoded != next.encoded) {
        service.privacyChanged(next);
      }
    })
    ..onDispose(() => unawaited(service.dispose()));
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
