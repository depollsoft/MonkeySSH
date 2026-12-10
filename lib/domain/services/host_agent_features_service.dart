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
/// opened, and only pushes policy updates when a host's `agentOrchestrator`
/// value actually flips or when the database stream errors (fail-closed).
final hostOrchestratorSyncProvider = Provider<void>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final monkeyMux = ref.watch(monkeyMuxServiceProvider);
  var latestByHost = ref.read(allHostAgentFeaturesProvider).asData?.value;
  var hadStreamError = false;
  ref.listen<AsyncValue<Map<int, HostAgentFeatures>>>(
    allHostAgentFeaturesProvider,
    (previous, next) {
      if (next.hasError) {
        final prevMap = latestByHost ?? previous?.asData?.value;
        latestByHost = null;
        hadStreamError = true;
        if (prevMap != null) {
          for (final entry in prevMap.entries) {
            if (entry.value.agentOrchestrator) {
              unawaited(
                syncHostOrchestratorMcpToConnectedSessions(
                  sessions: sshService.getSessionsForHost(entry.key),
                  monkeyMux: monkeyMux,
                  enabled: false,
                ),
              );
            }
          }
        }
        return;
      }
      final nextMap = next.asData?.value;
      if (nextMap == null) return;
      final prevMap = latestByHost ?? previous?.asData?.value;
      final recovering = hadStreamError;
      hadStreamError = false;
      latestByHost = nextMap;
      if (prevMap == null) {
        if (!recovering) return;
        for (final entry in nextMap.entries) {
          if (entry.value.agentOrchestrator) {
            unawaited(
              syncHostOrchestratorMcpToConnectedSessions(
                sessions: sshService.getSessionsForHost(entry.key),
                monkeyMux: monkeyMux,
                enabled: true,
              ),
            );
          }
        }
        return;
      }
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

/// Pushes an updated per-host orchestrator setting to connected SSH sessions
/// for a host, using attached MonkeyMux workspaces when present and falling
/// back to a host-level helper command over reachable SSH connections (for
/// example detached login shells or direct native ACP chat connections).
///
/// Best-effort: older MonkeyMux helpers, hosts without MonkeyMux installed,
/// and disconnected sessions are ignored.
Future<void> syncHostOrchestratorMcpToConnectedSessions({
  required Iterable<SshSession> sessions,
  required MonkeyMuxService monkeyMux,
  required bool enabled,
}) async {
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
        final (session, sessionName) = entry;
        try {
          final applied = await monkeyMux.setOrchestratorMcp(
            session,
            sessionName,
            enabled: enabled,
          );
          if (applied) {
            syncedHostPolicy = true;
          }
        } on Object {
          // Best-effort: fall through to any remaining reachable sessions.
        }
      }),
    );
  }

  if (syncedHostPolicy) return;

  final fallbackSessions = <SshSession>[
    ...unattached,
    for (final (session, _) in attached) session,
  ];
  for (final session in fallbackSessions) {
    if (session.isClosing) continue;
    try {
      final applied = await monkeyMux.setHostOrchestratorMcp(
        session,
        enabled: enabled,
      );
      if (applied) return;
    } on Object {
      // Best-effort: try the next reachable SSH session for this host.
    }
  }
}
