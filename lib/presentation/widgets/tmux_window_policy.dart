import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/agent_session_discovery_service.dart';

/// Use the same useful identity in the switcher and its collapsed handle.
/// Shells often set every pane title to the machine name. Retain that
/// context on the second line, and prefer live agent metadata as before.
extension WindowListLabels on TmuxWindow {
  /// The name to select or close.
  String get listTitle =>
      isNativeAcp || displayAgentTool != null ? displayTitle : handleTitle;

  /// Keep distinct pane context and give attention requests precedence.
  String? get listSubtitle {
    final attention = programStatus?.attentionMessage;
    if (attention != null) return attention;
    if (listTitle != displayTitle) return displayTitle;
    final detail = secondaryTitle;
    // A named CLI session can add the agent name to its pane context.
    // The leading agent icon already identifies it in a window list.
    final agent = displayAgentTool?.label;
    if (detail == null || agent == null || agentSessionDisplayTitle == null) {
      return detail;
    }
    if (detail == agent) return null;
    final prefix = '$agent · ';
    return detail.startsWith(prefix) ? detail.substring(prefix.length) : detail;
  }
}

/// Moves an available preferred tool first, preserving the remaining order.
List<AgentLaunchTool> orderedAgentLaunchTools(
  Iterable<AgentLaunchTool> tools, {
  AgentLaunchTool? preferredTool,
}) {
  final ordered = tools.toList(growable: false);
  if (preferredTool == null) {
    return ordered;
  }

  final preferredIndex = ordered.indexOf(preferredTool);
  if (preferredIndex <= 0) {
    return ordered;
  }

  return <AgentLaunchTool>[
    ordered[preferredIndex],
    ...ordered.take(preferredIndex),
    ...ordered.skip(preferredIndex + 1),
  ];
}

/// Filters detected tools in display order, using no tools on detection failure.
Future<List<AgentLaunchTool>> resolveTmuxNewWindowTools(
  Future<Set<AgentLaunchTool>>? installedToolsFuture, {
  AgentLaunchTool? preferredTool,
}) async {
  Iterable<AgentLaunchTool> availableTools;
  if (installedToolsFuture == null) {
    availableTools = [
      ...AgentLaunchTool.activeDisplayOrder,
      if (preferredTool != null && preferredTool.isDeprecated) preferredTool,
    ];
  } else {
    try {
      final installed = await installedToolsFuture;
      availableTools = AgentLaunchTool.uiDisplayOrder.where(installed.contains);
    } on Object {
      availableTools = const <AgentLaunchTool>[];
    }
  }
  return orderedAgentLaunchTools(availableTools, preferredTool: preferredTool);
}

/// Filters [installedTools] (plus any [liveTools] currently running resumable
/// sessions) to agents that support resumable session discovery, in
/// [AgentLaunchTool.uiDisplayOrder] with [preferredTool] moved first.
List<AgentLaunchTool> resolveResumableInstalledAgentTools(
  Iterable<AgentLaunchTool> installedTools, {
  Iterable<AgentLaunchTool> liveTools = const <AgentLaunchTool>[],
  AgentLaunchTool? preferredTool,
}) {
  final eligible = <AgentLaunchTool>{
    for (final tool in installedTools)
      if (tool.discoveredSessionToolName != null) tool,
    for (final tool in liveTools)
      if (tool.discoveredSessionToolName != null) tool,
  };
  return orderedAgentLaunchTools(
    AgentLaunchTool.uiDisplayOrder.where(eligible.contains),
    preferredTool: preferredTool,
  );
}

/// Extracts live high-confidence resumable sessions from MonkeyMux [windows]
/// (both interactive terminal agent windows and initialized built-in native ACP
/// windows).
///
/// Terminal windows that explicitly report `agentResumable == false` (such as
/// a shell pane retaining exited agent metadata) are excluded. When
/// [acpBridgeId] is non-null, native ACP windows from other bridges are
/// excluded.
List<ToolSessionInfo> liveMonkeyMuxAgentSessions(
  RemoteMuxBackend backend,
  Iterable<TmuxWindow> windows, {
  String? toolName,
  String? acpBridgeId,
  bool includeTerminalWindows = true,
  Set<String> excludedSessionIds = const <String>{},
}) {
  if (backend != RemoteMuxBackend.monkeyMux) {
    return const <ToolSessionInfo>[];
  }

  final sessions = <ToolSessionInfo>[];
  for (final window in windows) {
    final AgentLaunchTool? tool;
    final String? sessionId;
    if (window.isNativeAcp) {
      if (acpBridgeId != null && window.nativeAcpBridgeId != acpBridgeId) {
        continue;
      }
      tool = window.displayAgentTool;
      sessionId = window.nativeAcpSessionId?.trim();
    } else {
      if (!includeTerminalWindows) continue;
      if (window.agentResumable == false) continue;
      if (window.activeAgentSessionConfidence != AgentSessionConfidence.high) {
        continue;
      }
      tool = window.foregroundAgentTool;
      sessionId = window.activeAgentSessionId?.trim();
    }
    final discoveredToolName = tool?.discoveredSessionToolName;
    if (tool == null ||
        discoveredToolName == null ||
        sessionId == null ||
        sessionId.isEmpty ||
        excludedSessionIds.contains(sessionId) ||
        (toolName != null && discoveredToolName != toolName)) {
      continue;
    }
    final lastActivityEpochSeconds = window.lastActivityEpochSeconds;
    sessions.add(
      ToolSessionInfo(
        toolName: discoveredToolName,
        sessionId: sessionId,
        workingDirectory: window.currentPath,
        lastActive: lastActivityEpochSeconds == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                lastActivityEpochSeconds * 1000,
              ),
        summary:
            window.agentSessionDisplayTitle ?? 'Active ${tool.label} session',
      ),
    );
  }
  return sessions;
}

/// Returns resumable agent tools actively running in high-confidence MonkeyMux
/// windows.
List<AgentLaunchTool> liveMonkeyMuxResumableAgentTools(
  RemoteMuxBackend backend,
  Iterable<TmuxWindow> windows,
) => [
  for (final session in liveMonkeyMuxAgentSessions(backend, windows))
    ?session.tool,
];

/// Merges live high-confidence MonkeyMux sessions into [result], filtering both
/// discovered and live entries to [toolName] and [allowedToolNames] when set.
///
/// When [workingDirectory] is non-empty, live sessions whose recorded directory
/// does not match [workingDirectory] are excluded so directory-scoped pickers
/// do not surface live windows from unrelated projects.
DiscoveredSessionsResult mergeLiveMonkeyMuxAgentSessions(
  DiscoveredSessionsResult result, {
  required RemoteMuxBackend backend,
  required Iterable<TmuxWindow> windows,
  String? toolName,
  String? acpBridgeId,
  Set<String>? allowedToolNames,
  String? workingDirectory,
  bool includeTerminalWindows = true,
  Set<String> excludedSessionIds = const <String>{},
  Iterable<ToolSessionInfo> extraLiveSessions = const <ToolSessionInfo>[],
}) {
  bool isAllowed(String candidate) {
    if (toolName != null && candidate != toolName) return false;
    if (allowedToolNames != null && !allowedToolNames.contains(candidate)) {
      return false;
    }
    return true;
  }

  final filteredResult = toolName == null && allowedToolNames == null
      ? result
      : DiscoveredSessionsResult(
          sessions: result.sessions.where(
            (session) => isAllowed(session.toolName),
          ),
          failedTools: result.failedTools.where(isAllowed),
          attemptedTools: result.attemptedTools.where(isAllowed),
          incompleteTools: result.incompleteTools.where(isAllowed),
        );
  final trimmedScope = workingDirectory?.trim();
  final liveSessions =
      <ToolSessionInfo>[
            ...liveMonkeyMuxAgentSessions(
              backend,
              windows,
              toolName: toolName,
              acpBridgeId: acpBridgeId,
              includeTerminalWindows: includeTerminalWindows,
              excludedSessionIds: excludedSessionIds,
            ),
            ...extraLiveSessions,
          ]
          .where((session) {
            if (excludedSessionIds.contains(session.sessionId)) return false;
            if (!isAllowed(session.toolName)) return false;
            if (trimmedScope == null || trimmedScope.isEmpty) return true;
            final sessionDir = session.workingDirectory?.trim();
            if (sessionDir == null || sessionDir.isEmpty) return true;
            return discoveredSessionMatchesScope(session, trimmedScope);
          })
          .toList(growable: false);
  if (liveSessions.isEmpty) return filteredResult;

  // Prefer agent-listed or file-discovered metadata and ordering when it
  // exists. Live MonkeyMux identity fills the gap when history scanning is
  // empty or still in flight.
  final sessionsByIdentity = <String, ToolSessionInfo>{
    for (final session in filteredResult.sessions)
      '${session.toolName}\u001f${session.sessionId}': session,
  };
  for (final session in liveSessions) {
    sessionsByIdentity.putIfAbsent(
      '${session.toolName}\u001f${session.sessionId}',
      () => session,
    );
  }
  final sessions = sessionsByIdentity.values.toList(growable: false);
  final liveTools = liveSessions.map((session) => session.toolName).toSet();
  return DiscoveredSessionsResult(
    sessions: sessions,
    failedTools: filteredResult.failedTools.where(
      (tool) => !liveTools.contains(tool),
    ),
    attemptedTools: <String>{...filteredResult.attemptedTools, ...liveTools},
    incompleteTools: filteredResult.incompleteTools,
  );
}

/// Presentation mode for a supported coding-agent mux window.
enum AgentWindowMode {
  /// Run the agent's complete terminal CLI.
  terminal,

  /// Run the agent through its ACP-native conversation surface.
  nativeAcp,
}

/// Returns the automatic mode, or null when the user should choose.
AgentWindowMode? preferredAgentWindowMode({
  required AgentWindowModePreference preference,
  bool forcePicker = false,
  bool hasNativeProvider = true,
}) {
  if (!hasNativeProvider) return AgentWindowMode.terminal;
  if (forcePicker) return null;
  return switch (preference) {
    AgentWindowModePreference.preferNative => AgentWindowMode.nativeAcp,
    AgentWindowModePreference.preferTerminal => AgentWindowMode.terminal,
    AgentWindowModePreference.askEveryTime => null,
  };
}
