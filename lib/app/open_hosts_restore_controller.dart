import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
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

/// Maximum number of startup auto-reconnect attempts run in parallel.
const _maxConcurrentStartupReconnects = 4;

/// Coordinates persisting currently open hosts and reconnecting them on launch
/// when the app closed without an explicit disconnect or app exit.
final openHostsRestoreControllerProvider = Provider<OpenHostsRestoreController>(
  (ref) {
    final controller = OpenHostsRestoreController(ref);
    ref.onDispose(controller.dispose);
    return controller;
  },
);

typedef _StoredOpenHost = ({int hostId, String identity});

class _InFlightRestore {
  _InFlightRestore({required this.token});

  final SshConnectionCancellationToken token;
  Object? owner;
}

/// Computes an opaque identity digest for [host] so a restored entry never
/// connects to a different server after a host edit, deletion, or replacement.
@visibleForTesting
String openHostRestoreIdentity(Host host) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          host.id,
          host.createdAt.millisecondsSinceEpoch,
          host.hostname,
          host.port,
          host.username,
          host.keyId,
          host.jumpHostId,
        ]),
      ),
    )
    .toString();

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
          _cancelInFlightRestores();
          _backgroundLostHostIds.clear();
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
          _backgroundLostHostIds.clear();
          _trackedHostOrder.clear();
        }
      },
    );
    _scheduleStartupRestoreIfReady();
  }

  final Ref _ref;
  final _writes = SerialTaskQueue();
  final Map<int, Set<int>> _connectedConnectionsByHost = {};
  final List<int> _trackedHostOrder = [];
  final Set<int> _backgroundLostHostIds = {};
  final Map<int, _InFlightRestore> _inFlightRestores = {};

  late final VoidCallback _removeLifecycleListener;
  late final ProviderSubscription<AuthState> _authSubscription;
  late final ProviderSubscription<bool> _settingSubscription;
  late final ProviderSubscription<Object> _settingsGenerationSubscription;

  int? _startingRestoreHostId;
  int _persistRevision = 0;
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
        unawaited(handleExplicitAppExit());
        return;
    }
  }

  /// Prunes hosts that dropped while backgrounded once resume liveness probes
  /// have completed, unless they have reconnected or are actively reconnecting.
  void syncAfterResumeProbe() {
    if (_disposed ||
        _isBackgrounded ||
        _isExplicitExit ||
        _backgroundLostHostIds.isEmpty) {
      return;
    }
    final sessions = _ref.read(activeSessionsProvider.notifier);
    var changed = false;
    for (final hostId in _backgroundLostHostIds.toList(growable: false)) {
      if (_connectedConnectionsByHost.containsKey(hostId)) {
        _backgroundLostHostIds.remove(hostId);
        continue;
      }
      if (sessions.getConnectionAttempt(hostId)?.isInProgress == true) {
        continue;
      }
      _backgroundLostHostIds.remove(hostId);
      if (_trackedHostOrder.remove(hostId)) {
        changed = true;
      }
    }
    if (changed) {
      _schedulePersist();
    }
  }

  /// Marks an explicit whole-app close, cancelling in-flight startup restores
  /// and clearing the persisted open-hosts list before exit.
  Future<void> handleExplicitAppExit() async {
    if (_disposed) return;
    _isExplicitExit = true;
    _cancelInFlightRestores();
    _backgroundLostHostIds.clear();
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
        if (inFlight != null && !identical(inFlight.owner, owner)) {
          inFlight.token.cancel();
        }
        return;
      case ActiveSessionConnectedEvent(
        :final hostId,
        :final connectionId,
        :final isDemo,
      ):
        if (isDemo) return;
        _connectedConnectionsByHost
            .putIfAbsent(hostId, () => <int>{})
            .add(connectionId);
        if (_isExplicitExit) return;
        _backgroundLostHostIds.remove(hostId);
        _trackedHostOrder
          ..remove(hostId)
          ..insert(0, hostId);
        if (_trackedHostOrder.length > maxPersistedOpenHosts) {
          _trackedHostOrder.removeRange(
            maxPersistedOpenHosts,
            _trackedHostOrder.length,
          );
        }
        _schedulePersist();
        return;
      case ActiveSessionDisconnectedEvent(
        :final hostId,
        :final connectionId,
        :final explicit,
      ):
        final connections = _connectedConnectionsByHost[hostId];
        if (connections != null) {
          connections.remove(connectionId);
          if (connections.isEmpty) {
            _connectedConnectionsByHost.remove(hostId);
          }
        }
        if (_isExplicitExit) return;
        if (_connectedConnectionsByHost.containsKey(hostId)) {
          return;
        }
        if (!explicit && _isBackgrounded) {
          if (_trackedHostOrder.contains(hostId)) {
            _backgroundLostHostIds.add(hostId);
          }
          return;
        }
        _backgroundLostHostIds.remove(hostId);
        if (_trackedHostOrder.remove(hostId)) {
          _schedulePersist();
        }
        return;
      case ActiveSessionsClearedEvent():
        _connectedConnectionsByHost.clear();
        _backgroundLostHostIds.clear();
        if (_trackedHostOrder.isNotEmpty) {
          _trackedHostOrder.clear();
          _schedulePersist();
        } else if (!_isExplicitExit) {
          unawaited(_clearPersistedHosts());
        }
        return;
    }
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
    final hostIds = List<int>.unmodifiable(_trackedHostOrder);
    _writes.run(() => _persistHostIds(hostIds, revision: revision)).catchError((
      Object error,
    ) {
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

  Future<void> _persistHostIds(
    List<int> hostIds, {
    required int revision,
  }) async {
    if (_disposed || revision != _persistRevision) return;
    final settings = _ref.read(settingsServiceProvider);
    final enabled = await _ref
        .read(autoReconnectOpenHostsNotifierProvider.notifier)
        .initializedValue();
    if (_disposed || revision != _persistRevision) return;
    if (_isExplicitExit || !enabled || hostIds.isEmpty) {
      await settings.delete(SettingKeys.openHostsRestore);
      return;
    }

    final hostRepository = _ref.read(hostRepositoryProvider);
    final entries = <Map<String, Object>>[];
    for (final hostId in hostIds) {
      if (_disposed || revision != _persistRevision || _isExplicitExit) return;
      final host = await hostRepository.getById(hostId);
      if (host == null || isAppReviewDemoHost(host)) continue;
      entries.add(<String, Object>{
        'id': host.id,
        'identity': openHostRestoreIdentity(host),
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
    final future = Future<void>.microtask(_runStartupRestore)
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

  Future<void> _runStartupRestore() async {
    if (_disposed || _isExplicitExit) return;
    if (!canContinue(_ref.read(authStateProvider))) return;

    final enabled = await _ref
        .read(autoReconnectOpenHostsNotifierProvider.notifier)
        .initializedValue();
    if (_disposed || _isExplicitExit) return;
    if (!enabled) {
      await _clearPersistedHosts();
      return;
    }

    final settings = _ref.read(settingsServiceProvider);
    final raw = await settings.getJson(SettingKeys.openHostsRestore);
    if (_disposed || _isExplicitExit) return;
    final stored = _decodeStoredHosts(raw);
    if (stored.isEmpty) {
      if (raw != null && _trackedHostOrder.isEmpty) {
        await _clearPersistedHosts();
      }
      return;
    }

    // Consume the snapshot before starting reconnects so a crash or unreachable
    // host never loops across launches. Any host that connects is written back
    // automatically through ActiveSessionConnectedEvent.
    if (_trackedHostOrder.isEmpty) {
      await _clearPersistedHosts();
    } else {
      _schedulePersist();
      await _writes.run(() async {});
    }
    if (_disposed || _isExplicitExit) return;
    if (!canContinue(_ref.read(authStateProvider))) return;

    final hostRepository = _ref.read(hostRepositoryProvider);
    final sessions = _ref.read(activeSessionsProvider.notifier);
    final hostIdsToReconnect = <int>[];
    for (final entry in stored) {
      if (_disposed || _isExplicitExit) return;
      if (sessions.isHostRouteInUse(entry.hostId)) continue;
      final host = await hostRepository.getById(entry.hostId);
      if (host == null ||
          isAppReviewDemoHost(host) ||
          openHostRestoreIdentity(host) != entry.identity) {
        continue;
      }
      hostIdsToReconnect.add(host.id);
    }

    if (hostIdsToReconnect.isEmpty || _disposed || _isExplicitExit) {
      return;
    }

    DiagnosticsLogService.instance.info(
      'session.restore',
      'startup_restore_start',
      fields: {'hostCount': hostIdsToReconnect.length},
    );

    final monetizationState =
        _ref.read(monetizationStateProvider).asData?.value ??
        _ref.read(monetizationServiceProvider).currentState;
    final useHostThemeOverrides = monetizationState.allowsFeature(
      MonetizationFeature.hostSpecificThemes,
    );

    var nextIndex = 0;
    final workerCount =
        hostIdsToReconnect.length < _maxConcurrentStartupReconnects
        ? hostIdsToReconnect.length
        : _maxConcurrentStartupReconnects;

    Future<void> runWorker() async {
      while (nextIndex < hostIdsToReconnect.length) {
        if (_disposed ||
            _isExplicitExit ||
            !canContinue(_ref.read(authStateProvider))) {
          return;
        }
        final hostId = hostIdsToReconnect[nextIndex++];
        await _reconnectHost(
          hostId,
          useHostThemeOverrides: useHostThemeOverrides,
        );
      }
    }

    await Future.wait(List.generate(workerCount, (_) => runWorker()));
  }

  Future<void> _reconnectHost(
    int hostId, {
    required bool useHostThemeOverrides,
  }) async {
    if (_disposed || _isExplicitExit) return;
    final sessions = _ref.read(activeSessionsProvider.notifier);
    if (sessions.isHostRouteInUse(hostId)) return;

    final token = SshConnectionCancellationToken(
      allowInteractivePrompts: false,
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
      result.add((hostId: id, identity: identity));
      if (result.length >= maxPersistedOpenHosts) break;
    }
    return result;
  }
}
