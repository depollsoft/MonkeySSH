import 'dart:async';

import '../models/acp_handoff.dart';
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
/// chat gives its agent a few MCP tools, starts the other agent as a native
/// chat with its own window, sends it the task and hands its final message
/// back. None of that needs the app, so a handoff finishes while the phone
/// sleeps. What only the app knows is which agents are set up and how each
/// is started; this service works that out and the session manager sends it
/// to every bridge whose chat offers handoff.
class AcpHandoffService implements AcpHandoffHost {
  /// Creates the service and registers it as [manager]'s handoff host.
  AcpHandoffService({
    required AcpSessionManager manager,
    required AcpHandoffAgents agents,
    required bool Function() isEnabled,
    DiagnosticsLogger? diagnostics,
    this.cacheFor = const Duration(minutes: 2),
    DateTime Function() clock = DateTime.now,
  }) : _manager = manager,
       _agents = agents,
       _isEnabled = isEnabled,
       _clock = clock,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance {
    manager.handoffHost = this;
  }

  /// How long a host's agent list is reused. Listing asks the host what is
  /// installed, and every chat that opens or reconnects needs the list.
  final Duration cacheFor;

  final AcpSessionManager _manager;
  final AcpHandoffAgents _agents;
  final bool Function() _isEnabled;
  final DateTime Function() _clock;
  final DiagnosticsLogger _diagnostics;
  final _cache = <(int, bool), _CachedAgents>{};
  var _disposed = false;

  /// Handed-off tasks starting and ending.
  Stream<AcpHandoffEvent> get events => _manager.handoffEvents;

  @override
  bool get offersHandoff => !_disposed && _isEnabled();

  /// Applies a change of the handoff setting to the chats that are open.
  void settingChanged() {
    if (_disposed) return;
    _manager.refreshHandoffConfig();
  }

  /// Stops offering handoff to new chats.
  void dispose() {
    _disposed = true;
    _cache.clear();
    if (identical(_manager.handoffHost, this)) _manager.handoffHost = null;
  }

  @override
  Future<AcpHandoffConfig> configFor(
    int hostId, {
    required bool autoApprove,
  }) async {
    final key = (hostId, autoApprove);
    final cached = _cache[key];
    final listing = cached != null && cached.expires.isAfter(_clock())
        ? cached.agents
        : _agents.list(hostId, startInYoloMode: autoApprove);
    if (!identical(listing, cached?.agents)) {
      _cache[key] = _CachedAgents(listing, _clock().add(cacheFor));
    }
    List<AcpHandoffAgent> agents;
    try {
      agents = await listing;
    } on Object catch (error) {
      // The agent is told nothing is installed; the next chat asks again.
      if (identical(_cache[key]?.agents, listing)) _cache.remove(key);
      _diagnostics.warning(
        'acp.handoff',
        'agents_unavailable',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      agents = const <AcpHandoffAgent>[];
    }
    return AcpHandoffConfig(
      enabled: true,
      autoApprove: autoApprove,
      agents: agents,
    );
  }
}

final class _CachedAgents {
  _CachedAgents(this.agents, this.expires);

  final Future<List<AcpHandoffAgent>> agents;
  final DateTime expires;
}
