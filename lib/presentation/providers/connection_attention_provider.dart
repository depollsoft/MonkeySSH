/// Attention data for the Connections tab and the native session switcher.
///
/// Polls safe MonkeyMux bridge metadata for connected hosts while a surface
/// that shows it is on screen, and merges it with tracked native session state
/// into a "waiting on you" list. Nothing here is persisted: disconnected hosts
/// drop out on the next poll, the last snapshot is kept in memory for a short
/// grace period only, and no window title or path is stored or logged.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/database/database.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_activity.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/agent_usage_rings.dart';
import '../../domain/models/connection_attention.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_notification_target.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/ssh_exec_queue.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/user_engagement.dart';
import '../models/acp_request_focus.dart';
import '../widgets/acp_session_presentation.dart';
import 'agent_usage_rings_provider.dart';
import 'entity_list_providers.dart';
import 'host_row_providers.dart';

/// How often visible attention surfaces refresh host-reported bridge state.
///
/// A permission request on a detached or untracked native session reaches
/// the "waiting on you" list within one interval. Attached sessions update
/// immediately from their own state.
const connectionAttentionPollInterval = Duration(seconds: 5);

/// Lists safe bridge metadata over one SSH connection.
typedef ConnectionBridgeLister =
    Future<List<MonkeyMuxAcpBridgeMetadata>> Function(SshSession session);

/// Reads bridge metadata without ever prompting to install MonkeyMux.
///
/// Runs at low exec priority, behind user-visible work on the connection, and
/// without the routine debug entries a five-second poll would otherwise add
/// to the diagnostics ring buffer.
final connectionBridgeListerProvider = Provider<ConnectionBridgeLister>((ref) {
  final service = ref.watch(monkeyMuxAcpBridgeServiceProvider);
  return (session) => DiagnosticsLogService.runWithoutDebugEntries(
    () => service.list(session, priority: SshExecPriority.low),
  );
});

/// Whether attention surfaces under [context] are on screen.
///
/// Both checks are needed. An opaque route above disables tickers, but the
/// terminal route is not opaque (predictive back reveals Home), so Home keeps
/// its tickers under it; it is only the current route while nothing covers it.
bool attentionSurfaceVisible(BuildContext context) =>
    TickerMode.valuesOf(context).enabled &&
    (ModalRoute.isCurrentOf(context) ?? true);

// Request-scoped questions are mirrored across forks and have no child owner.
Iterable<String> _decisionSessions(
  AcpSessionState session,
  AttentionReason kind,
) => kind == AttentionReason.permission
    ? session.pendingPermissions.map((p) => p.sessionId)
    : session.pendingElicitations
          .map((e) => e.request.scope.sessionId)
          .whereType<String>();

typedef _ChildDecision = (AcpSessionKey, AttentionReason, String);

/// Bridges reported by one connected host.
@immutable
final class HostBridges {
  /// Creates a host's bridge list.
  HostBridges({
    required this.connectionId,
    required Iterable<MonkeyMuxAcpBridgeMetadata> bridges,
    this.generation = 0,
    Iterable<(AcpSessionKey, AttentionReason, String)> childDecisions =
        const [],
  }) : _childDecisions = Set.unmodifiable(childDecisions),
       byId = Map.unmodifiable({
         for (final bridge in bridges) bridge.id: bridge,
       });

  // An idle child alone cannot prove that a report is stale. Remember only
  // the parent, wire kind and hashed owner observed during this particular
  // read. A later identical report without that evidence must be rechecked.
  final Set<_ChildDecision> _childDecisions;

  /// Poll generation that confirmed this host. The inbox requires a fresh
  /// read on return even if another consumer kept the shared cache alive.
  final int generation;

  /// Connection the metadata was read over.
  final int connectionId;

  /// Bridges by opaque bridge id.
  final Map<String, MonkeyMuxAcpBridgeMetadata> byId;

  /// Returns a copy containing only bridges that match [test].
  HostBridges where(bool Function(MonkeyMuxAcpBridgeMetadata bridge) test) =>
      HostBridges(
        connectionId: connectionId,
        bridges: byId.values.where(test),
        generation: generation,
        childDecisions: _childDecisions,
      );

  static Object _signature(MonkeyMuxAcpBridgeMetadata bridge) => (
    bridge.id,
    bridge.providerId,
    bridge.sessionId,
    bridge.sessionTitle,
    bridge.cwd,
    bridge.provider,
    bridge.state,
    bridge.clientCount,
    bridge.pendingRequestCount,
    bridge.pendingPermissionCount,
    bridge.pendingInputCount,
    bridge.permissionSessionRef,
    bridge.inputSessionRef,
    bridge.inFlightTurnCount,
    bridge.activeSubagentCount,
    bridge.lastActivity,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostBridges &&
          generation == other.generation &&
          connectionId == other.connectionId &&
          setEquals(_childDecisions, other._childDecisions) &&
          setEquals(
            byId.values.map(_signature).toSet(),
            other.byId.values.map(_signature).toSet(),
          );

  @override
  int get hashCode => Object.hash(
    connectionId,
    generation,
    Object.hashAllUnordered(_childDecisions),
    Object.hashAllUnordered(byId.values.map(_signature)),
  );
}

/// Latest host-reported bridge metadata for connected hosts.
@immutable
final class HostBridgeMetadata {
  /// Creates a snapshot from per-host bridge lists.
  HostBridgeMetadata(Map<int, HostBridges> hosts)
    : hosts = Map.unmodifiable(hosts);

  /// No hosts polled yet.
  static final empty = HostBridgeMetadata(const <int, HostBridges>{});

  /// Bridge lists by host id.
  final Map<int, HostBridges> hosts;

  /// Metadata for [bridgeId] on [hostId], when the host reported it.
  MonkeyMuxAcpBridgeMetadata? bridge(int hostId, String bridgeId) =>
      hosts[hostId]?.byId[bridgeId];

  /// All bridges on [hostId], keyed by bridge id.
  Map<String, MonkeyMuxAcpBridgeMetadata> forHost(int hostId) =>
      hosts[hostId]?.byId ?? const <String, MonkeyMuxAcpBridgeMetadata>{};

  /// Returns a copy with [hostId] replaced or removed.
  HostBridgeMetadata withHost(int hostId, HostBridges? bridges) {
    final next = Map.of(hosts);
    if (bridges == null) {
      next.remove(hostId);
    } else {
      next[hostId] = bridges;
    }
    return HostBridgeMetadata(next);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostBridgeMetadata && mapEquals(hosts, other.hosts);

  @override
  int get hashCode => Object.hashAllUnordered(
    hosts.entries.map((entry) => Object.hash(entry.key, entry.value)),
  );
}

/// Polls bridge metadata for connected MonkeyMux hosts while watched.
///
/// Watch it only from visible surfaces (see [attentionSurfaceVisible]).
/// Polling stops as soon as the last watcher leaves; the snapshot is kept for
/// [connectionAttentionRetainAfterHidden] so a closing dialog does not flash
/// rows, then dropped.
final connectionBridgeMetadataProvider = _bridgePollerProvider;

// Keep the poller's lifecycle API private to this file. Consumers can share
// or wrap the public snapshot without adding a second poller.
final _bridgePollerProvider =
    NotifierProvider.autoDispose<
      ConnectionBridgeMetadataNotifier,
      HostBridgeMetadata
    >(ConnectionBridgeMetadataNotifier.new);

/// How long an unwatched snapshot stays in memory before it is dropped.
const connectionAttentionRetainAfterHidden = Duration(seconds: 30);

/// How long polling continues after the last watcher leaves.
const _pauseAfterUnwatched = Duration(milliseconds: 100);

/// Longest wait, in poll intervals, before retrying a host whose list failed.
const _maxFailureBackoffIntervals = 12;

/// Refreshes [HostBridgeMetadata] every [connectionAttentionPollInterval].
class ConnectionBridgeMetadataNotifier extends Notifier<HostBridgeMetadata> {
  EngagementTimer? _timer;
  Timer? _pause;
  Timer? _release;
  AppLifecycleListener? _lifecycle;
  bool _backgrounded = false;
  int _generation = 0;
  bool _pollScheduled = false;
  Set<int> _lastTargets = const {};

  /// Connections with a list in flight, and the failure backoff of each.
  /// Keyed by connection, not host, so a request stuck on a dropped
  /// connection never blocks its replacement, and a replacement starts
  /// without the old connection's backoff.
  final _inFlight = <int>{};
  final _failures = <int, int>{};
  final _skipPolls = <int, int>{};

  @override
  HostBridgeMetadata build() {
    final link = ref.keepAlive();
    ref
      ..onCancel(() {
        // A dependent provider that rebuilds (for example on each new poll
        // result) unsubscribes and resubscribes a scheduler tick later.
        // Pausing and polling again at once would loop, so wait a moment for
        // a watcher to come back before pausing.
        _pause?.cancel();
        _pause = Timer(_pauseAfterUnwatched, () {
          _pause = null;
          _stopTimer();
          _generation++;
          _release?.cancel();
          _release = Timer(connectionAttentionRetainAfterHidden, link.close);
        });
      })
      ..onResume(() {
        if (_pause != null) {
          _pause!.cancel();
          _pause = null;
          return;
        }
        _release?.cancel();
        _release = null;
        _startTimer();
        // Lifecycle callbacks may not read other providers; poll right after.
        _scheduleImmediatePoll();
      })
      ..onDispose(() {
        _stopTimer();
        _pause?.cancel();
        _release?.cancel();
        _lifecycle?.dispose();
      });
    // Home may already be showing a different host when another connects.
    // Check the new target without moving the timer or retrying the others.
    ref.listen(_connectedIds, (_, _) {
      if (_timer == null || _backgrounded || _pollScheduled) return;
      scheduleMicrotask(() {
        if (ref.mounted &&
            _timer != null &&
            !_pollScheduled &&
            _pause == null) {
          unawaited(poll(newTargetsOnly: true));
        }
      });
    });
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    _backgrounded = !_appVisible(WidgetsBinding.instance.lifecycleState);
    _startTimer();
    _scheduleImmediatePoll();
    return HostBridgeMetadata.empty;
  }

  // The shared poller might never have paused while Connections was covered.
  // Invalidate only the inbox's view of old results. The other consumers
  // continue reading the same snapshot until each host answers.
  void _beginInboxVisit() {
    if (_backgrounded || _pollScheduled || _timer == null) return;
    if (state.hosts.isEmpty && _inFlight.isEmpty) return;
    _generation++;
    _startTimer();
    _scheduleImmediatePoll();
  }

  void _scheduleImmediatePoll() {
    if (_pollScheduled) return;
    _pollScheduled = true;
    scheduleMicrotask(() {
      _pollScheduled = false;
      if (ref.mounted) unawaited(poll());
    });
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = EngagementTimer(
      interval: connectionAttentionPollInterval,
      onTick: () => unawaited(poll()),
    );
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  bool updateShouldNotify(
    HostBridgeMetadata previous,
    HostBridgeMetadata next,
  ) => previous != next;

  /// Desktop and split-screen windows stay visible while `inactive`, so only
  /// hidden, paused and detached apps stop polling.
  static bool _appVisible(AppLifecycleState? lifecycle) => switch (lifecycle) {
    null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
    AppLifecycleState.hidden ||
    AppLifecycleState.paused ||
    AppLifecycleState.detached => false,
  };

  void _onLifecycle(AppLifecycleState lifecycle) {
    if (!ref.mounted) return;
    if (!_appVisible(lifecycle)) {
      _backgrounded = true;
      _generation++;
      // Counts read before backgrounding are stale by the time anyone looks.
      state = HostBridgeMetadata.empty;
      return;
    }
    if (_backgrounded) {
      _backgrounded = false;
      // Only refresh while a visible surface is watching; otherwise the next
      // watcher polls when it arrives.
      if (_timer != null) unawaited(poll());
    }
  }

  /// Picks one connected session per host: a MonkeyMux workspace connection
  /// when there is one, otherwise any connection to a host with tracked
  /// native sessions. Hosts without either are never touched.
  Map<int, SshSession> _targets() {
    final states = ref.read(activeSessionsProvider);
    final sessions = ref.read(activeSessionsProvider.notifier);
    final nativeHosts = {
      for (final session in ref.read(acpSessionManagerProvider).state.sessions)
        session.key.hostId,
    };
    final targets = <int, SshSession>{};
    for (final entry in states.entries) {
      if (entry.value != SshConnectionState.connected) continue;
      final session = sessions.getSession(entry.key);
      if (session == null || session.isClosing) continue;
      final usesMonkeyMux =
          session.remoteMuxBackend == RemoteMuxBackend.monkeyMux;
      if (!usesMonkeyMux && !nativeHosts.contains(session.hostId)) continue;
      final existing = targets[session.hostId];
      if (existing == null ||
          (usesMonkeyMux &&
              existing.remoteMuxBackend != RemoteMuxBackend.monkeyMux)) {
        targets[session.hostId] = session;
      }
    }
    return targets;
  }

  /// Polls each host once. With [newTargetsOnly], skip the connections
  /// already selected at the previous poll, including those backing off.
  @visibleForTesting
  Future<void> poll({bool newTargetsOnly = false}) async {
    if (!ref.mounted || _backgrounded) return;
    final targets = _targets();
    var next = state;
    for (final hostId in state.hosts.keys) {
      if (!targets.containsKey(hostId)) next = next.withHost(hostId, null);
    }
    final polled = {for (final session in targets.values) session.connectionId};
    final previous = _lastTargets;
    _lastTargets = polled;
    _failures.removeWhere((connectionId, _) => !polled.contains(connectionId));
    _skipPolls.removeWhere((connectionId, _) => !polled.contains(connectionId));
    state = next;
    final lister = ref.read(connectionBridgeListerProvider);
    await Future.wait([
      for (final MapEntry(key: hostId, value: session) in targets.entries)
        if ((!newTargetsOnly || !previous.contains(session.connectionId)) &&
            !_backingOff(session.connectionId))
          _pollHost(lister, hostId, session),
    ]);
  }

  bool _backingOff(int connectionId) {
    final skip = _skipPolls[connectionId] ?? 0;
    if (skip <= 0) return false;
    _skipPolls[connectionId] = skip - 1;
    return true;
  }

  /// Whether [session] is still the connection polled for [hostId].
  bool _stillTarget(int hostId, SshSession session) =>
      ref.mounted && !_backgrounded && identical(_targets()[hostId], session);

  Set<_ChildDecision> _liveChildDecisions(int hostId) => {
    for (final session in ref.read(acpSessionManagerProvider).state.sessions)
      if (session.key.hostId == hostId &&
          session.isLive &&
          session.remoteWriter == null)
        for (final kind in const [
          AttentionReason.permission,
          AttentionReason.input,
        ])
          for (final id in _decisionSessions(session, kind))
            if (id.isNotEmpty && id != session.key.acpSessionId)
              (session.key, kind, MonkeyMuxAcpBridgeMetadata.sessionRef(id)),
  };

  Future<void> _pollHost(
    ConnectionBridgeLister lister,
    int hostId,
    SshSession session,
  ) async {
    if (!_inFlight.add(session.connectionId)) return;
    final generation = _generation;
    try {
      // An answer can arrive while the list is in flight.
      final children = _liveChildDecisions(hostId);
      final bridges = await lister(session);
      // The host may have disconnected, or the app gone to the background,
      // while the list was in flight; never resurrect it.
      if (generation != _generation || !_stillTarget(hostId, session)) return;
      _failures.remove(session.connectionId);
      _skipPolls.remove(session.connectionId);
      state = state.withHost(
        hostId,
        HostBridges(
          connectionId: session.connectionId,
          bridges: bridges,
          generation: generation,
          childDecisions: children..addAll(_liveChildDecisions(hostId)),
        ),
      );
    } on Object catch (error) {
      // A failure that lands after the host moved to another connection, or
      // after backgrounding, must not drop or back off the newer state.
      if (generation != _generation || !_stillTarget(hostId, session)) return;
      // Stale counts would claim an agent is waiting when it may not be.
      state = state.withHost(hostId, null);
      final failures = (_failures[session.connectionId] ?? 0) + 1;
      _failures[session.connectionId] = failures;
      // An older helper without these fields fails every time; back off
      // 1, 2, 4 ... intervals up to a minute instead of opening a channel
      // every five seconds.
      _skipPolls[session.connectionId] = math.min(
        (1 << math.min(failures - 1, 4)) - 1,
        _maxFailureBackoffIntervals - 1,
      );
      if (failures == 1) {
        DiagnosticsLogService.instance.info(
          'connections.attention',
          'bridge_poll_failed',
          fields: {
            'hostId': hostId,
            'connectionId': session.connectionId,
            'errorType': error.runtimeType,
          },
        );
      }
    } finally {
      _inFlight.remove(session.connectionId);
      // A return to the foreground during the old read skipped this host.
      // Refresh just that host immediately, without overlapping executions.
      if (generation != _generation &&
          _timer != null &&
          _stillTarget(hostId, session)) {
        unawaited(_pollHost(lister, hostId, session));
      }
    }
  }
}

/// A decision the user can reach from Connections.
@immutable
sealed class WaitingEntry {
  const WaitingEntry({
    required this.reason,
    required this.hostLabel,
    required this.title,
    required this.providerLabel,
    this.since,
  });

  /// Why the agent is blocked.
  final AttentionReason reason;

  /// Saved host label.
  final String hostLabel;

  /// Session title or terminal window reference.
  final String title;

  /// Agent display label.
  final String providerLabel;

  /// When the request arrived, if known.
  final DateTime? since;

  /// Terminal identity used for the row's agent icon.
  AgentLaunchTool? get tool;

  /// Stable, in-memory identity for matching taps after a refresh.
  Object get identity;

  Object get _signature =>
      (identity, reason, hostLabel, title, providerLabel, since, tool);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaitingEntry && _signature == other._signature;

  @override
  int get hashCode => _signature.hashCode;
}

/// A single live decision, or a session-level request reported by the host.
@immutable
final class WaitingOnYouItem extends WaitingEntry {
  /// Creates a native waiting item.
  const WaitingOnYouItem({
    required super.reason,
    required this.key,
    required super.hostLabel,
    required super.title,
    required super.providerLabel,
    required super.since,
    required this.tracked,
    this.cwdSummary,
    this.request,
    this.reported = false,
    this.alsoNeedsInput = false,
  });

  /// Exact native session to open.
  final AcpSessionKey key;

  /// Short working-directory summary, when known.
  final String? cwdSummary;

  /// Whether the app tracks this session.
  final bool tracked;

  /// Exact live decision to reveal, never passed in a URI.
  final AcpRequestFocus? request;

  /// Whether the host reported work without individual decision IDs.
  final bool reported;

  /// A single host report can cover both permissions and questions.
  final bool alsoNeedsInput;

  @override
  Object get identity => (key, request, reason, reported);

  @override
  Object get _signature => (
    super._signature,
    cwdSummary,
    tracked,
    alsoNeedsInput,
    request?.toolAction,
  );

  @override
  AgentLaunchTool? get tool =>
      agentLaunchToolForBuiltinAcpProviderId(key.providerId);

  /// The session inside its owning terminal, where its MonkeyMux window and
  /// pending request are shown.
  String get chatLocation => terminalLocation();

  /// The session inside the MonkeyMux window on [connectionId] (when known)
  /// that hosts its bridge, the same destination a notification tap resolves
  /// to.
  String terminalLocation([
    int? connectionId,
    String? tmuxSessionName,
    int? tmuxWindowIndex,
    String? tmuxWindowId,
  ]) => buildAgentChatLocation(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
    connectionId: connectionId,
    tmuxSessionName: tmuxSessionName,
    tmuxWindowIndex: tmuxWindowIndex,
    tmuxWindowId: tmuxWindowId,
  );
}

/// A terminal program explicitly reporting that it cannot continue.
@immutable
final class WaitingTerminal extends WaitingEntry {
  /// Creates a terminal waiting item.
  const WaitingTerminal({
    required super.reason,
    required super.hostLabel,
    required super.title,
    required super.providerLabel,
    required this.target,
    this.tool,
  });

  /// Only the existing opaque routing fields are populated.
  final TerminalNotificationPayload target;

  @override
  final AgentLaunchTool? tool;

  @override
  Object get identity => (target, reason);
}

/// Value-equal list of waiting items, most urgent first.
@immutable
final class WaitingOnYouSnapshot {
  /// Creates a snapshot.
  WaitingOnYouSnapshot(
    Iterable<WaitingEntry> items, {
    Iterable<String> unavailable = const [],
  }) : items = List.unmodifiable(items),
       unavailable = List.unmodifiable(unavailable);

  /// Nothing is waiting.
  static final empty = WaitingOnYouSnapshot(const []);

  /// Actionable items in display order.
  final List<WaitingEntry> items;

  /// Hosts with retained decisions we cannot verify. No stale request details
  /// or actions are exposed here.
  final List<String> unavailable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaitingOnYouSnapshot &&
          listEquals(items, other.items) &&
          listEquals(unavailable, other.unavailable);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(items), Object.hashAll(unavailable));
}

/// Builds the "waiting on you" list from tracked sessions and host-reported
/// bridges on [connectedHosts].
///
/// Tracked sessions use their own state, falling back to bridge counts while
/// detached. A bridge request that no tracked session claims is listed under
/// the session the bridge names, when it names its provider and session, so
/// it can be opened: one this app does not track (another device's fork, or
/// any session after an app restart), or a tracked one whose transport
/// failed. A null result from [recentKeys] means saved IDs are not yet
/// available to rule out a direct match before following a child association.
List<WaitingOnYouItem> buildWaitingOnYouItems({
  required List<AcpSessionState> sessions,
  required HostBridgeMetadata bridges,
  required Set<int> connectedHosts,
  required Map<int, String> hostLabels,
  Iterable<AcpSessionKey>? Function()? recentKeys,
  void Function(int hostId)? onUnknownOwner,
}) {
  String hostLabel(int hostId) => hostLabels[hostId] ?? 'Host $hostId';
  final items = <WaitingOnYouItem>[];
  final tracked = {for (final session in sessions) session.key: session};
  final attachedHere = locallyAttachedBridges(tracked.values);
  final forks = <(int, String), List<AcpSessionState>>{};
  final seen = <(AcpBridgeKey, String)>{};
  for (final session in tracked.values) {
    final key = session.key;
    final hostId = key.hostId;
    if (!connectedHosts.contains(hostId)) continue;
    final bridgeKey = (hostId, key.bridgeId);
    (forks[bridgeKey] ??= []).add(session);
    final reason = acpSessionWaitingReason(
      session,
      bridge: bridges.bridge(hostId, key.bridgeId),
      attachedHere: attachedHere.contains(bridgeKey),
    );
    if (reason == null) continue;
    // Detached request counts are allocated across the bridge below.
    if (!session.isLive && reason != AttentionReason.signIn) continue;
    void add(AttentionReason reason, {AcpRequestFocus? request}) {
      items.add(
        WaitingOnYouItem(
          reason: reason,
          key: key,
          hostLabel: hostLabel(hostId),
          title: acpSessionDisplayTitle(session),
          providerLabel: session.providerLabel,
          cwdSummary: acpCwdSummary(session.cwd),
          since: request?.since ?? session.lastActivityAt,
          tracked: true,
          request: request,
        ),
      );
    }

    if (!session.isLive) {
      add(reason);
      continue;
    }
    // Whichever fork displays a shared card can still have a blocked
    // child of its own. Deduplication order must not hide that work.
    var addedSessionCard = false;
    for (final request in AcpRequestFocus.pending(session)) {
      if (seen.add((key.bridge, request.anchor))) {
        add(request.kind.reason, request: request);
        if (!request.shared) addedSessionCard = true;
      }
    }
    final action = acpSessionAction(session);
    if (action != null &&
        (!addedSessionCard || action == AttentionReason.signIn)) {
      add(action);
    }
  }
  for (final MapEntry(key: hostId, value: host) in bridges.hosts.entries) {
    if (!connectedHosts.contains(hostId)) continue;
    for (final bridge in host.byId.values) {
      final bridgeKey = (hostId, bridge.id);
      final reason = bridgeWaitingReason(
        bridge,
        attachedHere: attachedHere.contains(bridgeKey),
      );
      if (reason == null) continue;
      final reports = _hostRequests(
        hostId,
        bridge,
        forks[bridgeKey] ?? const [],
        reason,
        childDecisions: host._childDecisions,
        recentKeys: recentKeys,
        onUnknownOwner: () => onUnknownOwner?.call(hostId),
      );
      for (final MapEntry(key: key, value: reasons) in reports.entries) {
        final session = tracked[key];
        // Local decisions (including a resolution) supersede a host poll.
        if (session != null &&
            (session.isLive ||
                session.remoteWriter != null ||
                session.status == AcpConnectionStatus.reconnecting ||
                !(session.isOpenMuxWindow ||
                    session.status == AcpConnectionStatus.failed))) {
          continue;
        }
        final primary = key.acpSessionId == bridge.sessionId?.trim();
        final bridgeTitle = primary ? bridge.sessionTitle?.trim() : null;
        final label = bridge.provider.trim().isEmpty
            ? 'Native agent'
            : bridge.provider.trim();
        final cwd = session?.cwd ?? (primary ? bridge.cwd : null);
        items.add(
          WaitingOnYouItem(
            reason: reasons.first,
            key: key,
            hostLabel: hostLabel(hostId),
            title: session != null
                ? acpSessionDisplayTitle(session)
                : (bridgeTitle?.isNotEmpty ?? false)
                ? bridgeTitle!
                : label,
            providerLabel: session?.providerLabel ?? label,
            cwdSummary: cwd == null ? null : acpCwdSummary(cwd),
            since: bridge.lastActivity,
            tracked: session != null,
            reported: true,
            alsoNeedsInput: reasons.length > 1,
          ),
        );
      }
    }
  }
  items.sort((a, b) {
    final reason = a.reason.index.compareTo(b.reason.index);
    if (reason != 0) return reason;
    final recency = b.since!.compareTo(a.since!);
    if (recency != 0) return recency;
    final session = a.key.value.compareTo(b.key.value);
    if (session != 0) return session;
    return (a.request?.anchor ?? '').compareTo(b.request?.anchor ?? '');
  });
  return items;
}

bool _hasRetainedDecision(AcpSessionState session) =>
    session.pendingPermissions.isNotEmpty ||
    session.pendingWrites.isNotEmpty ||
    session.pendingElicitations.isNotEmpty ||
    session.awaitingElicitations.isNotEmpty;

/// The host names the oldest owner of each kind, never individual cards.
/// Prefer those references, then retained requests on older helpers. A live
/// fork only accounts for the kind it actually holds. Browser continuations
/// are already accepted and cannot claim a new host question.
Map<AcpSessionKey, Set<AttentionReason>> _hostRequests(
  int hostId,
  MonkeyMuxAcpBridgeMetadata bridge,
  List<AcpSessionState> forks,
  AttentionReason reason, {
  required Set<_ChildDecision> childDecisions,
  required Iterable<AcpSessionKey>? Function()? recentKeys,
  required VoidCallback onUnknownOwner,
}) {
  final provider = bridge.providerId?.trim();
  final id = bridge.sessionId?.trim();
  final fallback =
      provider != null && provider.isNotEmpty && id != null && id.isNotEmpty
      ? AcpSessionKey.of(
          hostId: hostId,
          providerId: provider,
          bridgeId: bridge.id,
          acpSessionId: id,
        )
      : null;
  final candidates = [
    for (final live in [true, false])
      for (final session in forks)
        if (session.isLive == live &&
            (provider == null ||
                provider.isEmpty ||
                session.key.providerId == provider) &&
            (session.isOpenMuxWindow ||
                session.status == AcpConnectionStatus.failed))
          session,
  ];
  final reports = <AcpSessionKey, Set<AttentionReason>>{};
  void report(AcpSessionKey? key, AttentionReason kind) {
    if (key != null) (reports[key] ??= {}).add(kind);
  }

  if (reason == AttentionReason.hostRequest) {
    // A file-only or legacy report does not identify its owner. Never pick
    // the first of several retained forks merely because it was seen first.
    final live = <String>{};
    final matches = <AcpSessionKey, AttentionReason>{};
    for (final session in candidates) {
      for (final request in AcpRequestFocus.pending(session)) {
        if (request.kind == AcpDecisionKind.browser) continue;
        if (bridge.pendingPermissionCount != null &&
            request.kind != AcpDecisionKind.write) {
          continue;
        }
        if (session.isLive) {
          live.add(request.anchor);
        } else if (!live.contains(request.anchor)) {
          matches.putIfAbsent(session.key, () => request.kind.reason);
        }
      }
    }
    if (live.length >= bridge.pendingRequestCount) return reports;
    if (live.isNotEmpty || matches.length > 1) {
      onUnknownOwner();
    } else if (matches.isNotEmpty) {
      report(matches.keys.single, matches.values.single);
      if (bridge.pendingRequestCount > 1) onUnknownOwner();
    } else if (fallback != null) {
      report(fallback, reason);
    } else {
      onUnknownOwner();
    }
    return reports;
  }

  // A real session ID always outranks a child association, including a
  // saved fork. Wait for that lookup before making a child route actionable.
  ({AcpSessionKey key, bool answeredChild})? resolve(
    String ref,
    AttentionReason kind,
  ) {
    bool matches(String id) =>
        id.isNotEmpty && MonkeyMuxAcpBridgeMetadata.sessionRef(id) == ref;
    for (final session in candidates) {
      if (matches(session.key.acpSessionId)) {
        return (key: session.key, answeredChild: false);
      }
    }
    if (fallback != null && matches(fallback.acpSessionId)) {
      return (key: fallback, answeredChild: false);
    }
    if (provider == null || provider.isEmpty) return null;
    if (recentKeys != null) {
      final saved = recentKeys();
      if (saved == null) return null;
      for (final key in saved) {
        if (key.hostId == hostId &&
            key.bridgeId == bridge.id &&
            key.providerId == provider &&
            matches(key.acpSessionId)) {
          return (key: key, answeredChild: false);
        }
      }
    }

    // The helper normally reports the root. A request received before the
    // child association can still name the child. Detaching clears activity
    // but can leave its session-scoped card on the parent.
    final parent = candidates
        .where(
          (session) =>
              session.childStates.keys.any(matches) ||
              _decisionSessions(session, kind).any(matches) ||
              childDecisions.contains((session.key, kind, ref)),
        )
        .singleOrNull;
    if (parent == null ||
        parent.key.acpSessionId.isEmpty ||
        parent.remoteWriter != null) {
      return null;
    }
    if (!parent.isLive || _decisionSessions(parent, kind).any(matches)) {
      return (key: parent.key, answeredChild: false);
    }
    // Only a matching live card from this read can account for an answer.
    // Its parent may still have other cards of the same kind.
    if (!childDecisions.contains((parent.key, kind, ref))) return null;
    return (key: parent.key, answeredChild: true);
  }

  void allocate({
    required int count,
    required AttentionReason kind,
    required Iterable<String> Function(AcpSessionState) keys,
    String? ownerRef,
    AcpSessionKey? defaultOwner,
    bool writes = false,
  }) {
    if (count <= 0) return;
    final live = <String>{};
    final shared = <String>{};
    final retained = <AcpSessionKey>{};
    for (final session in candidates) {
      if (session.isLive) {
        live.addAll(keys(session));
        if (kind == AttentionReason.input) {
          shared.addAll(
            session.pendingElicitations
                .where((e) => e.isRequestScoped)
                .map((e) => e.requestKey),
          );
        }
      } else if (keys(session).any((key) => !live.contains(key))) {
        retained.add(session.key);
      }
    }
    var remaining = count - live.length;
    // A shared question can be live here while its origin is detached.
    // A session-scoped card, in contrast, cannot cover another named fork.
    if (remaining <= 0 && (shared.isNotEmpty || ownerRef == null)) return;
    void assign(AcpSessionKey key) {
      final session = candidates.where((s) => s.key == key).firstOrNull;
      final interactions =
          !writes &&
          kind == AttentionReason.permission &&
          session != null &&
          session.pendingPermissions.isNotEmpty &&
          session.pendingPermissions.every((p) => p.isInteraction);
      report(key, interactions ? AttentionReason.input : kind);
    }

    // Only the oldest owner is confirmed. Even an exact count match
    // cannot tell whether another fork's request was replaced remotely.
    if (ownerRef != null) {
      final owner = resolve(ownerRef, kind);
      if (owner == null) {
        if (remaining > 0) onUnknownOwner();
        return;
      }
      final origin = candidates.where((s) => s.key == owner.key).firstOrNull;
      if (origin != null && origin.isLive) {
        // The older poll can still include a locally resolved card.
        if (owner.answeredChild || keys(origin).isEmpty) remaining--;
      } else if (origin == null || !keys(origin).any(shared.contains)) {
        assign(owner.key);
        remaining--;
      }
      if (remaining > 0) onUnknownOwner();
      return;
    }

    // Older helpers and file requests lack owner references. Keep a
    // single candidate only when no other fork competes for that slot.
    if (retained.length > 1 || live.isNotEmpty) {
      onUnknownOwner();
    } else if (retained.isNotEmpty) {
      assign(retained.single);
      if (remaining > 1) onUnknownOwner();
    } else if (!writes) {
      // Untyped file reads and terminal calls do not imply approvals.
      if (defaultOwner != null) {
        assign(defaultOwner);
      } else {
        onUnknownOwner();
      }
    }
  }

  final permissions = bridge.pendingPermissionCount ?? 0;
  final questions = bridge.pendingInputCount ?? 0;
  allocate(
    count: permissions,
    kind: AttentionReason.permission,
    keys: (s) => s.pendingPermissions.map((p) => p.requestKey),
    ownerRef: bridge.permissionSessionRef,
    defaultOwner: fallback,
  );
  allocate(
    count: questions,
    kind: AttentionReason.input,
    keys: (s) => s.pendingElicitations.map((e) => e.requestKey),
    ownerRef: bridge.inputSessionRef,
    defaultOwner: reports.keys.firstOrNull ?? fallback,
  );
  allocate(
    count: bridge.pendingRequestCount - permissions - questions,
    kind: AttentionReason.permission,
    keys: (s) => s.pendingWrites.map((w) => w.requestKey),
    writes: true,
  );
  return reports;
}

/// Value-equal digest over a projected list of ACP sessions, used with
/// Riverpod `.select` so streamed timeline chunks never rebuild consumers that
/// only inspect session metadata or status.
@immutable
final class AcpSessionsDigest {
  /// Creates a digest from pre-projected [entries].
  const AcpSessionsDigest(this.entries);

  /// Digest of the fields that affect [waitingOnYouProvider].
  factory AcpSessionsDigest.forWaitingOnYou(List<AcpSessionState> sessions) =>
      AcpSessionsDigest([
        for (final session in sessions)
          (
            coreFields(session),
            session.remoteWriter != null,
            // Include lastActivityAt only when a session might be waiting, so
            // ordinary live streaming ticks keep the digest unchanged.
            (!session.isLive ||
                    _hasRetainedDecision(session) ||
                    session.pendingAuthentication ||
                    session.error != null)
                ? session.lastActivityAt
                : null,
          ),
        for (final session in sessions) ...[
          for (final request in AcpRequestFocus.pending(session))
            (session.key, request, request.toolAction),
          // A child can move without changing counts or activity. Permission
          // anchors already include the owner, question anchors do not.
          for (final id in session.childStates.keys) (session.key, id),
          for (final question in session.pendingElicitations)
            (
              session.key,
              question.requestKey,
              question.request.scope.sessionId,
            ),
        ],
      ]);

  /// Digest of open MonkeyMux native windows on [hostId] for home connection
  /// badges.
  factory AcpSessionsDigest.forHostMuxWindows(
    List<AcpSessionState> sessions, {
    required int? hostId,
  }) => AcpSessionsDigest([
    for (final session in sessions)
      if (session.key.hostId == hostId && session.isMuxWindowCandidate)
        (
          coreFields(session),
          AcpActivitySnapshot.fromSession(session),
          session.remoteWriter != null,
          session.usage,
        ),
  ]);

  /// Projects the core non-timeline fields of [session] shared across attention
  /// and home-badge selectors.
  static Object coreFields(AcpSessionState session) => (
    session.key,
    session.status,
    session.attached,
    session.promptStatus,
    session.hasActiveWork,
    acpChildNeedsAction(session),
    session.title,
    session.providerLabel,
    session.cwd,
    session.pendingAuthentication,
    session.error,
    session.pendingPermissions.length,
    session.pendingPermissions.firstOrNull?.requestKey,
    session.pendingWrites.length,
    session.pendingWrites.firstOrNull?.requestKey,
    session.pendingElicitations.length,
    session.pendingElicitations.firstOrNull?.requestKey,
    session.awaitingElicitations.length,
  );

  /// Projected per-session tuples compared by value.
  final List<Object?> entries;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! AcpSessionsDigest || entries.length != other.entries.length) {
      return false;
    }
    for (var i = 0; i < entries.length; i++) {
      if (entries[i] != other.entries[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(entries);
}

/// Confirmed workspace window state needed by the inbox.
@immutable
final class _WorkspaceAttention {
  const _WorkspaceAttention({
    this.confirmed = false,
    this.blocked = const <TmuxWindow>[],
    this.working = 0,
    this.nativeBridges = const <(String, String)>{},
    this.taskRequests = const [],
  });

  static const unconfirmed = _WorkspaceAttention();

  final bool confirmed;
  final List<TmuxWindow> blocked;
  final int working;
  final Set<(String, String)> nativeBridges;
  // One entry per window, independent of title changes. A terminal without
  // a bridge contributes one request unless OSC 7501 already counts it.
  final List<(String?, String?, String?)> taskRequests;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _WorkspaceAttention &&
          confirmed == other.confirmed &&
          working == other.working &&
          listEquals(blocked, other.blocked) &&
          listEquals(taskRequests, other.taskRequests) &&
          setEquals(nativeBridges, other.nativeBridges);

  @override
  int get hashCode => Object.hash(
    confirmed,
    working,
    Object.hashAll(blocked),
    Object.hashAll(taskRequests),
    Object.hashAllUnordered(nativeBridges),
  );
}

/// Subscribe only to status on the live MonkeyMux channel. No list command
/// or periodic agent discovery is needed for the inbox.
final _workspaceAttention = StreamProvider.autoDispose
    .family<_WorkspaceAttention, (SshSession, String)>((ref, workspace) {
      final (session, name) = workspace;
      final mux = ref.watch(monkeyMuxServiceProvider);
      return Stream<_WorkspaceAttention>.multi((controller) {
        var windows = const <TmuxWindow>[];
        var confirmed = false;
        void publish() => controller.add(
          _WorkspaceAttention(
            confirmed: confirmed,
            working: windows
                .where(
                  (window) =>
                      !window.isNativeAcp &&
                      window.programStatus?.state ==
                          TerminalProgramState.working,
                )
                .length,
            blocked: [
              for (final window in windows)
                if (!window.isNativeAcp &&
                    window.programStatus?.state == TerminalProgramState.blocked)
                  window,
            ],
            taskRequests: [
              for (final window in windows)
                if (window.taskStatus == MuxTaskStatus.needsInput &&
                    (window.isNativeAcp ||
                        window.programStatus?.state !=
                            TerminalProgramState.blocked))
                  (
                    window.nativeAcpBridgeId,
                    window.nativeAcpProviderId,
                    window.nativeAcpSessionId,
                  ),
            ],
            nativeBridges: {
              for (final window in windows)
                if (window.isNativeAcp) ...[
                  (window.nativeAcpBridgeId!, window.nativeAcpProviderId!),
                  for (final previous in window.nativeAcpPreviousBridgeIds)
                    (previous, window.nativeAcpProviderId!),
                ],
            },
          ),
        );
        final subscription = mux
            .watchWindowStatusChanges(session, name)
            .listen(
              (event) {
                // A removal invalidates indices until the shared observer refreshes.
                if (event is TmuxWindowReloadEvent) {
                  windows = const [];
                  confirmed = false;
                } else {
                  windows = applyTmuxWindowChangeEvent(windows, event);
                  confirmed = true;
                }
                publish();
              },
              onError: controller.addError,
              onDone: () => controller
                ..add(_WorkspaceAttention.unconfirmed)
                ..close(),
            );
        controller.onCancel = subscription.cancel;
        publish();
      }).distinct();
    });

/// Mux attachment and OSC status can change without an SSH connection-state
/// transition. Ignore other metadata such as output titles and progress.
typedef _TerminalSource = (RemoteMuxBackend?, String?, AttentionReason?);
final _terminalSource = Provider.autoDispose
    .family<_TerminalSource, SshSession>((ref, session) {
      _TerminalSource source() => (
        session.remoteMuxBackend,
        session.remoteMuxSessionName,
        session.remoteMuxBackend == null
            ? terminalProgramWaitingReason(session.programStatus)
            : null,
      );
      final current = source();
      void changed() {
        if (current != source()) ref.invalidateSelf();
      }

      session.addMetadataListener(changed);
      ref.onDispose(() => session.removeMetadataListener(changed));
      return current;
    });

/// Counts for the SSH notification and Live Activity. Reuse only the shared
/// status channel and attached chats. Watching the inbox itself would start
/// polling every host for detached bridges in the background.
final backgroundWorkCountsProvider = Provider.autoDispose((ref) {
  final sessions = ref.watch(activeSessionsProvider);
  final active = ref.read(activeSessionsProvider.notifier);
  final secondary = ref.watch(secondaryMuxAttachmentsProvider);
  final workspaces = <(int, String)>{};
  final connectedHosts = <int>{};
  var waiting = 0;
  var working = 0;
  for (final entry in sessions.entries) {
    if (entry.value != SshConnectionState.connected) continue;
    final session = active.getSession(entry.key);
    if (session == null || session.isClosing) continue;
    connectedHosts.add(session.hostId);
    final (backend, name, _) = ref.watch(_terminalSource(session));
    if (backend != RemoteMuxBackend.monkeyMux ||
        name == null ||
        name.isEmpty ||
        secondary.contains(entry.key) ||
        !workspaces.add((session.hostId, name))) {
      continue;
    }
    final snapshot = ref
        .watch(_workspaceAttention((session, name)))
        .asData
        ?.value;
    waiting += snapshot?.blocked.length ?? 0;
    working += snapshot?.working ?? 0;
  }
  if (connectedHosts.isNotEmpty) {
    final manager = ref.watch(acpSessionManagerProvider);
    final native = ref.watch(
      acpSessionManagerStateProvider.select((state) {
        var working = 0;
        var waiting = 0;
        for (final session
            in state.asData?.value.sessions ?? manager.state.sessions) {
          if (!connectedHosts.contains(session.key.hostId) ||
              !session.isLive ||
              session.status == AcpConnectionStatus.reconnecting) {
            continue;
          }
          if (acpSessionWaitingReason(session) != null) {
            waiting++;
          } else if (session.hasActiveWork) {
            working++;
          }
        }
        return (working, waiting);
      }),
    );
    working += native.$1;
    waiting += native.$2;
  }
  return (working: working, waiting: waiting);
});

final class _ConnectedWorkspaceState {
  final terminals = <WaitingTerminal>[];
  final monkeyMuxHosts = <int>{};
  final nonMonkeyMuxHosts = <int>{};
  final unconfirmedHosts = <int>{};
  final nativeBridges = <int, Set<(String, String)>>{};
}

_ConnectedWorkspaceState _collectWorkspaceState(
  Ref ref,
  Iterable<SshSession> connections,
  Map<int, String> hostLabels,
) {
  final state = _ConnectedWorkspaceState();
  final secondary = ref.watch(secondaryMuxAttachmentsProvider);
  for (final session in connections) {
    final id = session.connectionId;
    final hostId = session.hostId;
    final hostLabel = hostLabels[hostId] ?? 'Host $hostId';
    final (backend, name, reason) = ref.watch(_terminalSource(session));
    if (backend == null) {
      state.nonMonkeyMuxHosts.add(hostId);
      if (reason != null) {
        state.terminals.add(
          WaitingTerminal(
            hostLabel: hostLabel,
            title: 'Terminal #$id',
            providerLabel: 'SSH',
            reason: reason,
            target: TerminalNotificationPayload(
              hostId: hostId,
              connectionId: id,
            ),
          ),
        );
      }
      continue;
    }
    if (backend != RemoteMuxBackend.monkeyMux) {
      state.nonMonkeyMuxHosts.add(hostId);
      continue;
    }
    state.monkeyMuxHosts.add(hostId);
    if (name == null || name.isEmpty) {
      state.unconfirmedHosts.add(hostId);
      continue;
    }
    if (secondary.contains(id)) continue;
    final attention =
        ref.watch(_workspaceAttention((session, name))).asData?.value ??
        _WorkspaceAttention.unconfirmed;
    if (!attention.confirmed) {
      state.unconfirmedHosts.add(hostId);
    }
    if (attention.nativeBridges.isNotEmpty) {
      (state.nativeBridges[hostId] ??= {}).addAll(attention.nativeBridges);
    }
    for (final window in attention.blocked) {
      final reason = terminalProgramWaitingReason(window.programStatus);
      if (reason == null) continue;
      final tool = window.displayAgentTool;
      state.terminals.add(
        WaitingTerminal(
          hostLabel: hostLabel,
          title: '${tool?.label ?? 'Terminal'} · window ${window.index}',
          providerLabel: 'Connection #$id',
          reason: reason,
          tool: tool,
          target: TerminalNotificationPayload(
            hostId: hostId,
            connectionId: id,
            tmuxSessionName: name,
            tmuxWindowIndex: window.index,
            tmuxWindowId: window.id,
          ),
        ),
      );
    }
  }
  return state;
}

bool _matchesWorkspaceBridge(
  MonkeyMuxAcpBridgeMetadata bridge,
  Set<(String, String)> nativeBridges,
) {
  final provider = bridge.providerId?.trim();
  if (provider != null && provider.isNotEmpty) {
    return nativeBridges.contains((bridge.id, provider));
  }
  return nativeBridges.any((entry) => entry.$1 == bridge.id);
}

HostBridges _scopeHostBridges(
  int hostId,
  HostBridges host, {
  required _ConnectedWorkspaceState workspaceState,
  required Set<String> trackedBridgeIds,
}) {
  final hasMonkeyMux = workspaceState.monkeyMuxHosts.contains(hostId);
  final hasNonMonkeyMux = workspaceState.nonMonkeyMuxHosts.contains(hostId);
  if (hasMonkeyMux) {
    final nativeBridges =
        workspaceState.nativeBridges[hostId] ?? const <(String, String)>{};
    return host.where(
      (bridge) =>
          _matchesWorkspaceBridge(bridge, nativeBridges) ||
          (hasNonMonkeyMux && trackedBridgeIds.contains(bridge.id)),
    );
  }
  // Plain SSH hosts share the remote user's bridge list with every other saved
  // host pointing at that machine; keep only bridges tracked on this host.
  return host.where((bridge) => trackedBridgeIds.contains(bridge.id));
}

// Connections watches this only while the inbox is visible. Its lifetime
// spans every metadata, session and window update during that visit. Reading
// the notifier here adds no second subscription to the shared poller.
final _inboxVisitProvider = Provider.autoDispose<void>((ref) {
  ref.read(_bridgePollerProvider.notifier)._beginInboxVisit();
});

HostBridgeMetadata _inboxBridges(Ref ref, Map<int, SshSession> connections) {
  if (connections.isEmpty) return HostBridgeMetadata.empty;
  final metadata = ref.watch(connectionBridgeMetadataProvider);
  ref.watch(_inboxVisitProvider);
  final generation = ref.read(_bridgePollerProvider.notifier)._generation;
  // A replacement connection to the same host must wait for its own poll.
  return HostBridgeMetadata({
    for (final entry in metadata.hosts.entries)
      if (entry.value.generation == generation &&
          connections[entry.value.connectionId]?.hostId == entry.key)
        entry.key: entry.value,
  });
}

// Read the existing local index once per visit that needs it. Neither
// timeline content nor display metadata participates in owner resolution.
final _recentInboxKeys = FutureProvider.autoDispose<List<AcpSessionKey>>((
  ref,
) async {
  final recent = await ref
      .watch(acpSessionManagerProvider)
      .loadRecentSessions();
  return [for (final session in recent) session.key];
});

/// Value-equal snapshot of connected SSH connection IDs so
/// [waitingOnYouProvider] ignores unrelated [activeSessionsProvider] refreshes.
@immutable
final class _ConnectedConnectionIds {
  const _ConnectedConnectionIds(this.ids);

  final List<int> ids;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _ConnectedConnectionIds && listEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAll(ids);
}

final _connectedIds = activeSessionsProvider.select(
  (states) => _ConnectedConnectionIds([
    for (final entry in states.entries)
      if (entry.value == SshConnectionState.connected) entry.key,
  ]),
);

/// Native decisions and explicitly blocked terminals across connected hosts.
///
/// Watching this starts [connectionBridgeMetadataProvider] polling.
final waitingOnYouProvider = Provider.autoDispose<WaitingOnYouSnapshot>((ref) {
  final manager = ref.watch(acpSessionManagerProvider);
  ref.watch(
    acpSessionManagerStateProvider.select(
      (asyncState) => AcpSessionsDigest.forWaitingOnYou(
        asyncState.asData?.value.sessions ?? manager.state.sessions,
      ),
    ),
  );
  final sessions =
      ref.read(acpSessionManagerStateProvider).asData?.value.sessions ??
      manager.state.sessions;
  final connectedIds = ref.watch(_connectedIds);
  final activeSessions = ref.read(activeSessionsProvider.notifier);
  final connections = {
    for (final connectionId in connectedIds.ids)
      if (activeSessions.getSession(connectionId) case final session?
          when !session.isClosing)
        connectionId: session,
  };
  final connectedHosts = {
    for (final session in connections.values) session.hostId,
  };
  final rawBridges = _inboxBridges(ref, connections);
  final hosts = ref.watch(allHostsProvider).asData?.value ?? const <Host>[];
  final hostLabels = {for (final host in hosts) host.id: host.label};
  final workspaceState = _collectWorkspaceState(
    ref,
    connections.values,
    hostLabels,
  );
  final trackedBridgesByHost = <int, Set<String>>{};
  for (final session in sessions) {
    (trackedBridgesByHost[session.key.hostId] ??= {}).add(session.key.bridgeId);
  }
  final bridges = HostBridgeMetadata({
    for (final MapEntry(key: hostId, value: host) in rawBridges.hosts.entries)
      hostId: _scopeHostBridges(
        hostId,
        host,
        workspaceState: workspaceState,
        trackedBridgeIds: trackedBridgesByHost[hostId] ?? const {},
      ),
  });
  final unavailable = <int, String>{};
  late final recentKeys = ref.watch(_recentInboxKeys).asData?.value;
  final native = buildWaitingOnYouItems(
    sessions: sessions,
    bridges: bridges,
    connectedHosts: connectedHosts,
    hostLabels: hostLabels,
    recentKeys: () => recentKeys,
    onUnknownOwner: (id) {
      final label = hostLabels[id] ?? 'Host $id';
      unavailable[id] = '$label · requests unverified';
    },
  );
  final terminals = workspaceState.terminals;
  for (final session in sessions) {
    final hostId = session.key.hostId;
    final reconnecting = session.status == AcpConnectionStatus.reconnecting;
    final unconfirmedWorkspace = workspaceState.unconfirmedHosts.contains(
      hostId,
    );
    final reportedBridge =
        bridges.bridge(hostId, session.key.bridgeId) ??
        (unconfirmedWorkspace
            ? rawBridges.bridge(hostId, session.key.bridgeId)
            : null);
    final reportedWhileReconnecting =
        reconnecting && (reportedBridge?.pendingRequestCount ?? 0) > 0;
    if ((!_hasRetainedDecision(session) && !reportedWhileReconnecting) ||
        !(session.isOpenMuxWindow ||
            session.status == AcpConnectionStatus.failed)) {
      continue;
    }
    final host = hostLabels[hostId] ?? 'Host $hostId';
    if (!connectedHosts.contains(hostId)) {
      unavailable[hostId] = '$host · disconnected';
    } else if (reconnecting ||
        (!session.isLive &&
            (!bridges.hosts.containsKey(hostId) || unconfirmedWorkspace) &&
            !native.any((item) => item.key == session.key))) {
      unavailable[hostId] = '$host · requests unverified';
    }
  }
  return WaitingOnYouSnapshot([
    for (final reason in AttentionReason.values.where(
      (r) => r.isWaitingOnYou,
    )) ...[
      ...native.where((item) => item.reason == reason),
      ...terminals.where((item) => item.reason == reason),
    ],
  ], unavailable: unavailable.values);
});

/// Why agents wait in the workspaces open on [connectionIds], one reason for
/// each window or chat, most urgent first.
///
/// Watching this starts [connectionBridgeMetadataProvider] polling.
List<AttentionReason> watchWaitingWindows(
  WidgetRef ref,
  Iterable<int> connectionIds, {
  bool includeTaskRequests = false,
}) {
  final ids = connectionIds.toSet();
  final sessions = ref.read(activeSessionsProvider.notifier);
  (int, String, String)? workspaceOf(int? id, String? name) {
    final connection = id == null ? null : sessions.getActiveConnection(id);
    final workspace = name?.trim() ?? '';
    return connection == null || workspace.isEmpty
        ? null
        : (connection.hostId, connection.endpointKey, workspace);
  }

  // The list credits a workspace to its newest attachment, which can belong
  // to another project, so match the workspace instead of the connection.
  final secondary = ref.watch(secondaryMuxAttachmentsProvider);
  final workspaces = <(int, String, String), (SshSession, String)>{};
  for (final id in ids) {
    final state = ref.watch(activeSessionsProvider.select((s) => s[id]));
    if (state != SshConnectionState.connected) continue;
    final session = sessions.getSession(id);
    if (session == null || session.isClosing) continue;
    final (backend, name, _) = ref.watch(_terminalSource(session));
    final workspace = workspaceOf(id, name);
    if (backend != RemoteMuxBackend.monkeyMux || workspace == null) continue;
    if (!secondary.contains(id) || !workspaces.containsKey(workspace)) {
      workspaces[workspace] = (session, name!);
    }
  }
  final chats = <(int, String, String)>{};
  final requests = <(int, String?, String?, String?)>[];
  for (final source in workspaces.values) {
    final snapshot = ref.watch(_workspaceAttention(source)).asData?.value;
    if (snapshot == null) continue;
    final host = source.$1.hostId;
    for (final (bridge, provider) in snapshot.nativeBridges) {
      chats.add((host, bridge, provider));
    }
    if (includeTaskRequests) {
      for (final (bridge, provider, session) in snapshot.taskRequests) {
        requests.add((host, bridge, provider, session));
      }
    }
  }
  final reasons = <Object, AttentionReason>{};
  for (final item in ref.watch(waitingOnYouProvider).items) {
    final (Object row, isHere) = switch (item) {
      WaitingTerminal(:final target) => (
        target,
        target.tmuxSessionName == null
            ? ids.contains(target.connectionId)
            : workspaces.containsKey(
                workspaceOf(target.connectionId, target.tmuxSessionName),
              ),
      ),
      WaitingOnYouItem(:final key) => (
        key,
        chats.contains((key.hostId, key.bridgeId, key.providerId)),
      ),
    };
    if (isHere) reasons.putIfAbsent(row, () => item.reason);
  }
  // Prefer a specific permission or question on this conversation over
  // a second count for the agent's own needs_input report.
  final waiting = <(int, String, String, String?)>{
    for (final key in reasons.keys.whereType<AcpSessionKey>()) ...[
      (key.hostId, key.bridgeId, key.providerId, key.acpSessionId),
      (key.hostId, key.bridgeId, key.providerId, null),
    ],
  };
  return [
    ...reasons.values,
    for (final request in requests)
      if (!waiting.contains(request)) AttentionReason.input,
  ];
}

/// Resolves where Open should land for [item].
///
/// A restored project's first shell needs the same workspace name that
/// verified the bridge. Without a match, keep the host fallback for a single
/// workspace, but never let host-wide reuse choose between projects.
Future<String?> resolveWaitingOnYouLocation(
  WaitingOnYouItem item, {
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
}) async {
  final workspaces = <String>{};
  final resolved = await resolveAcpNotificationTarget(
    target: item.key,
    sessions: sessions,
    includeRestoredProjects: true,
    listWindows: (session, workspace) {
      workspaces.add(workspace);
      return listWindows(session, workspace);
    },
  );
  // Saved focus alone can refer to a chat from a different project.
  if (resolved?.tmuxWindowIndex == null && workspaces.length > 1) return null;
  return resolved == null
      ? item.terminalLocation()
      : item.terminalLocation(
          resolved.connectionId,
          resolved.tmuxSessionName,
          resolved.tmuxWindowIndex,
          resolved.tmuxWindowId,
        );
}

/// Agent identities on [session]'s host whose reported allowance is low.
///
/// Each identity is a tool plus Pi's live model provider. Reads the same
/// account rings the terminal bar shows, so it is empty unless usage rings
/// are enabled. Watches nothing while [context] is offstage.
Set<(AgentLaunchTool, String?)> watchLowQuotaTools(
  BuildContext context,
  WidgetRef ref, {
  required SshSession? session,
  required Iterable<(AgentLaunchTool, String?)> tools,
}) {
  if (session == null || !attentionSurfaceVisible(context)) {
    return const <(AgentLaunchTool, String?)>{};
  }
  final low = <(AgentLaunchTool, String?)>{};
  for (final identity in tools.toSet()) {
    final (tool, modelProvider) = identity;
    if (!supportsAgentUsageRings(tool, modelProvider: modelProvider)) continue;
    final rings = ref
        .watch(
          agentUsageRingsProvider((
            session: session,
            tool: tool,
            modelProvider: modelProvider,
          )),
        )
        .asData
        ?.value;
    if (rings?.isLow ?? false) low.add(identity);
  }
  return low;
}
