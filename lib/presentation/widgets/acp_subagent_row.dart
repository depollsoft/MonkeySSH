import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_live_tool_ticker.dart';
import 'acp_subagent_controls.dart';

/// Opens a child conversation and previews its current tool activity.
class AcpSubagentRow extends StatelessWidget {
  /// Creates a summary for the latest snapshot of [agent].
  const AcpSubagentRow({required this.agent, required this.onTap, super.key});

  /// Child conversation to identify.
  final AcpSubagentTranscriptEntry agent;

  /// Opens the child window.
  final VoidCallback? onTap;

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
  ) => Semantics(
    button: true,
    label: [
      'Subagent',
      agent.title,
      agent.statusLabel,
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
              padding: const EdgeInsets.symmetric(
                horizontal: FluttyTheme.spacingSm,
              ),
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  children: [
                    Icon(
                      Icons.account_tree_outlined,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: FluttyTheme.spacingSm),
                    Expanded(
                      child: Text(
                        agent.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge,
                      ),
                    ),
                    const SizedBox(width: FluttyTheme.spacingSm),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth * .42,
                      ),
                      child: Text(
                        agent.statusLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AcpChatTypography.monoStyleOf(context).copyWith(
                          fontSize: 12,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.chevron_right,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (activity != null)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: FluttyTheme.spacingSm,
              ),
              child: AcpLiveToolTicker(
                active: activity.call,
                additionalActiveCount: activity.additionalCount,
                isRunning: activity.running,
              ),
            ),
        ],
      ),
    ),
  );
}
