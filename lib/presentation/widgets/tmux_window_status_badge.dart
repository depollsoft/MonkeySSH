import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/models/connection_attention.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/models/tmux_state.dart';
import 'connection_window_status.dart';
import 'mux_window_status_badge.dart';

/// Compact status badge for a tmux window.
class TmuxWindowStatusBadge extends StatefulWidget {
  /// Creates a new [TmuxWindowStatusBadge].
  const TmuxWindowStatusBadge({
    required this.window,
    this.inferUnsampledShell = false,
    super.key,
  });

  /// In a window list, use Connections' quiet label until output is observed.
  final bool inferUnsampledShell;

  /// The tmux window whose status is being displayed.
  final TmuxWindow window;

  @override
  State<TmuxWindowStatusBadge> createState() => _TmuxWindowStatusBadgeState();

  static _TmuxWindowStatusVisual _statusVisual(
    ThemeData theme,
    TmuxWindow window,
  ) {
    if (window.reportedStatus case final status?) {
      return _programStatusVisual(theme.colorScheme, status);
    }
    if (window.hasAlert) {
      return _TmuxWindowStatusVisual(
        icon: Icons.notifications_active,
        foregroundColor: theme.colorScheme.onErrorContainer,
        backgroundColor: theme.colorScheme.errorContainer,
      );
    }
    // The program reports its own status and currently reports none, so
    // nothing is guessed from output timing.
    if (window.programStatusReporter) {
      return _TmuxWindowStatusVisual(
        icon: Icons.more_horiz,
        foregroundColor: theme.colorScheme.onSurfaceVariant,
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
      );
    }
    if (window.isIdle) {
      return _TmuxWindowStatusVisual(
        icon: Icons.hourglass_bottom,
        foregroundColor: theme.colorScheme.onTertiaryContainer,
        backgroundColor: theme.colorScheme.tertiaryContainer,
      );
    }
    return _TmuxWindowStatusVisual(
      icon: Icons.play_arrow,
      foregroundColor: theme.colorScheme.onPrimaryContainer,
      backgroundColor: theme.colorScheme.primaryContainer,
    );
  }

  /// Matches the rest of the mux list: red when the user must act now, yellow
  /// when the program waits for its next instruction, teal while it works.
  static _TmuxWindowStatusVisual _programStatusVisual(
    ColorScheme scheme,
    TerminalProgramStatus status,
  ) => switch (status.state) {
    TerminalProgramState.working => _TmuxWindowStatusVisual(
      icon: Icons.play_arrow,
      foregroundColor: scheme.onPrimaryContainer,
      backgroundColor: scheme.primaryContainer,
    ),
    TerminalProgramState.blocked => _TmuxWindowStatusVisual(
      icon: switch (status.kind) {
        TerminalProgramBlockedKind.permission => Icons.pending_actions,
        TerminalProgramBlockedKind.question => Icons.help_outline,
        TerminalProgramBlockedKind.auth => Icons.key,
        null => Icons.front_hand_outlined,
      },
      foregroundColor: scheme.onErrorContainer,
      backgroundColor: scheme.errorContainer,
    ),
    TerminalProgramState.done => _TmuxWindowStatusVisual(
      icon: Icons.check_circle_outline,
      foregroundColor: scheme.onTertiaryContainer,
      backgroundColor: scheme.tertiaryContainer,
    ),
    TerminalProgramState.error => _TmuxWindowStatusVisual(
      icon: Icons.error_outline,
      foregroundColor: scheme.onErrorContainer,
      backgroundColor: scheme.errorContainer,
    ),
    TerminalProgramState.idle => _TmuxWindowStatusVisual(
      icon: Icons.hourglass_bottom,
      foregroundColor: scheme.onTertiaryContainer,
      backgroundColor: scheme.tertiaryContainer,
    ),
  };
}

class _TmuxWindowStatusBadgeState extends State<TmuxWindowStatusBadge> {
  Timer? _idleRefreshTimer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateIdleRefreshTimer();
  }

  @override
  void didUpdateWidget(covariant TmuxWindowStatusBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.window == widget.window) return;
    _updateIdleRefreshTimer();
  }

  @override
  void dispose() {
    _idleRefreshTimer?.cancel();
    super.dispose();
  }

  // The status changes once, when the window has been quiet for long enough,
  // so one timer for that moment replaces checking every second.
  void _updateIdleRefreshTimer() {
    _idleRefreshTimer?.cancel();
    _idleRefreshTimer = null;
    final untilIdle = widget.window.timeUntilLocallyIdle;
    if (_usesInferredActivity ||
        untilIdle == null ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    _idleRefreshTimer = Timer(untilIdle, () {
      if (!mounted) return;
      setState(() {});
      _updateIdleRefreshTimer();
    });
  }

  // A shell with no program report has no way of asking for user input.
  // Match Connections' quiet/active vocabulary and its age refresh timer.
  bool get _usesInferredActivity {
    final window = widget.window;
    return !window.hasAlert &&
        !terminalWindowReportsOwnStatus(window) &&
        window.displayAgentTool == null &&
        (window.idleSeconds != null || widget.inferUnsampledShell) &&
        !terminalProgressIsRunning(window.activityProgress);
  }

  @override
  Widget build(BuildContext context) {
    final window = widget.window;
    if (_usesInferredActivity) {
      return ConnectionWindowStatusChip(
        entry: ConnectionWindowEntry(
          index: window.index,
          window: window,
          sortKey: AttentionSortKey(index: window.index),
        ),
      );
    }
    final visual = TmuxWindowStatusBadge._statusVisual(
      Theme.of(context),
      window,
    );

    final reportedStatus = window.reportedStatus;
    return MuxWindowStatusBadge(
      semanticsLabel: reportedStatus != null
          ? 'terminal window ${reportedStatus.semanticsLabel}'
          : window.programStatusReporter && !window.hasAlert
          ? 'terminal window has not reported a status'
          : 'terminal window ${window.statusLabel}',
      label: widget.window.statusLabel,
      icon: visual.icon,
      foregroundColor: visual.foregroundColor,
      backgroundColor: visual.backgroundColor,
    );
  }
}

class _TmuxWindowStatusVisual {
  const _TmuxWindowStatusVisual({
    required this.icon,
    required this.foregroundColor,
    required this.backgroundColor,
  });

  final IconData icon;
  final Color foregroundColor;
  final Color backgroundColor;
}
