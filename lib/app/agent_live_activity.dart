import 'dart:async';
import 'dart:math' show max;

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
import '../domain/models/monkeymux_acp_bridge.dart';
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
  void Function(DateTime)? onObservation,
  String? Function(int connectionId)? workspaceEndpointKey,
  DateTime? Function(int, String, String)? windowObservedAt,
}) {
  final waiting = <String?>[];
  final working = <String?>[];
  var requests = 0;
  var mirroredRequest = false;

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
    if (observedAt != null) onObservation?.call(observedAt);
  }

  final nativeWindows = <(int, String), (ActivityWorkspace, TmuxWindow)>{};
  final seenWindows = <(int, String?, String, String)>{};
  for (final workspace in workspaces) {
    final hostId = workspace.hostId;
    // Editing a saved host can leave connections to both endpoints alive.
    // Match Connections' grouping, keeping endpoint details local to this pass.
    final endpoint = workspaceEndpointKey?.call(workspace.connectionId);
    for (final window in workspace.windows) {
      if (!seenWindows.add((
        hostId,
        endpoint,
        workspace.name,
        window.stableKey,
      ))) {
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
      final observedAt = windowObservedAt?.call(
        workspace.connectionId,
        workspace.name,
        window.stableKey,
      );
      if (windowObservedAt != null && observedAt == null) continue;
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
        observedAt: observedAt,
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
    final prefs = connectedHosts[hostId];
    if (prefs == null) continue;
    final canShowRequests = prefs.allows(HostNotificationKind.agentAttention);
    final forks = byBridge[id] ?? const <AcpSessionState>[];
    final host = bridges.hosts[hostId];
    final bridge = host?.byId[bridgeId];
    final attached = forks.any((s) => s.isLive);
    final local = <String>{};
    final detached = <String, AcpSessionKey>{};
    final questions = <String>{};
    final browserSteps = <String>{};
    var localPermissions = 0;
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
        }
        if (reason == AttentionReason.signIn) {
          add(
            hostId,
            chat(key),
            pending: 1,
            observedAt: session.workObservedAt,
          );
          local.add(sessionId);
        }
        continue;
      }
      // A child can own a card shown in its parent chat. The bridge
      // identifies the child, but navigation must still open the parent.
      local
        ..add(sessionId)
        ..addAll(session.pendingPermissions.map((card) => card.sessionId))
        ..addAll(session.pendingWrites.map((card) => card.sessionId))
        ..addAll(
          session.pendingElicitations
              .map((card) => card.request.scope.sessionId)
              .whereType<String>(),
        );
      final blocked = _childNeedsAction(session);
      if (reason != null ||
          blocked ||
          session.awaitingElicitations.isNotEmpty) {
        localPermissions += session.pendingPermissions.length;
        localWrites += session.pendingWrites.length;
        var count =
            session.pendingPermissions.length + session.pendingWrites.length;

        // Request-scoped questions are mirrored across forks. URL consent
        // enters the awaiting registry before its pending RPC is removed,
        // so both phases share one bridge-local identity.
        for (final question in session.pendingElicitations) {
          if (!questions.add(question.requestKey)) {
            if (canShowRequests) mirroredRequest = true;
            continue;
          }
          final urlId = _urlId(question.request);
          if (urlId != null && !browserSteps.add(urlId)) {
            continue;
          }
          count++;
        }
        // Once answered, a browser step is still actionable locally but
        // cannot offset a sibling's unanswered request on the host.
        for (final step in session.awaitingElicitations) {
          if (browserSteps.add(step.elicitationId)) {
            count++;
          } else if (forks.length > 1 && step.sessionId == null) {
            if (canShowRequests) mirroredRequest = true;
          }
        }
        // A mirrored decision may already have been counted on another
        // fork. Decide the child fallback from the original cards.
        if (count == 0 &&
            session.pendingElicitations.isEmpty &&
            session.awaitingElicitations.isEmpty &&
            (blocked ||
                reason == AttentionReason.signIn ||
                reason == AttentionReason.blocked)) {
          count = 1;
        }
        if (count > 0) {
          add(
            hostId,
            chat(key),
            pending: count,
            observedAt: _sessionReportTime(session, bridge, host?.observedAt),
          );
        }
      } else if (nativeTurnState(session: session) == NativeTurnState.running) {
        // A busy reference can confirm a running turn. The bridge's setup
        // session ID alone says nothing about which fork is working.
        final confirmed =
            bridge?.inFlightSessionRefs != null &&
            bridge!.hasTurnInFlightFor(sessionId) &&
            nativeTurnState(bridge: bridge) == NativeTurnState.running;
        final time =
            confirmed && host!.observedAt.isAfter(session.workObservedAt)
            ? host.observedAt
            : session.workObservedAt;
        add(hostId, chat(key), observedAt: time);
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

    final busy = bridge.inFlightSessionRefs;
    final localRefs = {
      for (final sessionId in local)
        if (sessionId.isNotEmpty)
          MonkeyMuxAcpBridgeMetadata.sessionRef(sessionId),
    };
    final byRef = {
      for (final entry in candidates.entries)
        if (entry.key.isNotEmpty)
          MonkeyMuxAcpBridgeMetadata.sessionRef(entry.key): entry.value,
    };
    if (bridgeWaitingReason(bridge, attachedHere: attached) != null) {
      final permissions = bridge.pendingPermissionCount ?? 0;
      final inputs = bridge.pendingInputCount ?? 0;
      final owners = <String>[];
      final answered = <String>[];
      var missing = 0;

      // Only the oldest owner of each kind is known. An answer during
      // this read retires one slot, never the other decisions of that kind.
      void account(AttentionReason kind, int count, int here, String? owner) {
        if (count == 0) return;
        var unaccounted = count - here;
        if (owner != null) {
          if (host.answeredChildDecision(forks, provider, kind, owner)) {
            answered.add(owner);
            unaccounted--;
          } else {
            owners.add(owner);
          }
        }
        missing += max(0, unaccounted);
      }

      account(
        AttentionReason.permission,
        permissions,
        localPermissions,
        bridge.permissionSessionRef,
      );
      account(
        AttentionReason.input,
        inputs,
        questions.length,
        bridge.inputSessionRef,
      );
      if (permissions + inputs == 0) {
        // Legacy totals include writes as well as permissions and inputs.
        missing =
            bridge.pendingRequestCount -
            localPermissions -
            questions.length -
            localWrites;
      }
      final remaining = permissions + inputs - answered.length;
      final owner = remaining == 1 ? owners.singleOrNull : null;
      if (owner != null) {
        // A locally answered card can outlive its response in the last
        // host poll. Do not reassign it to an unrelated busy fork.
        if (!localRefs.contains(owner)) {
          addRemote(byRef[owner], pending: 1);
          if (busy == null || busy.isEmpty) continue;
          localRefs.add(owner);
        }
      } else {
        // The helper identifies only the oldest decision of each kind.
        // Those on other forks are a lower bound, even without busy turns.
        final remoteMinimum = owners.whereNot(localRefs.contains).length;
        final otherFork =
            answered.isNotEmpty ||
            local.isEmpty ||
            candidates.isNotEmpty ||
            (busy?.any((ref) => !localRefs.contains(ref)) ?? false);
        if (remoteMinimum > 0 || (otherFork && missing > 0)) {
          // A setup session alone cannot establish ownership.
          addRemote(null, pending: max(missing, remoteMinimum));
          continue;
        }
      }
      localRefs.addAll(answered);
    }
    if (nativeTurnState(bridge: bridge) != NativeTurnState.running) continue;
    if (busy != null && busy.isNotEmpty) {
      // Exclude the counted decision owner and local sessions. A
      // detached setup chat can still be busy while a sibling waits.
      for (final sessionRef in busy) {
        if (!localRefs.contains(sessionRef)) addRemote(byRef[sessionRef]);
      }
    } else if (!attached && local.isEmpty) {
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
    location: targets.length == 1 && !mirroredRequest ? targets.single : null,
  );
}

bool _childNeedsAction(AcpSessionState session) => session.childStates.values
    .any((child) => child.status == 'requires_action');

// The wire references identify the oldest decision of each kind. Only
// use one as proof of ownership when it identifies the whole decision.
String? _singleDecisionOwner(MonkeyMuxAcpBridgeMetadata bridge) {
  final permissions = bridge.pendingPermissionCount ?? 0;
  final inputs = bridge.pendingInputCount ?? 0;
  if (permissions + inputs != 1) return null;
  return permissions == 1
      ? bridge.permissionSessionRef
      : bridge.inputSessionRef;
}

// A new poll may reconfirm a quiet card. Neither the host's setup session
// nor a busy sibling proves that this particular decision is still pending.
DateTime _sessionReportTime(
  AcpSessionState session,
  MonkeyMuxAcpBridgeMetadata? bridge,
  DateTime? polledAt,
) {
  final dates = [
    for (final card in session.pendingPermissions) card.requestedAt,
    for (final card in session.pendingWrites) card.requestedAt,
    for (final card in session.pendingElicitations) card.requestedAt,
    for (final step in session.awaitingElicitations) step.acceptedAt,
  ];
  if (dates.isEmpty && _childNeedsAction(session)) {
    return session.blockedChildReports.values.minOrNull ??
        session.workObservedAt;
  }
  final received = dates.minOrNull ?? session.workObservedAt;
  if (bridge == null ||
      polledAt == null ||
      !polledAt.isAfter(received) ||
      bridge.state != MonkeyMuxAcpProviderState.running ||
      bridge.pendingRequestCount < 1 ||
      dates.length != 1) {
    return received;
  }
  final sameKind =
      (session.pendingPermissions.isNotEmpty &&
          bridge.pendingPermissionCount == 1) ||
      (session.pendingElicitations.isNotEmpty && bridge.pendingInputCount == 1);
  final owner = _singleDecisionOwner(bridge);
  final cardSession =
      session.pendingPermissions.firstOrNull?.sessionId ??
      session.pendingElicitations.firstOrNull?.request.scope.sessionId ??
      session.key.acpSessionId;
  if (!sameKind || owner == null) return received;
  // MonkeyMux attributes a known child's decision to its root chat.
  // A card borrowed from a replacement session has no such association.
  final confirmed =
      owner == MonkeyMuxAcpBridgeMetadata.sessionRef(cardSession) ||
      (session.childStates.containsKey(cardSession) &&
          owner ==
              MonkeyMuxAcpBridgeMetadata.sessionRef(session.key.acpSessionId));
  return confirmed ? polledAt : received;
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

// A tick can prompt a foreground check but never extends an observation.
// No timer runs for this surface in the background.
final _heartbeatProvider = StreamProvider.autoDispose<int>(
  (ref) => Stream.periodic(_refreshInterval, (tick) => tick),
);

// Ask for an updated list only for an aging contributing window and only
// over an already-live workspace. listWindows shares an in-flight request.
// The accepted server response (never this Future) dates the new snapshot.
final _recheckWindows = FutureProvider.autoDispose
    .family<void, (SshSession, String)>((ref, target) async {
      final (session, name) = target;
      ref.watch(_heartbeatProvider);
      final mux = ref.watch(monkeyMuxServiceProvider);
      if (!ref.watch(_visibilityProvider) ||
          session.isClosing ||
          !mux.hasLiveControlChannel(session, name)) {
        return;
      }
      try {
        await mux.listWindows(session, name);
      } on Object {
        // Leave the original observation to expire on failure.
      }
    });

String? _urlId(AcpElicitationRequest request) =>
    request is AcpUrlElicitation ? request.elicitationId : null;

DateTime? _ifDue(DateTime time, DateTime? threshold) =>
    threshold == null || !time.isBefore(threshold) ? time : null;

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
  final renewAfter = previous?.observedAt.add(_refreshInterval);
  ref.watch(
    acpSessionManagerStateProvider.select(
      (value) => AcpSessionsDigest([
        for (final session
            in value.asData?.value.sessions ?? manager.state.sessions) ...[
          (
            AcpSessionsDigest.coreFields(session),
            session.remoteWriter != null,
            _childNeedsAction(session),
            session.blockedChildReports.values.minOrNull,
            // Use the rolling publication deadline, not a wall-clock
            // minute boundary which may precede it by nearly a minute.
            _ifDue(session.workObservedAt, renewAfter),
          ),
          // Equal-length replacements can change cross-fork deduplication.
          // Only compare opaque identities, never URLs or prompt contents.
          for (final permission in session.pendingPermissions)
            (permission.requestKey, permission.sessionId),
          for (final question in session.pendingElicitations)
            (
              question.requestKey,
              question.request.scope.sessionId,
              _urlId(question.request),
            ),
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
    workspaceEndpointKey: (id) => active.getSession(id)?.endpointKey,
    windowObservedAt: (connectionId, name, windowKey) {
      final time = mux.windowStatusObservedAt(connectionId, name, windowKey);
      if (visible && time != null && now.difference(time) >= _refreshInterval) {
        final session = active.getSession(connectionId);
        if (session != null && prefs.containsKey(session.hostId)) {
          ref.watch(_recheckWindows((session, name)));
        }
      }
      return time;
    },
    onObservation: (date) {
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
          observedAt == previous.observedAt ||
          (now.difference(previous.observedAt) < _expiry &&
              observedAt.difference(previous.observedAt) < _refreshInterval))) {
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
       tapId =
           summary.location == null ||
               (observedAt != null &&
                   clock.now().difference(observedAt) >= _expiry)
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
