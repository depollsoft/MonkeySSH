import 'dart:async';

import '../models/acp_handoff.dart';
import '../models/acp_permission_policy.dart';
import '../models/agent_catalog.dart';
import 'acp_session_manager.dart';
import 'diagnostics_log_service.dart';

/// Finds the agents a host can run and how each is started without asking
/// the user anything.
// One method today; an interface so tests can list agents without a host.
// ignore: one_member_abstracts
abstract interface class AcpHandoffAgents {
  /// The agents installed on [hostId], each with the command that starts it
  /// or the reason it cannot be started. With [startInYoloMode] the commands
  /// carry the flags that let an agent act without asking.
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  });
}

/// Lets the agent of one native chat hand a task to another agent.
///
/// MonkeyMux carries a handoff out on the host: the bridge of the calling
/// chat gives its agent a few MCP tools, starts the other agent, sends it the
/// task and hands its final message back. None of that needs the app, so a
/// handoff finishes while the phone sleeps, and the bridge reports the other
/// agent as a subagent of the calling chat, which the chat already shows.
/// What only the app knows is which agents are set up and how each is
/// started; this service works that out and the session manager sends it to
/// every bridge whose chat offers handoff.
class AcpHandoffService implements AcpHandoffHost {
  /// Creates the service and registers it as [manager]'s handoff host.
  AcpHandoffService({
    required AcpSessionManager manager,
    required AcpHandoffAgents agents,
    required FutureOr<bool> Function(int hostId) isEnabledForHost,
    this.hiddenToolsForHost,
    DiagnosticsLogger? diagnostics,
    this.cacheFor = const Duration(minutes: 2),
    DateTime Function() clock = DateTime.now,
  }) : _manager = manager,
       _agents = agents,
       _isEnabledForHost = isEnabledForHost,
       _clock = clock,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance {
    manager.handoffHost = this;
  }

  /// How long a host's agent list is reused. Listing asks the host what is
  /// installed, and every chat that opens or reconnects needs the list.
  final Duration cacheFor;

  /// Read after discovery so edits apply to cached and in-flight lookups.
  final Future<Set<AgentLaunchTool>> Function(int hostId)? hiddenToolsForHost;

  final AcpSessionManager _manager;
  final AcpHandoffAgents _agents;
  final FutureOr<bool> Function(int hostId) _isEnabledForHost;
  final DateTime Function() _clock;
  final DiagnosticsLogger _diagnostics;
  final _cache = <(int, bool), _CachedAgents>{};
  final _changes = StreamController<int?>.broadcast();
  var _disposed = false;

  /// Emits the host ID (or `null` for all hosts) whenever handoff settings or
  /// agent visibility change so mounted chats refresh their switcher list.
  Stream<int?> get changes => _changes.stream;

  @override
  FutureOr<bool> offersHandoffForHost(int hostId) =>
      _disposed ? false : _isEnabledForHost(hostId);

  /// Applies a change of the handoff setting to the chats that are open on
  /// [hostId], or every open chat when [hostId] is null.
  void settingChanged({int? hostId}) {
    if (_disposed) return;
    _manager.refreshHandoffConfig(hostId: hostId);
    if (!_changes.isClosed) _changes.add(hostId);
  }

  /// Stops offering handoff to new chats.
  void dispose() {
    _disposed = true;
    _cache.clear();
    unawaited(_changes.close());
    if (identical(_manager.handoffHost, this)) _manager.handoffHost = null;
  }

  @override
  Future<AcpHandoffConfig> configFor(
    int hostId, {
    required bool autoApprove,
    AcpPermissionPolicy? permissionPolicy,
  }) async {
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprove ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask);
    final effectiveAutoApprove =
        autoApprove || resolvedPolicy == AcpPermissionPolicy.yolo;
    final key = (hostId, effectiveAutoApprove);
    final cached = _cache[key];
    final listing = cached != null && cached.expires.isAfter(_clock())
        ? cached.agents
        : _agents.list(hostId, startInYoloMode: effectiveAutoApprove);
    if (!identical(listing, cached?.agents)) {
      _cache[key] = _CachedAgents(listing, _clock().add(cacheFor));
    }
    List<AcpHandoffAgent> agents;
    var discoveryFailed = false;
    try {
      final rawAgents = await listing;
      final hasTransientFailure = rawAgents.any(
        (agent) => agent.transientFailure,
      );
      if (rawAgents.isEmpty || hasTransientFailure) {
        if (identical(_cache[key]?.agents, listing)) _cache.remove(key);
      }
      agents = rawAgents;
      final hidden = await hiddenToolsForHost?.call(hostId);
      if (hidden != null && hidden.isNotEmpty) {
        agents = [
          for (final agent in agents)
            if (!hidden.contains(
              agentToolForBuiltinAcpProviderId(agent.providerId),
            ))
              agent,
        ];
      }
      final hasLaunchableAgent = agents.any((agent) => agent.command != null);
      final hasVisibleTransientFailure = agents.any(
        (agent) => agent.transientFailure,
      );
      if (!hasLaunchableAgent && hasVisibleTransientFailure) {
        discoveryFailed = true;
        agents = const <AcpHandoffAgent>[];
        _diagnostics.warning(
          'acp.handoff',
          'agents_unavailable',
          fields: {'hostId': hostId, 'errorType': 'TransientProbeFailure'},
        );
      }
    } on Object catch (error) {
      // Ensure host visibility listeners still register when discovery fails.
      hiddenToolsForHost?.call(hostId).ignore();
      // The agent is told nothing is installed; the next chat asks again.
      if (identical(_cache[key]?.agents, listing)) _cache.remove(key);
      _diagnostics.warning(
        'acp.handoff',
        'agents_unavailable',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      agents = const <AcpHandoffAgent>[];
      discoveryFailed = true;
    }
    return AcpHandoffConfig(
      enabled: true,
      autoApprove: effectiveAutoApprove,
      permissionPolicy: resolvedPolicy,
      agents: agents,
      discoveryFailed: discoveryFailed,
    );
  }
}

final class _CachedAgents {
  _CachedAgents(this.agents, this.expires);

  final Future<List<AcpHandoffAgent>> agents;
  final DateTime expires;
}
