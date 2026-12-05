import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_live_tool_ticker.dart';
import 'acp_subagent_controls.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;
import 'cursor_block.dart';

/// Opens a child conversation and previews its current tool activity.
class AcpSubagentRow extends StatelessWidget {
  /// Creates a summary for the latest snapshot of [agent].
  const AcpSubagentRow({
    required this.agent,
    required this.onTap,
    this.surface,
    this.taskProgress,
    super.key,
  });

  /// Child conversation to identify.
  final AcpSubagentTranscriptEntry agent;

  /// Opens the child window.
  final VoidCallback? onTap;

  /// The fill the row sits on, which its status colors are made legible
  /// against. The page's when null.
  final Color? surface;

  /// Optional task progress counter `(done, total)` from the child session's
  /// latest checklist plan.
  final ({int done, int total})? taskProgress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final activity = agent.toolActivity;
    final row = _summary(context, theme, colors, activity);
    // Stop sits outside the summary's merged semantics so screen readers
    // reach it as its own button.
    final child = agent.sessionId;
    final owner = agent.owner;
    final onStop = AcpSubagentActions.maybeOf(context)?.onStop;
    if (child == null || onStop == null || owner is! AcpStatusEntry) {
      return row;
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: row),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Center(
            child: AcpSubagentStopButton(
              name: agent.title,
              stop: owner.stop,
              onStop: () => onStop(child),
            ),
          ),
        ),
      ],
    );
  }

  Widget _summary(
    BuildContext context,
    ThemeData theme,
    ColorScheme colors,
    AcpSubagentToolActivity? activity,
  ) {
    final description = agent.description;
    final lowerStatus = agent.statusLabel.trim().toLowerCase();
    final isRunning =
        (activity?.running ?? false) ||
        lowerStatus == 'running' ||
        lowerStatus == 'working';
    final isFailed = lowerStatus == 'failed' || lowerStatus == 'error';
    final isCompleted = lowerStatus == 'completed' || lowerStatus == 'done';
    final background = surface ?? colors.surface;
    final statusColor = isRunning
        ? legibleColor(colors.primary, background: background)
        : isFailed
        ? legibleColor(colors.error, background: background)
        : colors.onSurfaceVariant;
    final leading = isRunning
        ? CursorBlock(color: statusColor, size: 10)
        : Icon(
            isFailed
                ? Icons.error_outline
                : isCompleted
                ? Icons.check_circle_outline
                : Icons.account_tree_outlined,
            size: AcpCardMetrics.leadingExtent,
            color: statusColor,
          );
    final progress = taskProgress;
    final statusDisplay = progress == null
        ? agent.statusLabel
        : '${agent.statusLabel} · ${progress.done}/${progress.total}';
    return Semantics(
      button: true,
      label: [
        'Subagent',
        agent.title,
        ?description,
        agent.statusLabel,
        if (progress != null)
          '${progress.done} of ${progress.total} tasks complete',
        if (activity != null) activity.call.reason ?? activity.call.title,
        if (activity != null && activity.additionalCount > 0)
          '${activity.additionalCount} more',
      ].join(', '),
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                // The transcript cards' columns, in the thread and in the
                // activity bar alike.
                padding: const EdgeInsets.symmetric(
                  horizontal: AcpCardMetrics.inset,
                  vertical: 8,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) => Row(
                    children: [
                      AcpCardLeading(child: leading),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              agent.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelLarge,
                            ),
                            if (description != null)
                              Text(
                                description,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: FluttyTheme.spacingSm),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth * .42,
                        ),
                        child: Text(
                          statusDisplay,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AcpChatTypography.monoStyleOf(context)
                              .copyWith(
                                fontSize: 12,
                                fontWeight: isRunning || isFailed
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: statusColor,
                              ),
                        ),
                      ),
                      const SizedBox(width: FluttyTheme.spacingXs),
                      Icon(
                        Icons.chevron_right,
                        size: AcpCardMetrics.disclosureSize,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            AcpDebouncedLiveToolTicker(
              active: activity?.call,
              additionalActiveCount: activity?.additionalCount ?? 0,
              isRunning: activity?.running ?? false,
              holdWhenIdle: isRunning,
              // Indented under the title: the ticker's icon starts at the
              // title's text column.
              padding: const EdgeInsets.only(
                left: AcpCardMetrics.textIndent,
                right: AcpCardMetrics.inset,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
