/// Attaches a connection's native agent windows in the background.
library;

import 'dart:async';
import 'dart:math' as math;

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
///
/// Not used when several windows attach at once: their histories already load
/// at a pace that leaves the UI room.
const Duration nativeAcpPreloadPause = Duration(milliseconds: 250);

/// How many windows attach at once when their chats share the workspace
/// control connection.
const int nativeAcpConcurrentAttaches = 4;

/// How long windows that attach at once wait for a chat the user is opening.
///
/// They share its connection, and on a slow one their histories would make the
/// user wait several times as long. The limit is for a chat that does not open:
/// its agent hangs, or the user has to sign in first.
const Duration nativeAcpForegroundHeadStart = Duration(seconds: 30);

/// How long one bridge list serves the attaches of a pass.
const Duration _bridgeListLifetime = Duration(seconds: 3);

/// Backoff delays before rechecking a live native window whose bridge has not
/// reported an ACP session id yet (for example while `initialize` and
/// `session/new` are still finishing on a newly created window).
const List<Duration> nativeAcpUnidentifiedRetryDelays = <Duration>[
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 15),
];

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

/// The host's bridges, as one list request reported them.
class _BridgeListing {
  _BridgeListing(this.takenAt, this.judges, this.byId);

  final DateTime takenAt;

  /// The windows this list can tell about: the ones known when it was asked
  /// for, less those whose bridge has to be looked at again.
  final Set<(String, String, String?)> judges;
  final Map<String, MonkeyMuxAcpBridgeMetadata> byId;
}

/// What came of looking for the next window: whether to look for more, and
/// the attach to run, which returns the same.
typedef _NextAttach = ({bool goOn, Future<bool> Function()? attach});

/// Attaches a connection's native agent windows, so a window shows its
/// conversation as soon as the user selects it.
///
/// Windows attach in order: the current window first, then windows waiting
/// for the user, then the most recently active. Each loads its history at a
/// pace that leaves the UI room until the user opens that window (see
/// [AcpSessionManager.reconnectSession]).
///
/// Several attach at once when the host relays their chats over the
/// connection the workspace already has. On other hosts every attach needs an
/// SSH channel of its own, and those are few, so windows attach one at a time,
/// each after a foreground open has finished and at a quiet moment.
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
  /// native window open in progress, if any, and [foregroundBridgeId] the
  /// bridge it opens: a lone attach waits for it to finish, and attaches that
  /// run together wait for up to [foregroundHeadStart] and leave that window
  /// to it. [concurrentAttaches] says how many may run at once on a connection.
  NativeAcpWindowPreloader({
    required AcpSessionManager manager,
    required bool Function(int connectionId) canPreload,
    required bool Function() autoApprovePermissions,
    required Future<void>? Function() foregroundOpen,
    String? Function()? foregroundBridgeId,
    int Function(int connectionId)? concurrentAttaches,
    NativeAcpFrameWait waitForFrame = _endOfFrame,
    Duration pause = nativeAcpPreloadPause,
    Duration foregroundHeadStart = nativeAcpForegroundHeadStart,
    List<Duration> unidentifiedRetryDelays = nativeAcpUnidentifiedRetryDelays,
    DateTime Function() clock = DateTime.now,
    String Function() deviceLabel = currentAcpDeviceLabel,
    DiagnosticsLogger? diagnostics,
  }) : _manager = manager,
       _canPreload = canPreload,
       _autoApprovePermissions = autoApprovePermissions,
       _foregroundOpen = foregroundOpen,
       _foregroundBridgeId = foregroundBridgeId,
       _concurrentAttaches = concurrentAttaches,
       _waitForFrame = waitForFrame,
       _pause = pause,
       _foregroundHeadStart = foregroundHeadStart,
       _unidentifiedRetryDelays = List<Duration>.unmodifiable(
         unidentifiedRetryDelays,
       ),
       _clock = clock,
       _deviceLabel = deviceLabel,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  final AcpSessionManager _manager;
  final bool Function(int connectionId) _canPreload;
  final bool Function() _autoApprovePermissions;
  final Future<void>? Function() _foregroundOpen;
  final String? Function()? _foregroundBridgeId;
  final int Function(int connectionId)? _concurrentAttaches;
  final NativeAcpFrameWait _waitForFrame;
  final Duration _pause;
  final Duration _foregroundHeadStart;
  final List<Duration> _unidentifiedRetryDelays;
  final DateTime Function() _clock;
  final String Function() _deviceLabel;
  Timer? _pauseTimer;
  Completer<void>? _pauseDone;
  Completer<void>? _woken;
  Timer? _retryTimer;
  final DiagnosticsLogger _diagnostics;

  int? _hostId;
  int? _connectionId;
  List<TmuxWindow> _windows = const <TmuxWindow>[];
  String _fallbackWorkingDirectory = '~';

  final _handled = <(String, String, String?)>{};
  // A server window that closes mid-pass isn't a new local-only chat.
  final _listedBridges = <String>{};
  final _unidentifiedAttempts = <(String, String, String?), int>{};
  final _retryAfter = <(String, String, String?), DateTime>{};
  // Windows whose bridge had no session id yet when first checked. A later
  // window update that brings a session id or title wakes them immediately,
  // even after timer retries are exhausted.
  final _awaitingSession = <(String, String, String?)>{};
  final _observedWindowSignifiers = <(String, String), (String?, String?)>{};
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
      _unidentifiedAttempts.clear();
      _retryAfter.clear();
      _awaitingSession.clear();
      _observedWindowSignifiers.clear();
      _cancelRetryTimer();
      _generation++;
      _running = false;
    }
    _windows = List<TmuxWindow>.unmodifiable(windows);
    _listedBridges.addAll(windows.map((w) => w.nativeAcpBridgeId).nonNulls);
    _fallbackWorkingDirectory = fallbackWorkingDirectory;
    final presentIdentities = <(String, String, String?)>{};
    for (final window in windows) {
      if (!window.isNativeAcp) continue;
      final bridgeId = window.nativeAcpBridgeId!;
      final providerId = window.nativeAcpProviderId!;
      final windowKey = (bridgeId, providerId);
      final identity = (bridgeId, providerId, null);
      presentIdentities.add(identity);
      final nextSessionId = _trimmedOrNull(window.nativeAcpSessionId);
      final nextTitle = _trimmedOrNull(window.agentSessionTitle);
      final previous = _observedWindowSignifiers[windowKey];
      _observedWindowSignifiers[windowKey] = (nextSessionId, nextTitle);
      if (_awaitingSession.contains(identity)) {
        final sessionAppeared =
            nextSessionId != null && nextSessionId != previous?.$1;
        final titleAppeared = nextTitle != null && nextTitle != previous?.$2;
        if (sessionAppeared || titleAppeared) {
          _handled.remove(identity);
          _clearRetryState(identity);
        }
      }
    }
    _retryAfter.removeWhere(
      (identity, _) => !presentIdentities.contains(identity),
    );
    _unidentifiedAttempts.removeWhere(
      (identity, _) => !presentIdentities.contains(identity),
    );
    _awaitingSession.removeWhere(
      (identity) => !presentIdentities.contains(identity),
    );
    _observedWindowSignifiers.removeWhere(
      (windowKey, _) =>
          !presentIdentities.contains((windowKey.$1, windowKey.$2, null)),
    );
    _scheduleRetryTimer();
    if (_running) {
      _wake();
      return;
    }
    if (_candidates().isEmpty || !_canPreload(connectionId)) return;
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

  /// Stops attaching. Attaches in flight finish in the background.
  void dispose() {
    _disposed = true;
    _generation++;
    _endPause();
    _wake();
    _cancelRetryTimer();
  }

  bool _isCurrent(int generation) => !_disposed && generation == _generation;

  void _clearRetryState((String, String, String?) identity) {
    _unidentifiedAttempts.remove(identity);
    _retryAfter.remove(identity);
    _awaitingSession.remove(identity);
  }

  void _deferAwaitingSession((String, String, String?) identity) {
    _awaitingSession.add(identity);
    final attempt = _unidentifiedAttempts[identity] ?? 0;
    if (attempt < _unidentifiedRetryDelays.length) {
      _unidentifiedAttempts[identity] = attempt + 1;
      _retryAfter[identity] = _clock().add(_unidentifiedRetryDelays[attempt]);
    } else {
      _retryAfter.remove(identity);
      _unidentifiedAttempts.remove(identity);
      _handled.add(identity);
    }
  }

  void _cancelRetryTimer() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _scheduleRetryTimer() {
    _cancelRetryTimer();
    final connectionId = _connectionId;
    if (_disposed ||
        connectionId == null ||
        _retryAfter.isEmpty ||
        !_canPreload(connectionId)) {
      return;
    }
    final now = _clock();
    DateTime? earliest;
    for (final retryAt in _retryAfter.values) {
      if (!retryAt.isAfter(now)) continue;
      if (earliest == null || retryAt.isBefore(earliest)) {
        earliest = retryAt;
      }
    }
    if (earliest == null) return;
    final generation = _generation;
    _retryTimer = Timer(earliest.difference(now), () {
      _retryTimer = null;
      if (!_isCurrent(generation)) return;
      resume();
    });
  }

  bool _isCoolingDown((String, String, String?) identity) {
    final retryAt = _retryAfter[identity];
    return retryAt != null && _clock().isBefore(retryAt);
  }

  static String? _trimmedOrNull(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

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

  /// Native windows not tried yet that need an attach, less the ones on the
  /// bridge [besides].
  List<_PreloadTarget> _candidates({String? besides}) {
    final candidates = <_PreloadTarget>[];
    for (final window in _windows) {
      if (!window.isNativeAcp || window.nativeAcpBridgeId == besides) continue;
      final target = _PreloadTarget.window(window);
      if (!_handled.contains(target.identity) &&
          !_isCoolingDown(target.identity) &&
          _needsAttach(target)) {
        candidates.add(target);
      }
    }
    for (final session in _manager.state.sessions) {
      final key = session.key;
      if (key.hostId != _hostId ||
          key.acpSessionId.isEmpty ||
          key.bridgeId == besides ||
          _listedBridges.contains(key.bridgeId) ||
          !_lostConnection(session)) {
        continue;
      }
      final target = _PreloadTarget.local(key);
      if (!_handled.contains(target.identity)) candidates.add(target);
    }
    return candidates;
  }

  /// Attaches the windows left, as many at once as the connection allows.
  Future<void> _run(int generation) async {
    final connectionId = _connectionId!;
    final attaching = <Future<void>>{};
    final elapsed = Stopwatch()..start();
    var started = 0;
    var stopped = false;
    _BridgeListing? listing;
    Future<void>? headStartGiven;
    Future<void>? finishedOpening;
    try {
      while (_isCurrent(generation)) {
        final limit = math.max(1, _concurrentAttaches?.call(connectionId) ?? 1);
        // A lone attach waits for the user's own open below. Attaches that run
        // together leave it the window it opens, and go on with the others.
        Future<void>? openingNow() {
          final opening = limit > 1 ? _foregroundOpen() : null;
          return identical(opening, finishedOpening) ? null : opening;
        }

        List<_PreloadTarget> candidates() => _candidates(
          besides: openingNow() == null ? null : _foregroundBridgeId?.call(),
        );
        final opening = openingNow();
        if (stopped || candidates().isEmpty || attaching.length >= limit) {
          final waitsForForeground =
              !stopped && opening != null && _candidates().isNotEmpty;
          if (attaching.isEmpty && !waitsForForeground) return;
          final woken = (_woken ??= Completer<void>()).future;
          final wokenUp = await Future.any<bool>([
            for (final attach in attaching) attach.then((_) => false),
            if (waitsForForeground)
              _settled(opening).then((_) {
                finishedOpening = opening;
                return false;
              }),
            woken.then((_) => true),
          ]);
          // The windows, or whether they may attach, changed.
          if (wokenUp) stopped = false;
          continue;
        }
        if (limit > 1) {
          if (opening != null && !identical(opening, headStartGiven)) {
            headStartGiven = opening;
            await _giveHeadStart(opening);
            // The window it opened may need no attach any more.
            continue;
          }
          await _waitForFrame();
        } else {
          await _settleForeground();
          await _waitForFrame();
          if (!_isCurrent(generation)) return;
          await _pauseFor(_pause);
          if (!_isCurrent(generation)) return;
          // A foreground open may have started during the pause.
          await _settleForeground();
        }
        if (!_isCurrent(generation)) return;
        if (!_canPreload(connectionId)) {
          stopped = true;
          continue;
        }
        final wanted = candidates();
        if (wanted.isEmpty) continue;
        if (listing == null || !_canJudge(listing, wanted)) {
          listing = await _listBridges(generation, wanted);
          if (!_isCurrent(generation)) return;
          if (listing == null) {
            stopped = true;
            continue;
          }
        }
        final next = await _prepareNext(generation, listing, wanted);
        if (!next.goOn) stopped = true;
        final attach = next.attach;
        if (attach == null) continue;
        started++;
        late final Future<void> running;
        running = attach().then((goOn) {
          attaching.remove(running);
          if (!goOn) stopped = true;
        });
        attaching.add(running);
      }
    } finally {
      if (generation == _generation) {
        _running = false;
        if (started > 0) {
          _diagnostics.debug(
            'acp.window',
            'preload_finished',
            fields: {
              'connectionId': connectionId,
              'windows': started,
              'durationMs': elapsed.elapsedMilliseconds,
            },
          );
        }
        if (_isCurrent(generation)) _scheduleRetryTimer();
      }
    }
  }

  /// Lets a pass that waits look at the windows again.
  void _wake() {
    final woken = _woken;
    _woken = null;
    woken?.complete();
  }

  Future<void> _pauseFor(Duration duration) {
    _endPause();
    final done = _pauseDone = Completer<void>();
    _pauseTimer = Timer(duration, _endPause);
    return done.future;
  }

  /// Waits for [opening], but not for ever: opening a chat can take as long as
  /// its agent takes to load it, or the user to sign in.
  Future<void> _giveHeadStart(Future<void> opening) {
    final paused = _pauseFor(_foregroundHeadStart);
    final done = _pauseDone;
    unawaited(
      _settled(opening).then((_) {
        if (identical(done, _pauseDone)) _endPause();
      }),
    );
    return paused;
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
      await _settled(opening);
      if (identical(opening, _foregroundOpen())) return;
    }
  }

  static Future<void> _settled(Future<void> opening) async {
    try {
      await opening;
    } on Object {
      // The foreground open reports its own failure.
    }
  }

  /// Whether [listing] still tells enough about [candidates].
  bool _canJudge(_BridgeListing listing, List<_PreloadTarget> candidates) =>
      _clock().difference(listing.takenAt) < _bridgeListLifetime &&
      candidates.every((target) => listing.judges.contains(target.identity));

  /// Asks the host for its bridges, or returns `null` when it cannot tell.
  Future<_BridgeListing?> _listBridges(
    int generation,
    List<_PreloadTarget> candidates,
  ) async {
    final hostId = _hostId!;
    final takenAt = _clock();
    try {
      final bridges = await _manager.listRemoteBridges(hostId);
      return _BridgeListing(
        takenAt,
        {for (final target in candidates) target.identity},
        {for (final bridge in bridges) bridge.id: bridge},
      );
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.window',
        'preload_list_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      if (_isCurrent(generation)) {
        for (final target in candidates) {
          if (_retryAfter.containsKey(target.identity)) {
            _deferAwaitingSession(target.identity);
          }
        }
      }
      return null;
    }
  }

  /// Picks the most urgent of [candidates], and settles the ones [listing]
  /// shows cannot attach.
  Future<_NextAttach> _prepareNext(
    int generation,
    _BridgeListing listing,
    List<_PreloadTarget> candidates,
  ) async {
    const stop = (goOn: false, attach: null);
    const goOn = (goOn: true, attach: null);
    final hostId = _hostId!;
    final targets = <(_PreloadTarget, MonkeyMuxAcpBridgeMetadata)>[];
    for (final target in candidates) {
      final bridge = listing.byId[target.bridgeId];
      if (bridge == null || !_canResume(bridge)) {
        // A gone bridge needs the user: reopening it starts a new process.
        _clearRetryState(target.identity);
        _handled.add(target.identity);
        _logSkipped(hostId, bridge == null ? 'bridge_missing' : 'bridge_ended');
      } else if (_heldByAnotherDevice(bridge)) {
        _clearRetryState(target.identity);
        _handled.add(target.identity);
        _logSkipped(hostId, 'held_elsewhere');
      } else {
        targets.add((target, bridge));
      }
    }
    if (targets.isEmpty) return goOn;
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
    final bridgeSessionId = _trimmedOrNull(bridge.sessionId);
    final currentWindow = localKey == null
        ? _windows.firstWhereOrNull(
            (listed) =>
                listed.nativeAcpBridgeId == bridgeId &&
                listed.nativeAcpProviderId == providerId,
          )
        : null;
    final windowSessionId = _trimmedOrNull(
      currentWindow?.nativeAcpSessionId ?? target.window?.nativeAcpSessionId,
    );
    AcpRecentSessionRef? recent;
    if (localKey == null &&
        bridgeSessionId == null &&
        windowSessionId == null &&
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
      if (!_isCurrent(generation)) return stop;
    }
    final latestWindowSessionId = localKey == null
        ? _trimmedOrNull(
            _windows
                .firstWhereOrNull(
                  (listed) =>
                      listed.nativeAcpBridgeId == bridgeId &&
                      listed.nativeAcpProviderId == providerId,
                )
                ?.nativeAcpSessionId,
          )
        : null;
    final acpSessionId =
        localSessionId ??
        bridgeSessionId ??
        latestWindowSessionId ??
        windowSessionId ??
        tracked?.key.acpSessionId ??
        recent?.acpSessionId;
    // The app may have locked or gone to the background during the lookups,
    // and the user may have opened or detached this window meanwhile.
    final connectionId = _connectionId!;
    if (!_canPreload(connectionId)) {
      _logSkipped(hostId, 'paused');
      return stop;
    }
    if (!_needsAttach(target)) {
      _clearRetryState(identity);
      _handled.add(identity);
      _logSkipped(hostId, 'attached');
      return goOn;
    }
    if (acpSessionId == null || acpSessionId.isEmpty) {
      if (localKey == null) {
        // A freshly spawned bridge often appears in the window list before
        // `initialize` and `session/new` finish. Defer with bounded backoff
        // instead of skipping it permanently; a subsequent window update with
        // a session id or title wakes it sooner.
        _deferAwaitingSession(identity);
        listing.judges.remove(identity);
        _scheduleRetryTimer();
      } else {
        _handled.add(identity);
      }
      _logSkipped(hostId, 'no_session');
      return goOn;
    }
    _clearRetryState(identity);
    _handled.add(identity);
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
      return goOn;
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
    Future<bool> attach() async {
      final AcpSessionLaunchResult result;
      try {
        result = await _manager.reconnectSession(
          hostId: hostId,
          connectionId: connectionId,
          providerId: providerId,
          bridgeId: bridgeId,
          acpSessionId: acpSessionId,
          cwd: cwd,
          autoApprovePermissions: _autoApprovePermissions(),
          permissionPolicy:
              tracked == null &&
                  ((bridge.sessionId?.trim().isEmpty ?? true) ||
                      bridge.sessionId?.trim() == acpSessionId)
              ? bridge.permissionPolicy
              : null,
          selectOnSuccess: false,
          restoredWindow:
              currentWindow?.nativeAcpSessionId == acpSessionId &&
              currentWindow!.nativeAcpPreviousBridgeIds.isNotEmpty,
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
          listing.judges.remove(identity);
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

    return (goOn: true, attach: attach);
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
