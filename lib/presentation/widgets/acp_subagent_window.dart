import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_session_manager.dart';
import '../models/acp_timeline.dart';
import '../models/acp_timeline_mapper.dart';
import 'acp_message_thread.dart';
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
    super.key,
  });

  /// Owning native chat.
  final AcpSessionKey sessionKey;

  /// Stable group identifier, including when the launch row is trimmed.
  final String launchId;

  /// Fallback title if history is trimmed while the window is open.
  final String title;

  /// Whether to open at the latest output.
  final bool initiallyFollowTail;

  /// The native thread with workspace-relative actions.
  final Widget Function(
    List<AcpTimelineEntry>,
    bool followTail,
    VoidCallback pauseFollowing,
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
        : acpSessionSubagents(
            session,
            _mapper.map(session),
          ).where((a) => a.launchToolCallId == widget.launchId).firstOrNull;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: VerticalBarAppBar(
        AppBar(
          toolbarHeight: math.max(
            kToolbarHeight,
            MediaQuery.textScalerOf(context).scale(40) + 12,
          ),
          title: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                agent?.owner == null ? widget.title : agent!.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.displayMono(),
              ),
              Row(
                children: [
                  Icon(
                    Icons.account_tree_outlined,
                    size: 14,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: FluttyTheme.spacingXs),
                  Expanded(
                    child: Text(
                      [
                        'Subagent',
                        ?agent?.description,
                        if (agent != null) agent.statusLabel,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(color: colors.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: agent == null
            ? const Center(
                child: Text(
                  'This subagent’s transcript is no longer available.',
                ),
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
                  () => _setFollowing(false),
                ),
              ),
      ),
    );
  }
}
