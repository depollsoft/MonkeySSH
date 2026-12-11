import 'package:flutter/foundation.dart';

import 'acp_handoff.dart';
import 'acp_protocol.dart';
import 'acp_provider.dart';
import 'acp_session_state.dart';
import 'agent_catalog.dart';
import 'agent_outdated_restart.dart';
import 'tmux_state.dart';

/// Result of promoting a live terminal window to a persistent native ACP
/// bridge in place.
@immutable
final class MonkeyMuxWindowPromoteResult {
  /// Creates a promote result.
  const MonkeyMuxWindowPromoteResult({
    required this.bridgeId,
    required this.windowId,
    required this.agentTool,
    required this.agentSessionId,
    this.window,
  });

  /// Identifier of the newly started persistent ACP bridge.
  final String bridgeId;

  /// Preserved MonkeyMux `@N` window identifier.
  final String windowId;

  /// Canonical MonkeyMux agent wire id (`claude`, `codex`, `copilot`, ...).
  final String agentTool;

  /// Exact CLI session identifier verified by MonkeyMux before shutdown.
  final String agentSessionId;

  /// Updated window snapshot returned by the server, when included.
  final TmuxWindow? window;
}

/// Whether a MonkeyMux terminal window can be promoted in place to Native Chat.
@immutable
final class TerminalPromoteEligibility {
  /// Creates a promote eligibility snapshot.
  const TerminalPromoteEligibility({
    required this.canPromote,
    required this.showAction,
    this.disabledReason,
    this.tool,
    this.sessionId,
    this.builtinProviderId,
  });

  /// Creates an ineligible result that should stay hidden from menus.
  const TerminalPromoteEligibility.hidden()
    : canPromote = false,
      showAction = false,
      disabledReason = null,
      tool = null,
      sessionId = null,
      builtinProviderId = null;

  /// Creates a disabled result with an honest user-facing explanation.
  const TerminalPromoteEligibility.disabled({
    required this.disabledReason,
    this.tool,
    this.builtinProviderId,
    this.showAction = true,
  }) : canPromote = false,
       sessionId = null;

  /// Creates an eligible result ready for promotion.
  const TerminalPromoteEligibility.eligible({
    required AgentLaunchTool this.tool,
    required String this.sessionId,
    required String this.builtinProviderId,
  }) : canPromote = true,
       showAction = true,
       disabledReason = null;

  /// Whether promotion can run right now.
  final bool canPromote;

  /// Whether the action should be shown (enabled or disabled with explanation).
  final bool showAction;

  /// Honest explanation shown when [showAction] is true and [canPromote] is
  /// false.
  final String? disabledReason;

  /// Live detected CLI agent tool, when known.
  final AgentLaunchTool? tool;

  /// Verified exact CLI session identifier, when available.
  final String? sessionId;

  /// Built-in ACP provider ID corresponding to [tool], when available.
  final String? builtinProviderId;
}

/// Whether a MonkeyMux native ACP chat window can be demoted in place to a
/// resumed CLI terminal window.
@immutable
final class TerminalDemoteEligibility {
  /// Creates a demote eligibility snapshot.
  const TerminalDemoteEligibility({
    required this.canDemote,
    required this.showAction,
    this.disabledReason,
    this.tool,
    this.wireToolId,
    this.sessionId,
    this.acpSessionId,
  });

  /// Creates an ineligible result that should stay hidden.
  const TerminalDemoteEligibility.hidden()
    : canDemote = false,
      showAction = false,
      disabledReason = null,
      tool = null,
      wireToolId = null,
      sessionId = null,
      acpSessionId = null;

  /// Creates a disabled result with an honest explanation.
  const TerminalDemoteEligibility.disabled({
    required this.disabledReason,
    this.tool,
    this.wireToolId,
    this.showAction = true,
  }) : canDemote = false,
       sessionId = null,
       acpSessionId = null;

  /// Creates an eligible result ready for demotion.
  const TerminalDemoteEligibility.eligible({
    required AgentLaunchTool this.tool,
    required String this.wireToolId,
    required String this.sessionId,
    String? acpSessionId,
  }) : canDemote = true,
       showAction = true,
       disabledReason = null,
       acpSessionId = acpSessionId ?? sessionId;

  /// Whether demotion can run right now.
  final bool canDemote;

  /// Whether the action should be shown in menus.
  final bool showAction;

  /// Honest explanation shown when [showAction] is true and [canDemote] is
  /// false.
  final String? disabledReason;

  /// Backing CLI agent tool, when resolvable.
  final AgentLaunchTool? tool;

  /// Canonical MonkeyMux wire ID for [tool], when resolvable.
  final String? wireToolId;

  /// Exact CLI session ID to resume, when known.
  final String? sessionId;

  /// Original ACP session ID owned by the native bridge (for example
  /// `cursor~<uuid>` for adopted `any-agent` chats) to pass to MonkeyMux so
  /// the server validates and resolves the backend session.
  final String? acpSessionId;
}

/// Resolves an [AgentLaunchTool] from a MonkeyMux wire ID or handoff ID.
AgentLaunchTool? agentLaunchToolForWireOrHandoffId(String? rawId) {
  final normalized = rawId?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return null;
  for (final tool in AgentLaunchTool.values) {
    final identity = tool.descriptor.identity;
    if (identity.wireId == normalized || identity.handoffId == normalized) {
      return tool;
    }
  }
  return null;
}

/// Evaluates whether a MonkeyMux terminal [window] can be promoted in place
/// into a native ACP chat.
TerminalPromoteEligibility evaluateTerminalPromoteEligibility({
  required TmuxWindow window,
  required bool isMonkeyMux,
  required bool serverSupportsPromoteDemote,
}) {
  if (!isMonkeyMux || window.isNativeAcp) {
    return const TerminalPromoteEligibility.hidden();
  }
  final windowId = window.id?.trim();
  if (windowId == null || windowId.isEmpty) {
    return const TerminalPromoteEligibility.hidden();
  }

  final liveTool = confirmedLiveTerminalAgentTool(window);
  final displayTool = liveTool ?? window.foregroundAgentTool;
  if (liveTool == null) {
    if (displayTool == null) {
      return const TerminalPromoteEligibility.hidden();
    }
    return TerminalPromoteEligibility.disabled(
      tool: displayTool,
      disabledReason:
          'Start ${displayTool.label} in this pane before opening in Native Chat.',
    );
  }

  final builtinProviderId = acpBuiltinProviderIdForTool(liveTool);

  if (!serverSupportsPromoteDemote) {
    return TerminalPromoteEligibility.disabled(
      tool: liveTool,
      builtinProviderId: builtinProviderId,
      disabledReason: 'Update the MonkeyMux helper on this host to switch sessions in place.',
    );
  }

  final exactSessionId = window.activeAgentSessionId?.trim();
  final hasExactBinding =
      window.activeAgentSessionConfidence == AgentSessionConfidence.high &&
      exactSessionId != null &&
      exactSessionId.isNotEmpty;
  if (!hasExactBinding) {
    return TerminalPromoteEligibility.disabled(
      tool: liveTool,
      builtinProviderId: builtinProviderId,
      disabledReason:
          'Waiting for an exact ${liveTool.label} session ID before switching.',
    );
  }

  return TerminalPromoteEligibility.eligible(
    tool: liveTool,
    sessionId: exactSessionId,
    builtinProviderId: builtinProviderId,
  );
}

/// Tools whose MonkeyMux Go `agentRegistry[tool].launch` supports exact
/// session-ID resume (`resumeArgument` or `customResumeCommand`).
const Set<AgentLaunchTool> monkeyMuxDemoteResumableTools = <AgentLaunchTool>{
  AgentLaunchTool.claudeCode,
  AgentLaunchTool.copilotCli,
  AgentLaunchTool.codex,
  AgentLaunchTool.openCode,
  AgentLaunchTool.antigravity,
  AgentLaunchTool.cursorAgent,
  AgentLaunchTool.pi,
  AgentLaunchTool.museCode,
};

/// Whether [tool] supports in-place Demote ("Drop to Terminal") via MonkeyMux.
bool agentToolSupportsMonkeyMuxDemote(AgentLaunchTool tool) =>
    monkeyMuxDemoteResumableTools.contains(tool) &&
    agentToolSupportsTerminalResume(tool);

/// Evaluates whether a MonkeyMux native ACP [window] can be demoted in place
/// back into a resumed CLI terminal window.
TerminalDemoteEligibility evaluateTerminalDemoteEligibility({
  required TmuxWindow window,
  required AcpSessionState? session,
  required bool isMonkeyMux,
  required bool serverSupportsPromoteDemote,
}) {
  if (!isMonkeyMux || !window.isNativeAcp) {
    return const TerminalDemoteEligibility.hidden();
  }
  final windowId = window.id?.trim();
  final providerId = window.nativeAcpProviderId?.trim();
  if (windowId == null ||
      windowId.isEmpty ||
      providerId == null ||
      providerId.isEmpty) {
    return const TerminalDemoteEligibility.hidden();
  }

  if (!serverSupportsPromoteDemote) {
    return const TerminalDemoteEligibility.disabled(
      disabledReason:
          'Update the MonkeyMux helper on this host to drop to a terminal.',
    );
  }

  if (isAcpCustomProviderId(providerId)) {
    return const TerminalDemoteEligibility.disabled(
      disabledReason: 'Custom providers cannot drop to a terminal CLI.',
    );
  }

  AgentLaunchTool? tool;
  String? sessionId;
  final rawSessionId = _firstNonEmpty(
    session?.key.acpSessionId,
    window.nativeAcpSessionId,
  );

  if (providerId == kAcpAnyAgentProviderId) {
    final adopted = _parseAdoptedSessionId(rawSessionId);
    if (session != null) {
      final modelOption = session.configOptions
          .whereType<AcpSelectConfigOption>()
          .where((option) => option.id == kAcpAnyAgentModelOptionId)
          .firstOrNull;
      final currentValue = modelOption?.currentValue.trim();
      if (currentValue != null && currentValue.contains('/')) {
        final agentId = currentValue.split('/').first.trim();
        tool = agentLaunchToolForWireOrHandoffId(agentId);
      }
    }
    if (adopted != null) {
      tool ??= agentLaunchToolForWireOrHandoffId(adopted.agentId);
      sessionId = adopted.sessionId;
    } else {
      sessionId = rawSessionId;
    }
    if (tool == null) {
      return const TerminalDemoteEligibility.disabled(
        disabledReason:
            'Send a turn or select an agent before dropping to a terminal.',
      );
    }
  } else {
    tool = agentLaunchToolForBuiltinAcpProviderId(providerId);
    sessionId = rawSessionId;
  }

  if (tool == null) {
    return const TerminalDemoteEligibility.disabled(
      disabledReason: 'This native chat does not map to a terminal CLI.',
    );
  }

  final wireToolId = tool.descriptor.identity.wireId;
  if (!agentToolSupportsMonkeyMuxDemote(tool)) {
    return TerminalDemoteEligibility.disabled(
      tool: tool,
      wireToolId: wireToolId,
      disabledReason: '${tool.label} does not support resuming in a terminal.',
    );
  }

  if (session != null && _sessionIsBusyForDemote(session)) {
    return TerminalDemoteEligibility.disabled(
      tool: tool,
      wireToolId: wireToolId,
      disabledReason:
          'Wait for ${tool.label} to finish its current turn before dropping to a terminal.',
    );
  }

  if (sessionId == null || sessionId.isEmpty) {
    return TerminalDemoteEligibility.disabled(
      tool: tool,
      wireToolId: wireToolId,
      disabledReason: 'Waiting for a resumable ${tool.label} session ID.',
    );
  }

  return TerminalDemoteEligibility.eligible(
    tool: tool,
    wireToolId: wireToolId,
    sessionId: sessionId,
    acpSessionId: rawSessionId,
  );
}

bool _sessionIsBusyForDemote(AcpSessionState session) =>
    session.promptStatus == AcpPromptStatus.sending ||
    session.promptStatus == AcpPromptStatus.streaming ||
    session.promptStatus == AcpPromptStatus.cancelling ||
    session.pendingPermissions.isNotEmpty ||
    session.pendingWrites.isNotEmpty ||
    session.pendingElicitations.isNotEmpty ||
    session.awaitingElicitations.isNotEmpty;

String? _firstNonEmpty(String? first, String? second) {
  final a = first?.trim();
  if (a != null && a.isNotEmpty) return a;
  final b = second?.trim();
  if (b != null && b.isNotEmpty) return b;
  return null;
}

({String agentId, String sessionId})? _parseAdoptedSessionId(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final separator = trimmed.indexOf('~');
  if (separator <= 0 || separator >= trimmed.length - 1) return null;
  final agentId = trimmed.substring(0, separator).trim();
  final sessionId = trimmed.substring(separator + 1).trim();
  if (agentId.isEmpty || sessionId.isEmpty) return null;
  return (agentId: agentId, sessionId: sessionId);
}
