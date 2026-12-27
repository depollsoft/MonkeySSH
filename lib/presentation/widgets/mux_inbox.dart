import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/connection_attention.dart';
import '../../domain/models/monkeymux_acp_bridge.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/models/terminal_progress.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/settings_service.dart';
import 'acp_session_presentation.dart';
import 'attention_presentation.dart';
import 'mux_window_status_badge.dart';

bool _needsAttention(
  TmuxWindow? window,
  AcpSessionState? session,
  AttentionReason? reason,
) {
  // A retained bell or notification can outrank a later progress warning
  // in the badge. Keep that window visible even after a completion report.
  final progress = window?.activityProgress?.state;
  if (window?.programStatus?.state == TerminalProgramState.error ||
      progress == TerminalProgressState.error ||
      progress == TerminalProgressState.pausedOrWarning) {
    return true;
  }
  final attention =
      reason ?? (window == null ? null : terminalWindowAttentionReason(window));
  // A final terminal bell or completion notification often follows the
  // agent's last tool call. It doesn't reverse an explicit settlement.
  final completion =
      window?.taskStatus == MuxTaskStatus.settled &&
      (attention == AttentionReason.alert ||
          attention == AttentionReason.notification);
  if (attention != null &&
      attention != AttentionReason.lowQuota &&
      !completion) {
    return true;
  }
  return session != null &&
      (acpSessionWaitingReason(session) != null ||
          session.status == AcpConnectionStatus.failed ||
          session.status == AcpConnectionStatus.providerExited ||
          session.error != null);
}

/// Partitions a list for display without changing server order, numbering,
/// pinning, keyboard shortcuts or which sessions are already open.
class MuxInbox<T> {
  /// Only Inbox view groups working and settled conversations.
  MuxInbox({required this.enabled});

  /// Whether to fold unattended work.
  final bool enabled;
  final _working = <T>[];
  final _settled = <({T item, int time})>[];

  /// Returns true if [item] stays in the main list. A running turn alone
  /// never settles a task. A terminal redraw alone never counts as work.
  bool keep(
    T item, {
    required bool selected,
    TmuxWindow? window,
    AcpSessionState? session,
    MonkeyMuxAcpBridgeMetadata? bridge,
    AttentionReason? reason,
  }) {
    if (!enabled) return true;
    final report = window?.taskStatus;
    if (report == MuxTaskStatus.needsInput ||
        _needsAttention(window, session, reason)) {
      return true;
    }
    if (report == MuxTaskStatus.settled) {
      _settled.add((item: item, time: window!.settledAtEpochSeconds ?? 0));
      return false;
    }
    if (selected) return true;
    final state = window?.reportedStatus?.state;
    if (state == TerminalProgramState.done) return true;
    final turn = nativeTurnState(session: session, bridge: bridge);
    final working =
        turn == NativeTurnState.running ||
        (session != null &&
            session.isLive &&
            session.backgroundWork.watches.isNotEmpty) ||
        state == TerminalProgramState.working ||
        (window != null &&
            terminalProgressIsRunning(window.activityProgress)) ||
        report == MuxTaskStatus.watching ||
        (report == MuxTaskStatus.inProgress &&
            turn != NativeTurnState.idle &&
            state != TerminalProgramState.idle);
    if (!working) return true;
    _working.add(item);
    return false;
  }

  /// Number of windows folded out of the compact rail.
  int get foldedCount => _working.length + _settled.length;

  /// Builds only the disclosures until their contents are requested.
  List<Widget> sections(Widget Function(T item) row) {
    _settled.sort((a, b) => b.time.compareTo(a.time));
    return [
      if (_working.isNotEmpty)
        _InboxSection(
          key: const ValueKey('mux-working'),
          label: 'Working',
          icon: Icons.timelapse,
          count: _working.length,
          rows: () => _working.map(row),
        ),
      if (_settled.isNotEmpty)
        _InboxSection(
          key: const ValueKey('mux-settled'),
          label: 'Settled',
          icon: Icons.done_all,
          count: _settled.length,
          rows: () => _settled.map((entry) => row(entry.item)),
        ),
    ];
  }
}

/// Device preference shared by the sidebar, switcher and home window lists.
class MuxInboxButton extends ConsumerWidget {
  /// Creates the window list view toggle.
  const MuxInboxButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(muxInboxViewProvider);
    return IconButton(
      tooltip: 'Inbox view',
      isSelected: enabled,
      icon: const Icon(Icons.inbox_outlined, size: 20),
      selectedIcon: Icon(
        Icons.inbox,
        size: 20,
        color: Theme.of(context).colorScheme.primary,
      ),
      onPressed: () => unawaited(
        ref.read(muxInboxViewProvider.notifier).setEnabled(enabled: !enabled),
      ),
    );
  }
}

class _InboxSection extends StatefulWidget {
  const _InboxSection({
    required this.label,
    required this.count,
    required this.icon,
    required this.rows,
    super.key,
  });
  final String label;
  final int count;
  final IconData icon;
  final Iterable<Widget> Function() rows;

  @override
  State<_InboxSection> createState() => _InboxSectionState();
}

class _InboxSectionState extends State<_InboxSection> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Divider(height: 1),
        MergeSemantics(
          child: Semantics(
            button: true,
            expanded: _expanded,
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 4),
                  child: Row(
                    children: [
                      Icon(widget.icon, size: 18, color: color),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          widget.label,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: color,
                          ),
                        ),
                      ),
                      Text(
                        widget.count.toString(),
                        style: FluttyTheme.monoStyle.copyWith(color: color),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _expanded ? Icons.expand_less : Icons.expand_more,
                        size: 20,
                        color: color,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_expanded) ...widget.rows(),
      ],
    );
  }
}

/// Keep immediate requests and errors in the existing live status slot.
Widget? muxTaskBadge(
  BuildContext context,
  TmuxWindow? window,
  AcpSessionState? session, {
  AttentionReason? reason,
}) {
  final report = window?.taskStatus;
  if (report == null || _needsAttention(window, session, reason)) return null;
  if (report == MuxTaskStatus.inProgress &&
      (window?.reportedStatus?.state == TerminalProgramState.done ||
          window?.reportedStatus?.state == TerminalProgramState.idle ||
          nativeTurnState(session: session) == NativeTurnState.idle)) {
    return null;
  }
  final (label, icon, tone) = switch (report) {
    MuxTaskStatus.inProgress => (
      'in progress',
      Icons.timelapse,
      AcpStatusTone.active,
    ),
    MuxTaskStatus.watching => (
      'watching',
      Icons.visibility_outlined,
      AcpStatusTone.neutral,
    ),
    MuxTaskStatus.needsInput => (
      'needs input',
      Icons.chat_bubble_outline,
      AcpStatusTone.warning,
    ),
    MuxTaskStatus.settled => ('settled', Icons.done_all, AcpStatusTone.neutral),
  };
  final (foreground, background) = attentionToneColors(
    Theme.of(context).colorScheme,
    tone,
  );
  return MuxWindowStatusBadge(
    label: label,
    icon: icon,
    semanticsLabel: 'Task $label',
    foregroundColor: foreground,
    backgroundColor: background,
  );
}
