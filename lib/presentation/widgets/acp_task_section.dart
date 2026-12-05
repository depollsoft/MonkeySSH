import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import '../models/acp_task_board.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_plan.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;
import 'cursor_block.dart';

/// Minimum number of finished steps before they collapse into a single
/// expandable summary row while unfinished work remains.
const int kAcpCollapsedCompletedThreshold = 3;

/// Displays the current agent task list (and any secondary or document plans)
/// inside [AcpAgentWorkSheet] or the compact inline [AcpOngoingActivityBar].
///
/// Follows "The Quiet Terminal" rules:
/// - Lowercase mono section headers (`tasks`, `plan`, `other plans`) and mono
///   counters (`3/7`).
/// - Signal Teal marks only the active `inProgress` step (One Signal Rule).
/// - Neutral 2px progress track and fill; status is always paired with shape
///   and text (Status-Plus-Shape Rule).
/// - Flat tonal hierarchy with 1px hairlines and no nested cards.
class AcpTaskSection extends StatefulWidget {
  /// Creates a task section for [board].
  const AcpTaskSection({
    required this.board,
    required this.onShowInChat,
    this.compact = false,
    this.isLive = true,
    this.showEmptyState = false,
    this.surfaceColor,
    this.onOpenLocation,
    this.onTapLink,
    this.onOpenChildSession,
    this.onExpandAll,
    super.key,
  });

  /// Task board projection for the current session.
  final AcpTaskBoard board;

  /// Jumps to and highlights the plan entry in the chat transcript.
  final ValueChanged<AcpActivityEntryTarget> onShowInChat;

  /// Renders a compact preview (up to 3 representative steps + "All N tasks"
  /// link) suitable for the inline floating activity bar.
  final bool compact;

  /// Whether the backing session is currently attached and ready. When `false`,
  /// a quiet mono `last reported` badge clarifies that tasks are retained
  /// history rather than live execution.
  final bool isLive;

  /// Whether to render the quiet `no tasks yet` empty state when [board] has no
  /// plans.
  final bool showEmptyState;

  /// Surface background color behind this section, used to guarantee WCAG AA
  /// contrast on muted text and accent icons.
  final Color? surfaceColor;

  /// Opens a remote plan file referenced by a file plan.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Opens a web plan URI using the chat link policy.
  final MarkdownTapLinkCallback? onTapLink;

  /// Opens the subagent conversation owning a child plan.
  final ValueChanged<String>? onOpenChildSession;

  /// Opens the full tasks sheet from [compact] mode.
  final VoidCallback? onExpandAll;

  @override
  State<AcpTaskSection> createState() => _AcpTaskSectionState();
}

class _AcpTaskSectionState extends State<AcpTaskSection> {
  bool _showCompleted = false;
  final Set<String> _expandedOtherIds = <String>{};

  @override
  void didUpdateWidget(covariant AcpTaskSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.board.current?.id != widget.board.current?.id) {
      _showCompleted = false;
    }
    final validOtherIds = {for (final plan in widget.board.others) plan.id};
    _expandedOtherIds.removeWhere((id) => !validOtherIds.contains(id));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final background = widget.surfaceColor ?? scheme.surfaceContainerLow;
    final secondary = legibleColor(
      Color.lerp(scheme.onSurface, background, .34)!,
      background: background,
    );
    final activeAccent = legibleColor(scheme.primary, background: background);
    final mono = AcpChatTypography.monoStyleOf(context);

    if (widget.board.isEmpty) {
      if (!widget.showEmptyState) return const SizedBox.shrink();
      return _TaskEmptyState(secondary: secondary, mono: mono);
    }

    final current = widget.compact
        ? (widget.board.summaryChecklist ?? widget.board.current)
        : widget.board.current;
    if (current == null) {
      // No root plan exists, but one or more child subagents reported plans.
      return _buildChildOnlyPlans(
        context,
        theme: theme,
        scheme: scheme,
        secondary: secondary,
        mono: mono,
      );
    }

    final animDuration = (MediaQuery.maybeDisableAnimationsOf(context) ?? false)
        ? Duration.zero
        : const Duration(milliseconds: 160);

    final showPrimaryHeader = !widget.compact || !current.isChecklist;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showPrimaryHeader)
          _buildPrimaryHeader(
            context,
            taskList: current,
            theme: theme,
            scheme: scheme,
            secondary: secondary,
            mono: mono,
          ),
        if (current.isChecklist) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(
              AcpCardMetrics.inset,
              widget.compact ? 8 : 0,
              AcpCardMetrics.inset,
              0,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(1),
              child: LinearProgressIndicator(
                value: current.plan.progress,
                minHeight: 2,
                backgroundColor: scheme.outlineVariant,
                valueColor: AlwaysStoppedAnimation<Color>(secondary),
              ),
            ),
          ),
          SizedBox(height: widget.compact ? 4 : 6),
          if (widget.compact)
            _buildCompactChecklist(
              context,
              taskList: current,
              theme: theme,
              scheme: scheme,
              secondary: secondary,
              activeAccent: activeAccent,
              mono: mono,
            )
          else
            _buildFullChecklist(
              context,
              taskList: current,
              theme: theme,
              scheme: scheme,
              secondary: secondary,
              activeAccent: activeAccent,
              mono: mono,
              animDuration: animDuration,
            ),
        ] else
          _buildDocumentPlan(
            context,
            taskList: current,
            theme: theme,
            scheme: scheme,
            secondary: secondary,
            mono: mono,
          ),
        if (!widget.compact && widget.board.others.isNotEmpty) ...[
          const SizedBox(height: 6),
          const Divider(height: 1),
          _buildOtherPlans(
            context,
            theme: theme,
            scheme: scheme,
            secondary: secondary,
            activeAccent: activeAccent,
            mono: mono,
            animDuration: animDuration,
          ),
        ],
      ],
    );
  }

  Widget _buildPrimaryHeader(
    BuildContext context, {
    required AcpTaskList taskList,
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required TextStyle mono,
  }) {
    final counter = taskList.counter;
    final headerTitle = taskList.isChecklist
        ? 'tasks'
        : taskList.plan.isFileReference
        ? 'plan file'
        : 'plan';
    final counterText = counter == null
        ? null
        : '${counter.done}/${counter.total}';
    const showInChatTooltip = 'Show plan in chat';

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Padding(
        padding: const EdgeInsets.only(
          left: AcpCardMetrics.inset,
          right: 2,
          top: 4,
          bottom: 2,
        ),
        child: Row(
          children: [
            Text(
              headerTitle,
              style: mono.copyWith(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: secondary,
                letterSpacing: 0.2,
              ),
            ),
            if (counterText != null) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              Text(
                counterText,
                key: const ValueKey('acp-task-section-counter'),
                style: mono.copyWith(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ],
            if (!widget.isLive) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              Flexible(
                child: Text(
                  'last reported',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono.copyWith(fontSize: 11, color: secondary),
                ),
              ),
            ],
            const Spacer(),
            Semantics(
              button: true,
              label: counter == null
                  ? '$headerTitle, $showInChatTooltip'
                  : 'Tasks, ${counter.done} of ${counter.total} complete, '
                        '$showInChatTooltip',
              excludeSemantics: true,
              onTap: () => widget.onShowInChat(taskList.target),
              child: Tooltip(
                message: showInChatTooltip,
                child: TextButton.icon(
                  key: const ValueKey('acp-task-show-in-chat'),
                  onPressed: () => widget.onShowInChat(taskList.target),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: secondary,
                    textStyle: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  icon: Icon(
                    Icons.north_west_rounded,
                    size: 14,
                    color: secondary,
                  ),
                  label: const Text('Show in chat'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFullChecklist(
    BuildContext context, {
    required AcpTaskList taskList,
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required Color activeAccent,
    required TextStyle mono,
    required Duration animDuration,
  }) {
    final items = taskList.plan.items;
    final total = items.length;
    final indexed = [
      for (var i = 0; i < total; i++) (index: i, item: items[i]),
    ];

    final finishedItems = indexed
        .where((entry) => _isFinished(entry.item.status))
        .toList(growable: false);
    final unfinishedItems = indexed
        .where((entry) => !_isFinished(entry.item.status))
        .toList(growable: false);

    final collapseFinished =
        unfinishedItems.isNotEmpty &&
        finishedItems.length >= kAcpCollapsedCompletedThreshold;

    if (!collapseFinished) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final entry in indexed)
            _TaskStepRow(
              key: ValueKey((entry.index, entry.item.title)),
              stepNumber: entry.index + 1,
              totalSteps: total,
              item: entry.item,
              secondary: secondary,
              activeAccent: activeAccent,
              mono: mono,
            ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: _showCompleted,
          label:
              '${finishedItems.length} completed tasks, '
              '${_showCompleted ? 'collapse' : 'expand'}',
          excludeSemantics: true,
          onTap: () => setState(() => _showCompleted = !_showCompleted),
          child: InkWell(
            key: const ValueKey('acp-task-completed-toggle'),
            onTap: () => setState(() => _showCompleted = !_showCompleted),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AcpCardMetrics.inset,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    AcpCardLeading(
                      child: Icon(
                        Icons.check_circle,
                        size: 15,
                        color: secondary,
                      ),
                    ),
                    const SizedBox(width: AcpCardMetrics.leadingGap),
                    Expanded(
                      child: Text(
                        '${finishedItems.length} completed',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: secondary,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Icon(
                      _showCompleted ? Icons.expand_less : Icons.expand_more,
                      size: AcpCardMetrics.disclosureSize,
                      color: secondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: animDuration,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _showCompleted
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final entry in finishedItems)
                      _TaskStepRow(
                        key: ValueKey((entry.index, entry.item.title)),
                        stepNumber: entry.index + 1,
                        totalSteps: total,
                        item: entry.item,
                        secondary: secondary,
                        activeAccent: activeAccent,
                        mono: mono,
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
        for (final entry in unfinishedItems)
          _TaskStepRow(
            key: ValueKey((entry.index, entry.item.title)),
            stepNumber: entry.index + 1,
            totalSteps: total,
            item: entry.item,
            secondary: secondary,
            activeAccent: activeAccent,
            mono: mono,
          ),
      ],
    );
  }

  Widget _buildCompactChecklist(
    BuildContext context, {
    required AcpTaskList taskList,
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required Color activeAccent,
    required TextStyle mono,
  }) {
    final items = taskList.plan.items;
    final total = items.length;
    final selectedIndices = _compactSampleIndices(items);
    final hasMore =
        selectedIndices.length < total || widget.board.others.isNotEmpty;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final index in selectedIndices)
          _TaskStepRow(
            key: ValueKey(('compact', index, items[index].title)),
            stepNumber: index + 1,
            totalSteps: total,
            item: items[index],
            secondary: secondary,
            activeAccent: activeAccent,
            mono: mono,
            maxLines: 2,
            verticalPadding: 4,
          ),
        if (hasMore && widget.onExpandAll != null)
          Semantics(
            button: true,
            label: 'All $total tasks',
            excludeSemantics: true,
            onTap: widget.onExpandAll,
            child: InkWell(
              key: const ValueKey('acp-task-expand-all'),
              onTap: widget.onExpandAll,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AcpCardMetrics.inset,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      AcpCardLeading(
                        child: Icon(
                          Icons.checklist_rounded,
                          size: AcpCardMetrics.leadingExtent,
                          color: secondary,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Text(
                          'All $total tasks',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right,
                        size: AcpCardMetrics.disclosureSize,
                        color: secondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildDocumentPlan(
    BuildContext context, {
    required AcpTaskList taskList,
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required TextStyle mono,
  }) {
    final plan = taskList.plan;
    if (plan.isFileReference) {
      final resolvedPath = plan.path;
      final resolvedUri = plan.uri;
      final subtitle = resolvedPath ?? resolvedUri ?? '';
      final isWeb =
          resolvedPath == null && resolvedUri != null && _isWebUri(resolvedUri);
      final title = taskList.documentLabel;
      final showSeparateSubtitle = subtitle.isNotEmpty && subtitle != title;

      return Padding(
        padding: const EdgeInsets.fromLTRB(
          AcpCardMetrics.inset,
          2,
          AcpCardMetrics.inset,
          6,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AcpCardLeading(
                  child: Icon(
                    isWeb
                        ? Icons.link_rounded
                        : Icons.insert_drive_file_outlined,
                    size: 16,
                    color: secondary,
                  ),
                ),
                const SizedBox(width: AcpCardMetrics.leadingGap),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: mono.copyWith(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      if (showSeparateSubtitle) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: mono.copyWith(
                            fontSize: 11.5,
                            color: secondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (resolvedPath != null && widget.onOpenLocation != null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const ValueKey('acp-task-open-plan-file'),
                  onPressed: () => widget.onOpenLocation!(
                    AcpToolLocation(path: resolvedPath),
                  ),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  icon: const Icon(Icons.description_outlined, size: 16),
                  label: const Text('Open plan file'),
                ),
              )
            else if (isWeb && widget.onTapLink != null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const ValueKey('acp-task-open-plan-link'),
                  onPressed: () =>
                      widget.onTapLink!(resolvedUri, resolvedUri, ''),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: const Text('Open plan link'),
                ),
              ),
          ],
        ),
      );
    }

    final preview = _plainMarkdownPreview(plan.markdown ?? '');
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AcpCardMetrics.inset,
        2,
        AcpCardMetrics.inset,
        6,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (preview.isNotEmpty)
            Text(
              preview,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurface,
                height: 1.4,
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton.icon(
                  key: const ValueKey('acp-task-read-plan'),
                  onPressed: () => widget.onShowInChat(taskList.target),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  icon: const Icon(Icons.description_outlined, size: 16),
                  label: const Text('Read plan'),
                ),
                if (plan.path case final path?
                    when widget.onOpenLocation != null)
                  TextButton.icon(
                    onPressed: () =>
                        widget.onOpenLocation!(AcpToolLocation(path: path)),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Open file'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOtherPlans(
    BuildContext context, {
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required Color activeAccent,
    required TextStyle mono,
    required Duration animDuration,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(
          AcpCardMetrics.inset,
          10,
          AcpCardMetrics.inset,
          4,
        ),
        child: Text(
          'other plans',
          style: mono.copyWith(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: secondary,
            letterSpacing: 0.2,
          ),
        ),
      ),
      for (final other in widget.board.others)
        _buildExpandableOtherPlan(
          context,
          taskList: other,
          theme: theme,
          scheme: scheme,
          secondary: secondary,
          activeAccent: activeAccent,
          mono: mono,
          animDuration: animDuration,
        ),
    ],
  );

  Widget _buildExpandableOtherPlan(
    BuildContext context, {
    required AcpTaskList taskList,
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required Color activeAccent,
    required TextStyle mono,
    required Duration animDuration,
  }) {
    final expanded = _expandedOtherIds.contains(taskList.id);
    final counter = taskList.counter;
    final label = counter != null
        ? 'plan · ${counter.done}/${counter.total}'
        : taskList.documentLabel;
    final activeTitle = taskList.activeItem?.title;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() {
            if (!_expandedOtherIds.add(taskList.id)) {
              _expandedOtherIds.remove(taskList.id);
            }
          }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AcpCardMetrics.inset,
                vertical: 6,
              ),
              child: Row(
                children: [
                  AcpCardLeading(
                    child: Icon(
                      taskList.isChecklist
                          ? Icons.checklist_rounded
                          : Icons.description_outlined,
                      size: 16,
                      color: secondary,
                    ),
                  ),
                  const SizedBox(width: AcpCardMetrics.leadingGap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: mono.copyWith(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                        if (activeTitle != null)
                          Text(
                            activeTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: secondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Show plan in chat',
                    onPressed: () => widget.onShowInChat(taskList.target),
                    icon: Icon(
                      Icons.north_west_rounded,
                      size: 16,
                      color: secondary,
                    ),
                  ),
                  Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    size: AcpCardMetrics.disclosureSize,
                    color: secondary,
                  ),
                ],
              ),
            ),
          ),
        ),
        AnimatedSize(
          duration: animDuration,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: expanded
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: taskList.isChecklist
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (var i = 0; i < taskList.plan.items.length; i++)
                              _TaskStepRow(
                                stepNumber: i + 1,
                                totalSteps: taskList.plan.items.length,
                                item: taskList.plan.items[i],
                                secondary: secondary,
                                activeAccent: activeAccent,
                                mono: mono,
                              ),
                          ],
                        )
                      : _buildDocumentPlan(
                          context,
                          taskList: taskList,
                          theme: theme,
                          scheme: scheme,
                          secondary: secondary,
                          mono: mono,
                        ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildChildOnlyPlans(
    BuildContext context, {
    required ThemeData theme,
    required ColorScheme scheme,
    required Color secondary,
    required TextStyle mono,
  }) {
    final children = widget.board.childPlans.values.toList(growable: false);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AcpCardMetrics.inset,
            10,
            AcpCardMetrics.inset,
            4,
          ),
          child: Row(
            children: [
              Text(
                'subagent tasks',
                style: mono.copyWith(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: secondary,
                  letterSpacing: 0.2,
                ),
              ),
              if (!widget.isLive) ...[
                const SizedBox(width: FluttyTheme.spacingSm),
                Text(
                  'last reported',
                  style: mono.copyWith(fontSize: 11, color: secondary),
                ),
              ],
            ],
          ),
        ),
        for (final childPlan in children)
          InkWell(
            onTap: () {
              final childId = childPlan.childSessionId;
              if (childId != null && widget.onOpenChildSession != null) {
                widget.onOpenChildSession!(childId);
              } else {
                widget.onShowInChat(childPlan.target);
              }
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AcpCardMetrics.inset,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    AcpCardLeading(
                      child: Icon(
                        Icons.checklist_rounded,
                        size: 16,
                        color: secondary,
                      ),
                    ),
                    const SizedBox(width: AcpCardMetrics.leadingGap),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            childPlan.ownerLabel ?? 'Subagent',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (childPlan.activeItem case final active?)
                            Text(
                              active.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: secondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (childPlan.counter case final progress?) ...[
                      const SizedBox(width: FluttyTheme.spacingSm),
                      Text(
                        '${progress.done}/${progress.total}',
                        style: mono.copyWith(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: secondary,
                        ),
                      ),
                    ],
                    const SizedBox(width: FluttyTheme.spacingXs),
                    Icon(
                      Icons.chevron_right,
                      size: AcpCardMetrics.disclosureSize,
                      color: secondary,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  static bool _isFinished(AcpPlanItemStatus status) =>
      status == AcpPlanItemStatus.completed ||
      status == AcpPlanItemStatus.skipped;

  /// Selects up to 3 representative indices for compact inline disclosure:
  /// the last finished item, the active (in-progress or first pending) item,
  /// and the next pending item after it.
  static List<int> _compactSampleIndices(List<AcpPlanItem> items) {
    if (items.length <= 3) {
      return [for (var i = 0; i < items.length; i++) i];
    }
    var activeIndex = items.indexWhere(
      (item) => item.status == AcpPlanItemStatus.inProgress,
    );
    if (activeIndex < 0) {
      activeIndex = items.indexWhere((item) => !_isFinished(item.status));
    }
    if (activeIndex < 0) {
      // All finished: show the last 3 items.
      return [items.length - 3, items.length - 2, items.length - 1];
    }

    int? lastDoneIndex;
    for (var i = activeIndex - 1; i >= 0; i--) {
      if (_isFinished(items[i].status)) {
        lastDoneIndex = i;
        break;
      }
    }
    int? nextPendingIndex;
    for (var i = activeIndex + 1; i < items.length; i++) {
      if (!_isFinished(items[i].status)) {
        nextPendingIndex = i;
        break;
      }
    }

    final indices = <int>[?lastDoneIndex, activeIndex, ?nextPendingIndex];
    // Backfill to 3 items when either side is absent so the preview uses its
    // allotted rows predictably.
    for (var i = activeIndex + 1; i < items.length && indices.length < 3; i++) {
      if (!indices.contains(i)) indices.add(i);
    }
    for (var i = activeIndex - 1; i >= 0 && indices.length < 3; i--) {
      if (!indices.contains(i)) indices.insert(0, i);
    }
    indices.sort();
    return indices;
  }

  static bool _isWebUri(String value) {
    final scheme = Uri.tryParse(value)?.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https';
  }

  static final _markdownSyntax = RegExp(r'[`*_#>\[\]]');
  static final _whitespace = RegExp(r'\s+');

  static String _plainMarkdownPreview(String markdown) {
    final sample = markdown.length <= 600
        ? markdown
        : markdown.substring(0, 600);
    return sample
        .replaceAll(_markdownSyntax, '')
        .replaceAll(_whitespace, ' ')
        .trim();
  }
}

class _TaskStepRow extends StatelessWidget {
  const _TaskStepRow({
    required this.stepNumber,
    required this.totalSteps,
    required this.item,
    required this.secondary,
    required this.activeAccent,
    required this.mono,
    this.maxLines = 3,
    this.verticalPadding = 6,
    super.key,
  });

  final int stepNumber;
  final int totalSteps;
  final AcpPlanItem item;
  final Color secondary;
  final Color activeAccent;
  final TextStyle mono;
  final int maxLines;
  final double verticalPadding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final inProgress = item.status == AcpPlanItemStatus.inProgress;
    final finished =
        item.status == AcpPlanItemStatus.completed ||
        item.status == AcpPlanItemStatus.skipped;
    final iconColor = inProgress ? activeAccent : secondary;
    final showHighPriority = !finished && item.priority == AcpPlanPriority.high;

    return Semantics(
      container: true,
      label: [
        'Step $stepNumber of $totalSteps',
        item.status.semanticLabel.toLowerCase(),
        item.title,
        if (showHighPriority) 'high priority',
      ].join(', '),
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AcpCardMetrics.inset,
          vertical: verticalPadding,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: AcpCardLeading(
                child: Icon(item.status.icon, size: 15, color: iconColor),
              ),
            ),
            const SizedBox(width: AcpCardMetrics.leadingGap),
            Expanded(
              child: Text(
                item.title,
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: finished ? secondary : scheme.onSurface,
                  fontWeight: inProgress ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (item.status == AcpPlanItemStatus.skipped) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  'skipped',
                  style: mono.copyWith(fontSize: 11, color: secondary),
                ),
              ),
            ] else if (showHighPriority) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  'high',
                  style: mono.copyWith(fontSize: 11, color: secondary),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TaskEmptyState extends StatelessWidget {
  const _TaskEmptyState({required this.secondary, required this.mono});

  final Color secondary;
  final TextStyle mono;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CursorBlock(blink: false, color: secondary, size: 12),
              const SizedBox(width: FluttyTheme.spacingSm),
              Text(
                'no tasks yet',
                style: mono.copyWith(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'This agent hasn’t shared a task list in this session.',
            style: theme.textTheme.bodySmall?.copyWith(color: secondary),
          ),
        ],
      ),
    );
  }
}
