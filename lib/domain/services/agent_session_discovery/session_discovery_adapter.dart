part of '../agent_session_discovery_service.dart';

/// Per-request discovery context passed to each [_AgentSessionDiscoveryAdapter].
@immutable
final class _AgentSessionDiscoveryRequest {
  /// Creates an immutable discovery request.
  const _AgentSessionDiscoveryRequest({
    required this.workingDirectory,
    required this.relatedWorkingDirectories,
    required this.max,
    required this.previewOnly,
    required this.allowAcpDiscovery,
  });

  /// Active working directory to prefer when scoping sessions, if any.
  final String? workingDirectory;

  /// Related working directories (for example sibling git worktrees).
  final List<String> relatedWorkingDirectories;

  /// Maximum number of sessions requested for this adapter.
  final int max;

  /// Whether only a lightweight preview (top session) is requested.
  final bool previewOnly;

  /// Whether stdio ACP `session/list` fallback is enabled for this request.
  final bool allowAcpDiscovery;
}

/// Contract implemented by each coding agent's recent-session discovery
/// adapter.
abstract base class _AgentSessionDiscoveryAdapter {
  /// Creates an [_AgentSessionDiscoveryAdapter].
  const _AgentSessionDiscoveryAdapter();

  /// Canonical agent identity this adapter discovers sessions for.
  AgentLaunchTool get tool;

  /// Remote login environment variables required by this adapter's store
  /// readers (automatically added to the login environment capture).
  List<String> get requiredLoginEnvVars => const <String>[];

  /// Discovers recent sessions for [tool] on [session].
  Future<_ToolDiscoveryResult> discover(
    AgentSessionDiscoveryService service,
    SshSession session,
    _AgentSessionDiscoveryRequest request,
  );

  /// Clears any adapter-owned caches matching [matchesScope].
  void invalidateSession(
    bool Function(_AgentSessionDiscoveryScopeKey scopeKey) matchesScope,
  ) {}
}

/// Creates a fresh set of per-agent session discovery adapters in stable
/// discovery order.
List<_AgentSessionDiscoveryAdapter> _createAgentSessionDiscoveryAdapters() => [
  _OpenCodeSessionDiscoveryAdapter(),
  _CodexSessionDiscoveryAdapter(),
  _CopilotSessionDiscoveryAdapter(),
  _ClaudeSessionDiscoveryAdapter(),
  _AntigravitySessionDiscoveryAdapter(),
  _CursorSessionDiscoveryAdapter(),
  _PiSessionDiscoveryAdapter(),
  _HermesSessionDiscoveryAdapter(),
  _GrokSessionDiscoveryAdapter(),
  _MuseSessionDiscoveryAdapter(),
];

final List<String> _adapterRequiredLoginEnvVars = List<String>.unmodifiable({
  for (final adapter in _createAgentSessionDiscoveryAdapters())
    ...adapter.requiredLoginEnvVars,
});
