import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/host_repository.dart';
import '../models/host_agent_features.dart';
import 'monkeymux_service.dart';
import 'ssh_service.dart';

/// Reads a saved host's agent feature flags on demand.
///
/// Missing hosts return default (disabled) flags. Failed reads fall back to
/// the last good read, or disabled when none exists, so a transient database
/// error never turns on remote host automation.
final hostAgentFeaturesReaderProvider =
    Provider<Future<HostAgentFeatures> Function(int hostId)>((ref) {
      final repository = ref.watch(hostRepositoryProvider);
      final lastRead = <int, HostAgentFeatures>{};
      return (hostId) async {
        try {
          final features = await repository.getAgentFeatures(hostId);
          if (features == null) {
            lastRead.remove(hostId);
            return const HostAgentFeatures();
          }
          return lastRead[hostId] = features;
        } on Object {
          return lastRead[hostId] ?? const HostAgentFeatures();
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
