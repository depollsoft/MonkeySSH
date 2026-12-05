import 'dart:async';

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import '../models/acp_task_board.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_floating_surface.dart';
import 'acp_subagent_controls.dart';
import 'acp_subagent_row.dart';
import 'acp_task_section.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;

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
        ? (first?.kind == AcpActivityKind.schedule
              ? Icons.schedule_outlined
              : Icons.visibility_outlined)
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

/// Scrollable list of active decisions, tools, terminals, background work, and
/// subagents shared by [AcpOngoingActivityBar] and [AcpAgentWorkSheet].
class AcpOngoingActivityList extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final background = surfaceColor ?? colors.surfaceContainerLow;
    final secondary = legibleColor(
      Color.lerp(colors.onSurface, background, .32)!,
      background: background,
    );
    // Each listed agent already opens its window. Keep other work, including
    // tools running inside a child and activities whose history was trimmed.
    final activities = items
        .where((item) => item.kind != AcpActivityKind.subagent)
        .toList();
    final firstAgent = activities
        .takeWhile((item) => item.phase == AcpActivityPhase.needsInput)
        .length;
    final list = ListView.builder(
      primary: false,
      shrinkWrap: shrinkWrap,
      physics: physics,
      padding: padding,
      itemCount: activities.length + agents.length,
      itemBuilder: (context, index) {
        if (index >= firstAgent && index < firstAgent + agents.length) {
          final agent = agents[index - firstAgent];
          final progress = agent.sessionId == null
              ? null
              : childPlanProgress[agent.sessionId!];
          // The bar's Stop reaches a listed agent's row the same
          // way the transcript's does.
          return AcpSubagentActions(
            onStop: onStop,
            onOpen: AcpSubagentActions.maybeOf(context)?.onOpen,
            child: AcpSubagentRow(
              agent: agent,
              surface: background,
              taskProgress: progress,
              onTap: () => onOpenAgent(agent),
            ),
          );
        }
        final item =
            activities[index < firstAgent ? index : index - agents.length];
        final icon = switch (item.kind) {
          AcpActivityKind.subagent => Icons.account_tree_outlined,
          AcpActivityKind.terminal => Icons.terminal,
          AcpActivityKind.tool => Icons.build_outlined,
          AcpActivityKind.decision => Icons.front_hand_outlined,
          AcpActivityKind.background => Icons.terminal,
          AcpActivityKind.watch => Icons.visibility_outlined,
          AcpActivityKind.schedule => Icons.schedule_outlined,
        };
        return InkWell(
          onTap: () => onSelect(item.target),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AcpCardMetrics.inset,
              vertical: 8,
            ),
            child: Row(
              children: [
                AcpCardLeading(
                  child: Icon(
                    icon,
                    size: AcpCardMetrics.leadingExtent,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: AcpCardMetrics.leadingGap),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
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
                      Text(
                        _detailWithEnd(context, item),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: secondary,
                        ),
                      ),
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
                    onStop: () => stopCallback(child),
                  ),
                Icon(
                  Icons.chevron_right,
                  size: AcpCardMetrics.disclosureSize,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        );
      },
    );
    if (maxHeight == null) return list;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight!),
      child: list,
    );
  }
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
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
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
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.maxDetailHeight),
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (hasTaskRows) ...[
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
                    ],
                    if (hasTaskRows && hasActivityRows)
                      const Divider(height: 1),
                    if (hasActivityRows)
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
                ),
              ),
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
