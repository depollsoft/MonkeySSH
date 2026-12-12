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
import '../models/acp_request_focus.dart';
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

/// Bridges reported by one connected host.
@immutable
final class HostBridges {
  /// Creates a host's bridge list.
  HostBridges({
    required this.connectionId,
    required Iterable<MonkeyMuxAcpBridgeMetadata> bridges,
  }) : byId = Map.unmodifiable({
         for (final bridge in bridges) bridge.id: bridge,
       });

  /// Connection the metadata was read over.
  final int connectionId;

  /// Bridges by opaque bridge id.
  final Map<String, MonkeyMuxAcpBridgeMetadata> byId;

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
    bridge.inFlightTurnCount,
    bridge.activeSubagentCount,
    bridge.lastActivity,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostBridges &&
          connectionId == other.connectionId &&
          setEquals(
            byId.values.map(_signature).toSet(),
            other.byId.values.map(_signature).toSet(),
          );

  @override
  int get hashCode => Object.hash(
    connectionId,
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
final connectionBridgeMetadataProvider =
    NotifierProvider.autoDispose<
      ConnectionBridgeMetadataNotifier,
      HostBridgeMetadata
    >(ConnectionBridgeMetadataNotifier.new);

/// How long an unwatched snapshot stays in memory before it is dropped.
const connectionAttentionRetainAfterHidden = Duration(seconds: 30);

/// How long polling continues after the last watcher leaves.
const _pauseAfterUnwatched = Duration(seconds: 1);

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
        _scheduleImmediatePoll(clearRetained: true);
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

  void _scheduleImmediatePoll({bool clearRetained = false}) =>
      scheduleMicrotask(() {
        if (!ref.mounted) return;
        // A covered route may have answered the very request we kept in memory.
        if (clearRetained) state = HostBridgeMetadata.empty;
        unawaited(poll());
      });

  void _startTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(
      connectionAttentionPollInterval,
      (_) => unawaited(poll()),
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

  /// Polls every target host once. Exposed for tests.
  @visibleForTesting
  Future<void> poll() async {
    if (!ref.mounted || _backgrounded) return;
    final targets = _targets();
    var next = state;
    for (final hostId in state.hosts.keys) {
      if (!targets.containsKey(hostId)) next = next.withHost(hostId, null);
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

  Future<void> _pollHost(
    ConnectionBridgeLister lister,
    int hostId,
    SshSession session,
  ) async {
    if (!_inFlight.add(session.connectionId)) return;
    final generation = _generation;
    try {
      final bridges = await lister(session);
      // The host may have disconnected, or the app gone to the background,
      // while the list was in flight; never resurrect it.
      if (generation != _generation || !_stillTarget(hostId, session)) return;
      _failures.remove(session.connectionId);
      _skipPolls.remove(session.connectionId);
      state = state.withHost(
        hostId,
        HostBridges(connectionId: session.connectionId, bridges: bridges),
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
  Object get _signature =>
      (super._signature, cwdSummary, tracked, alsoNeedsInput);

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
/// failed.
List<WaitingOnYouItem> buildWaitingOnYouItems({
  required List<AcpSessionState> sessions,
  required HostBridgeMetadata bridges,
  required Set<int> connectedHosts,
  required Map<int, String> hostLabels,
}) {
  String hostLabel(int hostId) => hostLabels[hostId] ?? 'Host $hostId';
  final items = <WaitingOnYouItem>[];
  final tracked = {for (final session in sessions) session.key: session};
  final attachedHere = locallyAttachedBridges(tracked.values);
  final claimed = <(int, String)>{};
  // One capability registry per bridge. Request-scoped questions are
  // mirrored on every live fork, including their browser continuation.
  final seen = <(AcpBridgeKey, String)>{};
  // A detached bridge reports only aggregate counts. Prefer a live claimant,
  // then a retained decision, then the session named in the host report.
  final detached = tracked.values.where((s) => !s.isLive);
  for (final session in [
    ...tracked.values.where((s) => s.isLive),
    ...detached.where(_hasRetainedDecision),
    ...detached.where((s) => !_hasRetainedDecision(s)),
  ]) {
    final key = session.key;
    final hostId = key.hostId;
    if (!connectedHosts.contains(hostId)) continue;
    final bridgeKey = (hostId, key.bridgeId);
    if (!session.isLive && claimed.contains(bridgeKey)) continue;
    final bridge = bridges.bridge(hostId, key.bridgeId);
    final reason = acpSessionWaitingReason(
      session,
      bridge: bridge,
      attachedHere: attachedHere.contains(bridgeKey),
    );
    if (reason == null) continue;
    void add(AttentionReason reason, {AcpRequestFocus? request}) {
      final reported = !session.isLive && reason != AttentionReason.signIn;
      items.add(
        WaitingOnYouItem(
          reason: reason,
          key: key,
          hostLabel: hostLabel(hostId),
          title: acpSessionDisplayTitle(session),
          providerLabel: session.providerLabel,
          cwdSummary: acpCwdSummary(session.cwd),
          since:
              request?.since ??
              (bridge != null && _waitsOnHostRequest(session, reason)
                  ? bridge.lastActivity
                  : acpSessionWaitingSince(session)),
          tracked: true,
          request: request,
          reported: reported,
          alsoNeedsInput:
              reported &&
              reason == AttentionReason.permission &&
              (bridge?.pendingInputCount ?? 0) > 0,
        ),
      );
    }

    claimed.add(bridgeKey);
    if (!session.isLive || !_hasRetainedDecision(session)) {
      add(reason);
      continue;
    }
    for (final request in AcpRequestFocus.pending(session)) {
      if (seen.add((key.bridge, request.anchor))) {
        add(request.kind.reason, request: request);
      }
    }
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
      // A tracked session already had its say, including an explicit close
      // that may be newer than the host snapshot.
      if (tracked.containsKey(key)) continue;
      final bridgeTitle = bridge.sessionTitle?.trim();
      final label = bridge.provider.trim().isEmpty
          ? 'Native agent'
          : bridge.provider.trim();
      items.add(
        WaitingOnYouItem(
          reason: reason,
          key: key,
          hostLabel: hostLabel(hostId),
          title: (bridgeTitle?.isNotEmpty ?? false) ? bridgeTitle! : label,
          providerLabel: label,
          cwdSummary: switch (bridge.cwd) {
            final cwd? => acpCwdSummary(cwd),
            null => null,
          },
          since: bridge.lastActivity,
          tracked: false,
          reported: true,
          alsoNeedsInput:
              reason == AttentionReason.permission &&
              (bridge.pendingInputCount ?? 0) > 0,
        ),
      );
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
        for (final session in sessions)
          for (final request in AcpRequestFocus.pending(session))
            (session.key, request),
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

/// Listen to the shared MonkeyMux control stream, seeded from the service's
/// confirmed snapshot. No list command or periodic probe is needed here.
final _blockedWindows = StreamProvider.autoDispose
    .family<List<TmuxWindow>, (SshSession, String)>((ref, workspace) {
      final (session, name) = workspace;
      final mux = ref.watch(monkeyMuxServiceProvider);
      return Stream<List<TmuxWindow>>.multi((controller) {
        var windows =
            mux.confirmedWindowSnapshot(session, name)?.windows ??
            const <TmuxWindow>[];
        void publish() => controller.add([
          for (final window in windows)
            if (!window.isNativeAcp &&
                window.programStatus?.state == TerminalProgramState.blocked)
              window,
        ]);
        final subscription = mux
            .watchWindowChanges(session, name)
            .listen(
              (event) {
                // A removal invalidates indices until the shared observer refreshes.
                windows = event is TmuxWindowReloadEvent
                    ? const []
                    : applyTmuxWindowChangeEvent(windows, event);
                publish();
              },
              onError: controller.addError,
              onDone: () => controller
                ..add(const [])
                ..close(),
            );
        controller.onCancel = subscription.cancel;
        publish();
      }).distinct(listEquals);
    });

/// Plain shells deliver OSC 7501 via the existing SSH metadata listener.
final _plainReason = Provider.autoDispose.family<AttentionReason?, SshSession>((
  ref,
  session,
) {
  AttentionReason? reason() =>
      terminalProgramWaitingReason(session.programStatus);
  final current = reason();
  void changed() {
    if (current != reason()) ref.invalidateSelf();
  }

  session.addMetadataListener(changed);
  ref.onDispose(() => session.removeMetadataListener(changed));
  return current;
});

Iterable<WaitingTerminal> _terminalItems(
  Ref ref,
  Iterable<SshSession> connections,
  Map<int, String> hostLabels,
) sync* {
  final workspaces = <(int, String)>{};
  for (final session in connections) {
    final id = session.connectionId;
    final hostId = session.hostId;
    final hostLabel = hostLabels[hostId] ?? 'Host $hostId';
    if (session.remoteMuxBackend == null) {
      final reason = ref.watch(_plainReason(session));
      if (reason != null) {
        yield WaitingTerminal(
          hostLabel: hostLabel,
          title: 'Terminal #$id',
          providerLabel: 'SSH',
          reason: reason,
          target: TerminalNotificationPayload(hostId: hostId, connectionId: id),
        );
      }
      continue;
    }
    final name = session.remoteMuxSessionName;
    if (session.remoteMuxBackend != RemoteMuxBackend.monkeyMux ||
        name == null ||
        name.isEmpty ||
        !workspaces.add((hostId, name))) {
      continue;
    }
    final windows = ref.watch(_blockedWindows((session, name))).asData?.value;
    for (final window in windows ?? const <TmuxWindow>[]) {
      final reason = terminalProgramWaitingReason(window.programStatus);
      if (reason == null) continue;
      final tool = window.displayAgentTool;
      yield WaitingTerminal(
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
      );
    }
  }
}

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
  final metadata = ref.watch(connectionBridgeMetadataProvider);
  final states = ref.watch(activeSessionsProvider);
  final activeSessions = ref.read(activeSessionsProvider.notifier);
  final connections = {
    for (final entry in states.entries)
      if (entry.value == SshConnectionState.connected)
        if (activeSessions.getSession(entry.key) case final session?
            when !session.isClosing)
          entry.key: session,
  };
  final connectedHosts = {
    for (final session in connections.values) session.hostId,
  };
  // A replacement connection to the same host must wait for its own poll.
  final bridges = HostBridgeMetadata({
    for (final entry in metadata.hosts.entries)
      if (connections[entry.value.connectionId]?.hostId == entry.key)
        entry.key: entry.value,
  });
  final hosts = ref.watch(allHostsProvider).asData?.value ?? const <Host>[];
  final hostLabels = {for (final host in hosts) host.id: host.label};
  final native = buildWaitingOnYouItems(
    sessions: sessions,
    bridges: bridges,
    connectedHosts: connectedHosts,
    hostLabels: hostLabels,
  );
  final terminals = _terminalItems(
    ref,
    connections.values,
    hostLabels,
  ).toList();
  final unavailable = <int, String>{};
  for (final session in sessions) {
    if (!_hasRetainedDecision(session) ||
        !(session.isOpenMuxWindow ||
            session.status == AcpConnectionStatus.failed)) {
      continue;
    }
    final hostId = session.key.hostId;
    final host = hostLabels[hostId] ?? 'Host $hostId';
    if (!connectedHosts.contains(hostId)) {
      unavailable[hostId] = '$host · disconnected';
    } else if (session.status == AcpConnectionStatus.reconnecting ||
        (!session.isLive && !bridges.hosts.containsKey(hostId))) {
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
