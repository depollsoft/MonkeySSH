import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/host_repository.dart';
import '../models/host_agent_features.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_service.dart';
import 'ssh_service.dart';

/// Reads a saved host's agent feature flags on demand.
///
/// Missing hosts and failed reads return default (disabled) flags so a
/// transient database error never reuses an earlier grant or enables remote
/// host automation.
final hostAgentFeaturesReaderProvider =
    Provider<Future<HostAgentFeatures> Function(int hostId)>((ref) {
      final repository = ref.watch(hostRepositoryProvider);
      return (hostId) async {
        try {
          return await repository.getAgentFeatures(hostId) ??
              const HostAgentFeatures();
        } on Object {
          return const HostAgentFeatures();
        }
      };
    });

/// Watches a single host's agent feature flags without decrypting secrets.
final hostAgentFeaturesProvider = StreamProvider.autoDispose
    .family<HostAgentFeatures, int>((ref, hostId) {
      final repository = ref.watch(hostRepositoryProvider);
      return repository.watchAgentFeatures(hostId);
    });

/// Watches all saved hosts' agent feature flags keyed by host ID.
final allHostAgentFeaturesProvider =
    StreamProvider<Map<int, HostAgentFeatures>>(
      (ref) => ref.watch(hostRepositoryProvider).watchAllAgentFeatures(),
    );

/// Coordinates per-host MonkeyMux workspace orchestrator policy across live
/// setting changes, newly reachable SSH connections, and policy-bearing ACP
/// handshakes.
///
/// Per-host live updates are serialized so an older enable can never overtake
/// a newer disable or fail-closed stream error. Policy-bearing ACP handshakes
/// (`hello` and `start_acp_bridge`) acquire an [OrchestratorMcpHandshakeLease]
/// after channel/helper setup, wait for any in-flight live sync on the host,
/// and re-apply the current policy if a revocation or update overlaps the
/// in-flight handshake.
class HostOrchestratorPolicyCoordinator {
  /// Creates a per-host orchestrator policy coordinator.
  HostOrchestratorPolicyCoordinator({
    required SshService sshService,
    required MonkeyMuxService monkeyMux,
    required Future<HostAgentFeatures> Function(int hostId) readHostFeatures,
    Map<int, HostAgentFeatures>? initialFeatures,
    bool initialHadStreamError = false,
  }) : _sshService = sshService,
       _monkeyMux = monkeyMux,
       _readHostFeatures = readHostFeatures,
       _latestByHost = initialFeatures,
       _hadStreamError = initialHadStreamError;

  final SshService _sshService;
  final MonkeyMuxService _monkeyMux;
  final Future<HostAgentFeatures> Function(int hostId) _readHostFeatures;

  Map<int, HostAgentFeatures>? _latestByHost;
  bool _hadStreamError;
  final _desiredByHost = <int, ({bool enabled, bool unverified})>{};
  final _inFlightHosts = <int>{};
  final _syncEpochByHost = <int, int>{};
  final _hostSyncIdleCompleters = <int, Completer<void>>{};
  final _policyRevisionByHost = <int, int>{};
  final _pendingConnectSyncHosts = <int>{};
  final _activeHandshakeCountsByHost = <int, int>{};
  final _verificationRetries = <int, Timer>{};
  var _nextRevision = 0;
  var _streamErrorRevision = 0;
  var _initialSnapshotRevision = 0;
  var _disposed = false;

  int _effectiveRevision(int hostId) => math.max(
    _policyRevisionByHost[hostId] ?? 0,
    math.max(_streamErrorRevision, _initialSnapshotRevision),
  );

  bool? _currentEffectivePolicy(int hostId) {
    if (_hadStreamError) return false;
    final currentMap = _latestByHost;
    if (currentMap == null) return null;
    return currentMap[hostId]?.agentOrchestrator ?? false;
  }

  void _bumpPolicyRevision(int hostId) {
    _policyRevisionByHost[hostId] = ++_nextRevision;
  }

  void _scheduleSync(int hostId, {required bool enabled}) {
    if (_disposed) return;
    _verificationRetries.remove(hostId)?.cancel();
    final epoch = (_syncEpochByHost[hostId] ?? 0) + 1;
    _syncEpochByHost[hostId] = epoch;
    // Refresh the reason as well as the value on the next verified snapshot,
    // even when it confirms that the host is off.
    if (_hadStreamError) _pendingConnectSyncHosts.add(hostId);
    _desiredByHost[hostId] = (enabled: enabled, unverified: _hadStreamError);
    if (!_inFlightHosts.add(hostId)) {
      return;
    }
    final idleCompleter = Completer<void>();
    _hostSyncIdleCompleters[hostId] = idleCompleter;
    unawaited(() async {
      try {
        while (!_disposed) {
          final target = _desiredByHost.remove(hostId);
          if (target == null) return;
          final runEpoch = _syncEpochByHost[hostId]!;
          DiagnosticsLogService.instance.debug(
            'mux.orchestrator',
            'sync_requested',
            fields: {
              'hostId': hostId,
              'enabled': target.enabled,
              'streamError': target.unverified,
            },
          );
          try {
            await syncHostOrchestratorMcpToConnectedSessions(
              sessions: _sshService.getSessionsForHost(hostId),
              monkeyMux: _monkeyMux,
              enabled: target.enabled,
              unverified: target.unverified,
              isStale: () => _disposed || _syncEpochByHost[hostId] != runEpoch,
            );
          } on Object {
            // Best-effort: keep draining any newer policy update for this host.
          }
        }
      } finally {
        _inFlightHosts.remove(hostId);
        if (identical(_hostSyncIdleCompleters[hostId], idleCompleter)) {
          _hostSyncIdleCompleters.remove(hostId);
        }
        if (!idleCompleter.isCompleted) {
          idleCompleter.complete();
        }
      }
    }());
  }

  /// Processes an update from [allHostAgentFeaturesProvider].
  void handleFeaturesUpdate(
    AsyncValue<Map<int, HostAgentFeatures>>? previous,
    AsyncValue<Map<int, HostAgentFeatures>> next,
  ) {
    if (_disposed) return;
    if (next.hasError) {
      final prevMap = _latestByHost ?? previous?.asData?.value;
      _latestByHost = null;
      _hadStreamError = true;
      _streamErrorRevision = ++_nextRevision;
      final hostsToDisable = <int>{
        if (prevMap != null)
          for (final entry in prevMap.entries)
            if (entry.value.agentOrchestrator) entry.key,
        ..._pendingConnectSyncHosts,
        ..._activeHandshakeCountsByHost.keys,
      };
      _pendingConnectSyncHosts.clear();
      for (final hostId in hostsToDisable) {
        _scheduleSync(hostId, enabled: false);
      }
      return;
    }
    final nextMap = next.asData?.value;
    if (nextMap == null) return;
    final prevMap = _latestByHost ?? previous?.asData?.value;
    final recovering = _hadStreamError;
    _hadStreamError = false;
    _latestByHost = nextMap;
    final pendingConnectHosts = Set<int>.of(_pendingConnectSyncHosts);
    _pendingConnectSyncHosts.clear();

    // Every recovered snapshot supersedes outstanding unverified leases,
    // including those for hosts that are now confirmed off.
    if (recovering) _initialSnapshotRevision = ++_nextRevision;
    if (prevMap == null) {
      if (recovering) {
        for (final entry in nextMap.entries) {
          if (entry.value.agentOrchestrator) {
            _bumpPolicyRevision(entry.key);
            _scheduleSync(entry.key, enabled: true);
            pendingConnectHosts.remove(entry.key);
          }
        }
      } else {
        _initialSnapshotRevision = ++_nextRevision;
      }
      for (final hostId in pendingConnectHosts) {
        _scheduleSync(
          hostId,
          enabled: nextMap[hostId]?.agentOrchestrator ?? false,
        );
      }
      return;
    }

    final hostIds = {...prevMap.keys, ...nextMap.keys};
    for (final hostId in hostIds) {
      final wasOrchestrator = prevMap[hostId]?.agentOrchestrator ?? false;
      final isOrchestrator = nextMap[hostId]?.agentOrchestrator ?? false;
      if (wasOrchestrator != isOrchestrator) {
        _bumpPolicyRevision(hostId);
        _scheduleSync(hostId, enabled: isOrchestrator);
        pendingConnectHosts.remove(hostId);
      }
    }
    for (final hostId in pendingConnectHosts) {
      _scheduleSync(
        hostId,
        enabled: nextMap[hostId]?.agentOrchestrator ?? false,
      );
    }
  }

  /// Synchronizes the current saved policy whenever an SSH connection becomes
  /// reachable (including plain SSH shells without a MonkeyMux attach).
  void handleActiveSessionsChanged(
    Map<int, SshConnectionState>? previous,
    Map<int, SshConnectionState> next,
  ) {
    if (_disposed) return;
    final newlyConnectedHosts = <int>{};
    for (final entry in next.entries) {
      if (entry.value != SshConnectionState.connected) continue;
      if (previous?[entry.key] == SshConnectionState.connected) continue;
      final session = _sshService.getSession(entry.key);
      if (session == null || session.isClosing) continue;
      newlyConnectedHosts.add(session.hostId);
    }
    for (final hostId in newlyConnectedHosts) {
      syncCurrentPolicyForHost(hostId);
    }
  }

  /// Pushes the current saved (or fail-closed) orchestrator policy to [hostId]
  /// if it is known, or queues the sync for the first feature snapshot.
  void syncCurrentPolicyForHost(int hostId) {
    if (_disposed) return;
    if (_hadStreamError) {
      _scheduleSync(hostId, enabled: false);
      return;
    }
    final currentMap = _latestByHost;
    if (currentMap == null) {
      _pendingConnectSyncHosts.add(hostId);
      return;
    }
    _scheduleSync(
      hostId,
      enabled: currentMap[hostId]?.agentOrchestrator ?? false,
    );
  }

  /// Resolves the freshest orchestrator policy for [hostId] right before a
  /// policy-bearing handshake frame is transmitted, coordinating with live
  /// synchronization so a delayed grant cannot overwrite a newer revocation.
  Future<OrchestratorMcpHandshakeLease> acquirePolicyHandshake(
    int hostId, {
    Future<bool?> Function()? readFlag,
  }) async {
    _verificationRetries.remove(hostId)?.cancel();
    var retried = false;
    while (true) {
      final inFlight = _hostSyncIdleCompleters[hostId];
      if (inFlight != null) {
        await inFlight.future;
      }
      if (_disposed) {
        return OrchestratorMcpHandshakeLease.unverified();
      }

      final revisionBefore = _effectiveRevision(hostId);
      bool? resolved;
      var unverified = _hadStreamError;
      if (_hadStreamError) {
        resolved = false;
      } else {
        try {
          resolved = readFlag != null
              ? await readFlag()
              : (await _readHostFeatures(hostId)).agentOrchestrator;
        } on Object catch (error) {
          // A handshake writes the policy for every open chat. If an
          // enabled host has a transient read error, verify once more.
          // Only a successful fresh read can grant access.
          final retry = !retried && _currentEffectivePolicy(hostId) == true;
          DiagnosticsLogService.instance.warning(
            'mux.orchestrator',
            'read_failed',
            fields: {
              'hostId': hostId,
              'errorType': error.runtimeType.toString(),
              'retry': retry,
            },
          );
          if (retry) {
            retried = true;
            continue;
          }
          resolved = false;
          unverified = true;
        }
      }

      if (_disposed) {
        return OrchestratorMcpHandshakeLease.unverified();
      }

      // If a live policy update, stream error, or sync started while we were
      // reading the saved flag, loop so we never transmit a stale value.
      if (_effectiveRevision(hostId) != revisionBefore ||
          _inFlightHosts.contains(hostId) ||
          _desiredByHost.containsKey(hostId)) {
        continue;
      }

      final effectiveEnabled = _hadStreamError ? false : resolved;
      final handshakeRevision = _effectiveRevision(hostId);
      DiagnosticsLogService.instance.debug(
        'mux.orchestrator',
        'handshake_policy',
        fields: {
          'hostId': hostId,
          'enabled': effectiveEnabled,
          'streamError': _hadStreamError,
          'snapshotEnabled': ?_latestByHost?[hostId]?.agentOrchestrator,
        },
      );
      _activeHandshakeCountsByHost[hostId] =
          (_activeHandshakeCountsByHost[hostId] ?? 0) + 1;

      void decrementActive() {
        final remaining = (_activeHandshakeCountsByHost[hostId] ?? 1) - 1;
        if (remaining <= 0) {
          _activeHandshakeCountsByHost.remove(hostId);
        } else {
          _activeHandshakeCountsByHost[hostId] = remaining;
        }
      }

      return OrchestratorMcpHandshakeLease(
        enabled: effectiveEnabled,
        unverified: unverified,
        onCancel: decrementActive,
        onComplete: () {
          decrementActive();
          if (_disposed) return;
          if (_effectiveRevision(hostId) == handshakeRevision) {
            if (unverified) {
              _pendingConnectSyncHosts.add(hostId);
              if (!_hadStreamError) _retryVerification(hostId, readFlag);
            }
          } else {
            final currentEnabled = _currentEffectivePolicy(hostId);
            if (effectiveEnabled != null &&
                currentEnabled != null &&
                (effectiveEnabled != currentEnabled ||
                    unverified != _hadStreamError)) {
              syncCurrentPolicyForHost(hostId);
            }
          }
        },
      );
    }
  }

  // A failed one-shot read need not cause another stream event. Try once
  // after the denial settles, without ever authorizing from the snapshot.
  void _retryVerification(int hostId, Future<bool?> Function()? readFlag) {
    _verificationRetries.remove(hostId)?.cancel();
    late final Timer retry;
    retry = Timer(const Duration(milliseconds: 500), () async {
      try {
        final enabled = readFlag != null
            ? await readFlag()
            : (await _readHostFeatures(hostId)).agentOrchestrator;
        if (!identical(_verificationRetries[hostId], retry) ||
            _disposed ||
            _hadStreamError ||
            enabled == null ||
            enabled != _currentEffectivePolicy(hostId)) {
          return;
        }
        _pendingConnectSyncHosts.remove(hostId);
        _scheduleSync(hostId, enabled: enabled);
      } on Object {
        // Stay denied until a verified snapshot or another handshake.
      } finally {
        if (identical(_verificationRetries[hostId], retry)) {
          _verificationRetries.remove(hostId);
        }
      }
    });
    _verificationRetries[hostId] = retry;
  }

  /// Disposes this coordinator and wakes any handshake waiters.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final retry in _verificationRetries.values) {
      retry.cancel();
    }
    _verificationRetries.clear();
    for (final completer in _hostSyncIdleCompleters.values) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
    _hostSyncIdleCompleters.clear();
  }
}

/// Provides the shared [HostOrchestratorPolicyCoordinator] wired to host
/// feature changes and SSH connection reachability.
final hostOrchestratorPolicyCoordinatorProvider =
    Provider<HostOrchestratorPolicyCoordinator>((ref) {
      final sshService = ref.watch(sshServiceProvider);
      final monkeyMux = ref.watch(monkeyMuxServiceProvider);
      final repository = ref.watch(hostRepositoryProvider);
      final initialFeatures = ref.read(allHostAgentFeaturesProvider);
      final coordinator = HostOrchestratorPolicyCoordinator(
        sshService: sshService,
        monkeyMux: monkeyMux,
        // Keep read failures distinct from explicit disables and missing rows.
        readHostFeatures: (hostId) async =>
            await repository.getAgentFeatures(hostId) ??
            const HostAgentFeatures(),
        initialFeatures: initialFeatures.asData?.value,
        initialHadStreamError: initialFeatures.hasError,
      );
      ref
        ..onDispose(coordinator.dispose)
        ..listen<AsyncValue<Map<int, HostAgentFeatures>>>(
          allHostAgentFeaturesProvider,
          coordinator.handleFeaturesUpdate,
        )
        ..listen<Map<int, SshConnectionState>>(
          activeSessionsProvider,
          coordinator.handleActiveSessionsChanged,
        );
      coordinator.handleActiveSessionsChanged(
        null,
        ref.read(activeSessionsProvider),
      );
      return coordinator;
    });

/// Keeps connected MonkeyMux hosts in sync when a host's workspace orchestrator
/// setting changes (through Host Edit or backup import) or when SSH becomes
/// reachable.
///
/// Listened to once at app startup via `ref.listenManual` so changes propagate
/// even before any native chat is opened.
final hostOrchestratorSyncProvider = Provider<void>((ref) {
  ref.watch(hostOrchestratorPolicyCoordinatorProvider);
});

/// Pushes an updated per-host orchestrator setting to connected SSH sessions
/// for a host, using attached MonkeyMux workspaces when present and falling
/// back to a host-level helper command over reachable SSH connections (for
/// example detached login shells or direct native ACP chat connections).
///
/// When [isStale] returns `true`, remaining fallback attempts are skipped so an
/// older sync never overwrites a newer policy update.
///
/// Best-effort: older MonkeyMux helpers, hosts without MonkeyMux installed,
/// and disconnected sessions are ignored.
Future<void> syncHostOrchestratorMcpToConnectedSessions({
  required Iterable<SshSession> sessions,
  required MonkeyMuxService monkeyMux,
  required bool enabled,
  bool unverified = false,
  bool Function()? isStale,
}) async {
  if (isStale?.call() ?? false) return;
  final openSessions = sessions
      .where((session) => !session.isClosing)
      .toList(growable: false);
  if (openSessions.isEmpty) return;

  final attached = <(SshSession, String)>[];
  final unattached = <SshSession>[];
  for (final session in openSessions) {
    final sessionName = MonkeyMuxService.workspaceName(session);
    if (sessionName != null && sessionName.isNotEmpty) {
      attached.add((session, sessionName));
    } else {
      unattached.add(session);
    }
  }

  var syncedHostPolicy = false;
  if (attached.isNotEmpty) {
    await Future.wait(
      attached.map((entry) async {
        if (isStale?.call() ?? false) return;
        final (session, sessionName) = entry;
        try {
          final applied = await monkeyMux.setOrchestratorMcp(
            session,
            sessionName,
            enabled: enabled,
            unverified: unverified,
          );
          if (applied) {
            syncedHostPolicy = true;
          }
        } on Object catch (error) {
          DiagnosticsLogService.instance.warning(
            'mux.orchestrator',
            'control_sync_failed',
            fields: {
              'enabled': enabled,
              'errorType': error.runtimeType.toString(),
            },
          );
        }
      }),
    );
  }

  if (syncedHostPolicy || (isStale?.call() ?? false)) return;

  final fallbackSessions = <SshSession>[
    ...unattached,
    for (final (session, _) in attached) session,
  ];
  for (final session in fallbackSessions) {
    if (isStale?.call() ?? false) return;
    if (session.isClosing) continue;
    try {
      final applied = await monkeyMux.setHostOrchestratorMcp(
        session,
        enabled: enabled,
        unverified: unverified,
      );
      if (applied) return;
    } on Object catch (error) {
      // A timeout can leave a remote helper still running during an attach.
      DiagnosticsLogService.instance.warning(
        'mux.orchestrator',
        'host_sync_failed',
        fields: {'enabled': enabled, 'errorType': error.runtimeType.toString()},
      );
    }
  }
}
