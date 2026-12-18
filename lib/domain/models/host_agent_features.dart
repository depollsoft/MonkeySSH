import 'package:flutter/foundation.dart';

import '../../data/database/database.dart';

/// Per-host MonkeyMux agent automation features.
///
/// Both default to off because they run tools and spawn agents on the remote
/// host.
@immutable
class HostAgentFeatures {
  /// Creates host agent feature flags; both default to off.
  const HostAgentFeatures({
    this.agentHandoff = false,
    this.agentOrchestrator = false,
  });

  /// Reads the agent feature flags stored on [host].
  factory HostAgentFeatures.fromHost(Host host) => HostAgentFeatures(
    agentHandoff: host.agentHandoff,
    agentOrchestrator: host.agentOrchestrator,
  );

  /// Whether native chats on this host may delegate tasks to other host
  /// agents through the handoff MCP tools.
  final bool agentHandoff;

  /// Whether MonkeyMux on this host exposes workspace orchestrator MCP tools
  /// to agents running in its sessions.
  final bool agentOrchestrator;

  /// Returns a copy with the requested flags updated.
  HostAgentFeatures copyWith({bool? agentHandoff, bool? agentOrchestrator}) =>
      HostAgentFeatures(
        agentHandoff: agentHandoff ?? this.agentHandoff,
        agentOrchestrator: agentOrchestrator ?? this.agentOrchestrator,
      );

  @override
  bool operator ==(Object other) =>
      other is HostAgentFeatures &&
      other.agentHandoff == agentHandoff &&
      other.agentOrchestrator == agentOrchestrator;

  @override
  int get hashCode => Object.hash(agentHandoff, agentOrchestrator);
}
