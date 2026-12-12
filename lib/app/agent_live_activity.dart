import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../domain/models/acp_session_keys.dart';
import '../domain/models/acp_session_state.dart';
import '../domain/models/connection_attention.dart';
import '../domain/models/host_notifications.dart';
import '../domain/models/terminal_program_status.dart';
import '../domain/models/tmux_state.dart';
import '../domain/services/acp_session_manager.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/background_ssh_service.dart';
import '../domain/services/host_notification_prefs_reader.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/monkeymux_service.dart';
import '../domain/services/settings_service.dart';
import '../domain/services/ssh_service.dart';
import '../presentation/providers/connection_attention_provider.dart';

/// One confirmed workspace, read from the existing MonkeyMux observer.
typedef ActivityWorkspace = ({
  int hostId,
  int connectionId,
  String name,
  List<TmuxWindow> windows,
});

/// The route stays in memory on this device. Never serialize this record.
typedef AgentActivitySummary = ({int running, int requests, String? location});

const _empty = (running: 0, requests: 0, location: null);

/// Counts working sessions separately from requests blocking a session.
/// The only tap target is a unique waiting session, otherwise a unique
/// running session. The Connections list handles ambiguous destinations.
AgentActivitySummary summarizeAgentActivity({
  required List<AcpSessionState> sessions,
  required HostBridgeMetadata bridges,
  required Map<int, HostNotificationPrefs> connectedHosts,
  required Iterable<ActivityWorkspace> workspaces,
}) {
  final waiting = <String?>[];
  final working = <String?>[];
  var requests = 0;

  void add(int hostId, String? location, {int pending = 0}) {
    final prefs = connectedHosts[hostId];
    if (prefs == null) return;
    if (pending > 0) {
      if (!prefs.agentAttention) return;
      waiting.add(location);
      requests += pending;
    } else if (prefs.agentFinished) {
      working.add(location);
    }
  }

  final nativeWindows = <(int, String), (ActivityWorkspace, TmuxWindow)>{};
  final seenWindows = <(int, String, String)>{};
  for (final workspace in workspaces) {
    final hostId = workspace.hostId;
    for (final window in workspace.windows) {
      if (!seenWindows.add((hostId, workspace.name, window.stableKey))) {
        continue;
      }
      if (window.isNativeAcp) {
        nativeWindows[(hostId, window.nativeAcpBridgeId!)] = (
          workspace,
          window,
        );
        continue;
      }
      // As for agent notifications, only explicit OSC 7501 states count.
      // Never infer work from output, a title, a bell or an idle duration.
      final state = window.programStatus?.state;
      if (state != TerminalProgramState.working &&
          state != TerminalProgramState.blocked) {
        continue;
      }
      final location = !isValidTmuxWindowId(window.id ?? '')
          ? null
          : buildTmuxAlertTerminalLocation(
              TmuxAlertNotificationPayload(
                hostId: hostId,
                connectionId: workspace.connectionId,
                tmuxSessionName: workspace.name,
                windowIndex: window.index,
                windowId: window.id,
              ),
            );
      add(
        hostId,
        location,
        pending: state == TerminalProgramState.blocked ? 1 : 0,
      );
    }
  }

  String? chat(AcpSessionKey key) {
    if (key.acpSessionId.isEmpty || key.providerId.isEmpty) return null;
    final match = nativeWindows[(key.hostId, key.bridgeId)];
    return buildAgentChatLocation(
      hostId: key.hostId,
      providerId: key.providerId,
      bridgeId: key.bridgeId,
      acpSessionId: key.acpSessionId,
      connectionId: match?.$1.connectionId,
      tmuxSessionName: match?.$1.name,
      tmuxWindowIndex: match?.$2.index,
      tmuxWindowId: match?.$2.id,
    );
  }

  final attached = locallyAttachedBridges(sessions);
  final reported = <(int, String)>{
    for (final session in sessions)
      if (session.isLive && acpSessionWaitingReason(session) != null)
        (session.key.hostId, session.key.bridgeId),
  };
  for (final session in sessions) {
    final key = session.key;
    if (!connectedHosts.containsKey(key.hostId)) continue;
    final id = (key.hostId, key.bridgeId);
    if (!session.isLive && reported.contains(id)) continue;
    final bridge = bridges.bridge(key.hostId, key.bridgeId);
    final reason = acpSessionWaitingReason(
      session,
      bridge: bridge,
      attachedHere: attached.contains(id),
    );
    if (reason != null) {
      // A detached fork may retain already answered requests. Count the
      // host's aggregate at most once, never each fork's retained list.
      reported.add(id);
      final count = session.isLive
          ? session.pendingPermissions.length +
                session.pendingWrites.length +
                session.pendingElicitations.length
          : bridge?.pendingRequestCount ?? 0;
      add(key.hostId, chat(key), pending: count > 0 ? count : 1);
    } else if (nativeTurnState(session: session) == NativeTurnState.running) {
      add(key.hostId, chat(key));
    }
  }
  for (final MapEntry(key: hostId, value: host) in bridges.hosts.entries) {
    if (!connectedHosts.containsKey(hostId)) continue;
    for (final bridge in host.byId.values) {
      final id = (hostId, bridge.id);
      if (attached.contains(id) || reported.contains(id)) continue;
      final waiting = bridgeWaitingReason(bridge) != null;
      if (!waiting &&
          nativeTurnState(bridge: bridge) != NativeTurnState.running) {
        continue;
      }
      final key = AcpSessionKey.of(
        hostId: hostId,
        providerId: bridge.providerId ?? '',
        bridgeId: bridge.id,
        acpSessionId: bridge.sessionId ?? '',
      );
      add(hostId, chat(key), pending: waiting ? bridge.pendingRequestCount : 0);
    }
  }
  final targets = waiting.isNotEmpty ? waiting : working;
  return (
    running: working.length,
    requests: requests,
    location: targets.length == 1 ? targets.single : null,
  );
}

/// Rechecked when returning from iOS Settings.
final liveActivitiesAvailableProvider = FutureProvider<bool>(
  (ref) => BackgroundSshService.liveActivitiesEnabled(),
);

final _windowRevisionProvider = StreamProvider.autoDispose<int>((ref) {
  var revision = 0;
  return MonkeyMuxService.confirmedWindowsChanged.map((_) => ++revision);
});

final _summaryProvider = Provider.autoDispose<AgentActivitySummary>((ref) {
  final auth = ref.watch(authStateProvider);
  if (auth == AuthState.unknown ||
      auth == AuthState.locked ||
      !ref.watch(agentLiveActivityEnabledProvider) ||
      ref.watch(liveActivitiesAvailableProvider).value != true) {
    return _empty;
  }

  final states = ref.watch(activeSessionsProvider);
  final active = ref.read(activeSessionsProvider.notifier);
  final connections = [
    for (final entry in states.entries)
      if (entry.value == SshConnectionState.connected)
        if (active.getSession(entry.key) case final session?)
          if (!session.isClosing && !isAppReviewDemoSession(session)) session,
  ];
  final prefs = <int, HostNotificationPrefs>{
    for (final hostId in connections.map((s) => s.hostId).toSet())
      if (ref.watch(hostNotificationPrefsProvider(hostId)).asData?.value
          case final settings?)
        if (settings.agentAttention || settings.agentFinished) hostId: settings,
  };
  if (prefs.isEmpty) return _empty;

  final manager = ref.watch(acpSessionManagerProvider);
  ref.watch(
    acpSessionManagerStateProvider.select(
      (value) => AcpSessionsDigest([
        for (final session
            in value.asData?.value.sessions ?? manager.state.sessions)
          AcpSessionsDigest.coreFields(session),
      ]),
    ),
  );
  // The foreground list intentionally drops its cache when iOS hides the
  // app. That is not a report that a request was answered. Leave the last
  // observation to expire in ActivityKit, without retaining the bridge list
  // or polling in the background. Other changes (including lock, disconnect
  // and live client events) still recompute the aggregate immediately.
  ref.listen(connectionBridgeMetadataProvider, (_, next) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (next.hosts.isEmpty &&
        (lifecycle == AppLifecycleState.hidden ||
            lifecycle == AppLifecycleState.paused ||
            lifecycle == AppLifecycleState.detached)) {
      return;
    }
    ref.invalidateSelf();
  });
  final bridges = ref.read(connectionBridgeMetadataProvider);
  ref.watch(_windowRevisionProvider);
  final mux = ref.watch(monkeyMuxServiceProvider);
  return summarizeAgentActivity(
    sessions: manager.state.sessions,
    connectedHosts: prefs,
    bridges: HostBridgeMetadata({
      for (final entry in bridges.hosts.entries)
        if (connections.any(
          (s) =>
              s.connectionId == entry.value.connectionId &&
              s.hostId == entry.key,
        ))
          entry.key: entry.value,
    }),
    workspaces: [
      for (final session in connections)
        if (MonkeyMuxService.workspaceName(session) case final workspace?)
          if (mux.confirmedWindowSnapshot(session, workspace)
              case final snapshot?)
            (
              hostId: session.hostId,
              connectionId: session.connectionId,
              name: workspace,
              windows: snapshot.windows,
            ),
    ],
  );
});

/// A single, short-lived binding. An old URL cannot select new work, even
/// when the number of requests is unchanged. Never persist this lookup.
class AgentActivityReport {
  /// Binds [summary] to an opaque URL for the lifetime of this observation.
  AgentActivityReport(this.summary)
    : _observedAt = DateTime.now(),
      tapId = summary.location == null ? null : const Uuid().v4();

  /// Local summary, including a possible private destination.
  final AgentActivitySummary summary;

  /// The only identifier sent to ActivityKit.
  final String? tapId;
  final DateTime _observedAt;

  /// Matches the two-minute freshness window in ConnectionStatusAttributes.
  String? resolve(String? id, {DateTime? now}) {
    final age = (now ?? DateTime.now()).difference(_observedAt);
    return id != null &&
            id == tapId &&
            !age.isNegative &&
            age < const Duration(minutes: 2)
        ? summary.location
        : null;
  }

  /// Publish only the allowlisted fields.
  Future<void> publish() => BackgroundSshService.updateAgentStatus(
    running: summary.running,
    requests: summary.requests,
    tapId: tapId,
  );
}

/// Value comparison on the summary keeps timeline deltas, repeated polls
/// and foreground changes from extending an old observation's lifetime.
final agentActivityReportProvider = Provider.autoDispose<AgentActivityReport>(
  (ref) => AgentActivityReport(ref.watch(_summaryProvider)),
);
