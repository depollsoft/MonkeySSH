import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import '../models/acp_task_board.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_ongoing_activity_bar.dart';
import 'acp_subagent_controls.dart';
import 'acp_task_section.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;

/// Which section [AcpAgentWorkSheet] should focus when opened.
enum AcpAgentWorkSection {
  /// Default entry from the live activity chip or bar.
  activity,

  /// Explicit entry from the `Tasks` overflow menu item or `All N tasks`.
  tasks,
}

/// Sectioned live modal sheet displaying decisions needing input, agent tasks
/// / plans, and running tools, terminals, background work, and subagents.
class AcpAgentWorkSheet extends StatefulWidget {
  /// Creates an agent work sheet.
  const AcpAgentWorkSheet({
    required this.items,
    required this.agents,
    required this.board,
    required this.turnActive,
    required this.isLive,
    required this.onOpenAgent,
    required this.onSelect,
    required this.onOpenLinkedSession,
    this.initialSection = AcpAgentWorkSection.activity,
    this.onStop,
    this.onOpenLocation,
    this.onTapLink,
    super.key,
  });

  /// Live activity items (decisions, tools, terminals, background work).
  final List<AcpOngoingItem> items;

  /// Retained child conversations.
  final List<AcpSubagentTranscriptEntry> agents;

  /// All agent task lists and plan documents in the session.
  final AcpTaskBoard board;

  /// Whether the agent turn is currently active.
  final bool turnActive;

  /// Whether the session is attached and ready.
  final bool isLive;

  /// Initial section to emphasize/scroll to on open.
  final AcpAgentWorkSection initialSection;

  /// Opens a subagent window.
  final ValueChanged<AcpSubagentTranscriptEntry> onOpenAgent;

  /// Opens a transcript entry, decision, or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Opens a linked child session by ID.
  final ValueChanged<String> onOpenLinkedSession;

  /// Stops a running subagent by child session ID.
  final ValueChanged<String>? onStop;

  /// Opens a remote plan file.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Opens a web plan URI using the chat link policy.
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<AcpAgentWorkSheet> createState() => _AcpAgentWorkSheetState();
}

class _AcpAgentWorkSheetState extends State<AcpAgentWorkSheet> {
  final GlobalKey _tasksSectionKey = GlobalKey();
  bool _scrolledInitialSection = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialSection == AcpAgentWorkSection.tasks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _scrolledInitialSection) return;
        _scrolledInitialSection = true;
        final ctx = _tasksSectionKey.currentContext;
        if (ctx != null) {
          Scrollable.ensureVisible(
            ctx,
            duration: (MediaQuery.maybeDisableAnimationsOf(ctx) ?? false)
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final surface = colors.surfaceContainerLow;
    final secondary = legibleColor(
      Color.lerp(colors.onSurface, surface, .34)!,
      background: surface,
    );
    final mono = AcpChatTypography.monoStyleOf(context);

    final decisions = widget.items
        .where((item) => item.phase == AcpActivityPhase.needsInput)
        .toList(growable: false);
    final liveWork = widget.items
        .where((item) => item.phase != AcpActivityPhase.needsInput)
        .toList(growable: false);
    final hasLiveWork = liveWork.isNotEmpty || widget.agents.isNotEmpty;
    final hasTasks = widget.board.isNotEmpty;
    final openedForTasks = widget.initialSection == AcpAgentWorkSection.tasks;

    final summary = resolveAcpOngoingActivitySummary(
      items: widget.items,
      agents: widget.agents,
      board: widget.board,
      turnActive: widget.turnActive,
    );

    if (decisions.isEmpty && !hasLiveWork && !hasTasks) {
      if (openedForTasks) {
        return AcpTaskSection(
          board: widget.board,
          isLive: widget.isLive,
          showEmptyState: true,
          surfaceColor: surface,
          onShowInChat: widget.onSelect,
          onOpenLocation: widget.onOpenLocation,
          onTapLink: widget.onTapLink,
          onOpenChildSession: widget.onOpenLinkedSession,
        );
      }
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        child: Row(
          children: [
            Icon(
              Icons.check_circle_outline,
              size: 18,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'No ongoing activity',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final headerIcon = summary != null && !openedForTasks
        ? summary.icon
        : decisions.isNotEmpty
        ? Icons.pending_actions_outlined
        : widget.board.isCurrentAllDone
        ? Icons.task_alt
        : Icons.checklist_rounded;
    final headerIconColor = (summary?.needsInput ?? decisions.isNotEmpty)
        ? legibleColor(colors.error, background: surface)
        : (summary?.muted ?? (openedForTasks && !widget.board.hasUnfinished))
        ? secondary
        : legibleColor(colors.primary, background: surface);
    final headerTitleStyle = (theme.textTheme.titleSmall ?? const TextStyle())
        .copyWith(fontWeight: FontWeight.w600, color: colors.onSurface);
    final headerSpan = summary != null && !openedForTasks
        ? buildAcpActivitySummarySpan(
            label: summary.label,
            counter: summary.counter,
            counterLeads: summary.counterLeads,
            labelStyle: headerTitleStyle,
            monoStyle: mono.copyWith(fontSize: 13),
          )
        : buildAcpActivitySummarySpan(
            label: 'Tasks',
            counter: widget.board.counterLabel,
            labelStyle: headerTitleStyle,
            monoStyle: mono.copyWith(fontSize: 13),
          );

    final maxHeight = MediaQuery.sizeOf(context).height * 0.62;
    final sections = <Widget>[];

    void addSection(Widget section) {
      if (sections.isNotEmpty) {
        sections.add(const Divider(height: 1));
      }
      sections.add(section);
    }

    if (decisions.isNotEmpty) {
      addSection(
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SectionHeader(
              title: 'needs input',
              color: legibleColor(colors.error, background: surface),
              mono: mono,
            ),
            AcpOngoingActivityList(
              items: decisions,
              agents: const <AcpSubagentTranscriptEntry>[],
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.only(bottom: 4),
              surfaceColor: surface,
              onStop: widget.onStop,
              onOpenAgent: widget.onOpenAgent,
              onSelect: widget.onSelect,
            ),
          ],
        ),
      );
    }

    if (hasTasks || openedForTasks) {
      addSection(
        KeyedSubtree(
          key: _tasksSectionKey,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: AcpTaskSection(
              board: widget.board,
              isLive: widget.isLive,
              showEmptyState: openedForTasks,
              surfaceColor: surface,
              onShowInChat: widget.onSelect,
              onOpenLocation: widget.onOpenLocation,
              onTapLink: widget.onTapLink,
              onOpenChildSession: widget.onOpenLinkedSession,
            ),
          ),
        ),
      );
    }

    if (hasLiveWork) {
      addSection(
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (decisions.isNotEmpty || hasTasks || openedForTasks)
              _SectionHeader(
                title: liveWork.isEmpty && widget.agents.isNotEmpty
                    ? 'subagents'
                    : 'running',
                color: secondary,
                mono: mono,
              ),
            AcpOngoingActivityList(
              items: liveWork,
              agents: widget.agents,
              childPlanProgress: widget.board.childProgressBySessionId,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.only(bottom: 4),
              surfaceColor: surface,
              onStop: widget.onStop,
              onOpenAgent: widget.onOpenAgent,
              onSelect: widget.onSelect,
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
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
                    headerIcon,
                    size: AcpCardMetrics.leadingExtent,
                    color: headerIconColor,
                  ),
                ),
                const SizedBox(width: AcpCardMetrics.leadingGap),
                Expanded(
                  child: Text.rich(
                    headerSpan,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: AcpSubagentActions(
                onStop: widget.onStop,
                onOpen: widget.onOpenLinkedSession,
                child: SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: sections,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.color,
    required this.mono,
  });

  final String title;
  final Color color;
  final TextStyle mono;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AcpCardMetrics.inset,
      10,
      AcpCardMetrics.inset,
      2,
    ),
    child: Text(
      title,
      style: mono.copyWith(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: color,
        letterSpacing: 0.2,
      ),
    ),
  );
}
