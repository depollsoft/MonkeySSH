import 'package:flutter/foundation.dart';

import 'acp_session_activity.dart';
import 'acp_session_state.dart';
import 'agent_catalog.dart';
import 'agent_launch_preset.dart';
import 'agent_version.dart';
import 'command_names.dart';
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

/// Returns the coding agent confirmed to be running live in a terminal
/// [window], or `null` when the pane is at a shell prompt, running an
/// unrelated command, or only retaining stale metadata from an exited agent.
///
/// Unlike [TmuxWindow.foregroundAgentTool], which falls back to window names,
/// pane titles, and sticky launch options for UI labelling, outdated-agent
/// restart eligibility and version baselines require live foreground evidence:
/// either `currentCommand` directly names a supported agent CLI, or
/// `currentCommand` is a generic runtime (`node`, `python3`, etc.) backed by
/// a live agent process PID or a server-confirmed running agent version.
AgentLaunchTool? confirmedLiveTerminalAgentTool(TmuxWindow window) {
  if (window.isNativeAcp) return null;
  final command = window.currentCommand?.trim();
  if (command == null || command.isEmpty) return null;
  final commandTool = agentLaunchToolForCommandName(command);
  if (commandTool != null) return commandTool;
  if (isShellCommandBasename(command)) return null;
  if (!isGenericRuntimeCommandBasename(command)) return null;
  final hasLiveProcessEvidence =
      window.activeAgentProcessPid != null ||
      (window.agentVersion != null && window.agentVersion!.trim().isNotEmpty);
  if (!hasLiveProcessEvidence) return null;
  return window.foregroundAgentTool;
}

/// Whether a terminal [window] running an agent is idle and safe to restart.
bool isTerminalWindowIdleForRestart(TmuxWindow window) {
  if (confirmedLiveTerminalAgentTool(window) == null) return false;
  if (window.hasAlert) return false;
  if (window.programStatus case final status?) {
    return status.state == TerminalProgramState.idle ||
        status.state == TerminalProgramState.done;
  }
  if (window.programStatusReporter) return false;
  if (window.terminalProgress != null) return false;
  return window.isIdle;
}

/// Whether a terminal [window] can be restarted and resumed with its session.
bool isTerminalWindowResumableForRestart(TmuxWindow window) {
  final tool = confirmedLiveTerminalAgentTool(window);
  if (tool == null) return false;
  if (window.agentResumable case final reported?) return reported;
  if (window.activeAgentSessionConfidence == AgentSessionConfidence.low) {
    return false;
  }
  final sessionId = window.agentSessionId;
  if (sessionId == null ||
      sessionId.isEmpty ||
      !agentToolSupportsTerminalResume(tool)) {
    return false;
  }
  return resolveTerminalAgentLaunchProfile(
    tool,
    window.paneStartCommand,
    liveLaunchProfile: window.activeAgentProcessPid != null
        ? window.activeAgentLaunchProfile
        : null,
  ).determinable;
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
  final tool = confirmedLiveTerminalAgentTool(window);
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
        'term:${window.stableKey}:${window.panePid ?? 0}:${tool.name}:'
        '${window.activeAgentProcessPid ?? 0}:$running->$installed',
  );
}

@immutable
final class _TerminalAgentBaselineEntry {
  const _TerminalAgentBaselineEntry({
    required this.panePid,
    required this.tool,
    required this.agentProcessPid,
    required this.sessionId,
    required this.version,
  });

  final int? panePid;
  final AgentLaunchTool tool;
  final int? agentProcessPid;
  final String? sessionId;
  final String version;
}

/// Tracks best-effort running-version baselines for plain-tmux agent windows
/// (where the multiplexer does not report the agent's exact running version).
///
/// Baselines are invalidated whenever a window closes, returns to a non-agent
/// shell, switches tools, changes pane PID, spawns a new foreground agent
/// process PID, or (when no process PID is available) switches session IDs.
final class TerminalAgentVersionBaselineTracker {
  final Map<String, _TerminalAgentBaselineEntry> _entries =
      <String, _TerminalAgentBaselineEntry>{};

  /// Drops all tracked baselines (for example when switching SSH connections).
  void clear() => _entries.clear();

  /// Removes any baseline stored for [windowStableKey].
  void invalidateWindow(String windowStableKey) =>
      _entries.remove(windowStableKey);

  /// Reconciles baselines against the full [windows] snapshot, pruning closed
  /// windows and updating or clearing entries for every open window.
  void syncWindows(
    Iterable<TmuxWindow> windows, {
    required String? Function(AgentLaunchTool tool) installedVersionForTool,
  }) {
    final openKeys = <String>{};
    for (final window in windows) {
      openKeys.add(window.stableKey);
      final tool = confirmedLiveTerminalAgentTool(window);
      syncWindow(
        window,
        installedVersion: tool == null ? null : installedVersionForTool(tool),
      );
    }
    _entries.removeWhere((key, _) => !openKeys.contains(key));
  }

  /// Updates the baseline entry for a single [window].
  void syncWindow(TmuxWindow window, {required String? installedVersion}) {
    final key = window.stableKey;
    final tool = confirmedLiveTerminalAgentTool(window);
    if (window.isNativeAcp || window.agentVersion != null || tool == null) {
      _entries.remove(key);
      return;
    }

    final processPid = window.activeAgentProcessPid;
    final sessionId = _normalizedSessionId(window.agentSessionId);
    final existing = _entries[key];
    if (existing != null) {
      final sameProcess = _matchesTrackedProcess(
        existing,
        panePid: window.panePid,
        tool: tool,
        processPid: processPid,
        sessionId: sessionId,
      );
      if (sameProcess) {
        if ((existing.agentProcessPid == null && processPid != null) ||
            (existing.sessionId == null && sessionId != null)) {
          _entries[key] = _TerminalAgentBaselineEntry(
            panePid: existing.panePid,
            tool: existing.tool,
            agentProcessPid: existing.agentProcessPid ?? processPid,
            sessionId: existing.sessionId ?? sessionId,
            version: existing.version,
          );
        }
        return;
      }
      _entries.remove(key);
    }

    final normalizedInstalled = parseAgentVersion(installedVersion ?? '');
    if (normalizedInstalled == null) return;
    _entries[key] = _TerminalAgentBaselineEntry(
      panePid: window.panePid,
      tool: tool,
      agentProcessPid: processPid,
      sessionId: sessionId,
      version: normalizedInstalled,
    );
  }

  /// Returns the tracked baseline version for [window] when its current
  /// process still matches the tracked entry, or `null` otherwise.
  String? baselineFor(TmuxWindow window) {
    final tool = confirmedLiveTerminalAgentTool(window);
    if (window.isNativeAcp || window.agentVersion != null || tool == null) {
      return null;
    }
    final existing = _entries[window.stableKey];
    if (existing == null) return null;
    if (!_matchesTrackedProcess(
      existing,
      panePid: window.panePid,
      tool: tool,
      processPid: window.activeAgentProcessPid,
      sessionId: _normalizedSessionId(window.agentSessionId),
    )) {
      return null;
    }
    return existing.version;
  }

  static bool _matchesTrackedProcess(
    _TerminalAgentBaselineEntry existing, {
    required int? panePid,
    required AgentLaunchTool tool,
    required int? processPid,
    required String? sessionId,
  }) {
    if (existing.panePid != panePid || existing.tool != tool) {
      return false;
    }
    if (existing.agentProcessPid != null &&
        processPid != null &&
        existing.agentProcessPid != processPid) {
      return false;
    }
    if (existing.agentProcessPid == null &&
        processPid == null &&
        existing.sessionId != null &&
        sessionId != null &&
        existing.sessionId != sessionId) {
      return false;
    }
    return true;
  }

  static String? _normalizedSessionId(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
