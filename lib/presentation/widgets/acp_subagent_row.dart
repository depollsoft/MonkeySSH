import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_subagent_presentation.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_live_tool_ticker.dart';
import 'acp_subagent_controls.dart';
import 'acp_tool_chrome.dart'
    show AcpCardLeading, AcpCardMetrics, acpLineHeight;
import 'agent_tool_icon.dart';
import 'cursor_block.dart';

/// Text scale threshold above which status labels move under the title so
/// narrow rows keep room for readable titles and Stop controls.
const double kAcpStackStatusTextScaleThreshold = 1.2;

/// Optical width and height of the leading glyph drawn by [AcpSubagentRow]
/// for [agent], used to size tree connectors flush to the mark's real edge.
Size acpSubagentLeadingVisualSize(
  AcpSubagentTranscriptEntry agent, {
  bool compact = false,
}) {
  final lowerStatus = agent.statusLabel.trim().toLowerCase();
  final isNeedsInput = lowerStatus == 'needs input';
  final isRunning =
      !isNeedsInput &&
      ((agent.toolActivity?.running ?? false) ||
          lowerStatus == 'running' ||
          lowerStatus == 'working');
  if (isRunning) {
    final size = compact ? 9.0 : 10.0;
    return Size(size * 0.5, size * 0.92);
  }
  final iconBox = compact ? 14.0 : AcpCardMetrics.leadingExtent;
  if (isNeedsInput) {
    return Size(iconBox * 8.7 / 14, iconBox * 12.2 / 14);
  }
  return Size.square(iconBox * 20 / 24);
}

/// Opens a child conversation and previews its current tool activity.
class AcpSubagentRow extends StatelessWidget {
  /// Creates a summary for the latest snapshot of [agent].
  const AcpSubagentRow({
    required this.agent,
    required this.onTap,
    this.surface,
    this.taskProgress,
    this.showToolActivity = true,
    this.compact = false,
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

  /// Whether to render the inline live tool ticker beneath this row.
  ///
  /// Disabled in the activity panel when the subagent's live subtasks are
  /// rendered directly underneath as nested rows.
  final bool showToolActivity;

  /// Whether to render with tighter nested spacing and title hierarchy.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final activity = showToolActivity ? agent.toolActivity : null;
    final background = surface ?? colors.surface;
    final description = agent.description;
    final lowerStatus = agent.statusLabel.trim().toLowerCase();
    final isNeedsInput = lowerStatus == 'needs input';
    final isRunning =
        !isNeedsInput &&
        ((agent.toolActivity?.running ?? false) ||
            lowerStatus == 'running' ||
            lowerStatus == 'working');
    final isFailed = lowerStatus == 'failed' || lowerStatus == 'error';
    final isCompleted = lowerStatus == 'completed' || lowerStatus == 'done';
    final statusColor = isNeedsInput || isFailed
        ? legibleColor(colors.error, background: background)
        : isRunning
        ? legibleColor(colors.primary, background: background)
        : colors.onSurfaceVariant;
    final leading = isNeedsInput
        ? Icon(
            Icons.front_hand_outlined,
            size: compact ? 14 : AcpCardMetrics.leadingExtent,
            color: statusColor,
          )
        : isRunning
        ? CursorBlock(color: statusColor, size: compact ? 9 : 10)
        : Icon(
            isFailed
                ? Icons.error_outline
                : isCompleted
                ? Icons.check_circle_outline
                : Icons.account_tree_outlined,
            size: compact ? 14 : AcpCardMetrics.leadingExtent,
            color: statusColor,
          );
    final progress = taskProgress;
    final statusDisplay = progress == null
        ? agent.statusLabel
        : '${agent.statusLabel} · ${progress.done}/${progress.total}';
    final titleStyle = compact
        ? theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            color: colors.onSurface,
          )
        : theme.textTheme.labelLarge;
    final stackStatus =
        MediaQuery.textScalerOf(context).scale(1) >=
        kAcpStackStatusTextScaleThreshold;
    final rawDisplayTitle = acpSubagentDisplayTitle(
      agent.title,
      agentLabel: agent.agentLabel,
    );
    final displayTitle = rawDisplayTitle.replaceAll(' · ', '\u00A0· ');
    final runtimeText = acpSubagentRuntimeText(
      agentLabel: agent.agentLabel,
      modelLabel: agent.modelLabel,
    );
    final agentTool = acpSubagentAgentTool(
      providerId: agent.agentProviderId,
      agentLabel: agent.agentLabel,
    );
    final runtimeColor = legibleColor(
      colors.onSurfaceVariant,
      background: background,
    );
    final statusText = Text(
      statusDisplay,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AcpChatTypography.monoStyleOf(context).copyWith(
        fontSize: compact ? 11.5 : 12,
        fontWeight: isRunning || isFailed || isNeedsInput
            ? FontWeight.w600
            : FontWeight.w400,
        color: statusColor,
      ),
    );
    final runtimeStyle = theme.textTheme.bodySmall?.copyWith(
      fontSize: compact ? 11.5 : 12,
      fontWeight: FontWeight.w500,
      color: runtimeColor,
    );
    final titleColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          displayTitle,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: titleStyle,
        ),
        if (runtimeText != null) ...[
          const SizedBox(height: 2),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (agent.agentLabel != null ||
                  agent.agentProviderId != null) ...[
                // Center on the first line even when it wraps or the zoom
                // makes the line shorter than the square mark.
                SizedBox(
                  height: acpLineHeight(context, runtimeStyle),
                  child: OverflowBox(
                    fit: OverflowBoxFit.deferToChild,
                    minHeight: 0,
                    maxHeight: double.infinity,
                    child: AgentToolIcon(
                      tool: agentTool,
                      toolName: agent.agentLabel,
                      size: compact ? 11.5 : 12.5,
                      color: runtimeColor,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Text(
                  runtimeText,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: runtimeStyle,
                ),
              ),
            ],
          ),
        ],
        if (description != null) ...[
          const SizedBox(height: 1),
          Text(
            description,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
        if (stackStatus) ...[const SizedBox(height: 2), statusText],
      ],
    );
    final chevronSlot = SizedBox(
      width: AcpCardMetrics.disclosureSize,
      child: Center(
        child: Icon(
          Icons.chevron_right,
          size: compact ? 16 : AcpCardMetrics.disclosureSize,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
    final semanticsLabel = [
      'Subagent',
      rawDisplayTitle,
      if (agent.agentLabel != null &&
          agent.agentLabel!.trim().toLowerCase() !=
              rawDisplayTitle.trim().toLowerCase())
        agent.agentLabel!,
      ?agent.modelLabel,
      ?description,
      agent.statusLabel,
      if (progress != null)
        '${progress.done} of ${progress.total} tasks complete',
      if (activity != null) activity.call.reason ?? activity.call.title,
      if (activity != null && activity.additionalCount > 0)
        '${activity.additionalCount} more',
    ].join(', ');
    const minRowHeight = 48.0;
    final verticalPad = compact ? 6.0 : 8.0;

    // Stop sits outside the summary's merged semantics so screen readers
    // reach it as its own button, while staying vertically centered with the
    // status and far-right chevron.
    final child = agent.sessionId;
    final owner = agent.owner;
    final onStop = AcpSubagentActions.maybeOf(context)?.onStop;
    final hasStop =
        child != null &&
        onStop != null &&
        owner is AcpStatusEntry &&
        owner.stop != AcpSubagentStop.unavailable;

    final ticker = showToolActivity
        ? AcpDebouncedLiveToolTicker(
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
          )
        : null;

    if (!hasStop) {
      return Semantics(
        button: true,
        label: semanticsLabel,
        excludeSemantics: true,
        onTap: onTap,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: minRowHeight),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: AcpCardMetrics.inset,
                    vertical: verticalPad,
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) => Row(
                      children: [
                        AcpCardLeading(child: leading),
                        const SizedBox(width: AcpCardMetrics.leadingGap),
                        Expanded(child: titleColumn),
                        if (!stackStatus) ...[
                          const SizedBox(width: FluttyTheme.spacingSm),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: constraints.maxWidth * .42,
                            ),
                            child: statusText,
                          ),
                        ],
                        const SizedBox(width: FluttyTheme.spacingXs),
                        chevronSlot,
                      ],
                    ),
                  ),
                ),
              ),
              ?ticker,
            ],
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: semanticsLabel,
                excludeSemantics: true,
                onTap: onTap,
                child: InkWell(
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: minRowHeight),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        AcpCardMetrics.inset,
                        verticalPad,
                        4,
                        verticalPad,
                      ),
                      child: LayoutBuilder(
                        builder: (context, constraints) => Row(
                          children: [
                            AcpCardLeading(child: leading),
                            const SizedBox(width: AcpCardMetrics.leadingGap),
                            Expanded(child: titleColumn),
                            if (!stackStatus) ...[
                              const SizedBox(width: FluttyTheme.spacingSm),
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: constraints.maxWidth * .42,
                                ),
                                child: statusText,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            AcpSubagentStopButton(
              name: agent.title,
              stop: owner.stop,
              surface: background,
              onStop: () => onStop(child),
            ),
            ExcludeSemantics(
              child: InkWell(
                onTap: onTap,
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: minRowHeight),
                  child: Padding(
                    padding: const EdgeInsets.only(right: AcpCardMetrics.inset),
                    child: Center(child: chevronSlot),
                  ),
                ),
              ),
            ),
          ],
        ),
        if (ticker != null)
          InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            child: ticker,
          ),
      ],
    );
  }
}
