import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/tmux_state.dart';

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

/// Returns resumable agent tools actively running in high-confidence MonkeyMux
/// windows.
List<AgentLaunchTool> liveMonkeyMuxResumableAgentTools(
  RemoteMuxBackend backend,
  Iterable<TmuxWindow> windows,
) {
  if (backend != RemoteMuxBackend.monkeyMux) {
    return const <AgentLaunchTool>[];
  }

  final tools = <AgentLaunchTool>[];
  for (final window in windows) {
    final tool = window.foregroundAgentTool;
    final sessionId = window.activeAgentSessionId?.trim();
    if (tool == null ||
        tool.discoveredSessionToolName == null ||
        window.activeAgentSessionConfidence != AgentSessionConfidence.high ||
        sessionId == null ||
        sessionId.isEmpty) {
      continue;
    }
    tools.add(tool);
  }
  return tools;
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
