import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database/database.dart';
import '../data/repositories/host_repository.dart';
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

/// Maximum number of startup auto-reconnect attempts that work in parallel.
const _maxConcurrentStartupReconnects = 4;

/// How long opening a socket counts as work. Hosts that nobody answers for
/// would otherwise hold back the reachable ones until they time out.
const _startupReconnectSocketAllowance = Duration(seconds: 1);

/// Maximum number of startup auto-reconnect attempts that sign in to one server
/// at a time, stalled ones included. OpenSSH starts to refuse them at 10.
const _maxStartupLoginsPerServer = 8;

/// Coordinates persisting currently open hosts and reconnecting them on launch
/// when the app closed without an explicit disconnect or app exit.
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
    this.identity,
    this.projectIdentity,
  });

  final String? projectIdentity;

  String? identity;
  bool forwardingHeld;
}

class _InFlightRestore {
  _InFlightRestore({required this.token});

  final SshConnectionCancellationToken token;
  Object? owner;
}

/// Computes an opaque identity digest for [host] so a restored entry never
/// connects to a different server after a host edit, deletion, or replacement.
@visibleForTesting
String openHostRestoreIdentity(Host host) =>
    computeOpenHostRestoreIdentity(host);

/// Tracks open SSH hosts and restores them on cold start after an unexpected
/// close (OS background kill, crash, or reboot).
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
      } else if (next == AuthState.locked) {
        _cancelInFlightRestores();
      }
    });
    _settingSubscription = _ref.listen<bool>(
      autoReconnectOpenHostsNotifierProvider,
      (previous, next) {
        if (previous == next) return;
        if (!next) {
          _startupRestoreGeneration++;
          _cancelInFlightRestores();
          _backgroundLosses.clear();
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
          _backgroundLosses.clear();
          _trackedHostOrder.clear();
        }
      },
    );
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

  /// Keep all projects when a shared transport drops in the background.
  /// The disconnect callbacks arrive one logical session at a time.
  final Map<int, List<_TrackedConnection>> _backgroundLosses = {};
  final Map<int, _InFlightRestore> _inFlightRestores = {};

  /// Hosts touched by a manual connect or explicit disconnect during startup
  /// recovery so queued restore workers never reconnect them afterward.
  final Set<int> _supersededRestoreHostIds = {};

  late final VoidCallback _removeLifecycleListener;
  late final ProviderSubscription<AuthState> _authSubscription;
  late final ProviderSubscription<bool> _settingSubscription;
  late final ProviderSubscription<Object> _settingsGenerationSubscription;

  int? _startingRestoreHostId;
  int _persistRevision = 0;
  int _startupRestoreGeneration = 0;
  bool _isBackgrounded = false;
  bool _isExplicitExit = false;
  bool _startupRestoreTriggered = false;
  bool _disposed = false;
  Future<void>? _startupRestoreFuture;

  /// Waits for any in-flight startup restore and queued storage writes.
  @visibleForTesting
  Future<void> flushForTesting() async {
    final startup = _startupRestoreFuture;
    if (startup != null) {
      await startup;
    }
    await _writes.run(() async {});
  }

  /// Disposes listeners and cancels any in-flight startup reconnects.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _startupRestoreGeneration++;
    _cancelInFlightRestores();
    _removeLifecycleListener();
    _authSubscription.close();
    _settingSubscription.close();
    _settingsGenerationSubscription.close();
  }

  /// Updates tracking for an [AppLifecycleState] transition.
  void handleLifecycleStateChanged(AppLifecycleState state) {
    if (_disposed) return;
    switch (state) {
      case AppLifecycleState.resumed:
        _isBackgrounded = false;
        if (_isExplicitExit) {
          _isExplicitExit = false;
          if (_connectedConnectionsByHost.isNotEmpty) {
            _restoreTrackedOrderFromConnected();
            _schedulePersist();
          }
        }
        return;
      case AppLifecycleState.inactive:
        _isBackgrounded = false;
        return;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _isBackgrounded = true;
        return;
      case AppLifecycleState.detached:
        _isBackgrounded = true;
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

  /// Prunes hosts that dropped while backgrounded once resume liveness probes
  /// have completed, unless they have reconnected or are actively reconnecting.
  void syncAfterResumeProbe() {
    if (_disposed ||
        _isBackgrounded ||
        _isExplicitExit ||
        _backgroundLosses.isEmpty) {
      return;
    }
    var changed = false;
    for (final hostId in _backgroundLosses.keys.toList(growable: false)) {
      if (_reconcileBackgroundLostHost(hostId)) {
        changed = true;
      }
    }
    if (changed) {
      _schedulePersist();
    }
  }

  bool _reconcileBackgroundLostHost(int hostId) {
    if (!_backgroundLosses.containsKey(hostId)) return false;
    if (_connectedConnectionsByHost.containsKey(hostId)) {
      _backgroundLosses.remove(hostId);
      return true;
    }
    final sessions = _ref.read(activeSessionsProvider.notifier);
    if (sessions.getConnectionAttempt(hostId)?.isInProgress == true) {
      return false;
    }
    _backgroundLosses.remove(hostId);
    return _trackedHostOrder.remove(hostId);
  }

  /// Marks an explicit whole-app close, cancelling in-flight startup restores
  /// and clearing the persisted open-hosts list before exit.
  Future<void> handleExplicitAppExit() async {
    if (_disposed) return;
    _isExplicitExit = true;
    _startupRestoreGeneration++;
    _cancelInFlightRestores();
    _backgroundLosses.clear();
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
        _supersededRestoreHostIds.add(hostId);
        inFlight?.token.cancel();
        return;
      case ActiveSessionAttemptSettledEvent(:final hostId):
        if (_isBackgrounded || _isExplicitExit) return;
        if (_reconcileBackgroundLostHost(hostId)) {
          _schedulePersist();
        }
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
        if (!_inFlightRestores.containsKey(hostId)) {
          _supersededRestoreHostIds.add(hostId);
        }
        final connections = _connectedConnectionsByHost.putIfAbsent(
          hostId,
          () => <int, _TrackedConnection>{},
        );
        connections[connectionId] = _TrackedConnection(
          identity: hostIdentity,
          projectIdentity: projectIdentity,
          forwardingHeld: forwardingHeld,
        );
        if (_isExplicitExit) return;
        _backgroundLosses.remove(hostId);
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
        if (explicit) {
          _supersededRestoreHostIds.add(hostId);
        }
        final connections = _connectedConnectionsByHost[hostId];
        final removed = connections?.remove(connectionId);
        if (connections != null && connections.isEmpty) {
          _connectedConnectionsByHost.remove(hostId);
        }
        if (_isExplicitExit) return;
        if (!explicit &&
            _isBackgrounded &&
            _trackedHostOrder.contains(hostId) &&
            removed != null &&
            !removed.forwardingHeld) {
          (_backgroundLosses[hostId] ??= []).add(removed);
        }
        if (_connectedConnectionsByHost.containsKey(hostId)) {
          // A surviving sibling connection may belong to an older identity or
          // carry a forwarding hold; re-evaluate and re-persist immediately.
          _schedulePersist();
          return;
        }
        if (!explicit && _isBackgrounded) {
          if (!_backgroundLosses.containsKey(hostId) &&
              _trackedHostOrder.remove(hostId)) {
            _schedulePersist();
          }
          return;
        }
        _backgroundLosses.remove(hostId);
        if (_trackedHostOrder.remove(hostId)) {
          _schedulePersist();
        }
        return;
      case ActiveSessionsClearedEvent():
        _startupRestoreGeneration++;
        _cancelInFlightRestores();
        _connectedConnectionsByHost.clear();
        _backgroundLosses.clear();
        if (_trackedHostOrder.isNotEmpty) {
          _trackedHostOrder.clear();
          _schedulePersist();
        } else if (!_isExplicitExit) {
          unawaited(_clearPersistedHosts());
        }
        return;
    }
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
                    in _backgroundLosses[hostId] ??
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
              ...?_backgroundLosses[hostId],
            ])
              if (!connection.forwardingHeld &&
                  connection.identity == identity &&
                  connection.projectIdentity != null)
                connection.projectIdentity!,
          },
        ),
  ];

  String? _establishedIdentityForHost(int hostId) {
    final connections = _connectedConnectionsByHost[hostId];
    if (connections != null && connections.isNotEmpty) {
      for (final connection
          in connections.values.toList(growable: false).reversed) {
        if (!connection.forwardingHeld && connection.identity != null) {
          return connection.identity;
        }
      }
      return null;
    }
    return _backgroundLosses[hostId]?.lastOrNull?.identity;
  }

  void _restoreTrackedOrderFromConnected() {
    _trackedHostOrder
      ..clear()
      ..addAll(_connectedConnectionsByHost.keys.take(maxPersistedOpenHosts));
  }

  void _cancelInFlightRestores() {
    for (final restore in _inFlightRestores.values.toList(growable: false)) {
      restore.token.cancel();
    }
    _inFlightRestores.clear();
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

  bool _isStartupRestoreActive(int generation) =>
      !_disposed &&
      !_isExplicitExit &&
      generation == _startupRestoreGeneration &&
      canContinue(_ref.read(authStateProvider)) &&
      _ref.read(autoReconnectOpenHostsNotifierProvider);

  Future<void> _runStartupRestore(int generation) async {
    if (_disposed ||
        _isExplicitExit ||
        generation != _startupRestoreGeneration) {
      return;
    }
    if (!canContinue(_ref.read(authStateProvider))) return;

    final enabled = await _ref
        .read(autoReconnectOpenHostsNotifierProvider.notifier)
        .initializedValue();
    if (_disposed ||
        _isExplicitExit ||
        generation != _startupRestoreGeneration) {
      return;
    }
    if (!enabled) {
      await _clearPersistedHosts();
      return;
    }

    final settings = _ref.read(settingsServiceProvider);
    final raw = await settings.getJson(SettingKeys.openHostsRestore);
    if (!_isStartupRestoreActive(generation)) return;
    final stored = _decodeStoredHosts(raw);
    if (stored.isEmpty) {
      if (raw != null && _trackedHostOrder.isEmpty) {
        await _clearPersistedHosts();
      }
      return;
    }

    // Consume the snapshot durably before starting reconnects so a crash or
    // unreachable host never loops across launches. Any host that connects is
    // written back automatically through ActiveSessionConnectedEvent.
    final consumed = await _consumeStartupSnapshot(generation);
    if (!consumed || !_isStartupRestoreActive(generation)) return;

    final hostRepository = _ref.read(hostRepositoryProvider);
    final sessions = _ref.read(activeSessionsProvider.notifier);
    final entriesToReconnect = <_StoredOpenHost>[];
    for (final entry in stored) {
      if (!_isStartupRestoreActive(generation)) return;
      if (_supersededRestoreHostIds.contains(entry.hostId) ||
          sessions.isHostRouteInUse(entry.hostId)) {
        continue;
      }
      final host = await hostRepository.getById(entry.hostId);
      if (host == null ||
          isAppReviewDemoHost(host) ||
          computeOpenHostRestoreIdentity(host) != entry.identity) {
        continue;
      }
      entriesToReconnect.add(entry);
    }

    if (entriesToReconnect.isEmpty || !_isStartupRestoreActive(generation)) {
      return;
    }

    DiagnosticsLogService.instance.info(
      'session.restore',
      'startup_restore_start',
      fields: {'hostCount': entriesToReconnect.length},
    );

    final monetizationState =
        _ref.read(monetizationStateProvider).asData?.value ??
        _ref.read(monetizationServiceProvider).currentState;
    final useHostThemeOverrides = monetizationState.allowsFeature(
      MonetizationFeature.hostSpecificThemes,
    );

    final queue = _RestoreQueue();
    await Future.wait([
      for (final entry in entriesToReconnect)
        queue.run(
          (pacer) => _reconnectHost(
            entry,
            generation: generation,
            useHostThemeOverrides: useHostThemeOverrides,
            pacer: pacer,
          ),
        ),
    ]);
  }

  Future<void> _reconnectHost(
    _StoredOpenHost entry, {
    required int generation,
    required bool useHostThemeOverrides,
    required SshConnectionPacer pacer,
  }) async {
    if (!_isStartupRestoreActive(generation)) return;
    final hostId = entry.hostId;
    if (_supersededRestoreHostIds.contains(hostId)) return;
    final sessions = _ref.read(activeSessionsProvider.notifier);
    if (sessions.isHostRouteInUse(hostId)) return;

    // Revalidate immediately before connecting so a host edited while queued
    // behind slower workers is skipped before opening any socket. The token
    // also carries expectedHostIdentity so SshService.connectToHost rechecks
    // the exact row it loads.
    final host = await _ref.read(hostRepositoryProvider).getById(hostId);
    if (!_isStartupRestoreActive(generation) ||
        _supersededRestoreHostIds.contains(hostId) ||
        sessions.isHostRouteInUse(hostId) ||
        host == null ||
        isAppReviewDemoHost(host) ||
        computeOpenHostRestoreIdentity(host) != entry.identity) {
      return;
    }

    final token = SshConnectionCancellationToken.forAutoRestore(
      expectedHostIdentity: entry.identity,
      restoreProjects: entry.projects,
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
        useHostThemeOverrides: useHostThemeOverrides,
      );
    } finally {
      _startingRestoreHostId = null;
    }
    restore.owner ??= sessions.connectionProgressOwner(hostId);

    try {
      final result = await pending;
      if (_disposed) return;
      if (!result.success &&
          identical(sessions.connectionProgressOwner(hostId), restore.owner)) {
        sessions.clearConnectionAttempt(hostId);
      }
      DiagnosticsLogService.instance.info(
        'session.restore',
        'host_reconnect_finished',
        fields: {
          'hostId': hostId,
          'success': result.success,
          'cancelled': result.cancelled,
        },
      );
    } on Object catch (error) {
      if (!_disposed &&
          identical(sessions.connectionProgressOwner(hostId), restore.owner)) {
        sessions.clearConnectionAttempt(hostId);
      }
      DiagnosticsLogService.instance.warning(
        'session.restore',
        'host_reconnect_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
    } finally {
      if (identical(_inFlightRestores[hostId], restore)) {
        _inFlightRestores.remove(hostId);
      }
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

  /// Has waited for its socket longer than [_startupReconnectSocketAllowance],
  /// or waits for others that sign in to the same server.
  stalled,

  /// Has a socket and waits to start the handshake on it.
  waiting,
  handshaking,
}

/// Lets [_maxConcurrentStartupReconnects] startup reconnects work at a time,
/// in order.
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
      _maxConcurrentStartupReconnects;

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
        _maxStartupLoginsPerServer;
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
      _startupReconnectSocketAllowance,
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
          _maxConcurrentStartupReconnects &&
      _queue._attempts.firstWhere(
            (attempt) => attempt._phase == _RestorePhase.waiting,
          ) ==
          this;

  void _enter(_RestorePhase phase) {
    _phase = phase;
    _queue._notify();
  }
}
