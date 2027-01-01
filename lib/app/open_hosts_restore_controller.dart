import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database/database.dart';
import '../data/repositories/host_repository.dart';
import '../domain/models/host_project.dart';
import '../domain/models/monetization.dart';
import '../domain/services/app_review_demo_service.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/diagnostics_log_service.dart';
import '../domain/services/monetization_service.dart';
import '../domain/services/serial_task_queue.dart';
import '../domain/services/settings_service.dart';
import '../domain/services/ssh_service.dart';
import '../presentation/providers/continue_session.dart' show canContinue;

/// Maximum number of open hosts persisted for unexpected-close recovery.
const maxPersistedOpenHosts = 16;

/// Maximum number of auto-reconnect attempts that work in parallel.
const _maxConcurrentReconnects = 4;

/// How long opening a socket counts as work. Hosts that nobody answers for
/// would otherwise hold back the reachable ones until they time out.
const _reconnectSocketAllowance = Duration(seconds: 1);

/// Maximum number of auto-reconnect attempts that sign in to one server
/// at a time, stalled ones included. OpenSSH starts to refuse them at 10.
const _maxLoginsPerServer = 8;

/// Coordinates persisting currently open hosts and reconnecting them when the
/// app comes back, on launch or from the background, unless the user
/// disconnected them or closed the app.
final openHostsRestoreControllerProvider = Provider<OpenHostsRestoreController>(
  (ref) {
    final controller = OpenHostsRestoreController(ref);
    ref.onDispose(controller.dispose);
    return controller;
  },
);

typedef _StoredOpenHost = ({int hostId, String identity, Set<String> projects});

class _TrackedConnection {
  _TrackedConnection({
    required this.forwardingHeld,
    this.connectionId,
    this.identity,
    this.projectIdentity,
    this.isForLaunch = false,
  });

  /// Whether it was not open before, and is wanted only because the host
  /// connects on launch.
  final bool isForLaunch;

  /// Null for a connection of an earlier process.
  final int? connectionId;
  final String? projectIdentity;

  String? identity;
  bool forwardingHeld;
}

/// The connections of one host that the app brings back.
class _LostHost {
  final connections = <_TrackedConnection>[];

  /// Whether to bring them back now. False while the app is away and until the
  /// host's surviving connections have been checked.
  bool ready = false;

  /// Whether the host is set to connect when the app opens. That holds even
  /// when the app does not reconnect open hosts.
  bool onLaunch = false;

  /// Whether a reconnect waits for its turn.
  bool queued = false;

  /// Attempts since the app came back that could not reach the host.
  int failures = 0;
  Timer? retry;

  /// Whether the user or a terminal is connecting to this host. What is still
  /// missing afterwards comes back then.
  bool takenOver = false;

  /// Whether a terminal that lost its connection made that attempt.
  bool takenOverByTerminal = false;
}

class _InFlightRestore {
  _InFlightRestore({required this.token});

  final SshConnectionCancellationToken token;
  Object? owner;

  /// Whether this controller cancelled it, rather than the user.
  bool interrupted = false;

  void interrupt() {
    interrupted = true;
    token.cancel();
  }
}

/// Computes an opaque identity digest for [host] so a restored entry never
/// connects to a different server after a host edit, deletion, or replacement.
@visibleForTesting
String openHostRestoreIdentity(Host host) =>
    computeOpenHostRestoreIdentity(host);

/// Tracks open SSH hosts and brings them back.
///
/// On a cold start after an unexpected close (OS background kill, crash, or
/// reboot) those are the hosts that were open. When the app returns from the
/// background, they are the connections that dropped in the meantime, except
/// those of open terminals, which reconnect themselves.
///
/// Opening the app also connects the hosts that are set to do so, whether or
/// not they were open.
class OpenHostsRestoreController {
  /// Creates an [OpenHostsRestoreController] bound to [ref].
  OpenHostsRestoreController(this._ref) {
    final sessions = _ref.read(activeSessionsProvider.notifier);
    _removeLifecycleListener = sessions.addLifecycleListener(
      _handleSessionLifecycleEvent,
    );
    _authSubscription = _ref.listen<AuthState>(authStateProvider, (_, next) {
      if (canContinue(next)) {
        _scheduleStartupRestoreIfReady();
        _restoreAllLost();
      } else if (next == AuthState.locked) {
        _cancelInFlightRestores();
      }
    });
    _settingSubscription = _ref.listen<bool>(
      autoReconnectOpenHostsNotifierProvider,
      (previous, next) {
        if (previous == next) return;
        if (!next) {
          // The saved value also arrives here, during the startup restore.
          _forgetLostUnlessOnLaunch();
          _trackedHostOrder.clear();
          unawaited(_clearPersistedHosts());
        } else if (!_isExplicitExit && _connectedConnectionsByHost.isNotEmpty) {
          _restoreTrackedOrderFromConnected();
          _schedulePersist();
        }
      },
    );
    _settingsGenerationSubscription = _ref.listen<Object>(
      settingsGenerationProvider,
      (_, _) {
        if (_connectedConnectionsByHost.isEmpty) {
          _forgetAllLost();
          _trackedHostOrder.clear();
        }
      },
    );
    _openTerminals = _ref.read(openTerminalsProvider)
      ..addListener(_handleOpenTerminalsChanged);
    _scheduleStartupRestoreIfReady();
  }

  final Ref _ref;
  final _writes = SerialTaskQueue();

  /// Maps `hostId` -> (`connectionId` -> established connection metadata).
  ///
  /// Retaining the identity from connection time ensures editing a host while
  /// connected never overwrites the persisted digest with an untested endpoint.
  /// Tracking [forwardingHeld] ensures link/share connections awaiting Start
  /// approval are never persisted and restored without their hold.
  final Map<int, Map<int, _TrackedConnection>> _connectedConnectionsByHost = {};
  final List<int> _trackedHostOrder = [];

  /// Keep all projects when a shared transport drops while the app is away.
  /// The disconnect callbacks arrive one logical session at a time.
  final Map<int, _LostHost> _lost = {};
  final Map<int, _InFlightRestore> _inFlightRestores = {};

  /// Hosts that the user connected to or closed. The startup restore leaves
  /// them alone, as this can happen while it still reads what was open.
  final Set<int> _touchedHostIds = {};
  final _queue = _RestoreQueue();
  final Set<Future<void>> _runningRestores = {};

  late final VoidCallback _removeLifecycleListener;
  late final ProviderSubscription<AuthState> _authSubscription;
  late final ProviderSubscription<bool> _settingSubscription;
  late final ProviderSubscription<Object> _settingsGenerationSubscription;
  late final ConnectionViewers _openTerminals;

  int? _startingRestoreHostId;
  int _persistRevision = 0;
  int _startupRestoreGeneration = 0;
  bool _isOffScreen = false;
  bool _isExplicitExit = false;
  bool _startupRestoreTriggered = false;

  /// Whether the app was closed and opened again within one process, as
  /// Android does. Hosts that connect on launch are due again then.
  bool _isReopening = false;
  bool _disposed = false;
  Future<void>? _startupRestoreFuture;

  /// Waits for the startup restore, every reconnect that is not waiting for
  /// its next attempt, and queued storage writes.
  @visibleForTesting
  Future<void> flushForTesting() async {
    final startup = _startupRestoreFuture;
    if (startup != null) {
      await startup;
    }
    while (_runningRestores.isNotEmpty) {
      await Future.wait(_runningRestores.toList());
    }
    await _writes.run(() async {});
  }

  /// Disposes listeners and cancels any in-flight startup reconnects.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _startupRestoreGeneration++;
    _cancelInFlightRestores();
    _forgetAllLost();
    _openTerminals.removeListener(_handleOpenTerminalsChanged);
    _removeLifecycleListener();
    _authSubscription.close();
    _settingSubscription.close();
    _settingsGenerationSubscription.close();
  }

  /// Updates tracking for an [AppLifecycleState] transition.
  ///
  /// After [AppLifecycleState.resumed], call [settleAfterReturn] once the
  /// connections have been checked.
  void handleLifecycleStateChanged(AppLifecycleState state) {
    if (_disposed) return;
    if (state != AppLifecycleState.resumed) {
      _ref.read(activeSessionsProvider.notifier).isAway = true;
    }
    switch (state) {
      case AppLifecycleState.resumed:
        _isOffScreen = false;
        if (_isExplicitExit) {
          _isExplicitExit = false;
          _isReopening = true;
          // What the user does from here on counts for this launch.
          _touchedHostIds.clear();
          if (_connectedConnectionsByHost.isNotEmpty) {
            _restoreTrackedOrderFromConnected();
            _schedulePersist();
          }
        }
        return;
      case AppLifecycleState.inactive:
        _isOffScreen = false;
        return;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _pauseRetries();
        return;
      case AppLifecycleState.detached:
        _pauseRetries();
        // On Android, the shared cached FlutterEngine detaches whenever the
        // activity view is torn down even without a user-requested close.
        // Android reports explicit closes through MainActivity.onDestroy
        // (isFinishing && !isChangingConfigurations) and
        // SshConnectionService.onTaskRemoved instead.
        if (defaultTargetPlatform != TargetPlatform.android) {
          unawaited(handleExplicitAppExit());
        }
        return;
    }
  }

  /// Nothing new starts off screen. Coming back begins a new round, once
  /// [settleAfterReturn] says that the surviving connections were checked.
  void _pauseRetries() {
    _isOffScreen = true;
    for (final lost in _lost.values) {
      lost
        ..ready = false
        ..retry?.cancel()
        ..retry = null
        ..failures = 0;
    }
  }

  /// Check the surviving connections. A silent host can take seconds, so
  /// bring each lost host back as soon as all its own projects are checked.
  /// [settleAfterReturn] still handles later losses and an explicit reopen.
  Future<void> probeOnReturn(bool Function() isCurrent) {
    final sessions = _ref.read(activeSessionsProvider.notifier);
    final checks = sessions.probeActiveSessionsOnResume();
    if (_trackedHostOrder.length < 2 || _isReopening) return checks;

    Future<void> restoreWhenChecked(int hostId) async {
      await sessions.waitForResumeLivenessProbe(hostId: hostId);
      if (!_lost.containsKey(hostId)) return;
      // If the whole pass finishes together, let the usual sweep run
      // first, in order of most recently opened hosts.
      await Future<void>.delayed(Duration.zero);
      if (_disposed ||
          _isOffScreen ||
          _isExplicitExit ||
          !isCurrent() ||
          !sessions.isAway) {
        return;
      }
      final lost = _lost[hostId];
      if (lost == null || lost.ready) return;
      lost.ready = true;
      _restoreLost(hostId);
    }

    for (final hostId in _trackedHostOrder) {
      unawaited(restoreWhenChecked(hostId));
    }
    return checks;
  }

  /// Starts to bring back the connections that dropped while the app was away.
  ///
  /// Call it when the app is in the foreground again and the liveness probes
  /// have completed: a socket the system closed in the background often turns
  /// out to be dead only then.
  void settleAfterReturn() {
    if (_disposed || _isOffScreen) return;
    _ref.read(activeSessionsProvider.notifier).isAway = false;
    if (_isExplicitExit) return;
    if (_isReopening) {
      _isReopening = false;
      _startupRestoreTriggered = false;
      _scheduleStartupRestoreIfReady();
    }
    if (_lost.isEmpty) return;
    if (!_ref.read(autoReconnectOpenHostsNotifierProvider)) {
      _forgetLostUnlessOnLaunch();
    }
    for (final lost in _lost.values) {
      lost.ready = true;
    }
    _restoreAllLost();
  }

  void _handleOpenTerminalsChanged() {
    if (_lost.isEmpty) return;
    // Terminals close and connect while widgets build.
    scheduleMicrotask(_restoreAllLost);
  }

  bool _isInOpenTerminal(_TrackedConnection connection) =>
      connection.connectionId != null &&
      _openTerminals.contains(connection.connectionId!);

  /// Drops what is left to bring back for [hostId].
  void _forgetLost(int hostId) {
    final lost = _lost.remove(hostId);
    if (lost == null) return;
    lost.retry?.cancel();
    if (!_connectedConnectionsByHost.containsKey(hostId)) {
      _trackedHostOrder.remove(hostId);
    }
    _schedulePersist();
  }

  void _forgetAllLost() {
    for (final lost in _lost.values) {
      lost.retry?.cancel();
    }
    _lost.clear();
  }

  /// Stops bringing back hosts, except those that connect on launch.
  void _forgetLostUnlessOnLaunch() {
    for (final hostId in _lost.keys.toList(growable: false)) {
      if (_lost[hostId]!.onLaunch) continue;
      _inFlightRestores[hostId]?.interrupt();
      _forgetLost(hostId);
    }
  }

  /// Drops the lost connections of [hostId] that match [test].
  void _removeLost(int hostId, bool Function(_TrackedConnection) test) {
    final lost = _lost[hostId];
    if (lost == null) return;
    lost.connections.removeWhere(test);
    if (lost.connections.isEmpty) _forgetLost(hostId);
  }

  void _restoreAllLost() {
    // The most recently opened host first. The others are from a cold start.
    for (final hostId in {
      ..._trackedHostOrder.where(_lost.containsKey),
      ..._lost.keys,
    }) {
      _restoreLost(hostId);
    }
  }

  /// Queues a reconnect of the lost connections of [hostId], unless something
  /// else has to happen first.
  void _restoreLost(int hostId) {
    final lost = _lost[hostId];
    if (lost == null ||
        lost.queued ||
        lost.retry != null ||
        _inFlightRestores.containsKey(hostId) ||
        !_canRestore(hostId, lost)) {
      return;
    }
    lost.queued = true;
    late final Future<void> restore;
    restore = _queue
        .run((pacer) => _reconnectHost(hostId, lost, pacer: pacer))
        .catchError((Object error, StackTrace stackTrace) {
          DiagnosticsLogService.instance.warning(
            'session.restore',
            'host_restore_error',
            fields: {'hostId': hostId, 'errorType': error.runtimeType},
          );
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'open_hosts_restore',
              context: ErrorDescription('while reconnecting an open host'),
            ),
          );
        })
        .whenComplete(() => _runningRestores.remove(restore));
    _runningRestores.add(restore);
  }

  /// Whether [lost] is still wanted and nothing else brings it back.
  bool _canRestore(int hostId, _LostHost lost) {
    if (_disposed ||
        _isExplicitExit ||
        _isOffScreen ||
        !lost.ready ||
        lost.takenOver ||
        !identical(_lost[hostId], lost) ||
        !canContinue(_ref.read(authStateProvider)) ||
        !(lost.onLaunch || _ref.read(autoReconnectOpenHostsNotifierProvider))) {
      return false;
    }
    if (_ref.read(activeSessionsProvider.notifier).isConnecting(hostId)) {
      _takeOver(lost);
      return false;
    }
    return !lost.connections.every(_isInOpenTerminal);
  }

  void _takeOver(_LostHost lost) => lost
    ..retry?.cancel()
    ..retry = null
    ..takenOver = true
    ..takenOverByTerminal = lost.connections.any(_isInOpenTerminal);

  /// Tries an unreachable host again later, or gives up on it.
  void _retryLater(int hostId, _LostHost lost) {
    if (lost.failures >= lostConnectionRetryDelays.length) {
      _forgetLost(hostId);
      return;
    }
    if (_isOffScreen) return;
    lost.retry = Timer(lostConnectionRetryDelays[lost.failures++], () {
      lost.retry = null;
      _restoreLost(hostId);
    });
  }

  /// Marks an explicit whole-app close, cancelling in-flight restores
  /// and clearing the persisted open-hosts list before exit.
  Future<void> handleExplicitAppExit() async {
    if (_disposed) return;
    _isExplicitExit = true;
    _startupRestoreGeneration++;
    _cancelInFlightRestores();
    _forgetAllLost();
    _trackedHostOrder.clear();
    DiagnosticsLogService.instance.info('session.restore', 'explicit_app_exit');
    await _clearPersistedHosts();
  }

  void _handleSessionLifecycleEvent(ActiveSessionLifecycleEvent event) {
    if (_disposed) return;
    switch (event) {
      case ActiveSessionAttemptStartedEvent(:final hostId, :final owner):
        if (_startingRestoreHostId == hostId) {
          _inFlightRestores[hostId]?.owner = owner;
          return;
        }
        final inFlight = _inFlightRestores[hostId];
        if (inFlight != null && identical(inFlight.owner, owner)) {
          return;
        }
        _touchedHostIds.add(hostId);
        inFlight?.interrupt();
        if (_lost[hostId] case final lost?) _takeOver(lost);
        return;
      case ActiveSessionAttemptSettledEvent(:final hostId):
        final lost = _lost[hostId];
        final sessions = _ref.read(activeSessionsProvider.notifier);
        if (lost == null || !lost.takenOver || sessions.isConnecting(hostId)) {
          return;
        }
        lost.takenOver = false;
        final attempt = sessions.getConnectionAttempt(hostId);
        // Leaving a terminal cancels its attempt, not the wish to reconnect.
        if ((attempt?.cancelled ?? false)
            ? lost.takenOverByTerminal
            : attempt?.state != SshConnectionState.error) {
          _restoreLost(hostId);
        } else if (!(attempt?.unreachable ?? false)) {
          _forgetLost(hostId);
        } else if (!lost.connections.any(_isInOpenTerminal)) {
          _retryLater(hostId, lost);
        }
        // An open terminal that cannot reach the host tries again by itself.
        return;
      case ActiveSessionLossDismissedEvent(:final connectionId):
        for (final hostId in _lost.keys.toList(growable: false)) {
          _removeLost(hostId, (lost) => lost.connectionId == connectionId);
        }
        return;
      case ActiveSessionHostDismissedEvent(:final hostId):
        _touchedHostIds.add(hostId);
        _inFlightRestores[hostId]?.interrupt();
        _forgetLost(hostId);
        return;
      case ActiveSessionForwardingHoldReleasedEvent(:final hostId):
        final connections = _connectedConnectionsByHost[hostId];
        if (connections == null || connections.isEmpty) return;
        final sessions = _ref.read(activeSessionsProvider.notifier);
        var changed = false;
        for (final entry in connections.entries) {
          final stillHeld = sessions.isForwardingHeldForConnection(
            hostId,
            entry.key,
          );
          if (entry.value.forwardingHeld != stillHeld) {
            entry.value.forwardingHeld = stillHeld;
            changed = true;
          }
        }
        if (changed && !_isExplicitExit) {
          _schedulePersist();
        }
        return;
      case ActiveSessionConnectedEvent(
        :final hostId,
        :final connectionId,
        :final isDemo,
        :final hostIdentity,
        :final projectIdentity,
        :final forwardingHeld,
      ):
        if (isDemo) return;
        final connections = _connectedConnectionsByHost.putIfAbsent(
          hostId,
          () => <int, _TrackedConnection>{},
        );
        connections[connectionId] = _TrackedConnection(
          connectionId: connectionId,
          identity: hostIdentity,
          projectIdentity: projectIdentity,
          forwardingHeld: forwardingHeld,
        );
        if (_isExplicitExit) return;
        _touchedHostIds.add(hostId);
        // Any connection to the host stands for one without a project.
        _removeLost(
          hostId,
          (lost) =>
              (hostIdentity == null || lost.identity == hostIdentity) &&
              (lost.projectIdentity == null ||
                  lost.projectIdentity == projectIdentity),
        );
        _trackedHostOrder
          ..remove(hostId)
          ..insert(0, hostId);
        if (_trackedHostOrder.length > maxPersistedOpenHosts) {
          _trackedHostOrder.removeRange(
            maxPersistedOpenHosts,
            _trackedHostOrder.length,
          );
        }
        if (hostIdentity == null) {
          _captureConnectionIdentityOnce(hostId, connectionId);
        } else {
          _schedulePersist();
        }
        return;
      case ActiveSessionDisconnectedEvent(
        :final hostId,
        :final connectionId,
        :final explicit,
      ):
        final connections = _connectedConnectionsByHost[hostId];
        final removed = connections?.remove(connectionId);
        if (connections != null && connections.isEmpty) {
          _connectedConnectionsByHost.remove(hostId);
        }
        if (_isExplicitExit) return;
        if (explicit) {
          _touchedHostIds.add(hostId);
          _removeLost(hostId, (lost) => lost.projectIdentity == null);
        } else if (_ref.read(activeSessionsProvider.notifier).isAway &&
            _trackedHostOrder.contains(hostId) &&
            removed != null &&
            !removed.forwardingHeld &&
            !_hasLiveCounterpart(hostId, removed)) {
          (_lost[hostId] ??= _LostHost())
            ..connections.add(removed)
            ..ready = false;
        }
        if (_connectedConnectionsByHost.containsKey(hostId)) {
          // A surviving sibling connection may belong to an older identity or
          // carry a forwarding hold; re-evaluate and re-persist immediately.
          _schedulePersist();
        } else if (!_lost.containsKey(hostId) &&
            _trackedHostOrder.remove(hostId)) {
          _schedulePersist();
        }
        return;
      case ActiveSessionsClearedEvent():
        _startupRestoreGeneration++;
        _cancelInFlightRestores();
        _connectedConnectionsByHost.clear();
        _forgetAllLost();
        if (_trackedHostOrder.isNotEmpty) {
          _trackedHostOrder.clear();
          _schedulePersist();
        } else if (!_isExplicitExit) {
          unawaited(_clearPersistedHosts());
        }
        return;
    }
  }

  /// Whether a live connection of [hostId] makes [removed] redundant.
  bool _hasLiveCounterpart(int hostId, _TrackedConnection removed) {
    final live = _connectedConnectionsByHost[hostId];
    if (live == null) return false;
    // One that was opened before the host was edited leads somewhere else.
    return live.values.any(
      (connection) =>
          connection.identity == removed.identity &&
          (removed.projectIdentity == null ||
              connection.projectIdentity == removed.projectIdentity),
    );
  }

  /// Fallback for test doubles that emit [ActiveSessionConnectedEvent] without
  /// a precomputed `hostIdentity`: capture the host row once at connect time
  /// rather than re-reading a later edited row during unrelated writes.
  void _captureConnectionIdentityOnce(int hostId, int connectionId) {
    final revision = ++_persistRevision;
    _writes
        .run(() async {
          if (_disposed || _isExplicitExit) return;
          final connections = _connectedConnectionsByHost[hostId];
          if (connections != null && connections.containsKey(connectionId)) {
            final host = await _ref
                .read(hostRepositoryProvider)
                .getById(hostId);
            if (_disposed || _isExplicitExit) return;
            if (host != null && !isAppReviewDemoHost(host)) {
              final identity = computeOpenHostRestoreIdentity(host);
              final current = _connectedConnectionsByHost[hostId];
              final tracked = current?[connectionId];
              if (tracked != null) {
                tracked.identity = identity;
              } else {
                for (final loss
                    in _lost[hostId]?.connections ??
                        const <_TrackedConnection>[]) {
                  loss.identity ??= identity;
                }
              }
            }
          }
          await _persistHostSnapshot(_currentSnapshot(), revision: revision);
        })
        .catchError((Object error) {
          DiagnosticsLogService.instance.warning(
            'session.restore',
            'persist_failed',
            fields: {'errorType': error.runtimeType},
          );
        });
  }

  List<_StoredOpenHost> _currentSnapshot() => <_StoredOpenHost>[
    for (final hostId in _trackedHostOrder)
      if (_establishedIdentityForHost(hostId) case final identity?)
        (
          hostId: hostId,
          identity: identity,
          projects: {
            for (final connection in [
              ...?_connectedConnectionsByHost[hostId]?.values,
              ...?_lost[hostId]?.connections,
            ])
              if (!connection.forwardingHeld &&
                  connection.identity == identity &&
                  connection.projectIdentity != null)
                connection.projectIdentity!,
          },
        ),
  ];

  String? _establishedIdentityForHost(int hostId) {
    // The newest connection has the latest address of an edited host.
    _TrackedConnection? newest;
    for (final connection in [
      ...?_connectedConnectionsByHost[hostId]?.values,
      ...?_lost[hostId]?.connections,
    ]) {
      if (!connection.forwardingHeld &&
          connection.identity != null &&
          (connection.connectionId ?? 0) >= (newest?.connectionId ?? 0)) {
        newest = connection;
      }
    }
    return newest?.identity;
  }

  void _restoreTrackedOrderFromConnected() {
    _trackedHostOrder
      ..clear()
      ..addAll(_connectedConnectionsByHost.keys.take(maxPersistedOpenHosts));
  }

  void _cancelInFlightRestores() {
    for (final restore in _inFlightRestores.values) {
      restore.interrupt();
    }
  }

  void _schedulePersist() {
    final revision = ++_persistRevision;
    final snapshot = _currentSnapshot();
    _writes
        .run(() => _persistHostSnapshot(snapshot, revision: revision))
        .catchError((Object error) {
          DiagnosticsLogService.instance.warning(
            'session.restore',
            'persist_failed',
            fields: {'errorType': error.runtimeType},
          );
        });
  }

  Future<void> _clearPersistedHosts() {
    final revision = ++_persistRevision;
    return _writes
        .run(() async {
          if (_disposed || revision != _persistRevision) return;
          await _ref
              .read(settingsServiceProvider)
              .delete(SettingKeys.openHostsRestore);
        })
        .catchError((Object error) {
          DiagnosticsLogService.instance.warning(
            'session.restore',
            'clear_failed',
            fields: {'errorType': error.runtimeType},
          );
        });
  }

  /// Durably consumes the startup snapshot before any restore connection starts.
  ///
  /// Returns `false` if storage fails to delete/replace the snapshot so a
  /// broken write path cannot cause failed or crashing hosts to loop on every
  /// subsequent launch.
  Future<bool> _consumeStartupSnapshot(int generation) async {
    final revision = ++_persistRevision;
    try {
      return await _writes.run(() async {
        if (!_isStartupRestoreActive(generation)) return false;
        final snapshot = _currentSnapshot();
        if (snapshot.isEmpty) {
          if (revision != _persistRevision) return false;
          await _ref
              .read(settingsServiceProvider)
              .delete(SettingKeys.openHostsRestore);
          return true;
        }
        await _persistHostSnapshot(snapshot, revision: revision);
        return !_disposed && !_isExplicitExit;
      });
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'session.restore',
        'consume_snapshot_failed',
        fields: {'errorType': error.runtimeType},
      );
      return false;
    }
  }

  Future<void> _persistHostSnapshot(
    List<_StoredOpenHost> snapshot, {
    required int revision,
  }) async {
    if (_disposed || revision != _persistRevision) return;
    final settings = _ref.read(settingsServiceProvider);
    final enabled = await _ref
        .read(autoReconnectOpenHostsNotifierProvider.notifier)
        .initializedValue();
    if (_disposed || revision != _persistRevision) return;
    if (_isExplicitExit || !enabled || snapshot.isEmpty) {
      await settings.delete(SettingKeys.openHostsRestore);
      return;
    }

    final hostRepository = _ref.read(hostRepositoryProvider);
    final entries = <Map<String, Object>>[];
    for (final item in snapshot) {
      if (_disposed || revision != _persistRevision || _isExplicitExit) return;
      final host = await hostRepository.getById(item.hostId);
      if (host == null ||
          isAppReviewDemoHost(host) ||
          computeOpenHostRestoreIdentity(host) != item.identity) {
        continue;
      }
      entries.add(<String, Object>{
        'id': host.id,
        'identity': item.identity,
        if (item.projects.isNotEmpty) 'projects': item.projects.toList(),
      });
    }
    if (_disposed || revision != _persistRevision || _isExplicitExit) return;
    if (entries.isEmpty) {
      await settings.delete(SettingKeys.openHostsRestore);
      return;
    }
    await settings.setJson(SettingKeys.openHostsRestore, <String, dynamic>{
      'v': 1,
      'hosts': entries,
    });
  }

  void _scheduleStartupRestoreIfReady() {
    if (_disposed || _startupRestoreTriggered || _isExplicitExit) return;
    if (!canContinue(_ref.read(authStateProvider))) return;
    _startupRestoreTriggered = true;
    final generation = _startupRestoreGeneration;
    final future = Future<void>.microtask(() => _runStartupRestore(generation))
        .catchError((Object error, StackTrace stackTrace) {
          DiagnosticsLogService.instance.warning(
            'session.restore',
            'startup_restore_error',
            fields: {'errorType': error.runtimeType},
          );
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'open_hosts_restore',
              context: ErrorDescription(
                'while auto-reconnecting open hosts on startup',
              ),
            ),
          );
        });
    _startupRestoreFuture = future;
    unawaited(future);
  }

  /// Whether the startup restore still collects hosts. Locking the app does
  /// not end that: the hosts then wait in [_lost] for the unlock.
  bool _isStartupActive(int generation) =>
      !_disposed && !_isExplicitExit && generation == _startupRestoreGeneration;

  bool _isStartupRestoreActive(int generation) =>
      _isStartupActive(generation) &&
      _ref.read(autoReconnectOpenHostsNotifierProvider);

  Future<void> _runStartupRestore(int generation) async {
    if (!_isStartupActive(generation)) return;

    final stored = await _takeStoredHosts(generation);
    if (!_isStartupActive(generation)) return;
    final onLaunch = await _ref
        .read(hostRepositoryProvider)
        .getConnectOnLaunchHosts();
    if (!_isStartupActive(generation)) return;

    final sessions = _ref.read(activeSessionsProvider.notifier);
    bool isTaken(int hostId) {
      if (_touchedHostIds.contains(hostId)) return true;
      // An attempt from before the app was closed can still be ending. The
      // host waits for that.
      if (_inFlightRestores[hostId]?.interrupted ?? false) {
        return _connectedConnectionsByHost.containsKey(hostId);
      }
      return sessions.isHostRouteInUse(hostId);
    }

    // The setting can have been turned off since the hosts were read.
    if (_ref.read(autoReconnectOpenHostsNotifierProvider)) {
      for (final entry in stored) {
        if (isTaken(entry.hostId)) continue;
        _lost[entry.hostId] = _LostHost()
          ..ready = true
          ..connections.addAll([
            for (final String? project
                in entry.projects.isEmpty ? const [null] : entry.projects)
              _TrackedConnection(
                identity: entry.identity,
                projectIdentity: project,
                forwardingHeld: false,
              ),
          ]);
      }
    }
    for (final host in onLaunch) {
      if (isTaken(host.id) || isAppReviewDemoHost(host)) continue;
      final identity = computeOpenHostRestoreIdentity(host);
      final lost = (_lost[host.id] ??= _LostHost())
        ..ready = true
        ..onLaunch = true
        // What was open before the host was edited leads somewhere else.
        ..connections.removeWhere(
          (connection) => connection.identity != identity,
        );
      if (lost.connections.isEmpty) {
        lost.connections.add(
          _TrackedConnection(
            identity: identity,
            forwardingHeld: false,
            isForLaunch: true,
          ),
        );
      }
    }
    if (_lost.isEmpty) return;

    DiagnosticsLogService.instance.info(
      'session.restore',
      'startup_restore_start',
      fields: {'hostCount': _lost.length, 'onLaunchCount': onLaunch.length},
    );
    _restoreAllLost();
  }

  /// Reads the hosts that were open when the app closed unexpectedly, and
  /// removes them from storage.
  Future<List<_StoredOpenHost>> _takeStoredHosts(int generation) async {
    final enabled = await _ref
        .read(autoReconnectOpenHostsNotifierProvider.notifier)
        .initializedValue();
    if (!_isStartupActive(generation)) return const [];
    if (!enabled) {
      await _clearPersistedHosts();
      return const [];
    }

    final settings = _ref.read(settingsServiceProvider);
    final raw = await settings.getJson(SettingKeys.openHostsRestore);
    if (!_isStartupRestoreActive(generation)) return const [];
    final stored = _decodeStoredHosts(raw);
    if (stored.isEmpty) {
      if (raw != null && _trackedHostOrder.isEmpty) {
        await _clearPersistedHosts();
      }
      return const [];
    }

    // Consume the snapshot durably before starting reconnects so a crash or
    // unreachable host never loops across launches. Any host that connects is
    // written back automatically through ActiveSessionConnectedEvent.
    final consumed = await _consumeStartupSnapshot(generation);
    return consumed ? stored : const [];
  }

  Future<void> _reconnectHost(
    int hostId,
    _LostHost lost, {
    required SshConnectionPacer pacer,
  }) async {
    final Host? host;
    try {
      if (!_canRestore(hostId, lost)) return;
      // Validate immediately before connecting so a host edited while queued
      // behind slower workers is skipped before opening any socket. The token
      // also carries expectedHostIdentity so SshService.connectToHost rechecks
      // the exact row it loads.
      host = await _ref.read(hostRepositoryProvider).getById(hostId);
    } finally {
      // The last probe can finish during this read. Keep our place in the
      // queue until now so the final sweep cannot start another lookup.
      lost.queued = false;
    }
    if (!_canRestore(hostId, lost)) return;
    if (host == null || isAppReviewDemoHost(host)) {
      _forgetLost(hostId);
      return;
    }
    if (lost.onLaunch && !host.connectOnLaunch) {
      // Turned off since, by the user or because a synced jump host changed.
      lost.onLaunch = false;
      if (!_ref.read(autoReconnectOpenHostsNotifierProvider)) {
        _forgetLost(hostId);
        return;
      }
      _removeLost(hostId, (connection) => connection.isForLaunch);
    }
    final identity = computeOpenHostRestoreIdentity(host);
    if (lost.onLaunch) _replaceObsoleteProjects(lost, host, identity);
    _removeLost(hostId, (connection) => connection.identity != identity);
    final wanted = lost.connections
        .where((connection) => !_isInOpenTerminal(connection))
        .toList(growable: false);
    if (wanted.isEmpty) return;

    final monetizationState =
        _ref.read(monetizationStateProvider).asData?.value ??
        _ref.read(monetizationServiceProvider).currentState;
    final sessions = _ref.read(activeSessionsProvider.notifier);
    final token = SshConnectionCancellationToken.forAutoRestore(
      expectedHostIdentity: identity,
      restoreProjects: {
        for (final connection in wanted) ?connection.projectIdentity,
      },
      pacer: pacer,
    );
    final restore = _InFlightRestore(token: token);
    _inFlightRestores[hostId] = restore;
    _startingRestoreHostId = hostId;

    late final Future<SshConnectionResult> pending;
    try {
      pending = sessions.connect(
        hostId,
        cancellationToken: token,
        useHostThemeOverrides: monetizationState.allowsFeature(
          MonetizationFeature.hostSpecificThemes,
        ),
      );
    } finally {
      _startingRestoreHostId = null;
    }
    restore.owner ??= sessions.connectionProgressOwner(hostId);

    SshConnectionResult? result;
    try {
      result = await pending;
      DiagnosticsLogService.instance.info(
        'session.restore',
        'host_reconnect_finished',
        fields: {
          'hostId': hostId,
          'success': result.success,
          'cancelled': result.cancelled,
          'unreachable': result.unreachable,
        },
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'session.restore',
        'host_reconnect_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
    }
    _inFlightRestores.remove(hostId);
    if (_disposed) return;
    final success = result?.success ?? false;
    if (!success &&
        identical(sessions.connectionProgressOwner(hostId), restore.owner)) {
      sessions.clearConnectionAttempt(hostId);
    }
    if (!identical(_lost[hostId], lost)) {
      // The app can have opened again while this attempt was ending.
      _restoreLost(hostId);
      return;
    }
    if (success) {
      _removeLost(hostId, wanted.contains);
      _restoreLost(hostId);
    } else if (restore.interrupted) {
      _restoreLost(hostId);
    } else if (result?.unreachable ?? false) {
      // The attempt ran to its end, so it is safe to store the host again.
      if (!_trackedHostOrder.contains(hostId) &&
          _trackedHostOrder.length < maxPersistedOpenHosts) {
        _trackedHostOrder.add(hostId);
        _schedulePersist();
      }
      _retryLater(hostId, lost);
    } else {
      _forgetLost(hostId);
    }
  }

  /// Drops projects of an earlier process that [host] no longer has. A host
  /// that connects on launch then still connects, without a project.
  void _replaceObsoleteProjects(_LostHost lost, Host host, String identity) {
    final current = {
      for (final project in host.projects)
        projectRestoreIdentity(project, host.projectBackend),
    };
    lost.connections.removeWhere(
      (connection) =>
          connection.connectionId == null &&
          connection.identity == identity &&
          connection.projectIdentity != null &&
          !current.contains(connection.projectIdentity),
    );
    if (lost.connections.isEmpty) {
      lost.connections.add(
        _TrackedConnection(
          identity: identity,
          forwardingHeld: false,
          isForLaunch: true,
        ),
      );
    }
  }

  List<_StoredOpenHost> _decodeStoredHosts(Map<String, dynamic>? raw) {
    if (raw == null || raw['v'] != 1) return const [];
    final rawHosts = raw['hosts'];
    if (rawHosts is! List) return const [];
    final seen = <int>{};
    final result = <_StoredOpenHost>[];
    for (final item in rawHosts) {
      if (item is! Map) continue;
      final id = item['id'];
      final identity = item['identity'];
      if (id is! int ||
          identity is! String ||
          identity.length != 64 ||
          !seen.add(id)) {
        continue;
      }
      final rawProjects = item['projects'];
      final projects = <String>{};
      if (rawProjects != null) {
        if (rawProjects is! List) continue;
        projects.addAll(
          rawProjects.whereType<String>().where((s) => s.length == 64),
        );
        if (projects.isEmpty) continue;
      }
      result.add((hostId: id, identity: identity, projects: projects));
      if (result.length >= maxPersistedOpenHosts) break;
    }
    return result;
  }
}

enum _RestorePhase {
  /// Preparing, or opening a socket.
  starting,

  /// Has waited for its socket longer than [_reconnectSocketAllowance],
  /// or waits for others that sign in to the same server.
  stalled,

  /// Has a socket and waits to start the handshake on it.
  waiting,
  handshaking,
}

/// Lets [_maxConcurrentReconnects] reconnects work at a time, in order.
///
/// A stalled attempt does not count. The handshakes, which cost CPU time, have
/// the same limit of their own, so sockets that open late on a slow link do
/// not all start one at once.
class _RestoreQueue {
  /// The running attempts, in the order they started.
  final _attempts = <_RestoreAttempt>[];
  var _changed = Completer<void>();

  /// Runs [reconnect] when it is its turn.
  Future<void> run(
    Future<void> Function(SshConnectionPacer pacer) reconnect,
  ) async {
    while (_isFull) {
      await _changed.future;
    }
    final attempt = _RestoreAttempt(this);
    _attempts.add(attempt);
    try {
      await reconnect(attempt);
    } finally {
      _attempts.remove(attempt);
      _notify();
    }
  }

  bool get _isFull =>
      _count((attempt) => attempt._phase != _RestorePhase.stalled) >=
      _maxConcurrentReconnects;

  int _count(bool Function(_RestoreAttempt attempt) test) =>
      _attempts.where(test).length;

  void _notify() {
    final changed = _changed;
    _changed = Completer<void>();
    changed.complete();
  }
}

class _RestoreAttempt implements SshConnectionPacer {
  _RestoreAttempt(this._queue);

  final _RestoreQueue _queue;
  var _phase = _RestorePhase.starting;

  /// The server this attempt is signing in to.
  String? _server;

  @override
  Future<void> beforeSocket(String server) async {
    // The last login is over: a jump host's succeeded, or this is a second try.
    _server = null;
    bool isServerFull() =>
        _queue._count((attempt) => attempt._server == server) >=
        _maxLoginsPerServer;
    if (isServerFull()) {
      _enter(_RestorePhase.stalled);
      do {
        await _queue._changed.future;
      } while (isServerFull() || _queue._isFull);
    }
    _server = server;
    _enter(_RestorePhase.starting);
  }

  @override
  Future<void> beforeHandshake(Future<void> opening) async {
    final allowance = Timer(
      _reconnectSocketAllowance,
      () => _enter(_RestorePhase.stalled),
    );
    try {
      await opening;
    } on Object {
      return; // The attempt handles it.
    } finally {
      allowance.cancel();
    }
    _enter(_RestorePhase.waiting);
    while (_queue._attempts.contains(this) && !_isNextToShakeHands) {
      await _queue._changed.future;
    }
    _enter(_RestorePhase.handshaking);
  }

  bool get _isNextToShakeHands =>
      _queue._count((attempt) => attempt._phase == _RestorePhase.handshaking) <
          _maxConcurrentReconnects &&
      _queue._attempts.firstWhere(
            (attempt) => attempt._phase == _RestorePhase.waiting,
          ) ==
          this;

  void _enter(_RestorePhase phase) {
    _phase = phase;
    _queue._notify();
  }
}
