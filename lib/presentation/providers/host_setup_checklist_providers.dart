import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/acp_recent_session.dart';
import '../../domain/services/acp_recent_sessions_service.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/host_setup_checklist_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import 'entity_list_providers.dart';

/// Persisted checklist state for every host.
final hostSetupPersistedStateProvider =
    AsyncNotifierProvider<
      HostSetupPersistedStateNotifier,
      Map<int, HostSetupPersistedState>
    >(HostSetupPersistedStateNotifier.new);

/// Loads persisted checklist state and applies changes to it.
class HostSetupPersistedStateNotifier
    extends AsyncNotifier<Map<int, HostSetupPersistedState>> {
  @override
  Future<Map<int, HostSetupPersistedState>> build() {
    ref.watch(settingsGenerationProvider);
    return ref.watch(hostSetupChecklistStoreProvider).load();
  }

  /// Records [steps] as done for [hostId].
  Future<void> markDone(int hostId, Set<HostSetupStep> steps) async {
    if (steps.isEmpty) return;
    final store = ref.read(hostSetupChecklistStoreProvider);
    await store.markDone(hostId, steps);
    if (ref.mounted) ref.invalidateSelf();
  }

  /// Dismisses the invitation for this host, including on future connections.
  Future<void> dismiss(int hostId) async {
    await ref.read(hostSetupChecklistStoreProvider).dismiss(hostId);
    if (ref.mounted) ref.invalidateSelf();
  }
}

/// Hosts where a native agent session has started, which proves an agent
/// there is signed in. The ACP manager records a recent entry as soon as a
/// session starts, and every recorded change reads the list again.
final hostIdsWithAgentSessionsProvider = FutureProvider<Set<int>>((ref) async {
  ref.watch(settingsGenerationProvider);
  // A one-shot read refreshed on each write, rather than a watched query,
  // so widget tests don't leave a stream-query timer behind.
  final revision = ref.watch(acpRecentSessionsServiceProvider).revision;
  void refresh() => ref.invalidateSelf();
  revision.addListener(refresh);
  ref.onDispose(() => revision.removeListener(refresh));
  return _decodeRecentHostIds(
    await ref
        .watch(settingsServiceProvider)
        .getString(SettingKeys.acpRecentSessions),
  );
});

Set<int> _decodeRecentHostIds(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const {};
    return {
      for (final entry in decoded)
        if (AcpRecentSessionRef.tryFromJson(entry) case final ref?) ref.hostId,
    };
  } on FormatException {
    return const {};
  }
}

/// The first connected connection for a host, if any.
final hostConnectedConnectionIdProvider = Provider.autoDispose
    .family<int?, int>((ref, hostId) {
      final sessions = ref.read(activeSessionsProvider.notifier);
      return ref.watch(
        activeSessionsProvider.select(
          (states) => sessions
              .getConnectionsForHost(hostId)
              .firstWhereOrNull(
                (id) => states[id] == SshConnectionState.connected,
              ),
        ),
      );
    });

/// In-memory probe results, keyed by host ID.
final hostSetupProbeResultsProvider =
    NotifierProvider<
      HostSetupProbeResultsNotifier,
      Map<int, HostSetupProbeResult>
    >(HostSetupProbeResultsNotifier.new);

/// Runs checklist probes once per connection and remembers their results.
class HostSetupProbeResultsNotifier
    extends Notifier<Map<int, HostSetupProbeResult>> {
  final _inFlight = <int>{};

  @override
  Map<int, HostSetupProbeResult> build() => const {};

  /// Probes [connectionId] for [hostId] unless it already ran.
  Future<void> ensureProbed(int hostId, int connectionId) async {
    if (state[hostId]?.connectionId == connectionId ||
        !_inFlight.add(connectionId)) {
      return;
    }
    final HostSetupProbeResult result;
    try {
      final session = ref.read(sshServiceProvider).getSession(connectionId);
      if (session == null) return;
      result = await ref.read(hostSetupProberProvider).probe(session);
    } finally {
      // Once the result is visible, Check again must be able to start a
      // fresh probe even while the completed steps are still being saved.
      _inFlight.remove(connectionId);
    }
    if (!ref.mounted ||
        ref.read(hostConnectedConnectionIdProvider(hostId)) != connectionId) {
      return;
    }
    state = {...state, hostId: result};
    ref.invalidate(hostIdsWithAgentSessionsProvider);
    await ref.read(hostSetupPersistedStateProvider.notifier).markDone(hostId, {
      if (result.monkeyMuxInstalled ?? false) HostSetupStep.monkeyMux,
      if (result.agentsDetected ?? false) HostSetupStep.agents,
    });
  }

  /// Forgets [hostId]'s probe so the next connected build checks again.
  void forget(int hostId) {
    if (!state.containsKey(hostId)) return;
    state = Map.of(state)..remove(hostId);
  }
}

/// The setup checklist for one host, or null when there is none to show (the
/// host is gone, is the App Review demo host, or state is still loading).
final hostSetupChecklistProvider = Provider.autoDispose
    .family<HostSetupChecklist?, int>((ref, hostId) {
      final host = ref.watch(
        allHostsProvider.select(
          (hosts) =>
              hosts.asData?.value.firstWhereOrNull((host) => host.id == hostId),
        ),
      );
      if (host == null || isAppReviewDemoHost(host)) return null;
      final persisted = ref.watch(
        hostSetupPersistedStateProvider.select(
          (value) => value.whenData((states) => states[hostId]),
        ),
      );
      final recentsLoaded = ref.watch(
        hostIdsWithAgentSessionsProvider.select((value) => value.hasValue),
      );
      if (!persisted.hasValue || !recentsLoaded) return null;
      // Only completed steps survive a disconnect. A negative probe belongs
      // to its SSH connection, even while the next probe is still pending.
      final connectionId = ref.watch(hostConnectedConnectionIdProvider(hostId));
      final probe = ref.watch(
        hostSetupProbeResultsProvider.select((results) => results[hostId]),
      );
      return computeHostSetupChecklist(
        host: host,
        persisted: persisted.value ?? const HostSetupPersistedState(),
        probe: probe?.connectionId == connectionId ? probe : null,
        hasAgentSession: ref.watch(
          hostIdsWithAgentSessionsProvider.select(
            (ids) => ids.value?.contains(hostId) ?? false,
          ),
        ),
      );
    });
