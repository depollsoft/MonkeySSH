import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import '../models/acp_timeline.dart';
import 'acp_floating_surface.dart';
import 'acp_subagent_controls.dart';
import 'acp_subagent_row.dart';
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

/// Whether [items] and [agents] contain anything beyond ephemeral foreground
/// tool or terminal execution (for example decisions needing input, subagents,
/// plans, background commands, watches, or schedules).
bool acpOngoingActivityRequiresImmediateDisplay({
  required List<AcpOngoingItem> items,
  required List<AcpSubagentTranscriptEntry> agents,
}) {
  if (agents.isNotEmpty) return true;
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
/// surfacing decisions, subagents, plans, and background work immediately.
class AcpDebouncedOngoingActivity extends StatefulWidget {
  /// Creates a debounced ongoing activity gate.
  const AcpDebouncedOngoingActivity({
    required this.items,
    required this.agents,
    required this.turnActive,
    required this.builder,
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

  bool get _hasActivity => widget.items.isNotEmpty || widget.agents.isNotEmpty;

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

/// Semantic summary of ongoing activities and subagents for header and chip UI.
@immutable
final class AcpOngoingActivitySummary {
  /// Creates an activity summary.
  const AcpOngoingActivitySummary({
    required this.label,
    required this.icon,
    required this.needsInput,
  });

  /// Short summary such as `1 queued`, `2 running`, or `1 subagent · 1 running`.
  final String label;

  /// Icon representing the highest-priority ongoing work.
  final IconData icon;

  /// Whether at least one activity needs user attention.
  final bool needsInput;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpOngoingActivitySummary &&
          other.label == label &&
          other.icon == icon &&
          other.needsInput == needsInput;

  @override
  int get hashCode => Object.hash(label, icon, needsInput);
}

/// Computes the header/chip summary for [items] and [agents], or `null` when
/// there is nothing to show.
AcpOngoingActivitySummary? resolveAcpOngoingActivitySummary({
  required List<AcpOngoingItem> items,
  required List<AcpSubagentTranscriptEntry> agents,
}) {
  if (items.isEmpty && agents.isEmpty) return null;
  final first = items.firstOrNull;
  final needsInput = first?.phase == AcpActivityPhase.needsInput;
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
      : first?.phase == AcpActivityPhase.plan
      ? Icons.checklist_rounded
      : first?.phase == AcpActivityPhase.waiting
      ? (switch (first?.kind) {
          AcpActivityKind.schedule => Icons.schedule_outlined,
          AcpActivityKind.swarm => Icons.hub_outlined,
          _ => Icons.visibility_outlined,
        })
      : Icons.graphic_eq_rounded;
  return AcpOngoingActivitySummary(
    label: label,
    icon: icon,
    needsInput: needsInput,
  );
}

/// Scrollable list of active tasks, plans, terminals, and subagents shared by
/// [AcpOngoingActivityBar] and the MonkeyMux activity bottom sheet.
class AcpOngoingActivityList extends StatelessWidget {
  /// Creates an activity list.
  const AcpOngoingActivityList({
    required this.items,
    required this.agents,
    required this.onOpenAgent,
    required this.onSelect,
    this.onStop,
    this.maxHeight,
    this.shrinkWrap = true,
    this.padding = EdgeInsets.zero,
    this.surfaceColor,
    super.key,
  });

  /// Retained child conversations, including finished work.
  final List<AcpSubagentTranscriptEntry> agents;

  /// Opens the same child window as its parent transcript row.
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;

  /// Current activities, with decisions first and checklists last.
  final List<AcpOngoingItem> items;

  /// Opens the corresponding transcript row, decision or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Stops the subagent with this child session ID; null hides Stop.
  final ValueChanged<String>? onStop;

  /// Optional maximum height constraint for the list.
  final double? maxHeight;

  /// Whether the list should shrink-wrap its contents.
  final bool shrinkWrap;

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
      padding: padding,
      itemCount: activities.length + agents.length,
      itemBuilder: (context, index) {
        if (index >= firstAgent && index < firstAgent + agents.length) {
          final agent = agents[index - firstAgent];
          // The bar's Stop reaches a listed agent's row the same
          // way the transcript's does.
          return AcpSubagentActions(
            onStop: onStop,
            onOpen: AcpSubagentActions.maybeOf(context)?.onOpen,
            child: AcpSubagentRow(
              agent: agent,
              surface: background,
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
          AcpActivityKind.checklist => Icons.checklist_rounded,
          AcpActivityKind.background => Icons.terminal,
          AcpActivityKind.watch => Icons.visibility_outlined,
          AcpActivityKind.schedule => Icons.schedule_outlined,
          AcpActivityKind.swarm => Icons.hub_outlined,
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
                        item.kind == AcpActivityKind.checklist
                            ? 'Plan · ${item.detail}'
                            : _detailWithEnd(context, item),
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

/// Thumb-reachable overview of the work still visible to this ACP client.
class AcpOngoingActivityBar extends StatefulWidget {
  /// Creates a disclosure above the composer.
  const AcpOngoingActivityBar({
    required this.items,
    required this.agents,
    required this.onOpenAgent,
    required this.onSelect,
    required this.maxDetailHeight,
    this.onStop,
    super.key,
  });

  /// Retained child conversations, including finished work.
  final List<AcpSubagentTranscriptEntry> agents;

  /// Opens the same child window as its parent transcript row.
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;

  /// Current activities, with decisions first and checklists last.
  final List<AcpOngoingItem> items;

  /// Opens the corresponding transcript row, decision or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Available vertical space for the scrollable list.
  final double maxDetailHeight;

  /// Stops the subagent with this child session ID; null hides Stop.
  final ValueChanged<String>? onStop;

  @override
  State<AcpOngoingActivityBar> createState() => _AcpOngoingActivityBarState();
}

class _AcpOngoingActivityBarState extends State<AcpOngoingActivityBar> {
  bool _expanded = false;

  @override
  void didUpdateWidget(AcpOngoingActivityBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.items.isEmpty && widget.agents.isEmpty) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    final agents = widget.agents;
    final summary = resolveAcpOngoingActivitySummary(
      items: items,
      agents: agents,
    );
    if (summary == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    // A rounded card the width of the composer surface below it, floating
    // over the transcript like the composer does.
    return AcpFloatingSurface(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            expanded: _expanded,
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
                          color: summary.needsInput
                              ? colors.error
                              : colors.primary,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Text(
                          summary.label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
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
            AcpOngoingActivityList(
              items: items,
              agents: agents,
              maxHeight: widget.maxDetailHeight,
              surfaceColor: resolveAcpFloatingSurfaceColor(colors),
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
