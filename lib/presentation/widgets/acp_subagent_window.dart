import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart' show AcpSessionState;
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/acp_session_manager.dart';
import '../models/acp_subagent_presentation.dart';
import '../models/acp_timeline.dart';
import '../models/acp_timeline_mapper.dart';
import 'acp_chat_typography.dart';
import 'acp_message_thread.dart';
import 'agent_tool_icon.dart';
import 'system_vertical_bar.dart';

/// A read-only conversation opened from a subagent summary or the activity bar.
class AcpSubagentWindow extends ConsumerStatefulWidget {
  /// Opens a child belonging to [sessionKey].
  const AcpSubagentWindow({
    required this.sessionKey,
    required this.launchId,
    required this.title,
    required this.initiallyFollowTail,
    required this.buildThread,
    this.fallbackAgentLabel,
    this.fallbackAgentProviderId,
    this.fallbackModelLabel,
    this.withHistory,
    super.key,
  });

  /// Owning native chat.
  final AcpSessionKey sessionKey;

  /// Stable group identifier, including when the launch row is trimmed.
  final String launchId;

  /// Fallback title if history is trimmed while the window is open.
  final String title;

  /// Fallback agent label if history is trimmed while the window is open.
  final String? fallbackAgentLabel;

  /// Fallback provider ID if history is trimmed while the window is open.
  final String? fallbackAgentProviderId;

  /// Fallback model label if history is trimmed while the window is open.
  final String? fallbackModelLabel;

  /// Finds the subagent in the chat's earlier history and in what came since,
  /// for one that has a part in that history.
  final AcpSubagentTranscriptEntry? Function(AcpSessionState session)?
  withHistory;

  /// Whether to open at the latest output.
  final bool initiallyFollowTail;

  /// The native thread with workspace-relative actions.
  final Widget Function(
    List<AcpTimelineEntry>,
    bool followTail,
    ValueChanged<bool> setFollowing,
  )
  buildThread;

  @override
  ConsumerState<AcpSubagentWindow> createState() => _AcpSubagentWindowState();
}

class _AcpSubagentWindowState extends ConsumerState<AcpSubagentWindow> {
  final _transcriptScroll = AcpTranscriptScrollTracker();
  final _mapper = AcpTimelineMapperCache();
  late bool _followTail = widget.initiallyFollowTail;

  void _setFollowing(bool value) {
    if (_followTail != value) setState(() => _followTail = value);
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(
      acpSessionManagerStateProvider.select(
        (state) => state.asData?.value.byKeyValue(widget.sessionKey.value),
      ),
    );
    final agent = session == null
        ? null
        : widget.withHistory?.call(session) ??
              acpSessionSubagents(
                session,
                _mapper.map(session),
              ).where((a) => a.launchToolCallId == widget.launchId).firstOrNull;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final appBarSurface =
        theme.appBarTheme.backgroundColor ?? theme.scaffoldBackgroundColor;
    final agentLabel = agent != null
        ? agent.agentLabel
        : widget.fallbackAgentLabel;
    final agentProviderId = agent != null
        ? agent.agentProviderId
        : widget.fallbackAgentProviderId;
    final modelLabel = agent != null
        ? agent.modelLabel
        : widget.fallbackModelLabel;
    final rawTitle = agent?.owner == null ? widget.title : agent!.title;
    final displayTitle = acpSubagentDisplayTitle(
      rawTitle,
      agentLabel: agentLabel,
    );
    final runtimeText = acpSubagentRuntimeText(
      agentLabel: agentLabel,
      modelLabel: modelLabel,
    );
    final agentTool = acpSubagentAgentTool(
      providerId: agentProviderId,
      agentLabel: agentLabel,
    );
    final subtitleColor = legibleColor(
      colors.onSurfaceVariant,
      background: appBarSurface,
    );
    final lowerStatus = agent?.statusLabel.trim().toLowerCase() ?? '';
    final isNeedsInput = lowerStatus == 'needs input';
    final isRunning =
        !isNeedsInput &&
        ((agent?.toolActivity?.running ?? false) ||
            lowerStatus == 'running' ||
            lowerStatus == 'working');
    final isFailed = lowerStatus == 'failed' || lowerStatus == 'error';
    final statusColor = isNeedsInput || isFailed
        ? legibleColor(colors.error, background: appBarSurface)
        : isRunning
        ? legibleColor(colors.primary, background: appBarSurface)
        : subtitleColor;
    final mono = AcpChatTypography.monoStyleOf(context);
    final primarySubtitle = runtimeText ?? 'Subagent';
    final description = agent?.description;

    final bodyContent = agent == null
        ? const Center(
            child: Text('This subagent’s transcript is no longer available.'),
          )
        : agent.owner == null && agent.entries.isEmpty
        ? const Center(child: Text('No transcript updates yet.'))
        : NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              final followTail = _transcriptScroll.followTailAfter(
                notification,
              );
              if (followTail != null) _setFollowing(followTail);
              return false;
            },
            child: widget.buildThread(
              agent.windowEntries,
              _followTail,
              _setFollowing,
            ),
          );

    final appBar = AppBar(
      toolbarHeight: math.max(
        kToolbarHeight,
        MediaQuery.textScalerOf(context).scale(40) + 12,
      ),
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            displayTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: FluttyTheme.displayMono(),
          ),
          LayoutBuilder(
            builder: (context, subtitleConstraints) => Row(
              children: [
                if (agentLabel != null || agentProviderId != null)
                  AgentToolIcon(
                    tool: agentTool,
                    toolName: agentLabel,
                    size: 13,
                    color: subtitleColor,
                    fallbackIcon: Icons.account_tree_outlined,
                  )
                else
                  Icon(
                    Icons.account_tree_outlined,
                    size: 13,
                    color: subtitleColor,
                  ),
                const SizedBox(width: FluttyTheme.spacingXs),
                Flexible(
                  child: Text(
                    agent != null ? '$primarySubtitle · ' : primarySubtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: subtitleColor,
                    ),
                  ),
                ),
                if (agent != null)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: subtitleConstraints.maxWidth * 0.45,
                    ),
                    child: Text(
                      agent.statusLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono.copyWith(
                        fontSize: 12,
                        fontWeight: isRunning || isFailed || isNeedsInput
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: statusColor,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    final verticalBarFreeBand = VerticalBarAppBar.resolveFreeBand(
      context,
      appBar,
    );

    return Scaffold(
      appBar: VerticalBarAppBar(appBar),
      body: VerticalBarRailSpaceScope(
        freeBand: verticalBarFreeBand,
        child: SafeArea(
          top: false,
          child: description == null
              ? bodyContent
              : Column(
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        border: Border(
                          bottom: BorderSide(color: colors.outlineVariant),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: FluttyTheme.spacingMd,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.account_tree_outlined,
                              size: 13,
                              color: colors.onSurfaceVariant,
                            ),
                            const SizedBox(width: FluttyTheme.spacingXs),
                            Expanded(
                              child: Text(
                                'Subagent · $description',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(child: bodyContent),
                  ],
                ),
        ),
      ),
    );
  }
}
