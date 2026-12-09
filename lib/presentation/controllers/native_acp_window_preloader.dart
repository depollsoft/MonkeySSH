/// Attaches a connection's native agent windows in the background.
library;

import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/scheduler.dart';

import '../../domain/models/acp_recent_session.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_device_label.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';

/// Completes once the frame in progress, if any, has been drawn.
typedef NativeAcpFrameWait = Future<void> Function();

Future<void> _endOfFrame() => SchedulerBinding.instance.endOfFrame;

/// How long the preloader waits after a frame before each attach, so the UI
/// handles input between history loads.
///
/// An idle-priority scheduler task is not used: it never runs while an
/// animation ticks, such as an agent's activity indicator, and the scheduler
/// polls the event loop until it can.
const Duration nativeAcpPreloadPause = Duration(milliseconds: 250);

// A navigator row can be a server window or a tracked chat without one.
class _PreloadTarget {
  _PreloadTarget.window(TmuxWindow this.window) : localKey = null;
  _PreloadTarget.local(AcpSessionKey this.localKey) : window = null;

  final TmuxWindow? window;
  final AcpSessionKey? localKey;

  String get bridgeId => localKey?.bridgeId ?? window!.nativeAcpBridgeId!;
  String get providerId => localKey?.providerId ?? window!.nativeAcpProviderId!;
  (String, String, String?) get identity =>
      (bridgeId, providerId, localKey?.acpSessionId);
}

/// Attaches a connection's native agent windows one at a time, so a window
/// shows its conversation as soon as the user selects it.
///
/// Windows attach in order: the current window first, then windows waiting
/// for the user, then the most recently active. Each attach waits for a
/// foreground open to finish and for a quiet moment, and loads its history
/// at a pace that leaves the UI room until the user opens that window (see
/// [AcpSessionManager.reconnectSession]).
///
/// A window whose input another device holds is left to the user. An attach
/// takes a lease that has gone quiet without asking, and this device's
/// heartbeats would then keep it, so that device's chat would turn read-only
/// when it wakes although nobody opened it here. The bridge list can be a
/// little old by the time the attach lands, so a lease that is still fresh
/// is skipped too; this device would only get a read-only view of it.
///
/// A window attaches when this device has no session for it, or when its
/// session was detached because the host's connection ended. One the user
/// detached, or the app lock detached, waits for the user, wherever and
/// whenever that happened. Each window is tried once per preloader and
/// connection. Tracked chats without a server window are also recovered
/// after connection loss, by their own session key.
class NativeAcpWindowPreloader {
  /// Creates a preloader for one terminal screen.
  ///
  /// [canPreload] is checked with the current connection before every
  /// attach; while it is false, nothing starts. [foregroundOpen] returns the
  /// native window open in progress, if any, which every attach waits for.
  NativeAcpWindowPreloader({
    required AcpSessionManager manager,
    required bool Function(int connectionId) canPreload,
    required bool Function() autoApprovePermissions,
    required Future<void>? Function() foregroundOpen,
    NativeAcpFrameWait waitForFrame = _endOfFrame,
    Duration pause = nativeAcpPreloadPause,
    String Function() deviceLabel = currentAcpDeviceLabel,
    DiagnosticsLogger? diagnostics,
  }) : _manager = manager,
       _canPreload = canPreload,
       _autoApprovePermissions = autoApprovePermissions,
       _foregroundOpen = foregroundOpen,
       _waitForFrame = waitForFrame,
       _pause = pause,
       _deviceLabel = deviceLabel,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  final AcpSessionManager _manager;
  final bool Function(int connectionId) _canPreload;
  final bool Function() _autoApprovePermissions;
  final Future<void>? Function() _foregroundOpen;
  final NativeAcpFrameWait _waitForFrame;
  final Duration _pause;
  final String Function() _deviceLabel;
  Timer? _pauseTimer;
  Completer<void>? _pauseDone;
  final DiagnosticsLogger _diagnostics;

  int? _hostId;
  int? _connectionId;
  List<TmuxWindow> _windows = const <TmuxWindow>[];
  String _fallbackWorkingDirectory = '~';

  final _handled = <(String, String, String?)>{};
  // A server window that closes mid-pass isn't a new local-only chat.
  final _listedBridges = <String>{};
  var _generation = 0;
  var _running = false;
  var _disposed = false;

  /// Takes the latest windows of [connectionId] and attaches the native ones
  /// that are not attached yet.
  ///
  /// A new [connectionId] forgets which windows were tried.
  void update({
    required int hostId,
    required int connectionId,
    required List<TmuxWindow> windows,
    required String fallbackWorkingDirectory,
  }) {
    if (_disposed) return;
    if (connectionId != _connectionId || hostId != _hostId) {
      _connectionId = connectionId;
      _hostId = hostId;
      _handled.clear();
      _listedBridges.clear();
      _generation++;
      _running = false;
    }
    _windows = List<TmuxWindow>.unmodifiable(windows);
    _listedBridges.addAll(windows.map((w) => w.nativeAcpBridgeId).nonNulls);
    _fallbackWorkingDirectory = fallbackWorkingDirectory;
    if (_running || _candidates().isEmpty || !_canPreload(connectionId)) {
      return;
    }
    _running = true;
    unawaited(_run(_generation));
  }

  /// Starts again with the latest windows, for example once [canPreload]
  /// may have turned true after the app came back to the foreground.
  void resume() {
    final hostId = _hostId;
    final connectionId = _connectionId;
    if (hostId == null || connectionId == null) return;
    update(
      hostId: hostId,
      connectionId: connectionId,
      windows: _windows,
      fallbackWorkingDirectory: _fallbackWorkingDirectory,
    );
  }

  /// Stops attaching. An attach in flight finishes in the background.
  void dispose() {
    _disposed = true;
    _generation++;
    _endPause();
  }

  bool _isCurrent(int generation) => !_disposed && generation == _generation;

  /// Whether this device has no session for the window, or one the lost
  /// connection detached.
  bool _needsAttach(_PreloadTarget target) {
    final key = target.localKey;
    if (key != null) {
      return !_listedBridges.contains(key.bridgeId) &&
          _lostConnection(_manager.state.byKeyValue(key.value));
    }
    final hostId = _hostId;
    if (hostId == null) return false;
    final tracked = _manager.state.sessions.where(
      (session) =>
          session.key.hostId == hostId &&
          session.key.bridgeId == target.bridgeId &&
          session.key.providerId == target.providerId,
    );
    if (tracked.isEmpty) return true;
    if (tracked.any((session) => session.isLive)) return false;
    return _lostConnection(tracked.first);
  }

  static bool _lostConnection(AcpSessionState? session) =>
      session != null &&
      session.status == AcpConnectionStatus.detached &&
      session.remoteWriter == null &&
      session.detachReason == AcpDetachReason.connectionLost;

  /// Native windows not tried yet that need an attach.
  List<_PreloadTarget> _candidates() {
    final candidates = <_PreloadTarget>[];
    for (final window in _windows) {
      if (!window.isNativeAcp) continue;
      final target = _PreloadTarget.window(window);
      if (!_handled.contains(target.identity) && _needsAttach(target)) {
        candidates.add(target);
      }
    }
    for (final session in _manager.state.sessions) {
      final key = session.key;
      if (key.hostId != _hostId ||
          key.acpSessionId.isEmpty ||
          _listedBridges.contains(key.bridgeId) ||
          !_lostConnection(session)) {
        continue;
      }
      final target = _PreloadTarget.local(key);
      if (!_handled.contains(target.identity)) candidates.add(target);
    }
    return candidates;
  }

  Future<void> _run(int generation) async {
    try {
      while (_isCurrent(generation) && _candidates().isNotEmpty) {
        await _settleForeground();
        await _waitForFrame();
        if (!_isCurrent(generation)) return;
        await _pauseBriefly();
        if (!_isCurrent(generation)) return;
        // A foreground open may have started during the pause.
        await _settleForeground();
        if (!_isCurrent(generation) || !_canPreload(_connectionId!)) return;
        if (!await _attachNext(generation)) return;
      }
    } finally {
      if (generation == _generation) _running = false;
    }
  }

  Future<void> _pauseBriefly() {
    _endPause();
    final done = _pauseDone = Completer<void>();
    _pauseTimer = Timer(_pause, _endPause);
    return done.future;
  }

  void _endPause() {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    final done = _pauseDone;
    _pauseDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> _settleForeground() async {
    while (true) {
      final opening = _foregroundOpen();
      if (opening == null) return;
      try {
        await opening;
      } on Object {
        // The foreground open reports its own failure.
      }
      if (identical(opening, _foregroundOpen())) return;
    }
  }

  /// Attaches the most urgent window left. Returns false to stop for now.
  Future<bool> _attachNext(int generation) async {
    final hostId = _hostId!;
    final candidates = _candidates();
    if (candidates.isEmpty) return false;

    final List<MonkeyMuxAcpBridgeMetadata> bridges;
    try {
      bridges = await _manager.listRemoteBridges(hostId);
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.window',
        'preload_list_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return false;
    }
    if (!_isCurrent(generation)) return false;
    final bridgeById = {for (final bridge in bridges) bridge.id: bridge};

    final targets = <(_PreloadTarget, MonkeyMuxAcpBridgeMetadata)>[];
    // Only windows that existed when the list was asked for can be judged
    // by it; one that appeared since is looked at next time.
    for (final target in candidates) {
      final bridge = bridgeById[target.bridgeId];
      if (bridge == null || !_canResume(bridge)) {
        // A gone bridge needs the user: reopening it starts a new process.
        _handled.add(target.identity);
        _logSkipped(hostId, bridge == null ? 'bridge_missing' : 'bridge_ended');
      } else if (_heldByAnotherDevice(bridge)) {
        _handled.add(target.identity);
        _logSkipped(hostId, 'held_elsewhere');
      } else {
        targets.add((target, bridge));
      }
    }
    if (targets.isEmpty) return true;
    targets.sort(_byPriority);
    final (target, bridge) = targets.first;
    final identity = target.identity;
    final (bridgeId, providerId, localSessionId) = identity;
    final localKey = target.localKey;
    final tracked = localKey == null
        ? _manager.state.sessions.firstWhereOrNull(
            (session) =>
                session.key.hostId == hostId &&
                session.key.bridgeId == bridgeId &&
                session.key.providerId == providerId,
          )
        : _manager.state.byKeyValue(localKey.value);
    final bridgeSessionId = bridge.sessionId?.trim();
    AcpRecentSessionRef? recent;
    if (localKey == null &&
        (bridgeSessionId?.isEmpty ?? true) &&
        tracked == null) {
      try {
        recent = (await _manager.loadRecentSessions()).firstWhereOrNull(
          (candidate) =>
              candidate.hostId == hostId &&
              candidate.bridgeId == bridgeId &&
              candidate.providerId == providerId,
        );
      } on Object catch (error) {
        // Without its session id the window is left for the user to open.
        _diagnostics.debug(
          'acp.window',
          'preload_recents_failed',
          fields: {'hostId': hostId, 'errorType': error.runtimeType},
        );
      }
      if (!_isCurrent(generation)) return false;
    }
    final acpSessionId =
        localSessionId ??
        ((bridgeSessionId?.isNotEmpty ?? false)
            ? bridgeSessionId!
            : tracked?.key.acpSessionId ?? recent?.acpSessionId);
    // The app may have locked or gone to the background during the lookups,
    // and the user may have opened or detached this window meanwhile.
    final connectionId = _connectionId!;
    if (!_canPreload(connectionId)) {
      _logSkipped(hostId, 'paused');
      return false;
    }
    if (!_needsAttach(target)) {
      _handled.add(identity);
      _logSkipped(hostId, 'attached');
      return true;
    }
    _handled.add(identity);
    if (acpSessionId == null || acpSessionId.isEmpty) {
      _logSkipped(hostId, 'no_session');
      return true;
    }
    // An attach the user watched fail shows its error and Retry in the chat;
    // trying again is theirs.
    final key = AcpSessionKey.of(
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    );
    if (_manager.setupFailure(key) != null) {
      _logSkipped(hostId, 'setup_failed');
      return true;
    }

    final cwd =
        _firstNonEmpty([
          if (localKey == null) ...[
            bridge.cwd,
            tracked?.cwd,
          ] else ...[
            tracked?.cwd,
            bridge.cwd,
          ],
          recent?.cwd,
          target.window?.currentPath,
        ]) ??
        _fallbackWorkingDirectory;
    final AcpSessionLaunchResult result;
    try {
      result = await _manager.reconnectSession(
        hostId: hostId,
        providerId: providerId,
        bridgeId: bridgeId,
        acpSessionId: acpSessionId,
        cwd: cwd,
        autoApprovePermissions: _autoApprovePermissions(),
        selectOnSuccess: false,
        knownRemoteBridge: bridge,
        // Asked again just before attaching: the app can lock or go to the
        // background, or the window close, while the manager looks the
        // bridge up.
        stillWanted: () =>
            _isCurrent(generation) &&
            _canPreload(connectionId) &&
            (localKey != null
                ? _needsAttach(target)
                : _windows.any(
                    (listed) =>
                        listed.nativeAcpBridgeId == bridgeId &&
                        listed.nativeAcpProviderId == providerId,
                  )),
      );
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.window',
        'preload_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return true;
    }
    switch (result) {
      case AcpSessionLaunchStarted():
        _diagnostics.debug(
          'acp.window',
          'preload_ready',
          fields: {'hostId': hostId},
        );
      case AcpSessionLaunchFailed(error: acpBackgroundReconnectDeferred):
        // Not wanted when its turn came. Try again when it is; a detach or
        // an app lock cancels the attach instead, and is not undone.
        if (_isCurrent(generation)) _handled.remove(identity);
        _diagnostics.debug(
          'acp.window',
          'preload_deferred',
          fields: {'hostId': hostId},
        );
      case AcpSessionLaunchFailed(:final error):
        _diagnostics.debug(
          'acp.window',
          'preload_failed',
          fields: {'hostId': hostId, 'errorKind': error.kind.name},
        );
      case AcpSessionLaunchBlocked():
        // No room for another live chat. Stop, and try this window again
        // when the next window list arrives.
        if (_isCurrent(generation)) _handled.remove(identity);
        _logSkipped(hostId, 'no_room');
        return false;
    }
    return true;
  }

  int _byPriority(
    (_PreloadTarget, MonkeyMuxAcpBridgeMetadata) a,
    (_PreloadTarget, MonkeyMuxAcpBridgeMetadata) b,
  ) {
    final (targetA, bridgeA) = a;
    final (targetB, bridgeB) = b;
    final activeA = targetA.window?.isActive ?? false;
    final activeB = targetB.window?.isActive ?? false;
    if (activeA != activeB) return activeA ? -1 : 1;
    final waitingA = bridgeA.pendingRequestCount > 0;
    final waitingB = bridgeB.pendingRequestCount > 0;
    if (waitingA != waitingB) return waitingA ? -1 : 1;
    final recency = bridgeB.lastActivity.compareTo(bridgeA.lastActivity);
    if (recency != 0) return recency;
    final indexA = targetA.window?.index;
    final indexB = targetB.window?.index;
    if (indexA == null && indexB == null) {
      return targetA.localKey!.value.compareTo(targetB.localKey!.value);
    }
    if (indexA == null) return 1;
    if (indexB == null) return -1;
    return indexA.compareTo(indexB);
  }

  /// Whether a client other than this device holds the input. A lease of
  /// this device's own earlier connection is taken back. Device labels are
  /// coarse, so one of two devices of the same kind can pass for the other.
  /// Records why a window was left unattached. The reason is one of this
  /// file's own labels, never anything from the host.
  void _logSkipped(int hostId, String reason) => _diagnostics.debug(
    'acp.window',
    'preload_skipped',
    fields: {'hostId': hostId, 'reason': reason},
  );

  bool _heldByAnotherDevice(MonkeyMuxAcpBridgeMetadata bridge) {
    final writer = bridge.writer;
    // A device that shares the chat is joined, not displaced.
    return writer != null && !writer.shared && writer.label != _deviceLabel();
  }

  static bool _canResume(MonkeyMuxAcpBridgeMetadata bridge) =>
      switch (bridge.state) {
        MonkeyMuxAcpProviderState.exited ||
        MonkeyMuxAcpProviderState.stopped ||
        MonkeyMuxAcpProviderState.protocolError => false,
        MonkeyMuxAcpProviderState.starting ||
        MonkeyMuxAcpProviderState.running ||
        MonkeyMuxAcpProviderState.unknown => true,
      };

  static String? _firstNonEmpty(Iterable<String?> values) {
    for (final value in values) {
      final trimmed = value?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }
}
