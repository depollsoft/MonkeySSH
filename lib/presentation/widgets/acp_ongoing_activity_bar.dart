import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import '../models/acp_task_board.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_floating_surface.dart';
import 'acp_live_tool_ticker.dart'
    show kAcpLiveToolTickerAppearDelay, kAcpLiveToolTickerHideDelay;
import 'acp_subagent_controls.dart';
import 'acp_subagent_row.dart';
import 'acp_task_section.dart';
import 'acp_tool_call.dart' show AcpToolKindPresentation;
import 'acp_tool_chrome.dart'
    show
        AcpCardLeading,
        AcpCardMetrics,
        AcpToolExpandTransition,
        AcpToolSurfaces;

/// Dwell duration before ephemeral foreground tool/terminal activity surfaces
/// the ongoing activity bar or bottom-bar chip.
///
/// Sub-second tool calls complete before this elapses so quick bursts never
/// shift the chat viewport or flash the activity bar in and out.
const Duration kAcpOngoingToolActivityAppearDelay = Duration(milliseconds: 400);

/// Grace duration a visible ongoing activity bar or chip stays shown across
/// short idle gaps between consecutive tool calls while a turn is still active.
const Duration kAcpOngoingToolActivityHideDelay = Duration(milliseconds: 250);

bool _hasActiveTurnBoard(AcpTaskBoard board, {required bool turnActive}) =>
    turnActive &&
    (board.hasUnfinished || board.isCurrentAllDone || board.hasCurrentDocument);

/// Whether [items], [agents], and [board] contain anything beyond ephemeral
/// foreground tool or terminal execution (for example decisions needing input,
/// subagents, active-turn plans/tasks, background commands, watches, or
/// schedules).
bool acpOngoingActivityRequiresImmediateDisplay({
  required List<AcpOngoingItem> items,
  required List<AcpSubagentTranscriptEntry> agents,
  AcpTaskBoard board = AcpTaskBoard.empty,
  bool turnActive = true,
}) {
  if (agents.isNotEmpty) return true;
  if (_hasActiveTurnBoard(board, turnActive: turnActive)) return true;
  for (final item in items) {
    final isEphemeralTool =
        (item.kind == AcpActivityKind.tool ||
            item.kind == AcpActivityKind.terminal) &&
        (item.phase == AcpActivityPhase.queued ||
            item.phase == AcpActivityPhase.running);
    if (!isEphemeralTool) return true;
  }
  return false;
}

/// Signature for building debounced ongoing activity UI.
typedef AcpDebouncedOngoingActivityBuilder = Widget Function(
  BuildContext context,
  List<AcpOngoingItem> items,
  List<AcpSubagentTranscriptEntry> agents,
  bool visible,
);

/// Debounces visibility for ephemeral foreground tool/terminal activity while
/// surfacing decisions, subagents, active-turn plans/tasks, and background
/// work immediately.
class AcpDebouncedOngoingActivity extends StatefulWidget {
  /// Creates a debounced ongoing activity gate.
  const AcpDebouncedOngoingActivity({
    required this.items,
    required this.agents,
    required this.turnActive,
    required this.builder,
    this.board = AcpTaskBoard.empty,
    this.earliestToolStartedAt,
    this.appearDelay = kAcpOngoingToolActivityAppearDelay,
    this.hideDelay = kAcpOngoingToolActivityHideDelay,
    this.now,
    super.key,
  });

  /// Current ongoing activity items.
  final List<AcpOngoingItem> items;

  /// Retained child conversations.
  final List<AcpSubagentTranscriptEntry> agents;

  /// Current session task board.
  final AcpTaskBoard board;

  /// Whether the agent turn is currently active (not idle).
  final bool turnActive;

  /// Earliest observed start time among active foreground tools, when known.
  final DateTime? earliestToolStartedAt;

  /// Dwell duration before showing ephemeral foreground tool/terminal activity.
  final Duration appearDelay;

  /// Grace duration before hiding visible activity across brief gaps during an
  /// active turn.
  final Duration hideDelay;

  /// Optional clock override for deterministic tests.
  final DateTime Function()? now;

  /// Builds the bar or chip sync from the stabilized snapshot and visibility.
  final AcpDebouncedOngoingActivityBuilder builder;

  @override
  State<AcpDebouncedOngoingActivity> createState() =>
      _AcpDebouncedOngoingActivityState();
}

class _AcpDebouncedOngoingActivityState
    extends State<AcpDebouncedOngoingActivity> {
  var _shown = false;
  List<AcpOngoingItem> _retainedItems = const [];
  List<AcpSubagentTranscriptEntry> _retainedAgents = const [];
  Set<String> _pendingEphemeralIds = const {};
  Timer? _appearTimer;
  Timer? _hideTimer;

  DateTime _currentTime() => (widget.now ?? DateTime.now)();

  bool get _hasActivity =>
      widget.items.isNotEmpty ||
      widget.agents.isNotEmpty ||
      _hasActiveTurnBoard(widget.board, turnActive: widget.turnActive);

  static Set<String> _ephemeralIds(List<AcpOngoingItem> items) => {
    for (final item in items)
      switch (item.target) {
        AcpActivityEntryTarget(:final id) => 'entry:$id',
        AcpActivityTerminalTarget(:final terminal) =>
          'term:${terminal.sessionId}:${terminal.terminalId}',
        AcpActivityDetailsTarget(:final title) => 'details:$title',
        AcpActivityRequestTarget(:final key) => 'req:$key',
      },
  };

  void _cancelTimers() {
    _appearTimer?.cancel();
    _appearTimer = null;
    _pendingEphemeralIds = const {};
    _hideTimer?.cancel();
    _hideTimer = null;
  }

  void _rememberCurrent() {
    _retainedItems = widget.items;
    _retainedAgents = widget.agents;
  }

  Duration _remainingAppearDelay({required bool isInitialMount}) {
    final delay = widget.appearDelay;
    if (delay <= Duration.zero) return Duration.zero;
    final startedAt = widget.earliestToolStartedAt;
    if (startedAt == null) {
      return isInitialMount ? Duration.zero : delay;
    }
    final elapsed = _currentTime().difference(startedAt);
    if (elapsed >= delay) return Duration.zero;
    if (elapsed.isNegative) return delay;
    return delay - elapsed;
  }

  void _armAppearTimer(Duration delay, Set<String> ephemeralIds) {
    _appearTimer?.cancel();
    _pendingEphemeralIds = ephemeralIds;
    _appearTimer = Timer(delay, () {
      _appearTimer = null;
      _pendingEphemeralIds = const {};
      if (!mounted || !_hasActivity || _shown) return;
      setState(() {
        _rememberCurrent();
        _shown = true;
      });
    });
  }

  void _armHideTimer() {
    if (_hideTimer != null) return;
    final delay = widget.hideDelay;
    if (delay <= Duration.zero || !widget.turnActive) {
      _shown = false;
      return;
    }
    _hideTimer = Timer(delay, () {
      _hideTimer = null;
      if (!mounted || !_shown || _hasActivity) return;
      setState(() => _shown = false);
    });
  }

  @override
  void initState() {
    super.initState();
    if (!_hasActivity) return;
    if (acpOngoingActivityRequiresImmediateDisplay(
      items: widget.items,
      agents: widget.agents,
      board: widget.board,
      turnActive: widget.turnActive,
    )) {
      _rememberCurrent();
      _shown = true;
      return;
    }
    final remaining = _remainingAppearDelay(isInitialMount: true);
    if (remaining <= Duration.zero) {
      _rememberCurrent();
      _shown = true;
    } else {
      _armAppearTimer(remaining, _ephemeralIds(widget.items));
    }
  }

  @override
  void didUpdateWidget(covariant AcpDebouncedOngoingActivity oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_hasActivity) {
      _hideTimer?.cancel();
      _hideTimer = null;
      if (_shown) {
        _rememberCurrent();
        return;
      }
      if (acpOngoingActivityRequiresImmediateDisplay(
        items: widget.items,
        agents: widget.agents,
        board: widget.board,
        turnActive: widget.turnActive,
      )) {
        _appearTimer?.cancel();
        _appearTimer = null;
        _pendingEphemeralIds = const {};
        _rememberCurrent();
        _shown = true;
        return;
      }
      final currentIds = _ephemeralIds(widget.items);
      final replacedUntimestamped =
          widget.earliestToolStartedAt == null &&
          _pendingEphemeralIds.isNotEmpty &&
          _pendingEphemeralIds.intersection(currentIds).isEmpty;
      if (_appearTimer != null &&
          oldWidget.earliestToolStartedAt == widget.earliestToolStartedAt &&
          !replacedUntimestamped &&
          oldWidget.appearDelay == widget.appearDelay) {
        return;
      }
      final remaining = _remainingAppearDelay(isInitialMount: false);
      if (remaining <= Duration.zero) {
        _appearTimer?.cancel();
        _appearTimer = null;
        _pendingEphemeralIds = const {};
        _rememberCurrent();
        _shown = true;
      } else {
        _armAppearTimer(remaining, currentIds);
      }
      return;
    }
    _appearTimer?.cancel();
    _appearTimer = null;
    _pendingEphemeralIds = const {};
    if (_shown) {
      if (!widget.turnActive) {
        _hideTimer?.cancel();
        _hideTimer = null;
        _shown = false;
      } else {
        _armHideTimer();
      }
    }
  }

  @override
  void dispose() {
    _cancelTimers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final useLive = _shown && _hasActivity;
    final displayItems = useLive ? widget.items : _retainedItems;
    final displayAgents = useLive ? widget.agents : _retainedAgents;
    return widget.builder(context, displayItems, displayAgents, _shown);
  }
}

/// Semantic summary of ongoing activities, subagents, and agent tasks for
/// header and chip UI.
@immutable
final class AcpOngoingActivitySummary {
  /// Creates an activity summary.
  const AcpOngoingActivitySummary({
    required this.label,
    required this.icon,
    required this.needsInput,
    this.counter,
    this.counterLeads = false,
    this.muted = false,
  });

  /// Short summary such as `1 queued`, `2 running`, `Run migration tests`, or
  /// `done`.
  final String label;

  /// Optional mono task counter such as `3/7`.
  final String? counter;

  /// Whether [counter] leads [label] (`3/7 Run migration tests`) instead of
  /// trailing after a dot separator (`2 running · 3/7`).
  final bool counterLeads;

  /// Icon representing the highest-priority ongoing work.
  final IconData icon;

  /// Whether at least one activity needs user attention.
  final bool needsInput;

  /// Whether the summary represents quiet completed/document state that should
  /// render in muted surface ink instead of Signal Teal.
  final bool muted;

  /// Plain-text representation for semantics, tooltips, and accessibility.
  String get plainText {
    final count = counter;
    if (count == null || count.isEmpty) return label;
    if (label.isEmpty) return count;
    return counterLeads ? '$count $label' : '$label · $count';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpOngoingActivitySummary &&
          other.label == label &&
          other.counter == counter &&
          other.counterLeads == counterLeads &&
          other.icon == icon &&
          other.needsInput == needsInput &&
          other.muted == muted;

  @override
  int get hashCode =>
      Object.hash(label, counter, counterLeads, icon, needsInput, muted);
}

/// Builds a rich text span that renders [counter] in JetBrains Mono and
/// [label] in the ambient UI label style.
TextSpan buildAcpActivitySummarySpan({
  required String label,
  required TextStyle labelStyle,
  required TextStyle monoStyle,
  String? counter,
  bool counterLeads = false,
  Color? counterColor,
}) {
  final count = counter;
  if (count == null || count.isEmpty) {
    return TextSpan(text: label, style: labelStyle);
  }
  final resolvedMono = monoStyle.copyWith(
    color: counterColor ?? labelStyle.color,
    fontWeight: FontWeight.w600,
  );
  if (label.isEmpty) {
    return TextSpan(text: count, style: resolvedMono);
  }
  if (counterLeads) {
    return TextSpan(
      style: labelStyle,
      children: [
        TextSpan(text: count, style: resolvedMono),
        TextSpan(text: ' $label'),
      ],
    );
  }
  return TextSpan(
    style: labelStyle,
    children: [
      TextSpan(text: '$label · '),
      TextSpan(text: count, style: resolvedMono),
    ],
  );
}

/// Computes the header/chip summary for [items], [agents], and [board], or
/// `null` when there is nothing active to surface.
///
/// Precedence (highest wins):
/// 1. Decisions needing input (no counter; urgent decision owns the signal).
/// 2. Live execution/subagents, with mono `done/total` counter appended when an
///    unfinished checklist exists.
/// 3. Active-turn unfinished checklist (`3/7 Run migration tests` or
///    `2 plans · 3/7`).
/// 4. Active-turn completed checklist (`7/7 done`, muted) or plan document
///    (muted).
/// 5. Idle with only plans remaining -> `null` (trigger hides; plans remain
///    accessible via the Tasks menu and transcript card).
AcpOngoingActivitySummary? resolveAcpOngoingActivitySummary({
  required List<AcpOngoingItem> items,
  required List<AcpSubagentTranscriptEntry> agents,
  AcpTaskBoard board = AcpTaskBoard.empty,
  bool turnActive = true,
}) {
  final first = items.firstOrNull;
  final needsInput = first?.phase == AcpActivityPhase.needsInput;
  if (items.isNotEmpty || agents.isNotEmpty) {
    final label = [
      if (agents.isNotEmpty)
        '${agents.length} ${agents.length == 1 ? 'subagent' : 'subagents'}',
      if (items.isNotEmpty)
        acpActivitySummary(items, nameSingleAgent: agents.isEmpty),
    ].join(' · ');
    final icon = needsInput
        ? Icons.pending_actions_outlined
        : agents.isNotEmpty
        ? Icons.account_tree_outlined
        : first?.phase == AcpActivityPhase.waiting
        ? (switch (first?.kind) {
            AcpActivityKind.schedule => Icons.schedule_outlined,
            AcpActivityKind.swarm => Icons.hub_outlined,
            _ => Icons.visibility_outlined,
          })
        : Icons.graphic_eq_rounded;
    return AcpOngoingActivitySummary(
      label: label,
      counter: !needsInput && board.hasUnfinished ? board.counterLabel : null,
      icon: icon,
      needsInput: needsInput,
    );
  }

  if (!turnActive || board.isEmpty) return null;

  if (board.hasUnfinished) {
    final checklist = board.summaryChecklist!;
    final multiCount = board.unfinishedRootChecklistCount;
    if (multiCount > 1) {
      return AcpOngoingActivitySummary(
        label: '$multiCount plans',
        counter: board.counterLabel,
        icon: Icons.checklist_rounded,
        needsInput: false,
      );
    }
    return AcpOngoingActivitySummary(
      label: checklist.activeItem?.title ?? 'Tasks',
      counter: board.counterLabel,
      counterLeads: true,
      icon: Icons.checklist_rounded,
      needsInput: false,
    );
  }

  if (board.isCurrentAllDone) {
    return AcpOngoingActivitySummary(
      label: 'done',
      counter: board.counterLabel,
      counterLeads: true,
      icon: Icons.task_alt,
      needsInput: false,
      muted: true,
    );
  }

  if (board.hasCurrentDocument) {
    return AcpOngoingActivitySummary(
      label: board.current!.documentLabel,
      icon: Icons.description_outlined,
      needsInput: false,
      muted: true,
    );
  }

  return null;
}

/// Sheet header displaying [summary] with AA-legible accent color and
/// segment-aware line wrapping so middle dots never dangle at line ends.
class AcpOngoingActivitySheetHeader extends StatelessWidget {
  /// Creates a modal sheet header for ongoing activity.
  const AcpOngoingActivitySheetHeader({
    required this.summary,
    this.surfaceColor,
    super.key,
  });

  /// Summary returned by [resolveAcpOngoingActivitySummary].
  final AcpOngoingActivitySummary summary;

  /// Background fill behind the header for WCAG AA contrast.
  final Color? surfaceColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final background =
        surfaceColor ??
        theme.bottomSheetTheme.backgroundColor ??
        colors.surface;
    final accentColor = summary.muted
        ? colors.onSurfaceVariant
        : legibleColor(
            summary.needsInput ? colors.error : colors.primary,
            background: background,
          );
    final titleStyle = (theme.textTheme.titleSmall ?? const TextStyle())
        .copyWith(fontWeight: FontWeight.w600, color: colors.onSurface);
    final hasCounter = summary.counter != null && summary.counter!.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AcpCardMetrics.inset + 6,
        0,
        AcpCardMetrics.inset + 6,
        FluttyTheme.spacingSm,
      ),
      child: Row(
        children: [
          AcpCardLeading(
            child: Icon(
              summary.icon,
              size: AcpCardMetrics.leadingExtent,
              color: accentColor,
            ),
          ),
          const SizedBox(width: AcpCardMetrics.leadingGap),
          Expanded(
            child: hasCounter
                ? Text.rich(
                    buildAcpActivitySummarySpan(
                      label: summary.label,
                      counter: summary.counter,
                      counterLeads: summary.counterLeads,
                      labelStyle: titleStyle,
                      monoStyle: AcpChatTypography.monoStyleOf(context)
                          .copyWith(fontSize: 13),
                    ),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  )
                : _SummarySegmentsText(
                    label: summary.label,
                    maxLines: 3,
                    style: titleStyle,
                  ),
          ),
        ],
      ),
    );
  }
}

/// Packs ` · `-delimited summary segments onto whole lines so a separator dot
/// never trails a line and count/label pairs never split across lines.
class _SummarySegmentsText extends StatelessWidget {
  const _SummarySegmentsText({
    required this.label,
    required this.style,
    this.maxLines = 2,
  });

  final String label;
  final TextStyle? style;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final segments = label.split(' · ');
    if (segments.length <= 1) {
      return Text(
        label,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        if (!maxWidth.isFinite || maxWidth <= 0) {
          return Text(
            label,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        }
        double measure(String text) {
          final painter = TextPainter(
            text: TextSpan(text: text, style: effectiveStyle),
            textDirection: direction,
            textScaler: scaler,
            maxLines: 1,
          )..layout();
          return painter.width;
        }

        final dotWidth = measure(' · ');
        final lines = <List<String>>[];
        var current = <String>[];
        var currentWidth = 0.0;
        for (final segment in segments) {
          final segWidth = measure(segment);
          if (current.isEmpty) {
            current.add(segment);
            currentWidth = segWidth;
          } else if (currentWidth + dotWidth + segWidth <= maxWidth) {
            current.add(segment);
            currentWidth += dotWidth + segWidth;
          } else {
            lines.add(current);
            current = [segment];
            currentWidth = segWidth;
          }
        }
        if (current.isNotEmpty) lines.add(current);
        final formatted = [
          for (final line in lines)
            line
                .map(
                  (segment) => lines.length > 1
                      ? segment.replaceAll(' ', '\u00A0')
                      : segment,
                )
                .join(' · '),
        ].join('\n');
        return Text(
          formatted,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          style: style,
        );
      },
    );
  }
}

/// Scrollable list of active decisions, tools, terminals, background work, and
/// subagents shared by [AcpOngoingActivityBar] and [AcpAgentWorkSheet].
class AcpOngoingActivityList extends StatefulWidget {
  /// Creates an activity list.
  const AcpOngoingActivityList({
    required this.items,
    required this.agents,
    required this.onOpenAgent,
    required this.onSelect,
    this.childPlanProgress = const <String, ({int done, int total})>{},
    this.onStop,
    this.maxHeight,
    this.shrinkWrap = true,
    this.physics,
    this.padding = EdgeInsets.zero,
    this.surfaceColor,
    super.key,
  });

  /// Retained child conversations, including finished work.
  final List<AcpSubagentTranscriptEntry> agents;

  /// Optional per-child task progress counters (`done/total`) shown inline on
  /// subagent rows.
  final Map<String, ({int done, int total})> childPlanProgress;

  /// Opens the same child window as its parent transcript row.
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;

  /// Current activities, with decisions first.
  final List<AcpOngoingItem> items;

  /// Opens the corresponding transcript row, decision or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Stops the subagent with this child session ID; null hides Stop.
  final ValueChanged<String>? onStop;

  /// Optional maximum height constraint for the list.
  final double? maxHeight;

  /// Whether the list should shrink-wrap its contents.
  final bool shrinkWrap;

  /// Optional scroll physics (e.g. [NeverScrollableScrollPhysics] when nested
  /// inside a parent scroll view).
  final ScrollPhysics? physics;

  /// Padding around the scrollable list.
  final EdgeInsetsGeometry padding;

  /// Background surface color used to ensure legible secondary text contrast.
  final Color? surfaceColor;

  @override
  State<AcpOngoingActivityList> createState() => _AcpOngoingActivityListState();
}

class _AcpOngoingActivityListState extends State<AcpOngoingActivityList> {
  final ScrollController _scrollController = ScrollController();
  var _isScrollable = false;
  var _canScrollDown = false;
  double _safeBottomInset = 0;
  TextDirection _textDirection = TextDirection.ltr;

  @override
  void initState() {
    super.initState();
    _scheduleScrollMetricsCheck();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _safeBottomInset = MediaQuery.paddingOf(context).bottom;
    _textDirection = Directionality.of(context);
    _scheduleScrollMetricsCheck();
  }

  @override
  void didUpdateWidget(covariant AcpOngoingActivityList oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleScrollMetricsCheck();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scheduleScrollMetricsCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _syncScrollMetrics(_scrollController.position);
    });
  }

  void _syncScrollMetrics(ScrollMetrics metrics) {
    if (!mounted) return;
    final bottomPad = widget.padding.resolve(_textDirection).bottom;
    final nonSafeBottomPad = math.max<double>(0, bottomPad - _safeBottomInset);
    final overflowThreshold = nonSafeBottomPad + 12;
    final scrollable = metrics.maxScrollExtent > overflowThreshold;
    final canDown = scrollable && metrics.extentAfter > overflowThreshold;
    if (scrollable == _isScrollable && canDown == _canScrollDown) return;
    setState(() {
      _isScrollable = scrollable;
      _canScrollDown = canDown;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final background = widget.surfaceColor ?? colors.surfaceContainerLow;
    final secondary = legibleColor(
      Color.lerp(colors.onSurface, background, .32)!,
      background: background,
    );
    final railColor = legibleColor(
      surfaces.border,
      background: background,
      minimumContrast: 2.5,
    );
    final tree = buildAcpOngoingActivityTree(
      items: widget.items,
      agents: widget.agents,
    );

    final sections = <({bool isAgent, Widget widget})>[
      for (final item in tree.rootDecisions)
        (
          isAgent: false,
          widget: _TopLevelActivityRow(
            item: item,
            background: background,
            secondary: secondary,
            onSelect: widget.onSelect,
            onStop: widget.onStop,
          ),
        ),
      for (final node in tree.agents)
        (
          isAgent: true,
          widget: _OngoingAgentSubtree(
            key: ValueKey('acp-agent-tree-${node.agent.launchToolCallId}'),
            node: node,
            depth: 0,
            isLast: true,
            ancestorContinuations: const [],
            background: background,
            secondary: secondary,
            railColor: railColor,
            childPlanProgress: widget.childPlanProgress,
            onOpenAgent: widget.onOpenAgent,
            onSelect: widget.onSelect,
            onStop: widget.onStop,
          ),
        ),
      for (final item in tree.rootWork)
        (
          isAgent: false,
          widget: _TopLevelActivityRow(
            item: item,
            background: background,
            secondary: secondary,
            onSelect: widget.onSelect,
            onStop: widget.onStop,
          ),
        ),
    ];

    final sectionIndexByKey = <Key, int>{
      for (var i = 0; i < sections.length; i++) ?sections[i].widget.key: i,
    };

    final hasRootDecisions = tree.rootDecisions.isNotEmpty;
    final decisionEnd = tree.rootDecisions.length;
    final agentEnd = decisionEnd + tree.agents.length;

    final list = ListView.separated(
      controller: _scrollController,
      primary: false,
      shrinkWrap: widget.shrinkWrap,
      physics: widget.physics,
      padding: widget.padding,
      itemCount: sections.length,
      findItemIndexCallback: (key) => sectionIndexByKey[key],
      separatorBuilder: (context, index) {
        final nextIndex = index + 1;
        final crossesSection =
            (hasRootDecisions && nextIndex == decisionEnd) ||
            (tree.agents.isNotEmpty && nextIndex == agentEnd);
        final separatesAgents =
            sections[index].isAgent || sections[nextIndex].isAgent;
        if (!crossesSection && !separatesAgents) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AcpCardMetrics.inset,
            vertical: FluttyTheme.spacingXs,
          ),
          child: Divider(height: 1, thickness: 1, color: surfaces.rowDivider),
        );
      },
      itemBuilder: (context, index) => sections[index].widget,
    );

    final monitored = NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        _syncScrollMetrics(notification.metrics);
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          _syncScrollMetrics(notification.metrics);
          return false;
        },
        child: Scrollbar(
          controller: _scrollController,
          thumbVisibility: _isScrollable,
          thickness: 3,
          radius: const Radius.circular(2),
          child: list,
        ),
      ),
    );

    final bottomPad = widget.padding.resolve(Directionality.of(context)).bottom;
    final fadeHeight = (bottomPad > 12 ? math.min(28, bottomPad) : 20)
        .toDouble();

    final content = Stack(
      children: [
        monitored,
        if (_canScrollDown)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: fadeHeight,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [background.withValues(alpha: 0), background],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    if (widget.maxHeight == null) return content;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight!),
      child: content,
    );
  }
}

/// Maximum visual indentation depth for nested subagent trees so deep chains
/// preserve a comfortable text column on narrow mobile widths.
const int _kMaxVisualNestDepth = 3;

/// Leading icon center X for tree depth [level] (0 = top-level agent).
double _treeRailX(int level) =>
    AcpCardMetrics.inset +
    AcpCardMetrics.leadingExtent / 2 +
    level * AcpCardMetrics.textIndent;

IconData _activityIcon(AcpOngoingItem item) => switch (item.kind) {
  AcpActivityKind.subagent => Icons.account_tree_outlined,
  AcpActivityKind.terminal => Icons.terminal,
  AcpActivityKind.tool => item.toolKind?.icon ?? Icons.build_outlined,
  AcpActivityKind.decision => Icons.front_hand_outlined,
  AcpActivityKind.background => Icons.terminal,
  AcpActivityKind.watch => Icons.visibility_outlined,
  AcpActivityKind.schedule => Icons.schedule_outlined,
  AcpActivityKind.swarm => Icons.hub_outlined,
};

/// Optical width and height of the 14dp leading icon rendered for [item],
/// derived from each Material glyph's 24×24 viewBox bounds so tree branch
/// elbows terminate at a uniform gap from every glyph's left ink edge.
Size _activityLeadingVisualSize(AcpOngoingItem item) =>
    switch (_activityIcon(item)) {
      Icons.front_hand_outlined => const Size(8.7, 12.2),
      Icons.search => const Size(10.2, 10.2),
      Icons.visibility_outlined => const Size(12.8, 9),
      Icons.edit_outlined ||
      Icons.build_outlined ||
      Icons.description_outlined ||
      Icons.find_in_page_outlined ||
      Icons.language => const Size(10.5, 10.5),
      _ => const Size(11.7, 11.7),
    };

String _phaseStatusLabel(AcpOngoingItem item) => switch (item.phase) {
  AcpActivityPhase.needsInput => 'Needs input',
  AcpActivityPhase.running =>
    item.kind == AcpActivityKind.background ? 'Background' : 'Running',
  AcpActivityPhase.queued => 'Queued',
  AcpActivityPhase.waiting => switch (item.kind) {
    AcpActivityKind.schedule => 'Scheduled',
    AcpActivityKind.swarm => 'Active',
    _ => 'Watching',
  },
};

bool _isDwellableForegroundTool(AcpOngoingItem item) =>
    (item.kind == AcpActivityKind.tool ||
        item.kind == AcpActivityKind.terminal) &&
    (item.phase == AcpActivityPhase.running ||
        item.phase == AcpActivityPhase.queued) &&
    item.startedAt != null;

/// Renders a top-level ongoing activity item owned by the root agent.
class _TopLevelActivityRow extends StatelessWidget {
  const _TopLevelActivityRow({
    required this.item,
    required this.background,
    required this.secondary,
    required this.onSelect,
    required this.onStop,
  });

  final AcpOngoingItem item;
  final Color background;
  final Color secondary;
  final ValueChanged<AcpActivityTarget> onSelect;
  final ValueChanged<String>? onStop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final iconColor = item.phase == AcpActivityPhase.needsInput
        ? legibleColor(colors.error, background: background)
        : colors.onSurfaceVariant;
    return InkWell(
      onTap: () => onSelect(item.target),
      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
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
                  _activityIcon(item),
                  size: AcpCardMetrics.leadingExtent,
                  color: iconColor,
                ),
              ),
              const SizedBox(width: AcpCardMetrics.leadingGap),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: item.titleIsCommand
                          ? FluttyTheme.monoStyle.copyWith(
                              fontSize: 13,
                              color: colors.onSurface,
                            )
                          : theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurface,
                              fontWeight: FontWeight.w500,
                            ),
                    ),
                    _topLevelDetailText(context, item, secondary),
                  ],
                ),
              ),
              const SizedBox(width: FluttyTheme.spacingSm),
              if ((item.sessionId, onStop) case (
                final child?,
                final stopCallback?,
              ))
                AcpSubagentStopButton(
                  name: item.title,
                  stop: item.stop,
                  surface: background,
                  onStop: () => stopCallback(child),
                ),
              SizedBox(
                width: AcpCardMetrics.disclosureSize,
                child: Center(
                  child: Icon(
                    Icons.chevron_right,
                    size: AcpCardMetrics.disclosureSize,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _topLevelDetailText(
  BuildContext context,
  AcpOngoingItem item,
  Color secondary,
) {
  final theme = Theme.of(context);
  final baseStyle = theme.textTheme.bodySmall?.copyWith(color: secondary);
  final raw = _detailWithEnd(context, item);
  String? monoSegment;
  if (item.subtitleIsMono &&
      item.subtitle != null &&
      item.subtitle!.isNotEmpty) {
    monoSegment = item.subtitle;
  } else if (item.kind == AcpActivityKind.background &&
      !item.titleIsCommand &&
      raw.startsWith('Background command · ')) {
    final candidate = raw.substring('Background command · '.length);
    if (candidate.isNotEmpty && candidate != 'Running') {
      monoSegment = candidate;
    }
  }
  if (monoSegment != null) {
    final start = raw.indexOf(monoSegment);
    if (start >= 0) {
      final prefix = raw.substring(0, start);
      final suffix = raw.substring(start + monoSegment.length);
      final monoStyle = AcpChatTypography.monoStyleOf(context)
          .copyWith(fontSize: 11, color: secondary);
      final singleLineCommand = suffix.isEmpty;
      return Text.rich(
        TextSpan(
          style: baseStyle,
          children: [
            if (prefix.isNotEmpty) TextSpan(text: prefix),
            TextSpan(text: monoSegment, style: monoStyle),
            if (suffix.isNotEmpty) TextSpan(text: suffix),
          ],
        ),
        maxLines: singleLineCommand ? 1 : 2,
        softWrap: !singleLineCommand,
        overflow: TextOverflow.ellipsis,
      );
    }
  }
  return Text(
    raw,
    maxLines: 2,
    overflow: TextOverflow.ellipsis,
    style: baseStyle,
  );
}

/// Renders one subagent and its nested child subagents and subtasks, applying
/// appear dwell and hide grace to brand-new ephemeral foreground tool calls so
/// rapid bursts never bounce sibling Stop buttons.
class _OngoingAgentSubtree extends StatefulWidget {
  const _OngoingAgentSubtree({
    required this.node,
    required this.depth,
    required this.isLast,
    required this.ancestorContinuations,
    required this.background,
    required this.secondary,
    required this.railColor,
    required this.childPlanProgress,
    required this.onOpenAgent,
    required this.onSelect,
    required this.onStop,
    super.key,
  });

  final AcpOngoingAgentNode node;
  final int depth;
  final bool isLast;
  final List<bool> ancestorContinuations;
  final Color background;
  final Color secondary;
  final Color railColor;
  final Map<String, ({int done, int total})> childPlanProgress;
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;
  final ValueChanged<AcpActivityTarget> onSelect;
  final ValueChanged<String>? onStop;

  @override
  State<_OngoingAgentSubtree> createState() => _OngoingAgentSubtreeState();
}

class _OngoingAgentSubtreeState extends State<_OngoingAgentSubtree> {
  final Map<String, Timer> _appearTimers = <String, Timer>{};
  final Set<String> _revealedKeys = <String>{};
  Timer? _hideTimer;
  List<AcpOngoingItem> _retainedEphemeral = const [];
  bool _holdingHiddenEphemeral = false;

  static String _itemKey(AcpOngoingItem item) => switch (item.target) {
    AcpActivityEntryTarget(:final id) => 'entry:$id',
    AcpActivityTerminalTarget(:final terminal) =>
      'term:${terminal.sessionId}:${terminal.terminalId}',
    AcpActivityDetailsTarget(:final title) => 'details:$title',
    AcpActivityRequestTarget(:final key) => 'req:$key',
  };

  bool get _agentWorking {
    final lower = widget.node.agent.statusLabel.trim().toLowerCase();
    return (widget.node.agent.toolActivity?.running ?? false) ||
        lower == 'running' ||
        lower == 'working';
  }

  @override
  void initState() {
    super.initState();
    _syncTimers(initial: true);
  }

  @override
  void didUpdateWidget(covariant _OngoingAgentSubtree oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimers(initial: false);
  }

  @override
  void dispose() {
    for (final timer in _appearTimers.values) {
      timer.cancel();
    }
    _appearTimers.clear();
    _hideTimer?.cancel();
    super.dispose();
  }

  List<AcpOngoingItem> _visibleItems() {
    final visible = <AcpOngoingItem>[];
    for (final item in widget.node.items) {
      if (!_isDwellableForegroundTool(item) ||
          _revealedKeys.contains(_itemKey(item))) {
        visible.add(item);
      }
    }
    if (visible.isEmpty &&
        _holdingHiddenEphemeral &&
        _retainedEphemeral.isNotEmpty) {
      return _retainedEphemeral;
    }
    return visible;
  }

  void _syncTimers({required bool initial}) {
    final now = DateTime.now();
    final currentDwellKeys = <String>{};
    final currentVisibleEphemeral = <AcpOngoingItem>[];

    for (final item in widget.node.items) {
      if (!_isDwellableForegroundTool(item)) continue;
      final key = _itemKey(item);
      currentDwellKeys.add(key);
      if (_revealedKeys.contains(key)) {
        currentVisibleEphemeral.add(item);
        continue;
      }
      if (_appearTimers.containsKey(key)) continue;
      if (initial) {
        _revealedKeys.add(key);
        currentVisibleEphemeral.add(item);
        continue;
      }
      final elapsed = now.difference(item.startedAt!);
      if (elapsed >= kAcpLiveToolTickerAppearDelay) {
        _revealedKeys.add(key);
        currentVisibleEphemeral.add(item);
      } else {
        final remaining = elapsed.isNegative
            ? kAcpLiveToolTickerAppearDelay
            : kAcpLiveToolTickerAppearDelay - elapsed;
        _appearTimers[key] = Timer(remaining, () {
          _appearTimers.remove(key);
          if (!mounted) return;
          setState(() {
            _revealedKeys.add(key);
            _syncTimers(initial: false);
          });
        });
      }
    }

    _revealedKeys.removeWhere((key) => !currentDwellKeys.contains(key));
    for (final stale in _appearTimers.keys.toList(growable: false)) {
      if (!currentDwellKeys.contains(stale)) {
        _appearTimers.remove(stale)?.cancel();
      }
    }

    if (currentVisibleEphemeral.isNotEmpty) {
      _hideTimer?.cancel();
      _hideTimer = null;
      _holdingHiddenEphemeral = false;
      _retainedEphemeral = currentVisibleEphemeral;
      return;
    }

    final hasImmediateOther =
        widget.node.subagents.isNotEmpty ||
        widget.node.items.any((item) => !_isDwellableForegroundTool(item));

    if (!initial &&
        !hasImmediateOther &&
        _retainedEphemeral.isNotEmpty &&
        _agentWorking) {
      _holdingHiddenEphemeral = true;
      _hideTimer ??= Timer(kAcpLiveToolTickerHideDelay, () {
        _hideTimer = null;
        if (!mounted) return;
        setState(() {
          _holdingHiddenEphemeral = false;
          _retainedEphemeral = const [];
        });
      });
    } else {
      _hideTimer?.cancel();
      _hideTimer = null;
      _holdingHiddenEphemeral = false;
      _retainedEphemeral = const [];
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleItems = _visibleItems();
    final node = widget.node;

    // Order direct children inside this agent:
    // 1. Direct needsInput decisions
    // 2. Nested subagents that need input
    // 3. Direct active / queued / waiting subtasks
    // 4. Remaining nested subagents
    final directUrgent = <AcpOngoingItem>[];
    final directWork = <AcpOngoingItem>[];
    for (final item in visibleItems) {
      switch (item.phase) {
        case AcpActivityPhase.needsInput:
          directUrgent.add(item);
        case AcpActivityPhase.running ||
            AcpActivityPhase.queued ||
            AcpActivityPhase.waiting:
          directWork.add(item);
      }
    }
    final urgentSubagents = [
      for (final child in node.subagents)
        if (child.needsInput) child,
    ];
    final regularSubagents = [
      for (final child in node.subagents)
        if (!child.needsInput) child,
    ];

    final orderedChildren = <Object>[
      ...directUrgent,
      ...urgentSubagents,
      ...directWork,
      ...regularSubagents,
    ];
    final hasVisibleChildren = orderedChildren.isNotEmpty;
    final visualDepth = math.min(widget.depth, _kMaxVisualNestDepth);
    final childDepth = widget.depth + 1;
    final childVisualDepth = math.min(childDepth, _kMaxVisualNestDepth);
    final nextAncestors = widget.depth == 0
        ? const <bool>[]
        : [
            ...widget.ancestorContinuations,
            if (widget.depth < _kMaxVisualNestDepth) !widget.isLast,
          ];

    final progress = node.agent.sessionId == null
        ? null
        : widget.childPlanProgress[node.agent.sessionId!];
    final agentRow = AcpSubagentActions(
      onStop: widget.onStop,
      onOpen: AcpSubagentActions.maybeOf(context)?.onOpen,
      child: AcpSubagentRow(
        agent: node.agent,
        surface: widget.background,
        taskProgress: progress,
        showToolActivity: false,
        compact: widget.depth > 0,
        onTap: () => widget.onOpenAgent(node.agent),
      ),
    );

    final leadingVisualSize = acpSubagentLeadingVisualSize(
      node.agent,
      compact: widget.depth > 0,
    );
    final header = widget.depth == 0
        ? CustomPaint(
            painter: hasVisibleChildren
                ? _RootStemPainter(
                    railX: _treeRailX(0),
                    leadingVisualHeight: leadingVisualSize.height,
                    color: widget.railColor,
                  )
                : null,
            child: agentRow,
          )
        : CustomPaint(
            painter: _TreeBranchPainter(
              visualDepth: visualDepth,
              ancestorContinuations: widget.ancestorContinuations,
              isLast: widget.isLast,
              hasChildren: hasVisibleChildren && childVisualDepth > visualDepth,
              leadingVisualSize: leadingVisualSize,
              color: widget.railColor,
            ),
            child: Padding(
              padding: EdgeInsets.only(
                left: visualDepth * AcpCardMetrics.textIndent,
              ),
              child: agentRow,
            ),
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        AcpToolExpandTransition.builder(
          expanded: hasVisibleChildren,
          childBuilder: (context) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < orderedChildren.length; i++)
                switch (orderedChildren[i]) {
                  final AcpOngoingAgentNode childNode => _OngoingAgentSubtree(
                    key: ValueKey(
                      'acp-agent-tree-${childNode.agent.launchToolCallId}',
                    ),
                    node: childNode,
                    depth: childDepth,
                    isLast: i == orderedChildren.length - 1,
                    ancestorContinuations: nextAncestors,
                    background: widget.background,
                    secondary: widget.secondary,
                    railColor: widget.railColor,
                    childPlanProgress: widget.childPlanProgress,
                    onOpenAgent: widget.onOpenAgent,
                    onSelect: widget.onSelect,
                    onStop: widget.onStop,
                  ),
                  final AcpOngoingItem item => _NestedActivityRow(
                    item: item,
                    visualDepth: childVisualDepth,
                    ancestorContinuations: nextAncestors,
                    isLast: i == orderedChildren.length - 1,
                    background: widget.background,
                    secondary: widget.secondary,
                    railColor: widget.railColor,
                    onSelect: widget.onSelect,
                  ),
                  _ => const SizedBox.shrink(),
                },
            ],
          ),
        ),
      ],
    );
  }
}

/// A subtask nested beneath the subagent that is running or waiting on it.
class _NestedActivityRow extends StatelessWidget {
  const _NestedActivityRow({
    required this.item,
    required this.visualDepth,
    required this.ancestorContinuations,
    required this.isLast,
    required this.background,
    required this.secondary,
    required this.railColor,
    required this.onSelect,
  });

  final AcpOngoingItem item;
  final int visualDepth;
  final List<bool> ancestorContinuations;
  final bool isLast;
  final Color background;
  final Color secondary;
  final Color railColor;
  final ValueChanged<AcpActivityTarget> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final subtitle = _nestedSubtitle(context, item);
    final statusLabel = _phaseStatusLabel(item);
    final isNeedsInput = item.phase == AcpActivityPhase.needsInput;
    final isRunning = item.phase == AcpActivityPhase.running;

    final statusColor = isNeedsInput
        ? legibleColor(colors.error, background: background)
        : isRunning
        ? legibleColor(colors.primary, background: background)
        : secondary;
    final iconColor = isNeedsInput
        ? statusColor
        : isRunning
        ? legibleColor(colors.primary, background: background)
        : colors.onSurfaceVariant;

    final titleStyle = item.titleIsCommand
        ? monoStyle.copyWith(
            fontSize: 12.5,
            color: colors.onSurface,
            fontWeight: FontWeight.w500,
          )
        : theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurface,
            fontWeight: FontWeight.w500,
          );
    final subtitleStyle = item.subtitleIsMono
        ? monoStyle.copyWith(fontSize: 11.5, color: secondary)
        : theme.textTheme.bodySmall?.copyWith(color: secondary);
    final statusStyle = monoStyle.copyWith(
      fontSize: 11.5,
      fontWeight: isNeedsInput || isRunning ? FontWeight.w600 : FontWeight.w500,
      color: statusColor,
    );

    final stackStatus =
        MediaQuery.textScalerOf(context).scale(1) >=
        kAcpStackStatusTextScaleThreshold;
    final verticalPad = subtitle == null && !stackStatus ? 10.0 : 8.0;
    final indent = visualDepth * AcpCardMetrics.textIndent;

    return CustomPaint(
      painter: _TreeBranchPainter(
        visualDepth: visualDepth,
        ancestorContinuations: ancestorContinuations,
        isLast: isLast,
        hasChildren: false,
        leadingVisualSize: _activityLeadingVisualSize(item),
        color: railColor,
      ),
      child: Padding(
        padding: EdgeInsets.only(left: indent),
        child: Semantics(
          button: true,
          label: [item.title, ?subtitle, statusLabel].join(', '),
          excludeSemantics: true,
          onTap: () => onSelect(item.target),
          child: InkWell(
            onTap: () => onSelect(item.target),
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  AcpCardMetrics.inset,
                  verticalPad,
                  AcpCardMetrics.inset,
                  verticalPad,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) => Row(
                    children: [
                      AcpCardLeading(
                        child: Icon(
                          _activityIcon(item),
                          size: 14,
                          color: iconColor,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              item.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                            if (subtitle != null) ...[
                              const SizedBox(height: 2),
                              if (item.subtitleIsMono)
                                _MonoEllipsisText(
                                  text: subtitle,
                                  style: subtitleStyle,
                                )
                              else
                                _SummarySegmentsText(
                                  label: subtitle,
                                  style: subtitleStyle,
                                ),
                            ],
                            if (stackStatus) ...[
                              const SizedBox(height: 2),
                              Text(
                                statusLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: statusStyle,
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (!stackStatus) ...[
                        const SizedBox(width: FluttyTheme.spacingSm),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: constraints.maxWidth * .36,
                          ),
                          child: Text(
                            statusLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: statusStyle,
                          ),
                        ),
                      ],
                      const SizedBox(width: FluttyTheme.spacingXs),
                      SizedBox(
                        width: AcpCardMetrics.disclosureSize,
                        child: Center(
                          child: Icon(
                            Icons.chevron_right,
                            size: 16,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Single-line monospace text that attaches `…` flush to the last visible
/// character, stripping trailing whitespace and dangling flag/operator tokens
/// (`-`, `--`, `&`, `&&`, `|`, `||`) so truncated commands never show a detached
/// ellipsis or bare `-…`.
class _MonoEllipsisText extends StatelessWidget {
  const _MonoEllipsisText({required this.text, required this.style});

  final String text;
  final TextStyle? style;

  static String _cleanPrefix(String value) {
    var out = value.trimRight();
    while (out.isNotEmpty) {
      if (out.endsWith(' -') ||
          out.endsWith(' --') ||
          out.endsWith(' &') ||
          out.endsWith(' &&') ||
          out.endsWith(' |') ||
          out.endsWith(' ||')) {
        final cut = out.lastIndexOf(' ');
        out = cut > 0 ? out.substring(0, cut).trimRight() : '';
      } else {
        break;
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        if (!maxWidth.isFinite || maxWidth <= 0) {
          return Text(
            text,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        }
        double measure(String value) {
          final painter = TextPainter(
            text: TextSpan(text: value, style: effectiveStyle),
            textDirection: direction,
            textScaler: scaler,
            maxLines: 1,
          )..layout();
          return painter.width;
        }

        if (measure(text) <= maxWidth) {
          return Text(text, maxLines: 1, softWrap: false, style: style);
        }

        final clusters = text.characters.toList(growable: false);
        var low = 0;
        var high = clusters.length;
        while (low < high) {
          final mid = (low + high + 1) ~/ 2;
          final candidate = '${clusters.sublist(0, mid).join()}…';
          if (measure(candidate) <= maxWidth) {
            low = mid;
          } else {
            high = mid - 1;
          }
        }
        final rawPrefix = clusters.sublist(0, low).join();
        final cleaned = _cleanPrefix(rawPrefix);
        final display = cleaned.isEmpty ? rawPrefix.trimRight() : cleaned;
        return Text(
          '$display…',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.clip,
          style: style,
        );
      },
    );
  }
}

/// Paints the short downward connector stem from beneath a top-level parent
/// agent's leading mark to its first nested child row.
class _RootStemPainter extends CustomPainter {
  const _RootStemPainter({
    required this.railX,
    required this.leadingVisualHeight,
    required this.color,
  });

  final double railX;
  final double leadingVisualHeight;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final stemTop = math.min(
      size.height - 2,
      size.height / 2 + leadingVisualHeight / 2 + 4,
    );
    if (stemTop >= size.height) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.butt;
    canvas.drawLine(Offset(railX, stemTop), Offset(railX, size.height), paint);
  }

  @override
  bool shouldRepaint(covariant _RootStemPainter oldDelegate) =>
      railX != oldDelegate.railX ||
      leadingVisualHeight != oldDelegate.leadingVisualHeight ||
      color != oldDelegate.color;
}

/// Paints crisp 1px terminal-native tree connectors (ancestor spines, branch
/// elbow, and optional child stem) for a nested row in the subagent panel.
class _TreeBranchPainter extends CustomPainter {
  const _TreeBranchPainter({
    required this.visualDepth,
    required this.ancestorContinuations,
    required this.isLast,
    required this.hasChildren,
    required this.leadingVisualSize,
    required this.color,
  });

  final int visualDepth;
  final List<bool> ancestorContinuations;
  final bool isLast;
  final bool hasChildren;
  final Size leadingVisualSize;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    for (var level = 0; level < ancestorContinuations.length; level++) {
      if (!ancestorContinuations[level]) continue;
      final x = _treeRailX(level);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }

    final parentX = _treeRailX(visualDepth - 1);
    final ownX = _treeRailX(visualDepth);
    final elbowY = size.height / 2;
    final branchEndX = math.max(
      parentX + 2,
      ownX - leadingVisualSize.width / 2 - 3.3,
    );
    final double radius = math.min(
      5,
      math.min(elbowY, math.max(0, branchEndX - parentX)),
    );

    if (isLast) {
      final path = Path()
        ..moveTo(parentX, 0)
        ..lineTo(parentX, elbowY - radius)
        ..quadraticBezierTo(parentX, elbowY, parentX + radius, elbowY)
        ..lineTo(branchEndX, elbowY);
      canvas.drawPath(path, paint);
    } else {
      canvas.drawLine(Offset(parentX, 0), Offset(parentX, size.height), paint);
      final branch = Path()
        ..moveTo(parentX, math.max(0, elbowY - radius))
        ..quadraticBezierTo(parentX, elbowY, parentX + radius, elbowY)
        ..lineTo(branchEndX, elbowY);
      canvas.drawPath(branch, paint);
    }

    if (hasChildren) {
      final stemTop = math.min(
        size.height - 2,
        elbowY + leadingVisualSize.height / 2 + 4,
      );
      if (stemTop < size.height) {
        canvas.drawLine(
          Offset(ownX, stemTop),
          Offset(ownX, size.height),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _TreeBranchPainter oldDelegate) =>
      visualDepth != oldDelegate.visualDepth ||
      isLast != oldDelegate.isLast ||
      hasChildren != oldDelegate.hasChildren ||
      leadingVisualSize != oldDelegate.leadingVisualSize ||
      color != oldDelegate.color ||
      !_boolListEquals(
        ancestorContinuations,
        oldDelegate.ancestorContinuations,
      );

  static bool _boolListEquals(List<bool> a, List<bool> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Formats the concise subtitle for a subtask nested beneath its owning
/// subagent, omitting redundant owner-name prefixes.
String? _nestedSubtitle(BuildContext context, AcpOngoingItem item) {
  final parts = <String>[];
  final base = item.subtitle?.trim();
  if (base != null && base.isNotEmpty) {
    parts.add(base);
  }
  final until = item.until;
  if (until != null) {
    final time = MaterialLocalizations.of(context)
        .formatTimeOfDay(TimeOfDay.fromDateTime(until.toLocal()));
    final verb = item.kind == AcpActivityKind.schedule ? 'Fires at' : 'Ends by';
    parts.add('$verb $time');
  }
  if (parts.isEmpty) return null;
  return parts.join(' · ');
}

/// Thumb-reachable overview of live work and agent tasks above the composer
/// when no MonkeyMux bottom handle bar is hosting the chip.
class AcpOngoingActivityBar extends StatefulWidget {
  /// Creates a disclosure above the composer.
  const AcpOngoingActivityBar({
    required this.items,
    required this.agents,
    required this.onOpenAgent,
    required this.onSelect,
    required this.maxDetailHeight,
    this.board = AcpTaskBoard.empty,
    this.turnActive = true,
    this.isLive = true,
    this.onStop,
    this.onExpandAllTasks,
    this.onOpenLocation,
    this.onTapLink,
    this.onOpenChildSession,
    super.key,
  });

  /// Retained child conversations, including finished work.
  final List<AcpSubagentTranscriptEntry> agents;

  /// Current session task board.
  final AcpTaskBoard board;

  /// Whether the agent turn is currently active.
  final bool turnActive;

  /// Whether the session is attached and ready.
  final bool isLive;

  /// Opens the same child window as its parent transcript row.
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;

  /// Current activities, with decisions first.
  final List<AcpOngoingItem> items;

  /// Opens the corresponding transcript row, decision or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Available vertical space for the scrollable list.
  final double maxDetailHeight;

  /// Stops the subagent with this child session ID; null hides Stop.
  final ValueChanged<String>? onStop;

  /// Opens the full agent-work/tasks modal sheet from the compact task preview.
  final VoidCallback? onExpandAllTasks;

  /// Opens a remote plan file referenced by a file plan.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Opens a web plan link using the chat link policy.
  final MarkdownTapLinkCallback? onTapLink;

  /// Opens a child subagent conversation from a child-only plan.
  final ValueChanged<String>? onOpenChildSession;

  @override
  State<AcpOngoingActivityBar> createState() => _AcpOngoingActivityBarState();
}

class _AcpOngoingActivityBarState extends State<AcpOngoingActivityBar> {
  bool _expanded = false;

  @override
  void didUpdateWidget(AcpOngoingActivityBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final summary = resolveAcpOngoingActivitySummary(
      items: widget.items,
      agents: widget.agents,
      board: widget.board,
      turnActive: widget.turnActive,
    );
    if (summary == null) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    final agents = widget.agents;
    final board = widget.board;
    final summary = resolveAcpOngoingActivitySummary(
      items: items,
      agents: agents,
      board: board,
      turnActive: widget.turnActive,
    );
    if (summary == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final surface = resolveAcpFloatingSurfaceColor(colors);
    final iconColor = summary.needsInput
        ? legibleColor(colors.error, background: surface)
        : summary.muted
        ? colors.onSurfaceVariant
        : legibleColor(colors.primary, background: surface);
    final labelStyle = (theme.textTheme.labelLarge ?? const TextStyle())
        .copyWith(
          fontWeight: FontWeight.w600,
          color: summary.muted ? colors.onSurfaceVariant : colors.onSurface,
        );
    final monoStyle = AcpChatTypography.monoStyleOf(context).copyWith(
      fontSize: (labelStyle.fontSize ?? 14) - 1,
      fontWeight: FontWeight.w600,
    );
    final hasActivityRows = items.isNotEmpty || agents.isNotEmpty;
    final hasTaskRows = board.isNotEmpty;
    void toggleExpanded() => setState(() => _expanded = !_expanded);

    // A rounded card the width of the composer surface below it, floating
    // over the transcript like the composer does.
    return AcpFloatingSurface(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            expanded: _expanded,
            label: summary.plainText,
            excludeSemantics: true,
            onTap: toggleExpanded,
            child: InkWell(
              onTap: toggleExpanded,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  // The transcript cards' columns: icon, text and chevron
                  // line up with every card above the bar.
                  padding: const EdgeInsets.symmetric(
                    horizontal: AcpCardMetrics.inset,
                  ),
                  child: Row(
                    children: [
                      AcpCardLeading(
                        child: Icon(
                          summary.icon,
                          size: AcpCardMetrics.leadingExtent,
                          color: iconColor,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Text.rich(
                          buildAcpActivitySummarySpan(
                            label: summary.label,
                            counter: summary.counter,
                            counterLeads: summary.counterLeads,
                            labelStyle: labelStyle,
                            monoStyle: monoStyle,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: FluttyTheme.spacingSm),
                      Icon(
                        _expanded ? Icons.expand_more : Icons.expand_less,
                        size: AcpCardMetrics.disclosureSize,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded)
            if (hasTaskRows)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: widget.maxDetailHeight),
                child: SingleChildScrollView(
                  primary: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Divider(height: 1),
                      AcpTaskSection(
                        board: board,
                        compact: true,
                        isLive: widget.isLive,
                        surfaceColor: surface,
                        onShowInChat: (target) {
                          setState(() => _expanded = false);
                          widget.onSelect(target);
                        },
                        onOpenLocation: widget.onOpenLocation == null
                            ? null
                            : (location) {
                                setState(() => _expanded = false);
                                widget.onOpenLocation!(location);
                              },
                        onTapLink: widget.onTapLink == null
                            ? null
                            : (text, href, title) {
                                setState(() => _expanded = false);
                                widget.onTapLink!(text, href, title);
                              },
                        onOpenChildSession: widget.onOpenChildSession == null
                            ? null
                            : (childId) {
                                setState(() => _expanded = false);
                                widget.onOpenChildSession!(childId);
                              },
                        onExpandAll: widget.onExpandAllTasks == null
                            ? null
                            : () {
                                setState(() => _expanded = false);
                                widget.onExpandAllTasks!();
                              },
                      ),
                      if (hasActivityRows) ...[
                        const Divider(height: 1),
                        AcpOngoingActivityList(
                          items: items,
                          agents: agents,
                          childPlanProgress: board.childProgressBySessionId,
                          physics: const NeverScrollableScrollPhysics(),
                          surfaceColor: surface,
                          onStop: widget.onStop,
                          onOpenAgent: (agent) {
                            setState(() => _expanded = false);
                            widget.onOpenAgent(agent);
                          },
                          onSelect: (target) {
                            setState(() => _expanded = false);
                            widget.onSelect(target);
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              )
            else
              AcpOngoingActivityList(
                items: items,
                agents: agents,
                childPlanProgress: board.childProgressBySessionId,
                maxHeight: widget.maxDetailHeight,
                surfaceColor: surface,
                onStop: widget.onStop,
                onOpenAgent: (agent) {
                  setState(() => _expanded = false);
                  widget.onOpenAgent(agent);
                },
                onSelect: (target) {
                  setState(() => _expanded = false);
                  widget.onSelect(target);
                },
              ),
        ],
      ),
    );
  }
}

/// Appends the latest time an activity with no reported end can still run, or
/// when a scheduled wakeup fires.
String _detailWithEnd(BuildContext context, AcpOngoingItem item) {
  final until = item.until;
  if (until == null) return item.detail;
  final time = MaterialLocalizations.of(context)
      .formatTimeOfDay(TimeOfDay.fromDateTime(until.toLocal()));
  final verb = item.kind == AcpActivityKind.schedule ? 'Fires at' : 'Ends by';
  return '${item.detail} · $verb $time';
}
