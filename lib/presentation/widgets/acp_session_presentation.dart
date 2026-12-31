/// Shared, content-safe presentation helpers for rendering ACP session
/// metadata across the MonkeyMux navigator, session switcher, and chat screen.
///
/// None of these helpers persist or log transcript content; they only format
/// already-in-memory identifiers, coarse status, and timestamps for display.
library;

import 'package:material_ui/material_ui.dart';

import '../../domain/models/acp_background_work.dart';
import '../../domain/models/acp_session_activity.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart' show AcpActivityRecord;
import '../../domain/models/acp_updates.dart';
import '../../domain/models/terminal_progress.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/tmux_state.dart';

/// Computes `(completed, total)` for the session's latest root checklist plan,
/// covering both ACP v1 [AcpSessionState.plan] and ACP v2 `plan_update`
/// records.
({int completed, int total}) acpCurrentPlanProgress(AcpSessionState session) {
  bool isFinished(String status) => switch (status) {
    'completed' || 'cancelled' || 'canceled' || 'skipped' || 'failed' => true,
    _ => false,
  };

  AcpActivityRecord? latestV2;
  for (final entry in session.timeline.entries) {
    if (entry is! AcpActivityRecord ||
        entry.scope != null ||
        entry.kind != 'plan' ||
        entry.fields['type'] != 'items') {
      continue;
    }
    if (latestV2 == null || entry.updateSequence >= latestV2.updateSequence) {
      latestV2 = entry;
    }
  }

  final hasV1 = session.plan.isNotEmpty;
  final v1Sequence = session.timeline.legacyPlanUpdateSequence;
  if (latestV2 != null && (!hasV1 || latestV2.updateSequence > v1Sequence)) {
    final entries = AcpPlanUpdate.fromJson(latestV2.fields).entries;
    if (entries.isNotEmpty) {
      final done = entries
          .where((entry) => isFinished(entry.status.value))
          .length;
      return (completed: done, total: entries.length);
    }
  }

  if (hasV1) {
    final done = session.plan
        .where((entry) => isFinished(entry.status.value))
        .length;
    return (completed: done, total: session.plan.length);
  }

  return (completed: 0, total: 0);
}

/// A short, mono status label plus a color role for an ACP connection status.
@immutable
class AcpStatusDisplay {
  /// Creates a status display descriptor.
  const AcpStatusDisplay({
    required this.label,
    required this.icon,
    required this.tone,
    this.progressFraction,
    this.indeterminate = false,
    this.needsInput = false,
    this.isReady = false,
  });

  /// Lowercase, terminal-native status label (e.g. `ready`, `reconnecting`).
  final String label;

  /// Status icon paired with the label so color is never the sole signal.
  final IconData icon;

  /// Semantic tone used to resolve a theme color.
  final AcpStatusTone tone;

  /// Determinate progress from zero to one when the agent exposes a plan.
  final double? progressFraction;

  /// Whether work is active without a determinate progress value.
  final bool indeterminate;

  /// Whether the session is blocked on a local user decision.
  final bool needsInput;

  /// Whether the agent is connected and idle, ready for another prompt.
  final bool isReady;
}

/// Equality-stable native activity metadata used by shell chrome.
///
/// Transcript updates do not change this snapshot, allowing Riverpod `select`
/// consumers such as TerminalScreen to skip whole-shell rebuilds while text
/// streams into the native conversation.
@immutable
final class AcpActivitySnapshot {
  /// Creates a coarse activity snapshot.
  const AcpActivitySnapshot({
    required this.status,
    required this.promptStatus,
    required this.activeWork,
    required this.needsInput,
    required this.planItemCount,
    required this.completedPlanItemCount,
    this.restoringSession = false,
    this.watchingCount = 0,
    this.scheduledCount = 0,
    this.swarmCount = 0,
  });

  /// Extracts presentation-relevant fields without retaining transcript data.
  factory AcpActivitySnapshot.fromSession(AcpSessionState session) {
    var watchingCount = 0;
    var scheduledCount = 0;
    var swarmCount = 0;
    for (final watch in session.backgroundWork.watches.values) {
      switch (watch.kind) {
        case AcpBackgroundWatchKind.schedule || AcpBackgroundWatchKind.cron:
          scheduledCount++;
        case AcpBackgroundWatchKind.swarm:
          swarmCount++;
        case AcpBackgroundWatchKind.monitor || AcpBackgroundWatchKind.workflow:
          watchingCount++;
      }
    }
    final planProgress = acpCurrentPlanProgress(session);
    return AcpActivitySnapshot(
      status: session.status,
      restoringSession: session.restoringSession,
      promptStatus: session.promptStatus,
      activeWork: session.hasActiveWork,
      needsInput:
          session.pendingPermissions.isNotEmpty ||
          session.pendingWrites.isNotEmpty ||
          session.pendingElicitations.isNotEmpty,
      planItemCount: planProgress.total,
      completedPlanItemCount: planProgress.completed,
      watchingCount: watchingCount,
      scheduledCount: scheduledCount,
      swarmCount: swarmCount,
    );
  }

  /// Connection state.
  final AcpConnectionStatus status;

  /// Whether this session is still loading its existing conversation.
  final bool restoringSession;

  /// Current turn state.
  final AcpPromptStatus promptStatus;

  /// Whether the agent still works, which it can do after its prompt turn
  /// ended (see [AcpSessionActiveWork.hasActiveWork]).
  final bool activeWork;

  /// Whether a local decision blocks the agent.
  final bool needsInput;

  /// Total plan tasks.
  final int planItemCount;

  /// Completed plan tasks.
  final int completedPlanItemCount;

  /// Live monitors or background workflows waiting on events.
  final int watchingCount;

  /// Live scheduled wakeups or session-scoped cron jobs waiting to fire.
  final int scheduledCount;

  /// Live swarm workers spawned on this session.
  final int swarmCount;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpActivitySnapshot &&
          status == other.status &&
          restoringSession == other.restoringSession &&
          promptStatus == other.promptStatus &&
          activeWork == other.activeWork &&
          needsInput == other.needsInput &&
          planItemCount == other.planItemCount &&
          completedPlanItemCount == other.completedPlanItemCount &&
          watchingCount == other.watchingCount &&
          scheduledCount == other.scheduledCount &&
          swarmCount == other.swarmCount;

  @override
  int get hashCode => Object.hash(
    status,
    restoringSession,
    promptStatus,
    activeWork,
    needsInput,
    planItemCount,
    completedPlanItemCount,
    watchingCount,
    scheduledCount,
    swarmCount,
  );
}

/// Semantic tone for a status, resolved to a concrete color from the theme.
enum AcpStatusTone {
  /// Active / healthy.
  active,

  /// Neutral / idle.
  neutral,

  /// At-risk / transitional.
  warning,

  /// Failed / terminal error.
  error,
}

/// Resolves a [tone] to a concrete color from [scheme], never using color as
/// the only signal (labels and icons always accompany it).
///
/// When [background] is supplied, the color is lifted to WCAG AA (4.5:1)
/// against that surface so dark-mode status labels remain legible.
Color acpStatusColor(
  ColorScheme scheme,
  AcpStatusTone tone, {
  Color? background,
}) {
  final raw = switch (tone) {
    AcpStatusTone.active => scheme.primary,
    AcpStatusTone.neutral => scheme.onSurfaceVariant,
    AcpStatusTone.warning => scheme.tertiary,
    AcpStatusTone.error => scheme.error,
  };
  return background == null ? raw : legibleColor(raw, background: background);
}

/// The session's activity while the bridge is loading its conversation.
const acpResumingDisplay = AcpStatusDisplay(
  label: 'resuming',
  icon: Icons.sync,
  tone: AcpStatusTone.warning,
);

/// Maps a coarse [status] onto a display descriptor.
AcpStatusDisplay acpStatusDisplay(AcpConnectionStatus status) =>
    switch (status) {
      AcpConnectionStatus.idle => const AcpStatusDisplay(
        label: 'idle',
        icon: Icons.circle_outlined,
        tone: AcpStatusTone.neutral,
      ),
      AcpConnectionStatus.connecting => const AcpStatusDisplay(
        label: 'connecting',
        icon: Icons.sync,
        tone: AcpStatusTone.warning,
      ),
      AcpConnectionStatus.initializing => const AcpStatusDisplay(
        label: 'initializing',
        icon: Icons.sync,
        tone: AcpStatusTone.warning,
      ),
      AcpConnectionStatus.authenticationRequired => const AcpStatusDisplay(
        label: 'auth required',
        icon: Icons.lock_outline,
        tone: AcpStatusTone.warning,
      ),
      AcpConnectionStatus.ready => const AcpStatusDisplay(
        label: 'ready',
        icon: Icons.check_circle_outline,
        tone: AcpStatusTone.active,
        isReady: true,
      ),
      AcpConnectionStatus.reconnecting => const AcpStatusDisplay(
        label: 'reconnecting',
        icon: Icons.sync_problem,
        tone: AcpStatusTone.warning,
      ),
      AcpConnectionStatus.detached => const AcpStatusDisplay(
        label: 'detached',
        icon: Icons.pause_circle_outline,
        tone: AcpStatusTone.neutral,
      ),
      AcpConnectionStatus.bridgeExpired => const AcpStatusDisplay(
        label: 'expired',
        icon: Icons.error_outline,
        tone: AcpStatusTone.error,
      ),
      AcpConnectionStatus.providerExited => const AcpStatusDisplay(
        label: 'exited',
        icon: Icons.error_outline,
        tone: AcpStatusTone.error,
      ),
      AcpConnectionStatus.failed => const AcpStatusDisplay(
        label: 'failed',
        icon: Icons.error_outline,
        tone: AcpStatusTone.error,
      ),
      AcpConnectionStatus.closed => const AcpStatusDisplay(
        label: 'closed',
        icon: Icons.remove_circle_outline,
        tone: AcpStatusTone.neutral,
      ),
    };

/// Resolves connection, prompt-turn, permission, and plan state into one
/// terminal-like activity descriptor. User decisions take priority over active
/// work so a background native session cannot silently wait for attention.
AcpStatusDisplay acpSessionActivityDisplay(AcpSessionState session) =>
    session.remoteWriter != null
    ? _readOnlyStatusDisplay
    : acpActivitySnapshotDisplay(AcpActivitySnapshot.fromSession(session));

const _readOnlyStatusDisplay = AcpStatusDisplay(
  label: 'read-only',
  icon: Icons.devices_other,
  tone: AcpStatusTone.neutral,
);

/// Resolves a coarse activity snapshot without reading transcript content.
AcpStatusDisplay acpActivitySnapshotDisplay(AcpActivitySnapshot snapshot) {
  if (snapshot.status != AcpConnectionStatus.ready) {
    return snapshot.restoringSession
        ? acpResumingDisplay
        : acpStatusDisplay(snapshot.status);
  }
  if (snapshot.needsInput) {
    return const AcpStatusDisplay(
      label: 'waiting for input',
      icon: Icons.pending_actions,
      tone: AcpStatusTone.error,
      needsInput: true,
    );
  }

  switch (snapshot.promptStatus) {
    case AcpPromptStatus.idle when !snapshot.activeWork:
      if (snapshot.swarmCount > 0) {
        return AcpStatusDisplay(
          label: snapshot.swarmCount == 1
              ? 'swarm'
              : 'swarm · ${snapshot.swarmCount}',
          icon: Icons.hub_outlined,
          tone: AcpStatusTone.active,
          isReady: true,
        );
      }
      if (snapshot.watchingCount > 0) {
        return const AcpStatusDisplay(
          label: 'watching',
          icon: Icons.visibility_outlined,
          tone: AcpStatusTone.active,
          isReady: true,
        );
      }
      if (snapshot.scheduledCount > 0) {
        return const AcpStatusDisplay(
          label: 'scheduled',
          icon: Icons.schedule_outlined,
          tone: AcpStatusTone.active,
          isReady: true,
        );
      }
      return acpStatusDisplay(AcpConnectionStatus.ready);
    case AcpPromptStatus.sending:
      return const AcpStatusDisplay(
        label: 'sending',
        icon: Icons.arrow_upward_rounded,
        tone: AcpStatusTone.active,
        indeterminate: true,
      );
    // A streaming turn, or one that ended while its subagents still work.
    case AcpPromptStatus.idle || AcpPromptStatus.streaming:
      final progress = snapshot.planItemCount == 0
          ? null
          : snapshot.completedPlanItemCount / snapshot.planItemCount;
      return AcpStatusDisplay(
        label: 'working',
        icon: Icons.auto_awesome,
        tone: AcpStatusTone.active,
        progressFraction: progress,
        indeterminate: progress == null,
      );
    case AcpPromptStatus.cancelling:
      return const AcpStatusDisplay(
        label: 'cancelling',
        icon: Icons.stop_circle_outlined,
        tone: AcpStatusTone.warning,
        indeterminate: true,
      );
  }
}

/// Maps a native session onto the same compact waiting/running vocabulary used
/// by terminal mux windows.
AcpStatusDisplay acpSessionMuxStatusDisplay(AcpSessionState session) =>
    _muxStatusSnapshotDisplay(AcpActivitySnapshot.fromSession(session));

/// Resolves mux waiting/running status from a coarse activity snapshot.
AcpStatusDisplay _muxStatusSnapshotDisplay(AcpActivitySnapshot snapshot) {
  if (snapshot.status != AcpConnectionStatus.ready) {
    return acpActivitySnapshotDisplay(snapshot);
  }
  // Reserve waiting for an actionable request. A ready agent with no work
  // has the same neutral idle state as on Connections.
  if (snapshot.needsInput) {
    return const AcpStatusDisplay(
      label: 'waiting',
      icon: Icons.pending_actions,
      tone: AcpStatusTone.error,
      needsInput: true,
    );
  }
  return switch (snapshot.promptStatus) {
    AcpPromptStatus.idle when !snapshot.activeWork => const AcpStatusDisplay(
      label: 'idle',
      icon: Icons.circle_outlined,
      tone: AcpStatusTone.neutral,
      isReady: true,
    ),
    AcpPromptStatus.idle ||
    AcpPromptStatus.sending ||
    AcpPromptStatus.streaming ||
    AcpPromptStatus.cancelling => const AcpStatusDisplay(
      label: 'running',
      icon: Icons.play_arrow,
      tone: AcpStatusTone.active,
    ),
  };
}

/// Projects native agent activity onto the same progress model used by
/// MonkeyMux terminal windows and the terminal title bar.
TerminalProgress? acpActivityTerminalProgress(AcpStatusDisplay activity) {
  final fraction = activity.progressFraction;
  if (fraction != null) {
    return TerminalProgress(
      state: TerminalProgressState.normal,
      percentage: (fraction.clamp(0, 1) * 100).round(),
    );
  }
  return activity.indeterminate
      ? const TerminalProgress(state: TerminalProgressState.indeterminate)
      : null;
}

/// Only the workspace's server windows establish ownership of a project chat.
/// Host-wide chat state also includes sibling projects, even in the same
/// directory. Keep forks on a matching bridge, but never synthesize a row
/// from a different workspace's chat.
List<AcpSessionState> acpSessionsInWorkspace(
  List<AcpSessionState> sessions,
  List<TmuxWindow> windows,
) {
  if (sessions.isEmpty || windows.isEmpty) return const [];
  final bridges = {
    for (final window in windows)
      if (window.isNativeAcp)
        (window.nativeAcpBridgeId, window.nativeAcpProviderId),
  };
  return [
    for (final session in sessions)
      if (bridges.contains((session.key.bridgeId, session.key.providerId)))
        session,
  ];
}

/// Selects the conversation for each remote window. A locally selected fork
/// keeps ownership of its row even when a sibling updates more recently.
Map<(String, String), AcpSessionState> acpWindowSessionsByBridge(
  List<AcpSessionState> sessions, {
  AcpSessionKey? selectedChat,
  List<TmuxWindow> windows = const [],
}) {
  // A failed local transport stays visible only for its server conversation.
  // It must not displace a live sibling on the same bridge.
  Map<(String, String), String?>? serverSessions;
  final byBridge = <(String, String), AcpSessionState>{};
  for (final session in sessions) {
    final bridge = (session.key.bridgeId, session.key.providerId);
    if (!session.isOpenMuxWindow) {
      if (!session.isMuxWindowCandidate) continue;
      serverSessions ??= {
        for (final window in windows)
          if (window.isNativeAcp)
            (window.nativeAcpBridgeId!, window.nativeAcpProviderId!):
                window.nativeAcpSessionId,
      };
      if (!serverSessions.containsKey(bridge)) continue;
      final id = serverSessions[bridge];
      if (id != null && id != session.key.acpSessionId) continue;
      byBridge.putIfAbsent(bridge, () => session);
      continue;
    }
    final current = byBridge[bridge];
    if (current == null ||
        !current.isOpenMuxWindow ||
        current.key != selectedChat) {
      byBridge[bridge] = session;
    }
  }
  return byBridge;
}

/// Gives duplicate window titles the shortest directory suffix that
/// distinguishes their projects. Compute this once for the visible group.
/// A Windows remote may use backslashes even on a Unix client.
Map<AcpSessionKey, String> acpWindowFolderLabels(
  Iterable<(AcpSessionState, String?)> windows,
) {
  final groups = <String, Map<AcpSessionKey, String>>{};
  for (final (session, windowTitle) in windows) {
    final name = acpSessionDisplayTitle(session, windowTitle: windowTitle);
    if (session.cwd.isEmpty) continue;
    (groups[name] ??= {})[session.key] = session.cwd;
  }

  final labels = <AcpSessionKey, String>{};
  for (final group in groups.values) {
    if (group.length < 2) continue;
    group.updateAll((_, path) {
      // Backslashes are legal filename characters in absolute POSIX paths.
      final separated = path.startsWith('/')
          ? path
          : path.replaceAll(r'\', '/');
      final normalized = separated.replaceFirst(RegExp(r'/+$'), '');
      return normalized.isEmpty ? '/' : normalized;
    });
    final paths = group.values.toSet();
    if (paths.length < 2) continue;

    // Count each path once, even when several windows share it.
    final counts = <String, int>{};
    for (final path in paths) {
      for (final part in _folderSuffixes(path)) {
        counts[part] = (counts[part] ?? 0) + 1;
      }
    }
    for (final entry in group.entries) {
      labels[entry.key] = _folderSuffixes(entry.value)
          .firstWhere((part) => counts[part] == 1, orElse: () => entry.value);
    }
  }
  return labels;
}

Iterable<String> _folderSuffixes(String path) sync* {
  if (path == '/') {
    yield path;
    return;
  }
  var start = path.length;
  while (start > 0) {
    start = path.lastIndexOf('/', start - 1);
    yield path.substring(start + 1);
  }
}

/// Returns a compact, content-safe working-directory summary.

///
/// Home is shown as `~`; other paths keep their final segment prefixed with a
/// leading `…/` when they are nested, so a long absolute path never dominates a
/// row. The full path is never logged; it is display-only.
String acpCwdSummary(String? cwd) {
  final trimmed = cwd?.trim() ?? '';
  if (trimmed.isEmpty || trimmed == '~' || trimmed == '~/') {
    return '~';
  }
  // Backslashes are legal filename characters in absolute POSIX paths.
  final separated = trimmed.startsWith('/')
      ? trimmed
      : trimmed.replaceAll(r'\', '/');
  final normalized = separated.endsWith('/') && separated.length > 1
      ? separated.substring(0, separated.length - 1)
      : separated;
  final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) {
    return normalized;
  }
  final last = segments.last;
  return segments.length > 1
      ? '…/$last'
      : (normalized.startsWith('/') ? '/$last' : last);
}

/// Formats a coarse, human-friendly "time ago" label from [instant] to [now].
String acpRelativeTime(DateTime instant, {DateTime? now}) {
  final reference = now ?? DateTime.now();
  var delta = reference.difference(instant);
  if (delta.isNegative) {
    delta = Duration.zero;
  }
  if (delta.inMinutes < 1) {
    return 'just now';
  }
  if (delta.inMinutes < 60) {
    return '${delta.inMinutes}m ago';
  }
  if (delta.inHours < 24) {
    return '${delta.inHours}h ago';
  }
  return '${delta.inDays}d ago';
}

/// A short one-line title for a session, preferring the agent-reported title,
/// then [windowTitle], and otherwise the provider label.
///
/// [windowTitle] is the session label of the MonkeyMux window hosting the
/// session. Pi reports a title over ACP only after `/name`, so MonkeyMux reads
/// the label Pi's session picker shows from the session file instead.
String acpSessionDisplayTitle(AcpSessionState session, {String? windowTitle}) {
  for (final candidate in [session.title, windowTitle]) {
    final title = candidate?.trim();
    if (title != null && title.isNotEmpty) {
      return title;
    }
  }
  return session.providerLabel;
}
