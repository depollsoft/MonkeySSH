import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_code_block.dart';
import 'acp_markdown.dart';

/// Presentation helpers for [AcpPlanItemStatus].
extension AcpPlanItemStatusPresentation on AcpPlanItemStatus {
  /// Icon representing the item status.
  IconData get icon => switch (this) {
    AcpPlanItemStatus.pending => Icons.radio_button_unchecked,
    AcpPlanItemStatus.inProgress => Icons.adjust,
    AcpPlanItemStatus.completed => Icons.check_circle,
    AcpPlanItemStatus.skipped => Icons.remove_circle_outline,
  };

  /// Spoken status label for screen readers.
  String get semanticLabel => switch (this) {
    AcpPlanItemStatus.pending => 'Pending',
    AcpPlanItemStatus.inProgress => 'In progress',
    AcpPlanItemStatus.completed => 'Completed',
    AcpPlanItemStatus.skipped => 'Skipped',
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
    final fence = AcpCodeBlockSlice.maybeOf(context)?.part;
    final total = plan.totalCount;
    final completed = plan.finishedCount;
    final isFileReference = plan.isFileReference;
    final fileTarget = plan.path ?? plan.uri;

    return Semantics(
      container: true,
      label: isFileReference
          ? 'Plan file, ${fileTarget ?? ''}'
          : plan.markdown == null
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
          padding: EdgeInsets.fromLTRB(
            FluttyTheme.spacingSm,
            (fence?.first ?? true) ? FluttyTheme.spacingSm : 0,
            FluttyTheme.spacingSm,
            (fence?.last ?? true) ? FluttyTheme.spacingSm : 0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (first)
                Row(
                  children: [
                    Icon(
                      isFileReference
                          ? Icons.description_outlined
                          : Icons.checklist_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: FluttyTheme.spacingSm),
                    Expanded(
                      child: Text(
                        isFileReference ? 'Plan file' : 'Plan',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (plan.markdown == null && !isFileReference)
                      Text(
                        '$completed/$total',
                        style: AcpChatTypography.monoStyleOf(context).copyWith(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              if (first && total > 0) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: plan.progress,
                    minHeight: 3,
                    backgroundColor: scheme.outlineVariant,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
              if (first) const SizedBox(height: FluttyTheme.spacingSm),
              if (isFileReference && fileTarget != null)
                _PlanFileReferenceBody(
                  path: plan.path,
                  uri: plan.uri,
                  showActions: last,
                  onOpenLocation: onOpenLocation,
                  onTapLink: onTapLink,
                )
              else ...[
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
                if (last)
                  for (final item in plan.items) _PlanItemRow(item: item),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PlanFileReferenceBody extends StatelessWidget {
  const _PlanFileReferenceBody({
    required this.path,
    required this.uri,
    required this.showActions,
    this.onOpenLocation,
    this.onTapLink,
  });

  final String? path;
  final String? uri;
  final bool showActions;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  static bool _isWebUri(String value) {
    final scheme = Uri.tryParse(value)?.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https';
  }

  static String _displayTitle(String? path, String? uri) {
    final target = path ?? uri ?? '';
    final normalized = target.endsWith('/')
        ? target.substring(0, target.length - 1)
        : target;
    final slash = normalized.lastIndexOf('/');
    if (slash >= 0 && slash + 1 < normalized.length) {
      return normalized.substring(slash + 1);
    }
    return target;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final resolvedPath = path;
    final resolvedUri = uri;
    final isWeb =
        resolvedPath == null && resolvedUri != null && _isWebUri(resolvedUri);
    final subtitle = resolvedPath ?? resolvedUri ?? '';
    final title = _displayTitle(resolvedPath, resolvedUri);
    final showSeparateTitle = title.isNotEmpty && title != subtitle && !isWeb;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingSm,
              vertical: 8,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    isWeb
                        ? Icons.link_rounded
                        : Icons.insert_drive_file_outlined,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showSeparateTitle) ...[
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                      ],
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: mono.copyWith(
                          fontSize: 11.5,
                          color: showSeparateTitle
                              ? scheme.onSurfaceVariant
                              : scheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (showActions && resolvedPath != null && onOpenLocation != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: () =>
                  onOpenLocation!(AcpToolLocation(path: resolvedPath)),
              icon: const Icon(Icons.description_outlined, size: 16),
              label: const Text('Open plan file'),
            ),
          )
        else if (showActions && isWeb && onTapLink != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: () => onTapLink!(resolvedUri, resolvedUri, ''),
              icon: const Icon(Icons.open_in_new_rounded, size: 16),
              label: const Text('Open plan link'),
            ),
          ),
      ],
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
    final finished =
        item.status == AcpPlanItemStatus.completed ||
        item.status == AcpPlanItemStatus.skipped;
    final inProgress = item.status == AcpPlanItemStatus.inProgress;
    final priority = item.priority;
    final isLow = priority == AcpPlanPriority.low;
    final statusWord = item.status.semanticLabel;
    final priorityWord = switch (priority) {
      AcpPlanPriority.high => 'high priority',
      AcpPlanPriority.low => 'low priority',
      AcpPlanPriority.medium || null => null,
    };
    final semanticLabel = priorityWord == null
        ? '$statusWord, ${item.title}'
        : '$statusWord, $priorityWord, ${item.title}';
    // One Signal Rule: Signal Teal marks only the active in-progress step.
    // Completed, skipped, and pending steps stay muted and rely on icon shape.
    final iconColor = inProgress
        ? legibleColor(
            scheme.primary,
            background: theme.scaffoldBackgroundColor,
          )
        : scheme.onSurfaceVariant;
    final titleColor = finished || (isLow && !inProgress)
        ? scheme.onSurfaceVariant
        : scheme.onSurface;
    return Semantics(
      container: true,
      label: semanticLabel,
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
                  color: titleColor,
                  fontWeight: inProgress ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (item.status == AcpPlanItemStatus.skipped) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Text(
                  'skipped',
                  style: AcpChatTypography.monoStyleOf(context)
                      .copyWith(fontSize: 11, color: scheme.onSurfaceVariant),
                ),
              ),
            ],
            if (priority == AcpPlanPriority.high ||
                priority == AcpPlanPriority.low) ...[
              const SizedBox(width: FluttyTheme.spacingXs),
              _PlanPriorityBadge(priority: priority!, muted: finished),
            ],
          ],
        ),
      ),
    );
  }
}

class _PlanPriorityBadge extends StatelessWidget {
  const _PlanPriorityBadge({required this.priority, required this.muted});

  final AcpPlanPriority priority;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isHigh = priority == AcpPlanPriority.high;
    final label = isHigh ? 'High' : 'Low';
    final tooltip = isHigh ? 'High priority' : 'Low priority';

    final Color background;
    final Color borderColor;
    final Color foreground;
    if (isHigh && !muted) {
      background = Color.lerp(
        scheme.surface,
        scheme.tertiary,
        isDark ? 0.14 : 0.16,
      )!;
      borderColor = scheme.tertiary.withValues(alpha: isDark ? 0.32 : 0.4);
      foreground = legibleColor(scheme.tertiary, background: background);
    } else {
      background = scheme.surfaceContainerHighest;
      borderColor = scheme.outlineVariant;
      foreground = scheme.onSurfaceVariant;
    }

    return Tooltip(
      message: tooltip,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: borderColor),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          child: Text(
            label,
            style: AcpChatTypography.monoStyleOf(context).copyWith(
              fontSize: 10,
              fontWeight: isHigh ? FontWeight.w600 : FontWeight.w400,
              color: foreground,
            ),
          ),
        ),
      ),
    );
  }
}
