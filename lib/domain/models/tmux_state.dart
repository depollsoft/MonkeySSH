import 'package:flutter/foundation.dart';

import '../services/shell_quoting.dart';
import 'agent_catalog.dart';
import 'command_names.dart';
import 'terminal_backend.dart';
import 'terminal_program_status.dart';
import 'terminal_progress.dart';
import 'window_linked_artifact.dart';

/// Field separator used for tmux format strings.
///
/// tmux's format engine does not expand `\t`, and titles/commands may contain
/// visible delimiters such as `|`. ASCII Unit Separator keeps parsed snapshots
/// stable without constraining user-controlled window names.
const tmuxWindowFieldSeparator = '\x1f';

/// Confidence level for a live AI session inferred for a tmux pane.
enum AgentSessionConfidence {
  /// Flutty explicitly launched or resumed this session in this pane.
  high,

  /// Process metadata or open files strongly matched this session.
  medium,

  /// Directory and recency heuristics weakly matched this session.
  low,
}

/// Current tmux pane metadata needed for side-channel terminal features.
@immutable
class TmuxPaneContext {
  /// Creates a tmux pane context snapshot.
  const TmuxPaneContext({
    this.currentPath,
    this.currentCommand,
    this.worktreePath,
    this.worktreePaths = const [],
  });

  /// The working directory of the active pane, if available.
  final String? currentPath;

  /// The foreground command in the active pane, if available.
  final String? currentCommand;

  /// The primary active git worktree path reported for this window via
  /// MonkeyMux MCP, if any.
  final String? worktreePath;

  /// All active git worktree paths reported for this window via MonkeyMux MCP,
  /// ordered most recent first.
  final List<String> worktreePaths;

  /// Effective ordered worktree paths, falling back to [worktreePath] when
  /// [worktreePaths] is empty.
  List<String> get effectiveWorktreePaths => _effectiveWorktreePaths(
    worktreePaths: worktreePaths,
    worktreePath: worktreePath,
  );
}

List<String> _effectiveWorktreePaths({
  required List<String> worktreePaths,
  required String? worktreePath,
}) {
  final out = <String>[];
  for (final path in worktreePaths) {
    if (path.trim().isNotEmpty && !out.contains(path)) {
      out.add(path);
    }
  }
  if (out.isEmpty && worktreePath != null && worktreePath.trim().isNotEmpty) {
    out.add(worktreePath);
  }
  return out;
}

/// Desktop notification escape a multiplexer captured from a background
/// window's output, awaiting client delivery.
///
/// MonkeyMux observes notification OSC sequences (9 / 777 / 99) per window
/// and forwards background ones with their source window, mirroring the
/// background-bell alert. [payload] is the raw OSC payload (for example
/// `99;i=id:d=1:Build finished`), fed to [TerminalNotificationParser] on
/// the client so Kitty multipart, base64, timeout, and close semantics stay
/// in one implementation.
@immutable
class MuxWindowNotification {
  /// Creates a new [MuxWindowNotification].
  const MuxWindowNotification({required this.seq, required this.payload});

  /// Monotonic per-window sequence; never resets so clients can tell new
  /// arrivals from replays of already-seen state.
  final int seq;

  /// Raw OSC payload bytes decoded as text.
  final String payload;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MuxWindowNotification &&
          seq == other.seq &&
          payload == other.payload;

  @override
  int get hashCode => Object.hash(seq, payload);
}

/// Live launch profile observed from the running foreground process of a
/// profile-aware plain-tmux agent window (such as Hermes or OpenClaw).
///
/// Unlike tmux window options, this metadata is bound to the live agent
/// process and is cleared whenever the pane exits to a shell or switches
/// processes.
@immutable
class TmuxAgentLaunchProfile {
  /// Creates a live launch profile for [tool].
  ///
  /// A `null` [profile] represents [tool]'s fixed default profile (only valid
  /// for tools without a mutable active-profile file, such as OpenClaw).
  const TmuxAgentLaunchProfile({required this.tool, this.profile});

  /// Parses an encoded live launch profile (`<tool-command>/<profile>`, or
  /// `<tool-command>/` for a tool whose omitted profile flag selects a fixed
  /// default profile), returning `null` when absent, malformed, or implicit
  /// for a tool with a mutable active-profile file (such as Hermes).
  static TmuxAgentLaunchProfile? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final slashIndex = raw.indexOf('/');
    if (slashIndex <= 0) return null;
    final toolToken = raw.substring(0, slashIndex);
    final tool = agentLaunchToolForCommandName(toolToken);
    final profileConfig = tool == null
        ? null
        : agentDescriptorFor(tool).launchProfile;
    if (tool == null || profileConfig == null) return null;
    final profile = raw.substring(slashIndex + 1);
    if (profile.isEmpty) {
      if (profileConfig.activeProfileFile != null) return null;
      return TmuxAgentLaunchProfile(tool: tool);
    }
    if (profile.trim() != profile ||
        profile.startsWith('-') ||
        !isValidAgentLaunchProfileName(profile)) {
      return null;
    }
    return TmuxAgentLaunchProfile(tool: tool, profile: profile);
  }

  /// The profile-aware coding agent this live profile belongs to.
  final AgentLaunchTool tool;

  /// The explicit profile name, or `null` for [tool]'s fixed default profile.
  final String? profile;

  /// Encodes this launch profile (`<tool-command>/<profile>` or
  /// `<tool-command>/`).
  String encode() => '${tool.commandName}/${profile ?? ''}';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TmuxAgentLaunchProfile &&
          tool == other.tool &&
          profile == other.profile;

  @override
  int get hashCode => Object.hash(tool, profile);

  @override
  String toString() => 'TmuxAgentLaunchProfile(tool: $tool, profile: $profile)';
}

/// Returns the active window of [windows], if any.
TmuxWindow? activeTmuxWindow(Iterable<TmuxWindow> windows) {
  for (final window in windows) {
    if (window.isActive) return window;
  }
  return null;
}

/// An agent's assessment of the assignment, independent of turn activity.
enum MuxTaskStatus {
  /// Carrying out the assignment.
  inProgress,

  /// Monitoring work such as a review or merge.
  watching,

  /// A person has a decision or action to take.
  needsInput,

  /// The agent confirmed completion, merge and no remaining follow-up.
  settled;

  /// Unknown values from newer helpers leave the window in the normal list.
  static MuxTaskStatus? fromWire(Object? value) => switch (value) {
    'in_progress' => inProgress,
    'watching' => watching,
    'needs_input' => needsInput,
    'settled' => settled,
    _ => null,
  };
}

/// Represents a single window within a tmux session.
@immutable
class TmuxWindow {
  /// Creates a new [TmuxWindow].
  const TmuxWindow({
    required this.index,
    required this.name,
    required this.isActive,
    this.isPinned = false,
    this.id,
    this.panePid,
    this.currentCommand,
    this.currentPath,
    this.worktreePath,
    this.worktreePaths = const [],
    this.flags,
    this.bellSequence,
    this.paneTitle,
    this.paneStartCommand,
    this.agentTool,
    this.hasUnsupportedAgentTool = false,
    this.activeAgentLaunchProfile,
    this.activeAgentSessionId,
    this.agentModelProvider,
    this.agentSessionTitle,
    this.activeAgentSessionConfidence,
    this.activeAgentProcessPid,
    this.agentVersion,
    this.agentResumable,
    this.nativeAcpBridgeId,
    this.nativeAcpPreviousBridgeIds = const [],
    this.nativeAcpProviderId,
    this.nativeAcpSessionId,
    this.terminalReportsMouseWheel,
    this.terminalMouseReportSgr,
    this.terminalBracketedPasteMode,
    this.terminalKittyPasteEventsMode,
    this.terminalProgress,
    this.programStatus,
    this.programStatusReporter = false,
    this.taskStatus,
    this.settledAtEpochSeconds,
    int? idleSeconds,
    this.lastActivityEpochSeconds,
    this.pendingNotifications = const [],
    this.linkedArtifacts = const [],
  }) : _snapshotIdleSeconds = idleSeconds;

  /// Parses a [TmuxWindow] from a tmux format string.
  ///
  /// Expected format (from `tmux list-windows -F`) is Unit
  /// Separator-delimited:
  /// `index<US>name<US>active_flag<US>command<US>path<US>flags<US>`
  /// `pane_title<US>activity_epoch<US>pane_start_command<US>agent_tool<US>`
  /// `window_id<US>pane_pid<US>agent_session_id<US>agent_session_title<US>`
  /// `agent_session_confidence`
  factory TmuxWindow.fromTmuxFormat(String line) {
    final fields = line.split(tmuxWindowFieldSeparator);
    if (fields.length < 3) {
      throw FormatException('Invalid tmux window format: $line');
    }

    final activityEpoch = fields.length > 7 ? int.tryParse(fields[7]) : null;
    final storedTool = fields.length > 9 ? trimmedOrNull(fields[9]) : null;
    final agentTool = _agentToolFromMetadata(storedTool);
    final unsupportedTool = storedTool != null && agentTool == null;

    return TmuxWindow(
      index: int.tryParse(fields[0]) ?? 0,
      name: fields[1],
      isActive: fields[2] == '1',
      id: fields.length > 10 && isValidTmuxWindowId(fields[10])
          ? fields[10]
          : null,
      panePid: fields.length > 11 ? int.tryParse(fields[11]) : null,
      currentCommand: fields.length > 3 ? trimmedOrNull(fields[3]) : null,
      currentPath: fields.length > 4 ? trimmedOrNull(fields[4]) : null,
      flags: fields.length > 5 ? trimmedOrNull(fields[5]) : null,
      paneTitle: fields.length > 6 ? trimmedOrNull(fields[6]) : null,
      lastActivityEpochSeconds: activityEpoch != null && activityEpoch > 0
          ? activityEpoch
          : null,
      paneStartCommand: fields.length > 8 ? trimmedOrNull(fields[8]) : null,
      agentTool: agentTool,
      hasUnsupportedAgentTool: unsupportedTool,
      activeAgentSessionId: !unsupportedTool && fields.length > 12
          ? trimmedOrNull(fields[12])
          : null,
      agentSessionTitle: !unsupportedTool && fields.length > 13
          ? trimmedOrNull(fields[13])
          : null,
      activeAgentSessionConfidence: unsupportedTool
          ? null
          : _agentSessionConfidenceFromWindowFields(fields),
    );
  }

  /// The tmux-reported window index within the session.
  final int index;

  /// The stable tmux window ID (for example `@7`), when reported.
  final String? id;

  /// The tmux pane's root process ID, when reported.
  final int? panePid;

  /// The window name (often set by the running program or user).
  final String name;

  /// A key that stays stable across reloads: the tmux window ID when
  /// reported, otherwise the index.
  String get stableKey => id ?? '#$index';

  /// Whether this is the currently active window in the session.
  final bool isActive;

  /// Whether this window is pinned to the top of the MonkeyMux window list.
  ///
  /// Plain tmux snapshots and older MonkeyMux servers leave this false.
  final bool isPinned;

  /// The command currently running in the active pane, if available.
  final String? currentCommand;

  /// The working directory of the active pane, if available.
  final String? currentPath;

  /// The primary active git worktree path reported for this window via
  /// MonkeyMux MCP, if any.
  final String? worktreePath;

  /// All active git worktree paths reported for this window via MonkeyMux MCP,
  /// ordered most recent first.
  final List<String> worktreePaths;

  /// Effective ordered worktree paths, falling back to [worktreePath] when
  /// [worktreePaths] is empty.
  List<String> get effectiveWorktreePaths => _effectiveWorktreePaths(
    worktreePaths: worktreePaths,
    worktreePath: worktreePath,
  );

  /// tmux window flags (`*` active, `-` last, `#` alert/bell, etc.).
  final String? flags;

  /// Background bell sequence, absent on tmux and older MonkeyMux helpers.
  final int? bellSequence;

  /// The pane title set by the running application, if available.
  final String? paneTitle;

  /// The command tmux used when creating the pane, if available.
  final String? paneStartCommand;

  /// App-provided agent tool metadata stored on the tmux window, if available.
  final AgentLaunchTool? agentTool;

  /// Explicit tool metadata was rejected; weak labels must not substitute a tool.
  final bool hasUnsupportedAgentTool;

  /// Live launch profile observed from the running foreground process for a
  /// profile-aware plain-tmux agent window (such as Hermes or OpenClaw).
  final TmuxAgentLaunchProfile? activeAgentLaunchProfile;

  /// Live coding-agent session id observed from process metadata, if available.
  final String? activeAgentSessionId;

  /// Selected model provider reported by the live agent extension.
  final String? agentModelProvider;

  /// Live coding-agent session title observed from process metadata, if
  /// available.
  final String? agentSessionTitle;

  /// Confidence level for [activeAgentSessionId] and [agentSessionTitle].
  final AgentSessionConfidence? activeAgentSessionConfidence;

  /// Foreground coding-agent process ID observed from process metadata, if
  /// available.
  final int? activeAgentProcessPid;

  /// Running version of the foreground coding-agent CLI process, when reported
  /// by the multiplexer.
  final String? agentVersion;

  /// Whether the multiplexer confirms this terminal window can be restarted
  /// and resumed in place (for example via OSC 7577 or a persisted session id).
  ///
  /// Null when the backend does not report resumability directly (plain tmux
  /// or an older MonkeyMux server).
  final bool? agentResumable;

  /// Server-owned ACP bridge represented by this real MonkeyMux window.
  final String? nativeAcpBridgeId;

  /// Bridges this window's chat ran on before it was restarted or moved,
  /// newest last. A notification sent before the restart names one of these.
  final List<String> nativeAcpPreviousBridgeIds;

  /// Whether [bridgeId] is this window's bridge or one it replaced.
  bool hasNativeAcpBridge(String bridgeId) =>
      nativeAcpBridgeId == bridgeId ||
      nativeAcpPreviousBridgeIds.contains(bridgeId);

  /// Stable ACP provider id for [nativeAcpBridgeId].
  final String? nativeAcpProviderId;

  /// Active ACP session id reported by [nativeAcpBridgeId], once initialized.
  final String? nativeAcpSessionId;

  /// Whether this real MonkeyMux window uses the native ACP viewport.
  bool get isNativeAcp =>
      nativeAcpBridgeId != null && nativeAcpProviderId != null;

  /// Whether the foreground application requested terminal mouse-wheel input.
  final bool? terminalReportsMouseWheel;

  /// Whether the foreground application requested SGR mouse reporting.
  final bool? terminalMouseReportSgr;

  /// Whether the foreground application requested bracketed paste mode.
  final bool? terminalBracketedPasteMode;

  /// Whether the foreground application set kitty paste events (DEC private
  /// mode 5522), so a paste is announced with its MIME types instead of
  /// typed. Unset when the server does not report the mode.
  final bool? terminalKittyPasteEventsMode;

  /// OSC 9;4 progress reported by this MonkeyMux window, when available.
  ///
  /// Plain tmux snapshots leave this unset.
  final TerminalProgress? terminalProgress;

  /// The most urgent OSC 7501 status a program in this MonkeyMux window
  /// reported, when any.
  ///
  /// Plain tmux snapshots leave this unset.
  final TerminalProgramStatus? programStatus;

  /// Whether the program in this MonkeyMux window speaks OSC 7501: it asked
  /// for support or reported a status, and is still running.
  ///
  /// Its window shows only what it reports, never a guess from output timing,
  /// because a redraw (such as the one entering the window causes) would read
  /// as work. Plain tmux snapshots leave this false.
  final bool programStatusReporter;

  /// Task status explicitly reported by the agent in this window.
  final MuxTaskStatus? taskStatus;

  /// When the agent settled this task, in server time.
  final int? settledAtEpochSeconds;

  /// Progress to draw for this window: work a program reported through OSC
  /// 7501, otherwise its OSC 9;4 progress.
  ///
  /// Any OSC 7501 status replaces OSC 9;4, as the spec asks, so a reported
  /// state without a bar (done, or blocked without a percentage) hides a
  /// stale one rather than drawing it. So does a reporter with no status.
  TerminalProgress? get activityProgress {
    final status = programStatus;
    if (status != null) return status.terminalProgress;
    return programStatusReporter ? null : terminalProgress;
  }

  /// tmux's `window_activity` epoch seconds, if available.
  final int? lastActivityEpochSeconds;

  /// Desktop notification escapes the multiplexer captured from this window
  /// while it ran in the background, oldest first.
  ///
  /// Only MonkeyMux reports these; plain tmux snapshots leave this empty.
  final List<MuxWindowNotification> pendingNotifications;

  /// Durable external artifacts (such as pull requests, issues, CI runs,
  /// previews, or documents) reported for this MonkeyMux window via MCP.
  ///
  /// Plain tmux snapshots and older MonkeyMux helpers leave this empty.
  final List<WindowLinkedArtifact> linkedArtifacts;

  final int? _snapshotIdleSeconds;

  /// Seconds since last output activity in this window, if available.
  int? get idleSeconds {
    final activityEpoch = lastActivityEpochSeconds;
    if (activityEpoch == null) {
      return _snapshotIdleSeconds;
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final idleSeconds = now - activityEpoch;
    return idleSeconds < 0 ? 0 : idleSeconds;
  }

  /// Idle threshold (seconds) above which a window is considered "waiting".
  static const _idleThreshold = 15;

  /// Whether this window has a pending alert, bell, or activity notification.
  bool get hasAlert =>
      flags != null && (flags!.contains('#') || flags!.contains('!'));

  /// Whether the window appears to be idle (no output for a while).
  ///
  /// A CLI that has finished working and is waiting for the user to
  /// return will have a high idle time while still showing as the
  /// `currentCommand`, including when it is the currently selected window.
  bool get isIdle => idleSeconds != null && idleSeconds! > _idleThreshold;

  /// Whether the window's status can still change from running to waiting
  /// without tmux emitting a new control-mode notification.
  bool get needsLocalIdleRefresh =>
      programStatus == null &&
      !programStatusReporter &&
      !hasAlert &&
      idleSeconds != null &&
      idleSeconds! <= _idleThreshold;

  /// How long until [needsLocalIdleRefresh] turns false without new output,
  /// or null when it already is.
  Duration? get timeUntilLocallyIdle => needsLocalIdleRefresh
      ? Duration(seconds: _idleThreshold + 1 - idleSeconds!)
      : null;

  /// Returns a copy of this window with selectively overridden fields.
  TmuxWindow copyWith({
    int? index,
    int? panePid,
    bool? isActive,
    bool? isPinned,
    String? currentCommand,
    String? paneTitle,
    TmuxAgentLaunchProfile? activeAgentLaunchProfile,
    String? activeAgentSessionId,
    String? agentSessionTitle,
    AgentSessionConfidence? activeAgentSessionConfidence,
    int? activeAgentProcessPid,
    String? agentVersion,
    bool? agentResumable,
    bool clearActiveAgentSessionMetadata = false,
    bool clearActiveAgentProcessPid = false,
    bool clearActiveAgentLaunchProfile = false,
    int? lastActivityEpochSeconds,
    bool clearLastActivityEpochSeconds = false,
    List<WindowLinkedArtifact>? linkedArtifacts,
  }) => TmuxWindow(
    index: index ?? this.index,
    id: id,
    panePid: panePid ?? this.panePid,
    name: name,
    isActive: isActive ?? this.isActive,
    isPinned: isPinned ?? this.isPinned,
    currentCommand: currentCommand ?? this.currentCommand,
    currentPath: currentPath,
    worktreePath: worktreePath,
    worktreePaths: worktreePaths,
    flags: flags,
    bellSequence: bellSequence,
    paneTitle: paneTitle ?? this.paneTitle,
    paneStartCommand: paneStartCommand,
    agentTool: agentTool,
    hasUnsupportedAgentTool: hasUnsupportedAgentTool,
    activeAgentLaunchProfile:
        clearActiveAgentSessionMetadata ||
            clearActiveAgentProcessPid ||
            clearActiveAgentLaunchProfile
        ? null
        : activeAgentLaunchProfile ?? this.activeAgentLaunchProfile,
    activeAgentSessionId: clearActiveAgentSessionMetadata
        ? null
        : activeAgentSessionId ?? this.activeAgentSessionId,
    agentSessionTitle: clearActiveAgentSessionMetadata
        ? null
        : agentSessionTitle ?? this.agentSessionTitle,
    activeAgentSessionConfidence: clearActiveAgentSessionMetadata
        ? null
        : activeAgentSessionConfidence ?? this.activeAgentSessionConfidence,
    activeAgentProcessPid:
        clearActiveAgentSessionMetadata || clearActiveAgentProcessPid
        ? null
        : activeAgentProcessPid ?? this.activeAgentProcessPid,
    agentVersion: agentVersion ?? this.agentVersion,
    agentResumable: agentResumable ?? this.agentResumable,
    agentModelProvider: agentModelProvider,
    nativeAcpBridgeId: nativeAcpBridgeId,
    nativeAcpPreviousBridgeIds: nativeAcpPreviousBridgeIds,
    nativeAcpProviderId: nativeAcpProviderId,
    nativeAcpSessionId: nativeAcpSessionId,
    terminalReportsMouseWheel: terminalReportsMouseWheel,
    terminalMouseReportSgr: terminalMouseReportSgr,
    terminalBracketedPasteMode: terminalBracketedPasteMode,
    terminalKittyPasteEventsMode: terminalKittyPasteEventsMode,
    terminalProgress: terminalProgress,
    programStatus: programStatus,
    programStatusReporter: programStatusReporter,
    taskStatus: taskStatus,
    settledAtEpochSeconds: settledAtEpochSeconds,
    idleSeconds: _snapshotIdleSeconds,
    lastActivityEpochSeconds: clearLastActivityEpochSeconds
        ? null
        : lastActivityEpochSeconds ?? this.lastActivityEpochSeconds,
    pendingNotifications: pendingNotifications,
    linkedArtifacts: linkedArtifacts ?? this.linkedArtifacts,
  );

  /// A best-effort coding-agent session identifier found in tmux metadata.
  String? get agentSessionId {
    final activeId = activeAgentSessionId;
    if (activeId != null && activeId.isNotEmpty) return activeId;
    if (hasUnsupportedAgentTool) return null;
    final tool = foregroundAgentTool;
    if (tool == null) return null;
    return agentSessionIdFromLaunchCommand(paneStartCommand, tool: tool);
  }

  /// Short coding-agent session label suitable for secondary UI text.
  String? get _agentSessionLabel {
    final title = _normalizedTmuxTitle(agentSessionTitle);
    if (title != null && title.isNotEmpty) {
      final tool = foregroundAgentTool;
      return tool == null ? title : '${tool.label} · $title';
    }
    final id = agentSessionId;
    if (id == null || id.isEmpty) return null;
    return 'active session';
  }

  /// Live coding-agent session title suitable for primary UI text.
  String? get agentSessionDisplayTitle {
    final title = _normalizedTmuxTitle(agentSessionTitle);
    if (title == null || title.isEmpty) return null;
    return title;
  }

  /// Agent-aware title, preferring live session metadata when available.
  String? get _agentContextTitle {
    final sessionTitle = agentSessionDisplayTitle;
    if (sessionTitle != null) return sessionTitle;
    return _agentFallbackContextTitle;
  }

  String? get _agentFallbackContextTitle {
    final tool = foregroundAgentTool;
    if (tool == null) return null;
    final context = _windowContextLabelFromPath(currentPath);
    if (context != null) {
      return '${tool.label} · $context';
    }
    return tool.label;
  }

  /// A short display title — prefers live session metadata, then tmux titles.
  String get displayTitle {
    final sessionTitle = agentSessionDisplayTitle;
    if (sessionTitle != null) return sessionTitle;
    return _tmuxDisplayTitle;
  }

  ({
    String? normalizedPaneTitle,
    String? normalizedName,
    String? normalizedCommand,
    String? agentTitle,
    AgentLaunchTool? foregroundTool,
    String? agentFallback,
  })
  get _baseTitleContext {
    final normalizedPaneTitle = _normalizedTmuxTitle(
      paneTitle,
      stripPlaceholderPrefix: true,
    );
    final normalizedName = _normalizedTmuxTitle(
      name,
      stripPlaceholderPrefix: true,
    );
    final normalizedCommand = _normalizedTmuxTitle(
      currentCommand,
      stripPlaceholderPrefix: true,
    );
    final agentTitle = _agentFallbackContextTitle;
    final foregroundTool = foregroundAgentTool;
    final agentFallback =
        agentTitle != null &&
            foregroundTool != null &&
            _isUnhelpfulAgentTitle(
              normalizedPaneTitle,
              tool: foregroundTool,
              contextLabel: _windowContextLabelFromPath(currentPath),
            )
        ? agentTitle
        : null;
    return (
      normalizedPaneTitle: normalizedPaneTitle,
      normalizedName: normalizedName,
      normalizedCommand: normalizedCommand,
      agentTitle: agentTitle,
      foregroundTool: foregroundTool,
      agentFallback: agentFallback,
    );
  }

  String get _tmuxDisplayTitle {
    final ctx = _baseTitleContext;
    if (ctx.agentFallback != null) {
      return ctx.agentFallback!;
    }
    final normalizedPaneTitle = ctx.normalizedPaneTitle;
    final normalizedName = ctx.normalizedName;
    if (normalizedPaneTitle == null ||
        _isUnhelpfulTmuxTitle(
          normalizedPaneTitle,
          normalizedName: normalizedName,
          normalizedCommand: ctx.normalizedCommand,
        )) {
      return ctx.agentTitle ?? normalizedName ?? name;
    }
    if (normalizedName == null) return normalizedPaneTitle;
    if (_hasPlaceholderPrefix(name)) return normalizedPaneTitle;
    if (_isDecoratedVariantOfTitle(name, normalizedPaneTitle)) {
      return name.trim();
    }
    return normalizedPaneTitle;
  }

  /// A compact window label for surfaces that should track tmux window
  /// switches immediately.
  ///
  /// tmux updates `window_name` as part of the window-switch snapshot, while
  /// `pane_title` can lag slightly behind focus changes on some hosts. Prefer
  /// the normalized window name here so collapsed labels stay in sync with the
  /// active window selection. If the window name is just echoing the current
  /// command (for example `copilot` or `claude`), prefer the richer pane title
  /// instead so the collapsed handle still distinguishes agent sessions.
  String get handleTitle {
    final sessionTitle = agentSessionDisplayTitle;
    if (sessionTitle != null) return sessionTitle;
    final ctx = _baseTitleContext;
    if (ctx.agentFallback != null) {
      return ctx.agentFallback!;
    }
    final normalizedPaneTitle = ctx.normalizedPaneTitle;
    final normalizedName = ctx.normalizedName;
    final normalizedCommand = ctx.normalizedCommand;
    final foregroundTool = ctx.foregroundTool;
    if (_isUnhelpfulTmuxTitle(
      normalizedPaneTitle,
      normalizedName: normalizedName,
      normalizedCommand: normalizedCommand,
    )) {
      return ctx.agentTitle ?? normalizedName ?? displayTitle;
    }
    if (normalizedPaneTitle != null &&
        normalizedName != null &&
        foregroundTool != null &&
        _isAgentTitleAlias(normalizedName, foregroundTool)) {
      return normalizedPaneTitle;
    }
    if (normalizedPaneTitle != null &&
        normalizedName != null &&
        normalizedCommand != null &&
        normalizedName.toLowerCase() == normalizedCommand.toLowerCase() &&
        normalizedPaneTitle != normalizedName) {
      return normalizedPaneTitle;
    }
    return normalizedName ?? displayTitle;
  }

  /// Whether [handleTitle] and [foregroundAgentTool] stay the same whatever
  /// title the program sets, which the collapsed window bar relies on.
  bool get handleIgnoresPaneTitle =>
      agentSessionDisplayTitle != null &&
      (agentTool != null ||
          hasUnsupportedAgentTool ||
          agentLaunchToolForCommandName(currentCommand) != null);

  /// Secondary context for the window title when both pane and window names
  /// are useful and distinct.
  String? get secondaryTitle {
    final display = displayTitle;
    final sessionTitle = _normalizedTmuxTitle(agentSessionTitle);
    if (sessionTitle != null) {
      final toolLabel = foregroundAgentTool?.label;
      final tmuxTitle = _tmuxSecondaryTitleForAgentSession;
      final secondaryParts = <String>[
        if (toolLabel != null && !_titlesMatch(toolLabel, display)) toolLabel,
        if (tmuxTitle != null &&
            !_titlesMatch(tmuxTitle, display) &&
            !_titlesMatch(tmuxTitle, sessionTitle) &&
            !_titlesMatch(tmuxTitle, toolLabel))
          tmuxTitle,
      ];
      if (secondaryParts.isNotEmpty) {
        return secondaryParts.join(' · ');
      }
      return null;
    }
    final normalizedPaneTitle = _normalizedTmuxTitle(
      paneTitle,
      stripPlaceholderPrefix: true,
    );
    final normalizedName = _normalizedTmuxTitle(
      name,
      stripPlaceholderPrefix: true,
    );
    final sessionLabel = _agentSessionLabel;
    final agentTitle = _agentContextTitle;
    if (agentTitle != null && display == agentTitle) {
      return sessionLabel == display ? null : sessionLabel;
    }
    if (sessionLabel != null && sessionLabel != display) {
      final toolLabel = foregroundAgentTool?.label;
      final secondaryParts = <String>[
        if (toolLabel != null && !_titlesMatch(toolLabel, display)) toolLabel,
        sessionLabel,
      ];
      return secondaryParts.join(' · ');
    }

    if (_isDecoratedVariantOfTitle(name, normalizedPaneTitle)) {
      return null;
    }
    if (normalizedPaneTitle == null ||
        normalizedName == null ||
        normalizedName == normalizedPaneTitle) {
      return null;
    }
    if (_titlesMatch(normalizedName, display)) {
      return null;
    }
    return normalizedName;
  }

  String? get _tmuxSecondaryTitleForAgentSession {
    final tmuxTitle = _tmuxDisplayTitle;
    final fallbackAgentTitle = _agentFallbackContextTitle;
    if (_titlesMatch(tmuxTitle, fallbackAgentTitle)) return null;

    final foregroundTool = foregroundAgentTool;
    if (foregroundTool != null &&
        _isUnhelpfulAgentTitle(
          tmuxTitle,
          tool: foregroundTool,
          contextLabel: _windowContextLabelFromPath(currentPath),
        )) {
      return null;
    }
    return tmuxTitle;
  }

  /// A human-readable status label for display.
  ///
  /// A program's own OSC 7501 report replaces the guess from output timing. A
  /// blocked program outranks a pending alert; any other report yields to it.
  /// A [programStatusReporter] that currently reports nothing gets a neutral
  /// label rather than a guess.
  String get statusLabel {
    if (reportedStatus case final status?) return status.label;
    if (hasAlert) return 'alert';
    if (programStatusReporter) return 'no status';
    if (isIdle) return 'waiting';
    return 'running';
  }

  /// The [programStatus] the status badge shows, or null when it shows the
  /// alert or the output-timing guess instead.
  TerminalProgramStatus? get reportedStatus {
    final status = programStatus;
    if (status == null) return null;
    return status.state == TerminalProgramState.blocked || !hasAlert
        ? status
        : null;
  }

  /// The supported agent CLI running in the foreground, if one can be inferred.
  AgentLaunchTool? get foregroundAgentTool {
    for (final candidate in [currentCommand]) {
      final tool = agentLaunchToolForCommandName(candidate);
      if (tool != null) {
        return tool;
      }
    }
    if (agentTool != null) return agentTool;
    if (hasUnsupportedAgentTool) return null;
    for (final candidate in [name, paneTitle]) {
      final tool =
          agentLaunchToolForCommandName(candidate) ??
          _agentToolFromTerminalTitle(candidate);
      if (tool != null) {
        return tool;
      }
    }
    return agentLaunchToolForCommandText(paneStartCommand);
  }

  /// Whether [currentCommand] can represent a live foreground coding-agent
  /// process (either a supported agent binary or a generic runtime such as
  /// `node` or `python3`), rather than a shell or unrelated command.
  bool get canCarryLiveAgentProcessPid {
    if (isNativeAcp) return false;
    final command = currentCommand?.trim();
    if (command == null || command.isEmpty) return false;
    return agentLaunchToolForCommandName(command) != null ||
        isGenericRuntimeCommandBasename(command);
  }

  /// The agent identity to display for this window, unifying native ACP
  /// windows and interactive terminal panes.
  ///
  /// Native ACP windows resolve strictly from [nativeAcpProviderId] so custom
  /// providers are never misclassified from their chat title. Terminal windows
  /// fall back to [foregroundAgentTool].
  AgentLaunchTool? get displayAgentTool {
    final providerId = nativeAcpProviderId;
    if (providerId != null) {
      return agentToolForBuiltinAcpProviderId(providerId);
    }
    return foregroundAgentTool;
  }

  @override
  String toString() =>
      'TmuxWindow(index: $index, id: $id, name: $name, active: $isActive, '
      'pinned: $isPinned, command: $currentCommand, title: $paneTitle)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TmuxWindow &&
          index == other.index &&
          id == other.id &&
          panePid == other.panePid &&
          name == other.name &&
          isActive == other.isActive &&
          isPinned == other.isPinned &&
          currentCommand == other.currentCommand &&
          currentPath == other.currentPath &&
          worktreePath == other.worktreePath &&
          listEquals(worktreePaths, other.worktreePaths) &&
          flags == other.flags &&
          bellSequence == other.bellSequence &&
          paneTitle == other.paneTitle &&
          paneStartCommand == other.paneStartCommand &&
          agentTool == other.agentTool &&
          hasUnsupportedAgentTool == other.hasUnsupportedAgentTool &&
          activeAgentLaunchProfile == other.activeAgentLaunchProfile &&
          activeAgentSessionId == other.activeAgentSessionId &&
          agentModelProvider == other.agentModelProvider &&
          agentSessionTitle == other.agentSessionTitle &&
          activeAgentSessionConfidence == other.activeAgentSessionConfidence &&
          activeAgentProcessPid == other.activeAgentProcessPid &&
          agentVersion == other.agentVersion &&
          agentResumable == other.agentResumable &&
          nativeAcpBridgeId == other.nativeAcpBridgeId &&
          listEquals(
            nativeAcpPreviousBridgeIds,
            other.nativeAcpPreviousBridgeIds,
          ) &&
          nativeAcpProviderId == other.nativeAcpProviderId &&
          nativeAcpSessionId == other.nativeAcpSessionId &&
          terminalReportsMouseWheel == other.terminalReportsMouseWheel &&
          terminalMouseReportSgr == other.terminalMouseReportSgr &&
          terminalBracketedPasteMode == other.terminalBracketedPasteMode &&
          terminalKittyPasteEventsMode == other.terminalKittyPasteEventsMode &&
          terminalProgress == other.terminalProgress &&
          programStatus == other.programStatus &&
          programStatusReporter == other.programStatusReporter &&
          taskStatus == other.taskStatus &&
          settledAtEpochSeconds == other.settledAtEpochSeconds &&
          lastActivityEpochSeconds == other.lastActivityEpochSeconds &&
          _snapshotIdleSeconds == other._snapshotIdleSeconds &&
          listEquals(pendingNotifications, other.pendingNotifications) &&
          listEquals(linkedArtifacts, other.linkedArtifacts);

  @override
  int get hashCode => Object.hashAll([
    index,
    id,
    panePid,
    name,
    isActive,
    isPinned,
    currentCommand,
    currentPath,
    worktreePath,
    Object.hashAll(worktreePaths),
    flags,
    bellSequence,
    paneTitle,
    paneStartCommand,
    agentTool,
    hasUnsupportedAgentTool,
    activeAgentLaunchProfile,
    activeAgentSessionId,
    agentModelProvider,
    agentSessionTitle,
    activeAgentSessionConfidence,
    activeAgentProcessPid,
    agentVersion,
    agentResumable,
    nativeAcpBridgeId,
    Object.hashAll(nativeAcpPreviousBridgeIds),
    nativeAcpProviderId,
    nativeAcpSessionId,
    terminalReportsMouseWheel,
    terminalMouseReportSgr,
    terminalBracketedPasteMode,
    terminalKittyPasteEventsMode,
    terminalProgress,
    programStatus,
    programStatusReporter,
    taskStatus,
    settledAtEpochSeconds,
    lastActivityEpochSeconds,
    _snapshotIdleSeconds,
    Object.hashAll(pendingNotifications),
    Object.hashAll(linkedArtifacts),
  ]);
}

/// Live update emitted while watching a tmux session in control mode.
sealed class TmuxWindowChangeEvent {
  /// Creates a new [TmuxWindowChangeEvent].
  const TmuxWindowChangeEvent();
}

/// A direct per-window snapshot from tmux's `%subscription-changed` output.
class TmuxWindowSnapshotEvent extends TmuxWindowChangeEvent {
  /// Creates a new [TmuxWindowSnapshotEvent].
  const TmuxWindowSnapshotEvent(
    this.window, {
    this.orderRevision,
    this.authoritativeAgentMetadata = false,
  });

  /// The latest window snapshot from tmux.
  final TmuxWindow window;

  /// Structural window-order revision when reported by MonkeyMux.
  final int? orderRevision;

  /// Whether [window] carries the authoritative live agent metadata probe
  /// result (including cleared `activeAgentProcessPid` or cleared session
  /// metadata), so merging must not restore stale values from prior snapshots.
  final bool authoritativeAgentMetadata;
}

/// A signal that callers should refetch the full window list.
class TmuxWindowReloadEvent extends TmuxWindowChangeEvent {
  /// Creates a new [TmuxWindowReloadEvent].
  const TmuxWindowReloadEvent({this.isRoutineCheck = false});

  /// Whether nothing is known to have changed: the control channel was merely
  /// silent for a while. Work a change calls for waits until the refetched
  /// list shows one.
  final bool isRoutineCheck;
}

/// A full live window-list snapshot.
class TmuxWindowListEvent extends TmuxWindowChangeEvent {
  /// Creates a new [TmuxWindowListEvent].
  const TmuxWindowListEvent(
    this.windows, {
    this.orderRevision,
    this.appliedRequestId,
    this.authoritativeAgentMetadata = false,
  });

  /// The latest windows reported by the multiplexer.
  final List<TmuxWindow> windows;

  /// Structural window-order revision when reported by MonkeyMux.
  final int? orderRevision;

  /// Request ID of the layout mutation that produced this broadcast, if any.
  final String? appliedRequestId;

  /// Whether [windows] carry authoritative live agent metadata probe results
  /// (including cleared `activeAgentProcessPid`), so merging must not restore
  /// stale values from prior snapshots.
  final bool authoritativeAgentMetadata;
}

/// Applies a live tmux window update to an existing window list.
List<TmuxWindow> applyTmuxWindowChangeEvent(
  List<TmuxWindow> windows,
  TmuxWindowChangeEvent event,
) {
  switch (event) {
    case TmuxWindowReloadEvent():
      return windows;
    case TmuxWindowListEvent(
      windows: final nextWindows,
      authoritativeAgentMetadata: final authoritativeAgentMetadata,
    ):
      final byId = <String, TmuxWindow>{};
      final byIndex = <int, TmuxWindow>{};
      for (final window in windows) {
        if (window.id != null) byId.putIfAbsent(window.id!, () => window);
        byIndex.putIfAbsent(window.index, () => window);
      }
      final merged = nextWindows
          .map((nextWindow) {
            if (authoritativeAgentMetadata) return nextWindow;
            final existingWindow = nextWindow.id == null
                ? byIndex[nextWindow.index]
                : byId[nextWindow.id];
            return existingWindow == null
                ? nextWindow
                : _preserveActiveAgentSessionMetadata(
                    existingWindow,
                    nextWindow,
                  );
          })
          .toList(growable: false);
      return _sameWindows(windows, merged)
          ? windows
          : List<TmuxWindow>.unmodifiable(merged);
    case TmuxWindowSnapshotEvent(
      window: final window,
      authoritativeAgentMetadata: final authoritativeAgentMetadata,
    ):
      final updated = <TmuxWindow>[];
      var existingIndex = -1;
      var needsSort = false;
      for (final existing in windows) {
        final matches = window.id == null
            ? existing.index == window.index
            : existing.id == window.id;
        if (matches && existingIndex == -1) existingIndex = updated.length;
        if (updated.isNotEmpty && updated.last.index > existing.index) {
          needsSort = true;
        }
        updated.add(
          window.isActive && existing.isActive && !matches
              ? existing.copyWith(isActive: false)
              : existing,
        );
      }
      if (existingIndex == -1) {
        updated.add(window);
        needsSort = true;
      } else {
        needsSort |= updated[existingIndex].index != window.index;
        updated[existingIndex] = authoritativeAgentMetadata
            ? window
            : _preserveActiveAgentSessionMetadata(
                updated[existingIndex],
                window,
              );
      }
      if (needsSort) updated.sort((a, b) => a.index.compareTo(b.index));
      return _sameWindows(windows, updated)
          ? windows
          : List<TmuxWindow>.unmodifiable(updated);
  }
}

/// Whether [next] carries exactly the windows of [current], so callers can
/// keep the existing list instance and skip rebuilding.
bool _sameWindows(List<TmuxWindow> current, List<TmuxWindow> next) {
  if (current.length != next.length) return false;
  for (var i = 0; i < current.length; i++) {
    if (current[i] != next[i]) return false;
  }
  return true;
}

TmuxWindow _preserveActiveAgentSessionMetadata(
  TmuxWindow existing,
  TmuxWindow updated,
) {
  if (updated.hasUnsupportedAgentTool) {
    return updated;
  }
  final canPreserveProcessPid = updated.canCarryLiveAgentProcessPid;
  if (updated.agentSessionTitle != null) {
    if (canPreserveProcessPid &&
        updated.activeAgentProcessPid == null &&
        existing.activeAgentProcessPid != null &&
        existing.panePid == updated.panePid &&
        existing.foregroundAgentTool == updated.foregroundAgentTool &&
        (updated.activeAgentSessionId == null ||
            updated.activeAgentSessionId == existing.activeAgentSessionId)) {
      return updated.copyWith(
        activeAgentProcessPid: existing.activeAgentProcessPid,
        activeAgentLaunchProfile:
            updated.activeAgentLaunchProfile ??
            existing.activeAgentLaunchProfile,
      );
    }
    return updated;
  }
  // MonkeyMux snapshots can report the live session ID but omit its title,
  // which arrives in a separate metadata probe. Keep that title for the same
  // session so each snapshot does not switch the UI back to the terminal
  // title. The probe always reports a session ID with a title. A title
  // without one came from the snapshot itself, so its absence clears it.
  if (existing.activeAgentSessionId == null &&
      (!canPreserveProcessPid || existing.activeAgentProcessPid == null)) {
    return updated;
  }
  if (updated.activeAgentSessionId != null &&
      updated.activeAgentSessionId != existing.activeAgentSessionId) {
    return updated;
  }
  if (existing.panePid != updated.panePid ||
      existing.foregroundAgentTool != updated.foregroundAgentTool) {
    return updated;
  }
  final sameOrUnknownProcessPid =
      updated.activeAgentProcessPid == null ||
      updated.activeAgentProcessPid == existing.activeAgentProcessPid;
  return updated.copyWith(
    activeAgentSessionId: existing.activeAgentSessionId,
    agentSessionTitle: existing.agentSessionTitle,
    activeAgentSessionConfidence:
        updated.activeAgentSessionConfidence ??
        existing.activeAgentSessionConfidence,
    activeAgentProcessPid: canPreserveProcessPid
        ? updated.activeAgentProcessPid ?? existing.activeAgentProcessPid
        : null,
    activeAgentLaunchProfile: canPreserveProcessPid && sameOrUnknownProcessPid
        ? updated.activeAgentLaunchProfile ?? existing.activeAgentLaunchProfile
        : null,
    clearActiveAgentProcessPid: !canPreserveProcessPid,
    clearActiveAgentLaunchProfile:
        !canPreserveProcessPid || !sameOrUnknownProcessPid,
  );
}

/// Resolves the tmux window list after a full reload query.
///
/// A live tmux session should always report at least one window. Treat an
/// empty reload as transient: preserve the prior non-empty snapshot when
/// possible so the UI does not collapse into a broken-looking empty state
/// while a follow-up refresh retries in the background.
List<TmuxWindow>? resolveTmuxReloadedWindows(
  Iterable<TmuxWindow>? currentWindows,
  Iterable<TmuxWindow> reloadedWindows,
) {
  final nextWindows = reloadedWindows.toList(growable: false);
  if (nextWindows.isNotEmpty) {
    return nextWindows;
  }

  final previousWindows = currentWindows?.toList(growable: false);
  if (previousWindows != null && previousWindows.isNotEmpty) {
    return previousWindows;
  }

  return null;
}

/// Returns whether a transient empty tmux reload should keep showing the last
/// known non-empty window snapshot.
bool shouldPreserveTmuxWindowSnapshotOnEmptyReload(
  Iterable<TmuxWindow>? currentWindows, {
  required int consecutiveEmptyReloads,
  int maxConsecutiveEmptyReloads = 3,
}) {
  if (consecutiveEmptyReloads > maxConsecutiveEmptyReloads) {
    return false;
  }
  return currentWindows?.any((_) => true) ?? false;
}

/// Resolves the retry delay for tmux window reload recovery.
///
/// Uses exponential backoff so dead sessions do not get polled aggressively
/// forever while still continuing to self-heal if tmux comes back later.
Duration resolveTmuxWindowReloadRetryDelay(
  int retryAttempt, {
  Duration initialDelay = const Duration(seconds: 2),
  Duration maxDelay = const Duration(seconds: 30),
}) {
  if (retryAttempt <= 0) {
    return initialDelay;
  }

  var delay = initialDelay;
  for (var attempt = 0; attempt < retryAttempt; attempt++) {
    final doubledDelay = Duration(milliseconds: delay.inMilliseconds * 2);
    if (doubledDelay >= maxDelay) {
      return maxDelay;
    }
    delay = doubledDelay;
  }
  return delay;
}

/// Metadata for a recent AI coding tool session found on a remote host.
@immutable
class ToolSessionInfo {
  /// Creates a new [ToolSessionInfo].
  const ToolSessionInfo({
    required this.toolName,
    required this.sessionId,
    this.workingDirectory,
    this.originWorkingDirectory,
    this.lastActive,
    this.summary,
    this.additionalDirectories = const <String>[],
    this.archived = false,
  });

  /// Human-readable tool name (e.g., "Claude Code", "Codex").
  final String toolName;

  /// Typed coding-agent identity matching [toolName], when known.
  AgentLaunchTool? get tool =>
      agentDescriptorForLabel(toolName)?.tool ??
      agentDescriptorForMetadata(toolName)?.tool;

  /// Tool-specific session identifier used for resume commands.
  final String sessionId;

  /// The working directory this session was used in.
  final String? workingDirectory;

  /// The directory this session started in, when it since moved elsewhere.
  ///
  /// Pi rewrites a session into a new directory when work moves to a worktree,
  /// which leaves [workingDirectory] pointing away from where the user began
  /// the conversation. Keeping the original directory lets project-scoped
  /// pickers still offer the session where it started.
  final String? originWorkingDirectory;

  /// When this session was last active.
  final DateTime? lastActive;

  /// A brief summary or title for the session, if available.
  final String? summary;

  /// Additional workspace roots an ACP agent reported for this session via
  /// `session/list`, re-sent when the session is resumed natively.
  final List<String> additionalDirectories;

  /// Whether an ACP agent reported this session as archived via `session/list`.
  final bool archived;

  /// Returns a copy with [archived] updated.
  ToolSessionInfo copyWith({bool? archived}) => ToolSessionInfo(
    toolName: toolName,
    sessionId: sessionId,
    workingDirectory: workingDirectory,
    originWorkingDirectory: originWorkingDirectory,
    lastActive: lastActive,
    summary: summary,
    additionalDirectories: additionalDirectories,
    archived: archived ?? this.archived,
  );

  /// How long ago this session was active, as a human-readable string.
  String get timeAgoLabel {
    if (lastActive == null) return '';
    final diff = DateTime.now().difference(lastActive!);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return '${diff.inDays ~/ 7}w ago';
  }

  /// A compact absolute + relative timestamp label for session lists.
  String get lastUpdatedLabel {
    if (lastActive == null) return '';
    final localTime = lastActive!.toLocal();
    final now = DateTime.now();
    final month = _monthAbbreviations[localTime.month - 1];
    final dateLabel = localTime.year == now.year
        ? '$month ${localTime.day}'
        : '$month ${localTime.day}, ${localTime.year}';
    return '$dateLabel | $timeAgoLabel';
  }

  @override
  String toString() =>
      'ToolSessionInfo(tool: $toolName, id: $sessionId, '
      'lastActive: $lastActive)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ToolSessionInfo &&
          toolName == other.toolName &&
          sessionId == other.sessionId;

  @override
  int get hashCode => Object.hash(toolName, sessionId);
}

const _monthAbbreviations = <String>[
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// Returns whether [value] is a stable tmux window ID such as `@7`.
bool isValidTmuxWindowId(String value) => _tmuxWindowIdPattern.hasMatch(value);

final _tmuxWindowIdPattern = RegExp(r'^@\d+$');
final _placeholderPrefixPattern = RegExp(r'^_+\s*');
final _placeholderInfixPattern = RegExp(r'\s_+\s');
final _whitespacePattern = RegExp(r'\s+');
final _hostTitlePattern = RegExp(
  r'^[a-z0-9][a-z0-9-]*(?:\.[a-z0-9][a-z0-9-]*)+$',
  caseSensitive: false,
);
final _agentStatusTitlePattern = RegExp(
  r'^(?:idle|ready|running|thinking|waiting|working)(?:\s+\(([^)]+)\))?$',
);

String? _normalizedTmuxTitle(
  String? value, {
  bool stripPlaceholderPrefix = false,
}) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;

  var normalized = trimmed;
  if (stripPlaceholderPrefix) {
    normalized = normalized
        .replaceFirst(_placeholderPrefixPattern, '')
        .trimLeft();
    normalized = normalized.replaceAll(_placeholderInfixPattern, ' ').trim();
  }

  return normalized.isEmpty ? null : normalized;
}

bool _hasPlaceholderPrefix(String value) => value.trimLeft().startsWith('_');

const _genericTmuxTitles = <String>{
  'bash',
  'fish',
  'login',
  'sh',
  'shell',
  'terminal',
  'tmux',
  'zsh',
};

bool _isUnhelpfulTmuxTitle(
  String? value, {
  String? normalizedName,
  String? normalizedCommand,
}) {
  if (value == null || value.isEmpty) return true;
  if (_isDecorativeShellTitle(value)) return true;
  final lowered = value.toLowerCase();
  if (_genericTmuxTitles.contains(lowered)) return true;
  if (normalizedName != null && lowered == normalizedName.toLowerCase()) {
    return true;
  }
  if (normalizedCommand != null && lowered == normalizedCommand.toLowerCase()) {
    return true;
  }
  return _isLikelyDefaultHostTitle(value);
}

bool _isLikelyDefaultHostTitle(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.contains(_whitespacePattern)) return false;
  final lowered = trimmed.toLowerCase();
  if (lowered == 'localhost') return true;
  return _hostTitlePattern.hasMatch(trimmed);
}

bool _isUnhelpfulAgentTitle(
  String? value, {
  required AgentLaunchTool tool,
  required String? contextLabel,
}) {
  if (value == null || value.isEmpty) return true;
  if (_isDecorativeShellTitle(value)) return true;
  final lowered = _normalizeAgentTitleForComparison(value);
  if (lowered.isEmpty) return true;
  if (_isAgentTitleAlias(value, tool)) return true;
  if (_isLikelyDefaultHostTitle(value)) return true;

  final loweredContext = contextLabel?.trim().toLowerCase();
  if (loweredContext != null &&
      loweredContext.isNotEmpty &&
      lowered == loweredContext) {
    return true;
  }

  final statusMatch = _agentStatusTitlePattern.firstMatch(lowered);
  if (statusMatch == null) return false;
  final statusContext = statusMatch.group(1)?.trim();
  return statusContext == null ||
      statusContext.isEmpty ||
      statusContext == loweredContext;
}

bool _isAgentTitleAlias(String value, AgentLaunchTool tool) =>
    _agentTitleAliases(tool).contains(_normalizeAgentTitleForComparison(value));

bool _isDecorativeShellTitle(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return true;
  if (trimmed == '~' || trimmed.endsWith('|~')) return true;
  return !trimmed.runes.any(_isAsciiLetterOrDigit);
}

String _normalizeAgentTitleForComparison(String value) =>
    _stripLeadingDecorativePrefix(value)
        .replaceAll(_whitespacePattern, ' ')
        .trim()
        .toLowerCase();

List<String> _agentTitleAliases(AgentLaunchTool tool) =>
    agentDescriptorFor(tool).identity.titleAliases;

AgentLaunchTool? _agentToolFromTerminalTitle(String? value) {
  if (value == null || value.trim().isEmpty) return null;
  final normalized = _normalizeAgentTitleForComparison(value);
  if (normalized.isEmpty) return null;
  for (final tool in AgentLaunchTool.values) {
    for (final alias in _agentTitleAliases(tool)) {
      if (normalized == alias ||
          normalized.startsWith('$alias ') ||
          normalized.startsWith('$alias:')) {
        return tool;
      }
    }
  }
  return null;
}

bool _isDecoratedVariantOfTitle(String rawTitle, String? plainTitle) {
  if (plainTitle == null || plainTitle.isEmpty) return false;
  final trimmed = rawTitle.trim();
  if (trimmed.isEmpty || _hasPlaceholderPrefix(trimmed)) return false;
  final stripped = _stripLeadingDecorativePrefix(trimmed);
  return stripped.isNotEmpty && stripped == plainTitle && trimmed != plainTitle;
}

bool _titlesMatch(String? left, String? right) {
  final normalizedLeft = _normalizeTitleForComparison(left);
  final normalizedRight = _normalizeTitleForComparison(right);
  return normalizedLeft != null &&
      normalizedRight != null &&
      normalizedLeft == normalizedRight;
}

String? _normalizeTitleForComparison(String? value) {
  final normalized = _normalizedTmuxTitle(value, stripPlaceholderPrefix: true);
  if (normalized == null) return null;
  final comparable = _stripLeadingDecorativePrefix(normalized)
      .replaceAll(_whitespacePattern, ' ')
      .trim()
      .toLowerCase();
  return comparable.isEmpty ? null : comparable;
}

String _stripLeadingDecorativePrefix(String value) {
  final characters = value.runes.toList(growable: false);
  var startIndex = 0;
  while (startIndex < characters.length &&
      !_isAsciiLetterOrDigit(characters[startIndex])) {
    startIndex++;
  }
  if (startIndex == 0 || startIndex >= characters.length) return value;
  return String.fromCharCodes(characters.sublist(startIndex)).trimLeft();
}

bool _isAsciiLetterOrDigit(int rune) =>
    (rune >= 0x30 && rune <= 0x39) ||
    (rune >= 0x41 && rune <= 0x5A) ||
    (rune >= 0x61 && rune <= 0x7A);

AgentLaunchTool? _agentToolFromMetadata(String? value) =>
    agentDescriptorForMetadata(value)?.tool;

AgentSessionConfidence? _agentSessionConfidenceFromWindowFields(
  List<String> fields,
) {
  final confidence = fields.length > 14
      ? _agentSessionConfidenceFromMetadata(fields[14])
      : null;
  if (confidence != null) return confidence;
  final sessionId = fields.length > 12 ? trimmedOrNull(fields[12]) : null;
  final title = fields.length > 13 ? trimmedOrNull(fields[13]) : null;
  if (sessionId != null || title != null) return AgentSessionConfidence.high;
  return null;
}

AgentSessionConfidence? _agentSessionConfidenceFromMetadata(String? value) {
  final normalized = value?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return null;
  return switch (normalized) {
    'high' => AgentSessionConfidence.high,
    'medium' => AgentSessionConfidence.medium,
    'low' => AgentSessionConfidence.low,
    _ => null,
  };
}

/// Extracts a tool-specific session ID from a launch/resume command.
String? agentSessionIdFromLaunchCommand(
  String? value, {
  required AgentLaunchTool tool,
}) => agentDescriptorFor(tool).resume.extractSessionId(value);

final _windowsPathRoot = RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\)');
final _windowsSeparator = RegExp(r'[\\/]');

String? _windowContextLabelFromPath(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final parts = trimmed
      .split(_windowsPathRoot.hasMatch(trimmed) ? _windowsSeparator : '/')
      .where((part) => part.isNotEmpty && part != '.' && part != '~')
      .toList(growable: false);
  if (parts.isEmpty) return null;
  for (var index = 0; index < parts.length - 1; index++) {
    final segment = parts[index];
    if (segment.endsWith('.worktrees')) {
      return parts[index + 1];
    }
  }
  return parts.last;
}

// ── tmux command helpers ──────────────────────────────────────────────────

/// tmux command fragment that disables tmux's built-in status bar.
const tmuxDisableStatusBarCommand = r'\; set status off';

/// tmux command fragment that lets focus-aware TUIs receive focus events.
const tmuxEnableFocusEventsCommand = r'\; set-option -g focus-events on';

/// tmux command fragment that enables passthrough for visible panes when tmux's
/// global `allow-passthrough` option is still at its `off` default.
///
/// Queries the global option table directly via `show-options -gqv` on the same
/// server (`#{q:socket_path}`) so a pane or window override cannot downgrade
/// global `all` or mask global `off`, prints `off` on both tmux 3.3 (flag) and
/// 3.4+ (choice), and stays a quiet no-op on tmux builds older than 3.3.
const tmuxEnableAllowPassthroughCommand =
    r'\; if-shell '
    r"""'[ "$(tmux -S #{q:socket_path} show-options -gqv allow-passthrough 2>/dev/null)" = off ]' """
    "'set-option -gq allow-passthrough on'";

/// Builds a `tmux new-session` command from structured configuration.
///
/// Always uses `-A` (attach-or-create) so reconnecting reuses the session.
String buildTmuxCommand({
  required String sessionName,
  String? workingDirectory,
  String? extraFlags,
}) {
  final parts = <String>[
    'tmux new-session -A',
    // tmux expands formats in both arguments after the login shell unquotes
    // them. Treat project settings as literal names at both layers.
    '-s ${shellEscapePosixArg(sessionName.replaceAll('#', '##'))}',
    if (workingDirectory != null && workingDirectory.trim().isNotEmpty)
      '-c ${shellEscapePosixPath(workingDirectory.trim().replaceAll('#', '##'))}',
    // Extra flags are intentionally raw user input; never populate from imports.
    if (extraFlags != null && extraFlags.trim().isNotEmpty) extraFlags.trim(),
    tmuxEnableFocusEventsCommand,
    tmuxEnableAllowPassthroughCommand,
  ];
  return parts.join(' ');
}

/// Attempts to extract the tmux session name from a command string.
///
/// Handles common patterns:
/// - `tmux new-session -A -s myproject`
/// - `tmux new -As myproject`
/// - `tmux a -t myproject`
/// - `tmux attach -t myproject`
///
/// Returns `null` if the command doesn't appear to be a tmux invocation
/// or the session name can't be parsed.
String? parseTmuxSessionName(String? command) {
  if (command == null || command.isEmpty) return null;

  // Normalize: strip leading cd/env/path prefixes to find 'tmux ...'
  final tmuxIdx = command.indexOf('tmux ');
  if (tmuxIdx < 0) return null;
  final tmuxPart = command.substring(tmuxIdx);

  // Try -s <name> (new-session / new), then -t <name> (attach).
  for (final pattern in [_tmuxSessionFlagPattern, _tmuxTargetFlagPattern]) {
    final match = pattern.firstMatch(tmuxPart);
    if (match != null) {
      return match.group(1) ?? match.group(2) ?? match.group(3);
    }
  }
  return null;
}

// Match a shell argument: 'quoted', "quoted", or unquoted-word.
const _tmuxShellArgPattern = r"""(?:'([^']*)'|"([^"]*)"|(\S+))""";

// Use a whitespace lookbehind so we match standalone flags like `-s` or
// combined flags like `-As`, but not subcommand suffixes like `list-sessions`.
final _tmuxSessionFlagPattern = RegExp(
  '(?<=\\s)-[A-Za-z]*s\\s+$_tmuxShellArgPattern',
);
final _tmuxTargetFlagPattern = RegExp(
  '(?<=\\s)-[A-Za-z]*t\\s+$_tmuxShellArgPattern',
);

/// Resolves the preferred tmux session name before running remote queries.
///
/// Structured host settings win over parsed auto-connect commands because they
/// are explicit and avoid ambiguous tmux inference when multiple sessions exist.
String? resolvePreferredTmuxSessionName({
  String? structuredSessionName,
  String? autoConnectCommand,
}) {
  final structured = structuredSessionName?.trim();
  if (structured != null && structured.isNotEmpty) {
    return structured;
  }
  return parseTmuxSessionName(autoConnectCommand);
}
