import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/host_repository.dart';
import '../models/host_agent_features.dart';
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

/// Keeps connected MonkeyMux hosts in sync when a host's workspace orchestrator
/// setting changes (through Host Edit or backup import).
///
/// Read once at app startup so changes propagate even before any native chat is
/// opened, and only pushes `set_orchestrator_mcp` when a host's
/// `agentOrchestrator` value actually flips.
final hostOrchestratorSyncProvider = Provider<void>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final monkeyMux = ref.watch(monkeyMuxServiceProvider);
  var latestByHost = ref.read(allHostAgentFeaturesProvider).asData?.value;
  ref.listen<AsyncValue<Map<int, HostAgentFeatures>>>(
    allHostAgentFeaturesProvider,
    (previous, next) {
      final nextMap = next.asData?.value;
      if (nextMap == null) return;
      final prevMap = previous?.asData?.value ?? latestByHost;
      latestByHost = nextMap;
      if (prevMap == null) return;
      final hostIds = {...prevMap.keys, ...nextMap.keys};
      for (final hostId in hostIds) {
        final wasOrchestrator = prevMap[hostId]?.agentOrchestrator ?? false;
        final isOrchestrator = nextMap[hostId]?.agentOrchestrator ?? false;
        if (wasOrchestrator != isOrchestrator) {
          unawaited(
            syncHostOrchestratorMcpToConnectedSessions(
              sessions: sshService.getSessionsForHost(hostId),
              monkeyMux: monkeyMux,
              enabled: isOrchestrator,
            ),
          );
        }
      }
    },
  );
});

/// Pushes an updated per-host orchestrator setting to every currently open
/// MonkeyMux session in [sessions].
///
/// Best-effort: older MonkeyMux helpers or disconnected sessions are ignored.
Future<void> syncHostOrchestratorMcpToConnectedSessions({
  required Iterable<SshSession> sessions,
  required MonkeyMuxService monkeyMux,
  required bool enabled,
}) async {
  final futures = <Future<void>>[];
  for (final session in sessions) {
    if (session.isClosing) continue;
    final sessionName = MonkeyMuxService.workspaceName(session);
    if (sessionName == null || sessionName.isEmpty) continue;
    futures.add(
      monkeyMux
          .setOrchestratorMcp(session, sessionName, enabled: enabled)
          .catchError((Object _) {}),
    );
  }
  if (futures.isNotEmpty) {
    await Future.wait(futures);
  }
}
