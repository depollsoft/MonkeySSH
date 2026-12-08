import 'package:flutter/foundation.dart';

import 'acp_session_activity.dart';
import 'acp_session_state.dart';
import 'agent_catalog.dart';
import 'agent_version.dart';
import 'terminal_program_status.dart';
import 'tmux_state.dart';

/// A gentle offer to restart an idle, resumable agent window so it runs the
/// newer version currently installed on the host.
@immutable
final class AgentOutdatedRestartOffer {
  /// Creates an outdated-agent restart offer.
  const AgentOutdatedRestartOffer({
    required this.agentLabel,
    required this.runningVersion,
    required this.installedVersion,
    required this.dismissalKey,
  });

  /// Human-readable agent name shown in the offer.
  final String agentLabel;

  /// Normalized version currently running in the window.
  final String runningVersion;

  /// Normalized newer version currently installed on the host.
  final String installedVersion;

  /// Stable key identifying this window/session and version transition so
  /// dismissing an offer hides it until either the window changes or an even
  /// newer version is installed.
  final String dismissalKey;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AgentOutdatedRestartOffer &&
          agentLabel == other.agentLabel &&
          runningVersion == other.runningVersion &&
          installedVersion == other.installedVersion &&
          dismissalKey == other.dismissalKey;

  @override
  int get hashCode =>
      Object.hash(agentLabel, runningVersion, installedVersion, dismissalKey);
}

/// Returns whether [runningVersion] is strictly older than [installedVersion].
///
/// Unparseable or missing versions return `false` so unknown builds never
/// trigger spurious restart prompts.
bool isAgentVersionOutdated({
  required String? runningVersion,
  required String? installedVersion,
}) {
  final running = parseAgentVersion(runningVersion ?? '');
  final installed = parseAgentVersion(installedVersion ?? '');
  if (running == null || installed == null) return false;
  return compareAgentVersions(running, installed) < 0;
}

/// Whether a terminal [tool] supports resuming a session by ID on restart.
bool agentToolSupportsTerminalResume(AgentLaunchTool tool) =>
    agentDescriptorFor(tool).resume.resumeFlag.trim().isNotEmpty;

/// Whether a native ACP [session] is idle and safe to restart right now.
bool isNativeAcpSessionIdleForRestart(
  AcpSessionState session, {
  bool hasQueuedPrompts = false,
}) =>
    session.isLive &&
    session.status == AcpConnectionStatus.ready &&
    session.remoteWriter == null &&
    !session.queuesPromptsDuringSetup &&
    !session.hasActiveWork &&
    session.v2BackgroundWork.isEmpty &&
    session.liveTools.isEmpty &&
    session.pendingPermissions.isEmpty &&
    session.pendingWrites.isEmpty &&
    session.pendingElicitations.isEmpty &&
    session.awaitingElicitations.isEmpty &&
    !hasQueuedPrompts;

/// Whether a native ACP [session] can be resumed after restarting its process.
bool isNativeAcpSessionResumableForRestart(AcpSessionState session) {
  if (session.key.acpSessionId.isEmpty) return false;
  final capabilities = session.capabilities;
  return capabilities.loadSession || capabilities.session.resume;
}

/// Evaluates whether [session] should gently offer a restart onto
/// [installedVersion].
AgentOutdatedRestartOffer? evaluateNativeAcpOutdatedRestart({
  required AcpSessionState session,
  required String? installedVersion,
  bool hasQueuedPrompts = false,
  bool bridgeShared = false,
}) {
  if (bridgeShared) return null;
  if (!isNativeAcpSessionIdleForRestart(
    session,
    hasQueuedPrompts: hasQueuedPrompts,
  )) {
    return null;
  }
  if (!isNativeAcpSessionResumableForRestart(session)) return null;
  final running = parseAgentVersion(
    session.initialization?.agentInfo?.version ?? '',
  );
  final installed = parseAgentVersion(installedVersion ?? '');
  if (running == null || installed == null) return null;
  if (compareAgentVersions(running, installed) >= 0) return null;
  return AgentOutdatedRestartOffer(
    agentLabel: session.providerLabel,
    runningVersion: running,
    installedVersion: installed,
    dismissalKey:
        'acp:${session.key.bridgeId}:${session.key.acpSessionId}:'
        '$running->$installed',
  );
}

/// Whether a terminal [window] running an agent is idle and safe to restart.
bool isTerminalWindowIdleForRestart(TmuxWindow window) {
  if (window.isNativeAcp || window.foregroundAgentTool == null) return false;
  if (window.hasAlert) return false;
  if (window.programStatus case final status?) {
    return status.state == TerminalProgramState.idle ||
        status.state == TerminalProgramState.done;
  }
  if (window.terminalProgress != null) return false;
  return window.isIdle;
}

/// Whether a terminal [window] can be restarted and resumed with its session.
bool isTerminalWindowResumableForRestart(TmuxWindow window) {
  if (window.isNativeAcp) return false;
  final tool = window.foregroundAgentTool;
  if (tool == null) return false;
  if (window.agentResumable case final reported?) return reported;
  final sessionId = window.agentSessionId;
  return sessionId != null &&
      sessionId.isNotEmpty &&
      agentToolSupportsTerminalResume(tool);
}

/// Evaluates whether a terminal [window] should gently offer a restart onto
/// [installedVersion].
AgentOutdatedRestartOffer? evaluateTerminalWindowOutdatedRestart({
  required TmuxWindow window,
  required String? installedVersion,
  String? fallbackRunningVersion,
}) {
  if (!isTerminalWindowIdleForRestart(window)) return null;
  if (!isTerminalWindowResumableForRestart(window)) return null;
  final tool = window.foregroundAgentTool;
  if (tool == null) return null;
  final running = parseAgentVersion(
    window.agentVersion ?? fallbackRunningVersion ?? '',
  );
  final installed = parseAgentVersion(installedVersion ?? '');
  if (running == null || installed == null) return null;
  if (compareAgentVersions(running, installed) >= 0) return null;
  return AgentOutdatedRestartOffer(
    agentLabel: tool.label,
    runningVersion: running,
    installedVersion: installed,
    dismissalKey:
        'term:${window.stableKey}:${window.panePid ?? 0}:$running->$installed',
  );
}
