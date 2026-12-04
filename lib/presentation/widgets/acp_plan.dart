import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_markdown.dart';

/// Presentation helpers for [AcpPlanItemStatus].
extension AcpPlanItemStatusPresentation on AcpPlanItemStatus {
  /// Icon representing the item status.
  IconData get icon => switch (this) {
    AcpPlanItemStatus.pending => Icons.radio_button_unchecked,
    AcpPlanItemStatus.inProgress => Icons.adjust,
    AcpPlanItemStatus.completed => Icons.check_circle,
  };
}

/// Renders an ACP plan as a compact progress surface: a header with a
/// completion count and progress bar, followed by status-tagged items.
///
/// Status is conveyed with an icon and text, never colour alone.
class AcpPlanView extends StatelessWidget {
  /// Creates a plan view.
  const AcpPlanView({
    required this.plan,
    this.markdownSegment,
    this.first = true,
    this.last = true,
    this.onTapLink,
    this.onOpenLocation,
    super.key,
  });

  /// The Markdown for this virtual segment of a long plan.
  final String? markdownSegment;

  /// Whether this segment owns the plan heading.
  final bool first;

  /// Whether this segment owns the plan file action.
  final bool last;

  /// Opens links in the plan using the chat navigation policy.
  final MarkdownTapLinkCallback? onTapLink;

  /// Opens the plan file on the session host.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// The plan to render.
  final AcpPlan plan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final total = plan.totalCount;
    final completed = plan.completedCount;

    return Semantics(
      container: true,
      label: plan.markdown == null
          ? 'Plan, $completed of $total complete'
          : 'Plan',
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.vertical(
            top: first
                ? const Radius.circular(FluttyTheme.radiusSm)
                : Radius.zero,
            bottom: last
                ? const Radius.circular(FluttyTheme.radiusSm)
                : Radius.zero,
          ),
          border: Border(
            left: BorderSide(color: scheme.outline),
            right: BorderSide(color: scheme.outline),
            top: first ? BorderSide(color: scheme.outline) : BorderSide.none,
            bottom: last ? BorderSide(color: scheme.outline) : BorderSide.none,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingSm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (first)
                Row(
                  children: [
                    Icon(
                      Icons.checklist_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: FluttyTheme.spacingSm),
                    Expanded(
                      child: Text(
                        'Plan',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (plan.markdown == null)
                      Text(
                        '$completed/$total',
                        style: AcpChatTypography.monoStyleOf(context).copyWith(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              if (total > 0) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: plan.progress,
                    minHeight: 4,
                    backgroundColor: scheme.outlineVariant,
                    valueColor: AlwaysStoppedAnimation<Color>(scheme.primary),
                  ),
                ),
              ],
              if (first) const SizedBox(height: FluttyTheme.spacingSm),
              if (markdownSegment ?? plan.markdown case final markdown?)
                AcpMarkdown(data: markdown, onTapLink: onTapLink),
              if (plan.path case final path?
                  when last && onOpenLocation != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () =>
                        onOpenLocation!(AcpToolLocation(path: path)),
                    icon: const Icon(Icons.description_outlined, size: 16),
                    label: const Text('Open plan file'),
                  ),
                ),
              for (final item in plan.items) _PlanItemRow(item: item),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlanItemRow extends StatelessWidget {
  const _PlanItemRow({required this.item});

  final AcpPlanItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final completed = item.status == AcpPlanItemStatus.completed;
    final inProgress = item.status == AcpPlanItemStatus.inProgress;
    final statusWord = completed
        ? 'Completed'
        : inProgress
        ? 'In progress'
        : 'Pending';
    final iconColor = completed || inProgress
        ? scheme.primary
        : scheme.onSurfaceVariant;
    return Semantics(
      container: true,
      label: '$statusWord, ${item.title}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(item.status.icon, size: 15, color: iconColor),
            ),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                item.title,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: completed ? scheme.onSurfaceVariant : scheme.onSurface,
                  decoration: completed
                      ? TextDecoration.lineThrough
                      : TextDecoration.none,
                  fontWeight: inProgress ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
