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

import 'package:clock/clock.dart';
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
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_notification_target.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/ssh_exec_queue.dart';
import '../../domain/services/ssh_service.dart';
import '../widgets/acp_session_presentation.dart';
import 'agent_usage_rings_provider.dart';
import 'entity_list_providers.dart';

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

  /// Connection the metadata was read over.
  final int connectionId;

  /// Bridges by opaque bridge id.
  final Map<String, MonkeyMuxAcpBridgeMetadata> byId;

  /// Local observation time. Excluded from equality for the visible lists.
  final DateTime observedAt = clock.now();

  /// Whether a unique writable parent showed this child decision during
  /// the read and no longer has it. An idle child alone is insufficient.
  bool answeredChildDecision(
    Iterable<AcpSessionState> forks,
    String? providerId,
    AttentionReason kind,
    String ownerRef,
  ) {
    if (_childDecisions.isEmpty || providerId == null || providerId.isEmpty) {
      return false;
    }
    final parent = forks
        .where(
          (session) =>
              session.key.providerId == providerId &&
              _childDecisions.contains((session.key, kind, ownerRef)),
        )
        .singleOrNull;
    if (parent == null || !parent.isLive || parent.remoteWriter != null) {
      return false;
    }
    bool matches(String? id) =>
        id != null &&
        id.isNotEmpty &&
        MonkeyMuxAcpBridgeMetadata.sessionRef(id) == ownerRef;
    // Explicit session IDs take precedence over a child association.
    // Only a still-open card of the same kind can account for this slot.
    return !matches(byId[parent.key.bridgeId]?.sessionId?.trim()) &&
        !forks.any(
          (s) => s.key.providerId == providerId && matches(s.key.acpSessionId),
        ) &&
        !_decisionSessions(parent, kind).any(matches);
  }

  static Object _signature(MonkeyMuxAcpBridgeMetadata bridge) => (
    bridge.id,
    bridge.providerId,
    bridge.sessionId,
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
    bridge.inFlightSessionRefs == null
        ? null
        : (bridge.inFlightSessionRefs!.toList()..sort()).join(),
    bridge.activeSubagentCount,
    bridge.lastActivity,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostBridges &&
          connectionId == other.connectionId &&
          setEquals(_childDecisions, other._childDecisions) &&
          setEquals(
            byId.values.map(_signature).toSet(),
            other.byId.values.map(_signature).toSet(),
          );

  @override
  int get hashCode => Object.hash(
    connectionId,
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
/// An opted-in Live Activity shares the poller at a lower cadence when this
/// list has no watchers. Otherwise polling pauses and the snapshot is kept for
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

/// Last successful observations for the opt-in Live Activity. Unlike the
/// visible list, these survive a background cache clear until each host's
/// next poll succeeds or fails. Reuses the same low-priority SSH requests.
final activityBridgeReportsProvider =
    NotifierProvider.autoDispose<_ActivityBridgeReports, HostBridgeMetadata>(
      _ActivityBridgeReports.new,
    );

class _ActivityBridgeReports extends Notifier<HostBridgeMetadata> {
  @override
  HostBridgeMetadata build() {
    // A keep-alive link preserves the shared worker without counting as
    // a visible subscriber. Watching even just .notifier here would mask
    // the last screen leaving and the first screen returning.
    final poller = ref.read(_bridgePollerProvider.notifier);
    ref.onDispose(
      poller._observeActivity((hostId, report) {
        state = state.withHost(hostId, report);
      }),
    );
    return ref.read(_bridgePollerProvider);
  }

  // An identical successful response still confirms the observation date.
  @override
  bool updateShouldNotify(
    HostBridgeMetadata previous,
    HostBridgeMetadata next,
  ) => true;
}

/// How long an unwatched snapshot stays in memory before it is dropped.
const connectionAttentionRetainAfterHidden = Duration(seconds: 30);

/// How long polling continues after the last watcher leaves.
const _pauseAfterUnwatched = Duration(milliseconds: 100);

/// Longest wait, in poll intervals, before retrying a host whose list failed.
const _maxFailureBackoffIntervals = 12;

/// Refreshes [HostBridgeMetadata] every [connectionAttentionPollInterval].
class ConnectionBridgeMetadataNotifier extends Notifier<HostBridgeMetadata> {
  Timer? _timer;
  Timer? _pause;
  Timer? _release;
  AppLifecycleListener? _lifecycle;
  bool _backgrounded = false;
  int _generation = 0;
  bool _pollScheduled = false;

  /// Connections with a list in flight, and the failure backoff of each.
  /// Keyed by connection, not host, so a request stuck on a dropped
  /// connection never blocks its replacement, and a replacement starts
  /// without the old connection's backoff.
  final _inFlight = <int>{};
  final _failures = <int, int>{};
  final _skipPolls = <int, int>{};

  int _ticks = 0;
  bool _activityOnly = false;
  void Function(int, HostBridges?)? _onReport;

  VoidCallback _observeActivity(void Function(int, HostBridges?) onReport) {
    final link = ref.keepAlive();
    _onReport = onReport;
    return () {
      _onReport = null;
      if (_activityOnly) _stopTimer();
      link.close();
    };
  }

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
          if (_onReport == null) {
            _stopTimer();
            _generation++;
          } else {
            // Activity-only polls update the dated report, never the
            // actionable list. Returning screens must start empty.
            _activityOnly = true;
            state = HostBridgeMetadata.empty;
          }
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
        if (_activityOnly) {
          // A read started under the covering route cannot authorize a
          // request on return. Its finally block will retry without overlap.
          _activityOnly = false;
          _generation++;
        }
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
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    _backgrounded = !_appVisible(WidgetsBinding.instance.lifecycleState);
    _startTimer();
    _scheduleImmediatePoll();
    return HostBridgeMetadata.empty;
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
    _ticks = 0;
    _timer = Timer.periodic(connectionAttentionPollInterval, (_) {
      // Only a visible list needs five-second updates. With the Live
      // Activity alone, check at most twice a minute while foregrounded.
      if (_activityOnly && ++_ticks < 6) return;
      _ticks = 0;
      unawaited(poll());
    });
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
      _ticks = 0;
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
      if (session == null) continue;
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

  /// Polls every target host once. Exposed for tests.
  @visibleForTesting
  Future<void> poll() async {
    if (!ref.mounted || _backgrounded) return;
    final targets = _targets();
    var next = state;
    for (final hostId in state.hosts.keys) {
      if (!targets.containsKey(hostId)) {
        next = next.withHost(hostId, null);
        _onReport?.call(hostId, null);
      }
    }
    final polled = {for (final session in targets.values) session.connectionId};
    _failures.removeWhere((connectionId, _) => !polled.contains(connectionId));
    _skipPolls.removeWhere((connectionId, _) => !polled.contains(connectionId));
    state = next;
    final lister = ref.read(connectionBridgeListerProvider);
    await Future.wait([
      for (final MapEntry(key: hostId, value: session) in targets.entries)
        if (!_backingOff(session.connectionId))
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
      final report = HostBridges(
        connectionId: session.connectionId,
        bridges: bridges,
        childDecisions: children..addAll(_liveChildDecisions(hostId)),
      );
      if (!_activityOnly) state = state.withHost(hostId, report);
      _onReport?.call(hostId, report);
    } on Object catch (error) {
      // A failure that lands after the host moved to another connection, or
      // after backgrounding, must not drop or back off the newer state.
      if (generation != _generation || !_stillTarget(hostId, session)) return;
      // Stale counts would claim an agent is waiting when it may not be.
      state = state.withHost(hostId, null);
      _onReport?.call(hostId, null);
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

/// One native session that is blocked until the user answers.
@immutable
final class WaitingOnYouItem {
  /// Creates a waiting item.
  const WaitingOnYouItem({
    required this.reason,
    required this.key,
    required this.hostLabel,
    required this.title,
    required this.providerLabel,
    required this.since,
    required this.tracked,
    this.cwdSummary,
  });

  /// Why the session is blocked.
  final AttentionReason reason;

  /// Exact native session to open.
  final AcpSessionKey key;

  /// Saved host label, shown so the user knows which machine is waiting.
  final String hostLabel;

  /// Session title, or the provider label when the agent reported none.
  final String title;

  /// Provider display label.
  final String providerLabel;

  /// Short working-directory summary, when known.
  final String? cwdSummary;

  /// When the session started waiting, or its last reported activity.
  final DateTime since;

  /// Whether the app tracks this session. Untracked sessions open through
  /// the MonkeyMux window that hosts their bridge, which can reattach them.
  final bool tracked;

  /// Terminal identity used for the row's agent icon.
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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaitingOnYouItem &&
          reason == other.reason &&
          key == other.key &&
          hostLabel == other.hostLabel &&
          title == other.title &&
          providerLabel == other.providerLabel &&
          cwdSummary == other.cwdSummary &&
          since == other.since &&
          tracked == other.tracked;

  @override
  int get hashCode => Object.hash(
    reason,
    key,
    hostLabel,
    title,
    providerLabel,
    cwdSummary,
    since,
    tracked,
  );
}

/// Value-equal list of waiting items, most urgent first.
@immutable
final class WaitingOnYouSnapshot {
  /// Creates a snapshot.
  WaitingOnYouSnapshot(Iterable<WaitingOnYouItem> items)
    : items = List.unmodifiable(items);

  /// Nothing is waiting.
  static final empty = WaitingOnYouSnapshot(const <WaitingOnYouItem>[]);

  /// Items in display order.
  final List<WaitingOnYouItem> items;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WaitingOnYouSnapshot && listEquals(items, other.items);

  @override
  int get hashCode => Object.hashAll(items);
}

/// Builds the "waiting on you" list from tracked sessions and host-reported
/// bridges on [connectedHosts].
///
/// Tracked sessions use their own state, falling back to bridge counts while
/// detached. A bridge request that no tracked session claims is listed under
/// the session the bridge names, when it names its provider and session, so
/// it can be opened: one this app does not track (another device's fork, or
/// any session after an app restart), or a tracked one whose transport
/// failed.
List<WaitingOnYouItem> buildWaitingOnYouItems({
  required List<AcpSessionState> sessions,
  required HostBridgeMetadata bridges,
  required Set<int> connectedHosts,
  required Map<int, String> hostLabels,
}) {
  String hostLabel(int hostId) => hostLabels[hostId] ?? 'Host $hostId';
  final items = <WaitingOnYouItem>[];
  final attachedHere = locallyAttachedBridges(sessions);
  final tracked = {for (final session in sessions) session.key.value: session};
  // Bridges whose pending request a tracked session already lists.
  final claimed = <(int, String)>{};
  for (final session in sessions) {
    final hostId = session.key.hostId;
    if (!connectedHosts.contains(hostId)) continue;
    final bridgeKey = (hostId, session.key.bridgeId);
    final bridge = bridges.bridge(hostId, session.key.bridgeId);
    final reason = acpSessionWaitingReason(
      session,
      bridge: bridge,
      attachedHere: attachedHere.contains(bridgeKey),
    );
    if (reason == null) continue;
    claimed.add(bridgeKey);
    items.add(
      WaitingOnYouItem(
        reason: reason,
        key: session.key,
        hostLabel: hostLabel(hostId),
        title: acpSessionDisplayTitle(session),
        providerLabel: session.providerLabel,
        cwdSummary: acpCwdSummary(session.cwd),
        since: bridge != null && _waitsOnHostRequest(session, reason)
            ? bridge.lastActivity
            : acpSessionWaitingSince(session),
        tracked: true,
      ),
    );
  }
  for (final MapEntry(key: hostId, value: host) in bridges.hosts.entries) {
    if (!connectedHosts.contains(hostId)) continue;
    for (final bridge in host.byId.values) {
      final bridgeKey = (hostId, bridge.id);
      if (claimed.contains(bridgeKey)) continue;
      final reason = bridgeWaitingReason(
        bridge,
        attachedHere: attachedHere.contains(bridgeKey),
      );
      final providerId = bridge.providerId?.trim();
      final sessionId = bridge.sessionId?.trim();
      if (reason == null ||
          providerId == null ||
          providerId.isEmpty ||
          sessionId == null ||
          sessionId.isEmpty) {
        continue;
      }
      final key = AcpSessionKey.of(
        hostId: hostId,
        providerId: providerId,
        bridgeId: bridge.id,
        acpSessionId: sessionId,
      );
      final session = tracked[key.value];
      // A live session shows its own requests; it found none waiting.
      if (session != null && session.isLive) continue;
      final bridgeTitle = bridge.sessionTitle?.trim();
      final label = bridge.provider.trim().isEmpty
          ? 'Native agent'
          : bridge.provider.trim();
      items.add(
        WaitingOnYouItem(
          reason: reason,
          key: key,
          hostLabel: hostLabel(hostId),
          title: session == null
              ? ((bridgeTitle?.isNotEmpty ?? false) ? bridgeTitle! : label)
              : acpSessionDisplayTitle(session, windowTitle: bridgeTitle),
          providerLabel: session?.providerLabel ?? label,
          cwdSummary: switch (session?.cwd ?? bridge.cwd) {
            final cwd? => acpCwdSummary(cwd),
            null => null,
          },
          since: bridge.lastActivity,
          tracked: session != null,
        ),
      );
    }
  }
  items.sort((a, b) {
    final reason = a.reason.index.compareTo(b.reason.index);
    if (reason != 0) return reason;
    final recency = b.since.compareTo(a.since);
    if (recency != 0) return recency;
    return a.key.value.compareTo(b.key.value);
  });
  return items;
}

/// Whether [session] waits for [reason] only because its host reports a
/// request, with no retained request of that kind to date it.
bool _waitsOnHostRequest(AcpSessionState session, AttentionReason reason) =>
    !session.isLive &&
    switch (reason) {
      AttentionReason.hostRequest => true,
      AttentionReason.permission =>
        session.pendingPermissions.isEmpty && session.pendingWrites.isEmpty,
      AttentionReason.input => session.pendingElicitations.isEmpty,
      _ => false,
    };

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
            // Include lastActivityAt only when a session might be waiting, so
            // ordinary live streaming ticks keep the digest unchanged.
            (!session.isLive ||
                    session.pendingPermissions.isNotEmpty ||
                    session.pendingWrites.isNotEmpty ||
                    session.pendingElicitations.isNotEmpty ||
                    session.pendingAuthentication ||
                    session.error != null)
                ? session.lastActivityAt
                : null,
          ),
      ]);

  /// Digest of open MonkeyMux native windows on [hostId] for home connection
  /// badges.
  factory AcpSessionsDigest.forHostMuxWindows(
    List<AcpSessionState> sessions, {
    required int? hostId,
  }) => AcpSessionsDigest([
    for (final session in sessions)
      if (session.key.hostId == hostId && session.isOpenMuxWindow)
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

/// Native sessions waiting on the user across every connected host.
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
  final bridges = ref.watch(connectionBridgeMetadataProvider);
  final states = ref.watch(activeSessionsProvider);
  final activeSessions = ref.read(activeSessionsProvider.notifier);
  final connectedHosts = <int>{
    for (final entry in states.entries)
      if (entry.value == SshConnectionState.connected)
        ?activeSessions.getActiveConnection(entry.key)?.hostId,
  };
  final hosts = ref.watch(allHostsProvider).asData?.value ?? const <Host>[];
  final items = buildWaitingOnYouItems(
    sessions: sessions,
    bridges: bridges,
    connectedHosts: connectedHosts,
    hostLabels: {for (final host in hosts) host.id: host.label},
  );
  return items.isEmpty
      ? WaitingOnYouSnapshot.empty
      : WaitingOnYouSnapshot(items);
});

/// Resolves where Open should land for [item].
///
/// Always opens inside the connected MonkeyMux workspace whose window hosts
/// [item]'s bridge (whether tracked or untracked), using the same lookup a
/// notification tap uses. When no live window lookup matches, still opens the
/// host's terminal route with the native target so the terminal attaches and
/// selects the MonkeyMux window rather than opening a standalone chat without
/// the MonkeyMux bar.
Future<String> resolveWaitingOnYouLocation(
  WaitingOnYouItem item, {
  required Iterable<SshSession> sessions,
  required Future<List<TmuxWindow>> Function(SshSession, String) listWindows,
}) async {
  final resolved = await resolveAcpNotificationTarget(
    target: item.key,
    sessions: sessions,
    listWindows: listWindows,
  );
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
