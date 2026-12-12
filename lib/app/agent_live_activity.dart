import 'dart:async';

import 'package:clock/clock.dart';
import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../domain/models/acp_elicitation.dart';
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
import '../domain/services/push/push_event.dart';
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
  void Function(DateTime)? onBridgeObservation,
}) {
  final waiting = <String?>[];
  final working = <String?>[];
  var requests = 0;

  void add(
    int hostId,
    String? location, {
    int pending = 0,
    DateTime? observedAt,
  }) {
    final prefs = connectedHosts[hostId];
    if (prefs == null) return;
    if (pending > 0) {
      if (!prefs.allows(HostNotificationKind.agentAttention)) return;
      waiting.add(location);
      requests += pending;
    } else {
      if (!prefs.allows(HostNotificationKind.agentFinished)) return;
      working.add(location);
    }
    if (observedAt != null) onBridgeObservation?.call(observedAt);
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

  // A bridge can host several forks. The last session set up on the
  // bridge is not necessarily the one working or awaiting a decision.
  final byBridge = groupBy(sessions, (s) => (s.key.hostId, s.key.bridgeId));
  for (final id in {
    ...byBridge.keys,
    for (final entry in bridges.hosts.entries)
      for (final bridgeId in entry.value.byId.keys) (entry.key, bridgeId),
  }) {
    final (hostId, bridgeId) = id;
    if (!connectedHosts.containsKey(hostId)) continue;
    final forks = byBridge[id] ?? const <AcpSessionState>[];
    final host = bridges.hosts[hostId];
    final bridge = host?.byId[bridgeId];
    final attached = forks.any((s) => s.isLive);
    final local = <String>{};
    final detached = <String, AcpSessionKey>{};
    final waitingHere = <String>{};
    final questions = <String>{};
    final browserSteps = <String>{};
    var localDecisions = 0;
    var localWrites = 0;
    for (final session in forks) {
      final key = session.key;
      final sessionId = key.acpSessionId;
      if (session.remoteWriter != null ||
          session.status == AcpConnectionStatus.reconnecting) {
        // Neither a retained card nor a stale host poll can make this
        // device the owner of a read-only or reconnecting chat.
        local.add(sessionId);
        continue;
      }
      final reason = acpSessionWaitingReason(
        session,
        bridge: bridge,
        attachedHere: attached,
      );
      if (!session.isLive) {
        if (session.isOpenMuxWindow ||
            session.status == AcpConnectionStatus.failed) {
          detached[sessionId] = key;
          if (reason != null) waitingHere.add(sessionId);
        }
        if (reason == AttentionReason.signIn) {
          add(hostId, chat(key), pending: 1, observedAt: host?.observedAt);
          local.add(sessionId);
        }
        continue;
      }
      local.add(sessionId);
      if (reason != null || session.awaitingElicitations.isNotEmpty) {
        localDecisions += session.pendingPermissions.length;
        localWrites += session.pendingWrites.length;
        var count =
            session.pendingPermissions.length + session.pendingWrites.length;

        // Request-scoped questions are mirrored across forks. URL consent
        // enters the awaiting registry before its pending RPC is removed,
        // so both phases share one bridge-local identity.
        for (final question in session.pendingElicitations) {
          if (!questions.add(question.requestKey)) continue;
          localDecisions++;
          final urlId = _urlId(question.request);
          if (urlId != null && !browserSteps.add(urlId)) {
            continue;
          }
          count++;
        }
        // Once answered, a browser step is still actionable locally but
        // cannot offset a sibling's unanswered request on the host.
        for (final step in session.awaitingElicitations) {
          if (browserSteps.add(step.elicitationId)) count++;
        }
        if (count > 0) {
          add(hostId, chat(key), pending: count);
        } else if (reason == AttentionReason.signIn ||
            reason == AttentionReason.blocked) {
          add(hostId, chat(key), pending: 1);
        }
      } else if (nativeTurnState(session: session) == NativeTurnState.running) {
        add(hostId, chat(key));
      }
    }
    if (host == null || bridge == null) continue;
    final primary = bridge.sessionId?.trim();
    final provider = bridge.providerId?.trim();
    final candidates = <String, AcpSessionKey>{
      if (primary != null &&
          primary.isNotEmpty &&
          provider != null &&
          provider.isNotEmpty &&
          !local.contains(primary))
        primary: AcpSessionKey.of(
          hostId: hostId,
          providerId: provider,
          bridgeId: bridgeId,
          acpSessionId: primary,
        ),
      ...detached,
    };
    void addRemote(AcpSessionKey? key, {int pending = 0}) {
      add(
        hostId,
        key == null ? null : chat(key),
        pending: pending,
        observedAt: host.observedAt,
      );
    }

    if (bridgeWaitingReason(bridge, attachedHere: attached) != null) {
      // The aggregate includes attached decisions already counted above.
      // Typed helpers distinguish these from transient protocol requests.
      final decisions =
          (bridge.pendingPermissionCount ?? 0) +
          (bridge.pendingInputCount ?? 0);
      // A write is a file request in the aggregate, never a typed decision.
      final missing = decisions > 0
          ? decisions - localDecisions
          : bridge.pendingRequestCount - localDecisions - localWrites;
      if (missing > 0 && (local.isEmpty || candidates.isNotEmpty)) {
        addRemote(candidates.values.singleOrNull, pending: missing);
        // With no per-request fork ID we cannot safely attribute a busy
        // turn to a different session than the one waiting.
        continue;
      }
    }
    if (nativeTurnState(bridge: bridge) != NativeTurnState.running) continue;
    final busy = bridge.inFlightSessionRefs;
    if (busy != null && busy.isNotEmpty) {
      final byRef = {
        for (final entry in candidates.entries)
          pushNativeChat(bridgeId, entry.key)?.sessionRef: entry.value,
      };
      final excluded = {
        for (final sessionId in {...local, ...waitingHere})
          pushNativeChat(bridgeId, sessionId)?.sessionRef,
      };
      for (final sessionRef in busy) {
        if (!excluded.contains(sessionRef)) addRemote(byRef[sessionRef]);
      }
    } else if (!attached && local.isEmpty && waitingHere.isEmpty) {
      // Older helpers only confirm bridge-level work. A setup ID by
      // itself cannot identify a running fork. Only use a sole tracked
      // session when there is no competing candidate.
      addRemote(detached.length == 1 ? candidates.values.singleOrNull : null);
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

final _visibilityProvider = NotifierProvider.autoDispose<_Visibility, bool>(
  _Visibility.new,
);

class _Visibility extends Notifier<bool> {
  @override
  bool build() {
    final listener = AppLifecycleListener(
      onStateChange: (lifecycle) =>
          state = lifecycle == AppLifecycleState.resumed,
    );
    ref.onDispose(listener.dispose);
    final initial = WidgetsBinding.instance.lifecycleState;
    return initial == null || initial == AppLifecycleState.resumed;
  }
}

const _refreshInterval = Duration(minutes: 1);
const _expiry = Duration(minutes: 2);

// Re-evaluate live local state at a bounded cadence. No network I/O and no
// timer while backgrounded. Remote observations carry their own deadlines.
final _heartbeatProvider = StreamProvider.autoDispose<int>(
  (ref) => Stream.periodic(_refreshInterval, (tick) => tick),
);

String? _urlId(AcpElicitationRequest request) =>
    request is AcpUrlElicitation ? request.elicitationId : null;

AgentActivityReport _observe(Ref ref, AgentActivityReport? previous) {
  final auth = ref.watch(authStateProvider);
  if (auth == AuthState.unknown ||
      auth == AuthState.locked ||
      !ref.watch(agentLiveActivityEnabledProvider) ||
      ref.watch(liveActivitiesAvailableProvider).value != true) {
    return AgentActivityReport(_empty);
  }

  final visible = ref.watch(_visibilityProvider);
  final protect =
      auth == AuthState.unlocked &&
      ref.watch(autoLockTimeoutNotifierProvider) > 0;
  // The timeout is evaluated on resume. iOS may suspend us before its
  // deadline, so clear the report as soon as a protected app leaves focus.
  if (protect && !visible) return AgentActivityReport(_empty);

  final states = ref.watch(activeSessionsProvider);
  final active = ref.read(activeSessionsProvider.notifier);
  final connections = [
    for (final entry in states.entries)
      if (entry.value == SshConnectionState.connected)
        if (active.getSession(entry.key) case final session?)
          if (!session.isClosing && !isAppReviewDemoSession(session)) session,
  ];
  final hostIds = connections.map((s) => s.hostId).toSet();
  final prefs = <int, HostNotificationPrefs>{
    for (final hostId in hostIds)
      if (ref.watch(hostNotificationPrefsProvider(hostId)).asData?.value
          case final settings?)
        if (settings.allows(HostNotificationKind.agentAttention) ||
            settings.allows(HostNotificationKind.agentFinished))
          hostId: settings,
  };
  // A temporary mute can expire without a database event. Recheck policy
  // locally, even if every host is muted and there's no active report.
  if (visible && prefs.length < hostIds.length) ref.watch(_heartbeatProvider);
  if (prefs.isEmpty) return AgentActivityReport(_empty);

  final manager = ref.watch(acpSessionManagerProvider);
  ref.watch(
    acpSessionManagerStateProvider.select(
      (value) => AcpSessionsDigest([
        for (final session
            in value.asData?.value.sessions ?? manager.state.sessions) ...[
          (AcpSessionsDigest.coreFields(session), session.remoteWriter != null),
          // Equal-length replacements can change cross-fork deduplication.
          // Only compare opaque identities, never URLs or prompt contents.
          for (final question in session.pendingElicitations)
            (question.requestKey, _urlId(question.request)),
          for (final step in session.awaitingElicitations) step.elicitationId,
        ],
      ]),
    ),
  );
  final bridges = ref.watch(activityBridgeReportsProvider);
  ref.watch(_windowRevisionProvider);
  final mux = ref.watch(monkeyMuxServiceProvider);
  final now = clock.now();
  var observedAt = now;
  final summary = summarizeAgentActivity(
    onBridgeObservation: (date) {
      if (date.isBefore(observedAt)) observedAt = date;
    },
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
          if (mux.hasLiveControlChannel(session, workspace))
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
  if (summary == _empty) return AgentActivityReport(_empty);
  if (visible) ref.watch(_heartbeatProvider);
  if (previous != null &&
      !observedAt.isBefore(previous.observedAt) &&
      previous.summary == summary &&
      previous.protect == protect &&
      (!visible ||
          observedAt.difference(previous.observedAt) < _refreshInterval)) {
    return previous;
  }
  return AgentActivityReport(
    summary,
    observedAt: observedAt,
    protect: protect,
    previous: previous,
  );
}

/// A single, short-lived binding. An old URL cannot select new work, even
/// when the number of requests is unchanged. Never persist this lookup.
class AgentActivityReport {
  /// Binds [summary] to an opaque URL for the lifetime of this observation.
  AgentActivityReport(
    this.summary, {
    DateTime? observedAt,
    this.protect = false,
    AgentActivityReport? previous,
  }) : observedAt = observedAt ?? clock.now(),
       tapId = summary.location == null
           ? null
           : previous != null &&
                 previous.resolve(previous.tapId) == summary.location
           ? previous.tapId
           : const Uuid().v4();

  /// Local summary, including a possible private destination.
  final AgentActivitySummary summary;

  /// The only identifier sent to ActivityKit.
  final String? tapId;

  /// Oldest contributing observation, including any retained host report.
  final DateTime observedAt;

  /// Whether iOS must hide this report before suspending the app.
  final bool protect;

  /// Matches the two-minute freshness window in ConnectionStatusAttributes.
  String? resolve(String? id, {DateTime? now}) {
    final age = (now ?? clock.now()).difference(observedAt);
    return id != null && id == tapId && !age.isNegative && age < _expiry
        ? summary.location
        : null;
  }

  /// Publish only the allowlisted fields.
  Future<void> publish() => BackgroundSshService.updateAgentStatus(
    running: summary.running,
    requests: summary.requests,
    tapId: tapId,
    observedAt: summary == _empty ? null : observedAt,
    protect: protect,
  );
}

class _Reports extends Notifier<AgentActivityReport> {
  AgentActivityReport? _last;

  @override
  AgentActivityReport build() {
    final report = _observe(ref, _last);
    if (report.summary == _empty && _last?.summary == _empty) return _last!;
    return _last = report;
  }
}

final _reportsProvider =
    NotifierProvider.autoDispose<_Reports, AgentActivityReport>(_Reports.new);

/// Current report, shared by the channel publisher and the tap resolver.
final agentActivityReportProvider = Provider.autoDispose<AgentActivityReport>(
  (ref) => ref.watch(_reportsProvider),
);
