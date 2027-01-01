import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/services/acp_history_pages.dart' show AcpHistoryPrompt;
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_code_block.dart';
import 'acp_entry_actions.dart';
import 'acp_inline_image.dart';
import 'acp_inline_terminal.dart';
import 'acp_markdown.dart';
import 'acp_markdown_body.dart';
import 'acp_mcp_app_actions.dart';
import 'acp_mcp_app_card.dart';
import 'acp_model_change_entry.dart';
import 'acp_plan.dart';
import 'acp_prompt_rail.dart';
import 'acp_queued_prompt_stack.dart';
import 'acp_resource_chip.dart';
import 'acp_status_entry.dart';
import 'acp_subagent_row.dart';
import 'acp_terminal_output.dart';
import 'acp_thought.dart';
import 'acp_thread_projection.dart';
import 'acp_tool_call.dart';
import 'acp_tool_call_group.dart';
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;
import 'acp_trailing_corner.dart';
import 'acp_usage.dart';
import 'acp_user_prompt.dart';
import 'scroll_anchoring_sliver_list.dart';
import 'system_vertical_bar.dart';
import 'viewport_end_anchored_scroll_physics.dart';
import 'widget_memo.dart';

export 'acp_thread_projection.dart' show acpUserPromptSummary;

/// Identifies a transcript child. A thread that opens there has it at the
/// viewport's scroll origin (`0.0`).
@immutable
final class AcpThreadScrollAnchor {
  /// Creates an anchor pointing to [childKey] within [entryId].
  const AcpThreadScrollAnchor({required this.entryId, required this.childKey});

  /// Stable identifier of the top-level entry owning [childKey].
  final String entryId;

  /// Key of the child.
  final String childKey;

  @override
  bool operator ==(Object other) =>
      other is AcpThreadScrollAnchor &&
      other.entryId == entryId &&
      other.childKey == childKey;

  @override
  int get hashCode => Object.hash(entryId, childKey);
}

/// Tracks explicit user scrolling independently of layout and programmatic jumps.
class AcpTranscriptScrollTracker {
  /// Whether a user gesture or its ballistic scroll is still in progress.
  bool get isUserScrolling => _isUserScrolling;
  bool _isUserScrolling = false;

  /// Returns a new follow-tail decision, or null for unrelated notifications.
  bool? followTailAfter(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return null;
    }
    final isUserStart =
        notification is ScrollStartNotification &&
        notification.dragDetails != null;
    final isUserMove =
        notification is UserScrollNotification &&
        notification.direction != ScrollDirection.idle;
    if (!_isUserScrolling && (isUserStart || isUserMove)) {
      _isUserScrolling = true;
      return false;
    }
    if (_isUserScrolling && notification is ScrollEndNotification) {
      _isUserScrolling = false;
      return notification.metrics.extentAfter <= 2;
    }
    return null;
  }
}

/// Height of the pinned prompt summary that can cover the viewport top.
const double kAcpThreadStickyPromptHeight = 44;

const double _stickyPromptHeight = kAcpThreadStickyPromptHeight;

/// Shortest viewport that shows the sticky prompt summary. A shorter one,
/// such as a phone in landscape with its keyboard and find bar up, is left
/// to the transcript, which the summary would mostly cover.
const double kAcpThreadStickyPromptMinHeight = 2 * kAcpThreadStickyPromptHeight;

/// How far from the edge the prompt rail takes a drag when it stands in the
/// thread's margin. It is narrow, so a scroll near the edge stays a scroll.
const double _marginPromptRailWidth = 28;

/// Shortest viewport that shows the prompt rail.
const double kAcpThreadPromptNavigationMinHeight =
    kAcpThreadStickyPromptHeight + AcpPromptRail.minHeight + 8;

/// Characters of transcript prose a line holds at most on a wide screen.
/// Transcripts mix prose with code, diffs and tool output, so they read
/// wider than the 65–75 character measure DESIGN.md sets for body text; at
/// about 100 a tablet's chat still fills most of its width.
const int kAcpReadingMeasureCharacters = 100;

/// Size of the transcript's prose, which [AcpMarkdown] and the user prompt
/// set on the theme's body style.
const double _proseFontSize = 15;

/// Ordinary prose whose average character width stands for the transcript's.
/// Real text mixes narrow spaces and punctuation with its letters, so this is
/// truer than the lowercase alphabet or the width of "0" (CSS's `ch`): in
/// Inter, a measure built from those holds about 80 and 93 characters.
const String _measureSample =
    'The agent finished the change, ran the tests, and left a short summary '
    'of what it touched and why.';

({TextStyle style, TextScaler scaler, double width})? _lastReadingMeasure;

/// Width of [kAcpReadingMeasureCharacters] characters of transcript prose in
/// [context]'s theme and at its text scale, so the reading column grows with
/// the chat's zoom and the user's text size.
double acpReadingMeasure(BuildContext context) {
  final style = (Theme.of(context).textTheme.bodyMedium ?? const TextStyle())
      .copyWith(fontSize: _proseFontSize);
  final scaler = MediaQuery.textScalerOf(context);
  final last = _lastReadingMeasure;
  if (last != null && last.style == style && last.scaler == scaler) {
    return last.width;
  }
  final painter = TextPainter(
    text: TextSpan(text: _measureSample, style: style),
    textDirection: TextDirection.ltr,
    textScaler: scaler,
    maxLines: 1,
  )..layout();
  final width =
      painter.width / _measureSample.length * kAcpReadingMeasureCharacters;
  painter.dispose();
  _lastReadingMeasure = (style: style, scaler: scaler, width: width);
  return width;
}

/// Default padding around a thread's content.
const EdgeInsets kAcpMessageThreadPadding = EdgeInsets.symmetric(
  horizontal: 12,
  vertical: FluttyTheme.spacingSm,
);

/// Space added to either side of content at most [maxContentWidth] wide, with
/// [padding] around it, to centre it in [width]. Zero when it fills [width]
/// or [maxContentWidth] is null.
double acpColumnGutter(
  double width, {
  required double? maxContentWidth,
  EdgeInsetsGeometry padding = kAcpMessageThreadPadding,
}) {
  if (maxContentWidth == null || !width.isFinite) return 0;
  return math.max(0, (width - padding.horizontal - maxContentWidth) / 2);
}

/// Fits a scroll control's tap target in the right [gutter], leaving the
/// thread padding between it and the text. As the gutter narrows, the
/// control stops short of the viewport edge.
double acpScrollControlRightInset(double gutter) =>
    math.max(FluttyTheme.spacingSm, gutter - kMinInteractiveDimension);

/// The transcript child a search wants revealed and highlighted.
@immutable
final class AcpThreadSearchFocus {
  /// Creates a search focus. A new [serial] asks the thread to scroll to the
  /// target again, even when it is the same child.
  const AcpThreadSearchFocus({
    required this.entryIndex,
    required this.childKey,
    required this.entryId,
    required this.serial,
  });

  /// Index of the top-level entry containing the target.
  final int entryIndex;

  /// Key of the thread child to reveal and highlight.
  final String childKey;

  /// Identifier of the entry rendering the target. A collapsed tool call or
  /// reasoning block with this identifier expands so the match is visible.
  final String entryId;

  /// Changes whenever the target should be scrolled into view.
  final int serial;
}

/// Room left above the unread divider after a jump, for the pinned prompt
/// summary that can cover the top of the viewport.
const double _unreadDividerTopInset = 44;

/// Transcript width from which the unread divider's label is set larger,
/// matching the chat's wide layout breakpoint.
const double _unreadDividerWideWidth = 840;

/// Finds the entry of [now] that shows what the entry [id] of [before] did.
///
/// Entries are numbered from the first one, so after a load of the whole
/// conversation the same message has another ID. It reads the same as before.
/// Of several that do, it is the one as far from the end as it was. One that
/// reads differently, such as the first of a part, is taken to be there too,
/// unless it has to have the [sameContent].
@visibleForTesting
String? acpEntryIdAfterLoad(
  List<AcpTimelineEntry> before,
  List<AcpTimelineEntry> now,
  String id, {
  bool sameContent = false,
}) {
  // What follows the conversation, and comes and goes with the chat's state.
  int conversationLength(List<AcpTimelineEntry> entries) =>
      entries.lastIndexWhere(
        (entry) => switch (entry) {
          AcpPlanEntry(:final id) => id != 'plan',
          AcpUsageEntry() => false,
          AcpStatusEntry(:final id) => !id.startsWith('status-'),
          _ => true,
        },
      ) +
      1;

  Object? contentOf(AcpTimelineEntry entry) => switch (entry) {
    AcpUserPromptEntry(:final parts) => (
      'user',
      parts.whereType<AcpTextPart>().map((part) => part.text).join('\n'),
    ),
    AcpAssistantMessageEntry(:final markdown) => ('assistant', markdown),
    AcpThoughtEntry(:final markdown) => ('thought', markdown),
    AcpStatusEntry(:final groupId?) => ('subagent', groupId),
    AcpStatusEntry(:final message, :final body) => (
      'status',
      message,
      body?.markdown,
    ),
    AcpQuestionResponseEntry(:final displayText) => ('response', displayText),
    AcpModelChangeEntry(:final displayText) => ('model', displayText),
    AcpPlanEntry(:final plan) => ('plan', plan),
    // Named by the agent or this app, not by their place.
    AcpToolCallEntry() ||
    AcpSubagentTranscriptEntry() ||
    AcpInlineTerminalEntry() ||
    AcpUsageEntry() => entry.id,
  };

  final index = before.indexWhere((entry) => entry.id == id);
  if (index < 0) return null;
  final length = conversationLength(now);
  if (index >= conversationLength(before)) {
    return now.skip(length).any((entry) => entry.id == id)
        ? id
        : now.lastOrNull?.id;
  }
  final aligned = index + length - conversationLength(before);
  final content = contentOf(before[index]);
  int? found;
  for (var i = 0; i < length; i++) {
    if (contentOf(now[i]) == content &&
        (found == null || (i - aligned).abs() < (found - aligned).abs())) {
      found = i;
    }
  }
  if (found == null && sameContent) return null;
  found ??= aligned;
  return found < 0 || found >= length ? null : now[found].id;
}

/// What a thread offers above its first entry when the conversation began
/// before it.
@immutable
final class AcpThreadEarlierMessages {
  /// Creates an offer to load the messages before the first entry.
  const AcpThreadEarlierMessages({
    this.loading = false,
    this.waitsForAgent = false,
    this.onLoad,
  });

  /// Whether the messages were asked for and are not here yet.
  final bool loading;

  /// Whether the agent is busy, and sends them only once it is done.
  final bool waitsForAgent;

  /// Asks for the messages. Null while that is not possible.
  final VoidCallback? onLoad;
}

/// The conversation around a thread's entries, which its owner loads as the
/// reader comes near it.
@immutable
final class AcpThreadHistory {
  /// Creates the surroundings of a thread's entries.
  const AcpThreadHistory({
    required this.onOpenPrompt,
    required this.onCancelOpen,
    required this.onVisibleRows,
    this.earlierPrompts = const [],
    this.laterPrompts = const [],
    this.hasEarlier = false,
    this.hasLater = false,
    this.waitsForConnection = false,
    this.onAskAgain,
    this.opened,
  });

  /// The prompts before the first entry, oldest first.
  final List<AcpHistoryPrompt> earlierPrompts;

  /// The prompts after the last entry, oldest first.
  final List<AcpHistoryPrompt> laterPrompts;

  /// Whether the conversation goes on before the first entry.
  final bool hasEarlier;

  /// Whether the conversation goes on after the last entry.
  final bool hasLater;

  /// Whether what is missing can only be loaded once the chat is connected.
  final bool waitsForConnection;

  /// Asks for what is missing again. Null while that happens by itself.
  final VoidCallback? onAskAgain;

  /// The prompt that [onOpenPrompt] brought last. The thread goes there when
  /// the serial changes.
  final ({String entryId, int serial})? opened;

  /// Loads the entries at a prompt that is not among the thread's. Completes
  /// when they are here, or cannot be loaded.
  final Future<void> Function(AcpHistoryPrompt prompt) onOpenPrompt;

  /// Has a prompt that [onOpenPrompt] still loads stay away. The reader went
  /// somewhere else.
  final VoidCallback onCancelOpen;

  /// Reports the first and last entry on screen, and whether the reader is
  /// near the thread's first or last entry.
  final void Function({
    required String firstRow,
    required String lastRow,
    required bool nearStart,
    required bool nearEnd,
  })
  onVisibleRows;
}

/// Where the "unread since you left" divider sits in a thread.
@immutable
final class AcpThreadUnreadDivider {
  /// Creates a divider above the top-level entry at [entryIndex].
  const AcpThreadUnreadDivider({
    required this.entryIndex,
    required this.earlierHistoryUnavailable,
  });

  /// Index of the top-level entry the divider sits above.
  final int entryIndex;

  /// Whether the divider marks the start of loaded history because where the
  /// user left off is no longer loaded.
  final bool earlierHistoryUnavailable;
}

/// Where the unread divider currently sits relative to the visible viewport.
enum AcpUnreadDividerPosition {
  /// The divider is scrolled above the visible viewport (or covered by the
  /// sticky prompt header), so an upward jump pill is useful.
  aboveViewport,

  /// The divider itself is currently visible in the viewport.
  visible,

  /// The user has scrolled above the divider into earlier history.
  belowViewport,
}

/// Renders an ordered list of [AcpTimelineEntry]s as a conversation thread.
///
/// The renderer is suitable for both live streaming and replay. It stays lazy,
/// preserves external scroll-controller behavior, and pins a one-line summary
/// of the user prompt whose following response is currently at the viewport
/// top. The summary disappears whenever that full prompt is itself visible.
class AcpMessageThread extends StatefulWidget {
  /// Creates a message thread.
  const AcpMessageThread({
    required this.entries,
    super.key,
    this.controller,
    this.padding = kAcpMessageThreadPadding,
    this.maxContentWidth,
    this.shrinkWrap = false,
    this.physics,
    this.footer,
    this.onStickyPromptTap,
    this.onSteerQueuedPrompt,
    this.canSteerQueuedPrompt = true,
    this.steeringMessageId,
    this.onEditQueuedPrompt,
    this.onCancelQueuedPrompt,
    this.editingQueuedMessageId,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.mcpAppActions,
    this.onTapLink,
    this.onCopyCode,
    this.onInsertCommand,
    this.onOpenLocation,
    this.followTail = false,
    this.showsPromptRail = true,
    this.awayFromLatest = false,
    this.onJumpToLatest,
    this.searchFocus,
    this.earlierMessages,
    this.history,
    this.unreadDivider,
    this.unreadJumpSerial = 0,
    this.onUnreadDividerPositionChanged,
    this.onStickyPromptVisibilityChanged,
    this.onLastVisibleEntryChanged,
    this.onOpenSubagent,
    this.onOpenLinkedMessage,
    this.initialTargetAtTop = false,
    this.onTargetAtTopChanged,
    this.initialScrollAnchor,
    this.onReaderMoved,
    this.initialExpandedActivities = const <String>{},
    this.onExpandedActivitiesChanged,
    this.entryActions,
    this.bottomOverlayInset = 0,
  });

  /// The ordered timeline entries to render.
  final List<AcpTimelineEntry> entries;

  /// Optional scroll controller.
  final ScrollController? controller;

  /// Padding around the list content.
  final EdgeInsetsGeometry padding;

  /// Widest the content grows inside [padding]. A wider viewport splits the
  /// rest evenly to either side, so the content sits in a centred column
  /// while the scroll view, and its scrollbar, still span the viewport. The
  /// pinned prompt text lines up with the column and the prompt navigation
  /// sits beside it when there is room.
  /// Null fills the width.
  final double? maxContentWidth;

  /// Whether the list shrink-wraps its content.
  final bool shrinkWrap;

  /// Optional scroll physics.
  final ScrollPhysics? physics;

  /// The messages from before [entries] that can be loaded, if there are any.
  /// A shrink-wrapped thread does not show them.
  final AcpThreadEarlierMessages? earlierMessages;

  /// The conversation around [entries], where its owner can load any part of
  /// it. A shrink-wrapped thread does not use it.
  final AcpThreadHistory? history;

  /// Optional live indicator shown inline with a final usage entry, or below
  /// the last history entry, above any queued prompts.
  final Widget? footer;

  /// Called synchronously before a sticky prompt starts navigating upward.
  ///
  /// Containers can use this to suspend live-follow behavior before the scroll
  /// animation begins.
  final VoidCallback? onStickyPromptTap;

  /// Offers one local queued prompt to the active turn. Null when the agent
  /// cannot steer.
  final ValueChanged<String>? onSteerQueuedPrompt;

  /// Whether [onSteerQueuedPrompt] can be used right now; Steer shows disabled
  /// while it cannot.
  final bool canSteerQueuedPrompt;

  /// Prompt currently awaiting acknowledgement from the agent.
  final String? steeringMessageId;

  /// Opens one local queued prompt in the composer to replace it in-place.
  final ValueChanged<String>? onEditQueuedPrompt;

  /// Cancels and removes one local queued prompt before it is sent.
  final ValueChanged<String>? onCancelQueuedPrompt;

  /// Local queued prompt currently open for editing in the composer.
  final String? editingQueuedMessageId;

  /// Resolver for non-inline images.
  final AcpImageResolver? imageResolver;

  /// Called when an image is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called when a resource chip is opened.
  final ValueChanged<AcpResourceRef>? onOpenResource;

  /// Called when a resource chip is copied.
  final ValueChanged<AcpResourceRef>? onCopyResource;

  /// Host callbacks and overrides for interactive MCP App surfaces.
  final AcpMcpAppActionsData? mcpAppActions;

  /// Custom Markdown link handler; defaults to a safe launcher.
  final MarkdownTapLinkCallback? onTapLink;

  /// Called when a code block is copied.
  final ValueChanged<String>? onCopyCode;

  /// Stages a Bash block in the composer for review before running it.
  final ValueChanged<String>? onInsertCommand;

  /// Opens the selected subagent's conversation window.
  final ValueChanged<AcpSubagentTranscriptEntry>? onOpenSubagent;

  /// Opens a message between sessions where the other session has it.
  final ValueChanged<AcpLinkedMessage>? onOpenLinkedMessage;

  /// Called when a tool-call file location is opened.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Anchors initial layout at the tail so long conversations open directly at
  /// the newest output while earlier history scrolls in continuously upward.
  final bool followTail;

  /// Whether scrolling brings up the prompt rail. Off while something else,
  /// such as search, steers the scroll position.
  final bool showsPromptRail;

  /// Whether the reader has left the newest messages. A prompt rail over the
  /// text stays up meanwhile, since its line is the way back. One in a gutter
  /// never goes away.
  final bool awayFromLatest;

  /// Called as the thread scrolls back to the newest messages, so its owner
  /// follows them again.
  final VoidCallback? onJumpToLatest;

  /// The active transcript search match, revealed and highlighted.
  final AcpThreadSearchFocus? searchFocus;

  /// The "unread since you left" divider, when there is unread history.
  final AcpThreadUnreadDivider? unreadDivider;

  /// Grows each time the user asks to jump to [unreadDivider]. It is passed
  /// apart from the divider so a thread built without one still knows which
  /// requests were already handled.
  final int unreadJumpSerial;

  /// Reports where [unreadDivider] currently sits relative to the visible
  /// viewport, or `null` when no divider is present.
  final ValueChanged<AcpUnreadDividerPosition?>? onUnreadDividerPositionChanged;

  /// Reports whether the sticky prompt header at the top of the viewport is
  /// currently visible, so top floating overlays can clear it.
  final ValueChanged<bool>? onStickyPromptVisibilityChanged;

  /// Reports the last row at least partly on screen, as the user scrolls:
  /// the index and stable ID of the visible entry in this window.
  final void Function(int entryIndex, String rowEntryId)?
  onLastVisibleEntryChanged;

  /// Whether a target the thread placed at the top of the viewport (a search
  /// match, a prompt, the unread divider, the first message) was still there
  /// when an earlier thread for this conversation unmounted. A resize then
  /// keeps the top instead of the end.
  final bool initialTargetAtTop;

  /// Reports when a target is placed at the top of the viewport, or the
  /// reader scrolls away from it, so an owner can restore it with
  /// [initialTargetAtTop]. It can be called during a build.
  final ValueChanged<bool>? onTargetAtTopChanged;

  /// The row an earlier thread for this conversation last told
  /// [onReaderMoved]. The thread starts its list there, so a [controller] that
  /// starts at the offset told with it shows the same place, however far that
  /// is from the messages the earlier thread had started at.
  final AcpThreadScrollAnchor? initialScrollAnchor;

  /// Tells the topmost row on screen, and the scroll offset that shows the
  /// same place in a thread with that row as its [initialScrollAnchor].
  final void Function(AcpThreadScrollAnchor row, double offset)? onReaderMoved;

  /// Activity and large-prompt disclosure keys expanded in an earlier thread
  /// for this conversation, so restoring a retained scroll offset lays out the
  /// same rows.
  final Set<String> initialExpandedActivities;

  /// Reports the expanded disclosure keys whenever they change. It can be
  /// called during a build.
  final ValueChanged<Set<String>>? onExpandedActivitiesChanged;

  /// The actions menu under top-level entries: copy, time and fork points.
  final AcpEntryActions? entryActions;

  /// Height of floating controls overlaying the bottom edge of the thread.
  ///
  /// Added to the trailing scroll padding so the newest message can scroll
  /// clear above the overlay while scrolled content flows behind it.
  final double bottomOverlayInset;

  @override
  State<AcpMessageThread> createState() => _AcpMessageThreadState();
}

// Entry, prompt part (if any), and source offset of the opening fence.
typedef _FenceKey = (String, int?, int);

class _AcpMessageThreadState extends State<AcpMessageThread> {
  final _fenceScroll = <_FenceKey, AcpCodeBlockScrollGroup>{};
  final _savedPans = <_FenceKey, AcpCodeBlockScrollState>{};
  _FenceKey? _scrollingFence;
  final GlobalKey _centerKey = GlobalKey();
  final GlobalKey _earlierSliverKey = GlobalKey();
  final GlobalKey _forwardSliverKey = GlobalKey();
  final GlobalKey _unreadDividerKey = GlobalKey();
  ScrollController? _ownedController;
  List<AcpTimelineEntry>? _threadEntries;
  int? _splitBeforeEntryIndex;
  late final Set<String> _expandedActivities = <String>{
    ...widget.initialExpandedActivities,
  };
  final Map<String, FocusNode> _userPromptToggleFocusNodes =
      <String, FocusNode>{};
  final Map<String, FocusNode> _queuedStackHeaderFocusNodes =
      <String, FocusNode>{};
  bool _hasInitializedAnchor = false;
  AcpThreadScrollAnchor? _scrollAnchor;
  int _anchorRunStartEntryIndex = 0;
  List<AcpThreadChild> _forwardChildren = const [];
  Map<int, int> _forwardFirstChildIndexByEntry = const {};
  Map<String, int> _forwardChildIndexByKey = const {};

  /// Materialized children before the center anchor, in reverse chronological
  /// order (index 0 sits immediately above [_forwardChildren].first).
  final List<AcpThreadChild> _earlierChildren = [];
  final Map<int, int> _earlierFirstChildIndexByEntry = {};
  final Map<String, int> _earlierChildIndexByKey = {};

  /// Next unmaterialized entry index counting down toward 0. Zero once every
  /// earlier entry has been materialized into [_earlierChildren].
  int _earlierNextEntryIndex = 0;
  int _estimatedUnmaterializedEarlierChildren = 0;
  int _preAnchorFromRunCount = 0;
  int _builtEarlierSemanticCount = 0;
  bool _semanticReindexScheduled = false;

  int _firstQueuedEntryIndex = 0;
  bool _historyBeforeQueueEndsWithUsage = false;
  bool _queuedStackExpanded = false;
  int _queuedStackVisibleLimit = kAcpQueuedStackPageSize;
  int? _stickyPromptIndex;

  /// The entry whose corner shows its actions; at most one at a time.
  String? _expandedCorner;
  int? _firstVisibleEntryIndex;
  final _userScroll = AcpTranscriptScrollTracker();
  Timer? _promptNavigationHideTimer;
  bool _promptNavigationVisible = false;
  bool _scrolls = false;
  bool _atEnd = false;

  // The entries the prompt rail stops at, and the one it last jumped to. That
  // one stays current until something else scrolls the chat, since a prompt
  // near the end cannot reach the top of the viewport.
  List<int> _promptStops = const [];

  // The entry the prompt rail jumped to, marked as the one being read until
  // the reader scrolls. Its id survives older entries being trimmed.
  String? _heldPromptStop;

  // Where the prompt starts that the rail was asked for and that is not
  // loaded yet. It is marked meanwhile.
  int? _openingPrompt;
  int? _handledOpenedSerial;
  bool _stickyUpdateScheduled = false;
  bool _tailAnchorScheduled = false;
  bool _userOwnsScrollPosition = false;
  late bool _awaitingInitialTailJump = widget.followTail;

  /// Whether the thread last scrolled a target to the top of the viewport
  /// (a search match, a prompt, the unread divider, the first message). A
  /// resize then keeps the top, so the target stays in view, until the
  /// reader scrolls or follows the live tail again.
  late bool _targetAtViewportTop =
      widget.initialTargetAtTop && !widget.followTail;

  /// Whether [_fillUnderfilledTranscript] moved a row since the last build, so
  /// that the layout there is does not fit the scroll offset any more.
  bool _promotedRow = false;
  int _tailAnchorAttempts = 0;
  int _tailAnchorStableFrames = 0;
  double? _lastTailMaxExtent;
  int _searchRevealGeneration = 0;

  /// The [_searchRevealGeneration] of a slide to the latest message. The tail
  /// is not anchored during that, which would cut it short.
  int? _latestSlide;
  bool get _slidingToLatest => _latestSlide == _searchRevealGeneration;
  bool _searchRevealSeeking = false;

  /// Whether the last layout had room for the sticky prompt summary.
  bool _stickyPromptFits = true;
  int _handledUnreadJumpSerial = 0;
  (int, String)? _reportedLastVisibleRow;
  (AcpThreadScrollAnchor, double)? _reportedPlace;
  bool? _reportedStickyPromptVisible;
  AcpUnreadDividerPosition? _reportedUnreadDividerPosition;
  bool _hasReportedUnreadDividerPosition = false;

  /// The bottom overlay inset the scroll offset accounts for. Set when the
  /// thread mounts, not on first use: the scroll position first asks for the
  /// inset's change after the inset has changed.
  double _settledBottomInset = 0;
  bool _bottomInsetSettleScheduled = false;

  ScrollController get _controller =>
      widget.controller ?? (_ownedController ??= ScrollController());

  double _takeBottomInsetDelta() {
    final delta = widget.bottomOverlayInset - _settledBottomInset;
    _settledBottomInset = widget.bottomOverlayInset;
    return delta;
  }

  /// Has the scroll position consult its physics in the next layout.
  ///
  /// It does so by itself only when its extents or its viewport changed.
  /// While history is on screen above a tail shorter than the viewport, a
  /// taller or shorter dock changes neither, and the end would not be kept.
  void _requestBottomInsetCorrection() {
    if (widget.shrinkWrap || !_controller.hasClients) return;
    final position = _controller.position;
    if (position.hasPixels) position.correctBy(0);
  }

  void _scheduleBottomInsetSettle() {
    if (_bottomInsetSettleScheduled) return;
    _bottomInsetSettleScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomInsetSettleScheduled = false;
      if (mounted) _settledBottomInset = widget.bottomOverlayInset;
    });
  }

  bool _hasEditingQueuedPrompt() {
    final editingId = widget.editingQueuedMessageId;
    if (editingId == null) return false;
    return widget.entries.any(
      (entry) =>
          entry is AcpUserPromptEntry &&
          entry.queued &&
          entry.localMessageId == editingId,
    );
  }

  bool _anyQueuedEntryHasExpandedVirtualText() => widget.entries.any(
    (entry) =>
        entry is AcpUserPromptEntry &&
        entry.queued &&
        hasExpandedVirtualAcpUserText(entry, _expandedActivities),
  );

  void _setQueuedStackExpanded(bool expanded, {String? headerFocusEntryId}) {
    if (_queuedStackExpanded == expanded) return;
    final switchedProjection = _anyQueuedEntryHasExpandedVirtualText();
    final restoreHeaderFocus =
        switchedProjection &&
        headerFocusEntryId != null &&
        (_queuedStackHeaderFocusNodes[headerFocusEntryId]?.hasPrimaryFocus ??
            false);
    setState(() {
      _queuedStackExpanded = expanded;
      if (switchedProjection) {
        _refreshTranscriptDisclosure();
      }
    });
    _scheduleStickyUpdate();
    if (expanded && _followsContentEnd()) {
      _scheduleTailAnchor(reset: true);
    }
    if (restoreHeaderFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_restoreQueuedStackHeaderFocus(headerFocusEntryId));
      });
    }
  }

  void _setQueuedStackVisibleLimit(int limit) {
    if (_queuedStackVisibleLimit == limit) return;
    setState(() => _queuedStackVisibleLimit = limit);
  }

  void _ensureQueuedEntryVisible({String? entryId, String? localMessageId}) {
    if (entryId == null && localMessageId == null) return;
    final entryIndex = widget.entries.indexWhere(
      (entry) =>
          entry is AcpUserPromptEntry &&
          entry.queued &&
          ((entryId != null && entry.id == entryId) ||
              (localMessageId != null &&
                  entry.localMessageId == localMessageId)),
    );
    if (entryIndex < 0) return;
    final runStart = acpGroupedRunStart(
      widget.entries,
      entryIndex,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
    );
    final itemIndex = entryIndex - runStart;
    if (itemIndex >= _queuedStackVisibleLimit) {
      _queuedStackVisibleLimit =
          ((itemIndex ~/ kAcpQueuedStackPageSize) + 1) *
          kAcpQueuedStackPageSize;
    }
  }

  @override
  void initState() {
    super.initState();
    // Where the reader left the chat is restored, not the prompt opened there.
    _handledOpenedSerial = widget.history?.opened?.serial;
    _settledBottomInset = widget.bottomOverlayInset;
    if (_hasEditingQueuedPrompt()) {
      _queuedStackExpanded = true;
      _ensureQueuedEntryVisible(localMessageId: widget.editingQueuedMessageId);
    }
    _syncThreadChildren();
    _controller.addListener(_scheduleStickyUpdate);
    _scheduleStickyUpdate();
    _scheduleTailAnchor(reset: true);
    final focus = widget.searchFocus;
    if (focus != null) _revealSearchFocus(focus);
    // A thread mounted after a Jump does not replay it.
    _handledUnreadJumpSerial = widget.unreadJumpSerial;
  }

  @override
  void didUpdateWidget(covariant AcpMessageThread oldWidget) {
    super.didUpdateWidget(oldWidget);
    var openedStackForEdit = false;
    if (widget.editingQueuedMessageId != oldWidget.editingQueuedMessageId &&
        _hasEditingQueuedPrompt()) {
      _ensureQueuedEntryVisible(localMessageId: widget.editingQueuedMessageId);
      if (!_queuedStackExpanded) {
        _queuedStackExpanded = true;
        openedStackForEdit = true;
      }
    }
    final synced = _syncThreadChildren(
      loadedAnew:
          (oldWidget.earlierMessages?.loading ?? false) &&
          !(widget.earlierMessages?.loading ?? false),
    );
    if (!synced &&
        openedStackForEdit &&
        _anyQueuedEntryHasExpandedVirtualText()) {
      _refreshTranscriptDisclosure();
    }
    if (oldWidget.bottomOverlayInset != widget.bottomOverlayInset) {
      _requestBottomInsetCorrection();
      _scheduleBottomInsetSettle();
    }
    if (!oldWidget.followTail && widget.followTail) {
      if (!_slidingToLatest) {
        // Takes over from a jump still seeking its target.
        _searchRevealGeneration++;
        _searchRevealSeeking = false;
      }
      _userOwnsScrollPosition = false;
      _heldPromptStop = null;
      _setTargetAtViewportTop(false);
    } else if (oldWidget.followTail &&
        !widget.followTail &&
        _awaitingInitialTailJump) {
      _awaitingInitialTailJump = false;
    }
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _ownedController)?.removeListener(
        _scheduleStickyUpdate,
      );
      _controller.addListener(_scheduleStickyUpdate);
    }
    _scheduleStickyUpdate();
    _scheduleTailAnchor(reset: true);
    final focus = widget.searchFocus;
    if (focus == null) {
      // Search closed or lost its match: a reveal still seeking stops where
      // it is.
      if (oldWidget.searchFocus != null) _stopSearchReveal();
    } else if (focus.serial != oldWidget.searchFocus?.serial) {
      _revealSearchFocus(focus);
    }
    _jumpToUnreadDividerIfAsked();
  }

  /// Scrolls to a search match. Search navigation is the user moving through
  /// the transcript, so it suspends live-follow like a drag does.
  void _revealSearchFocus(AcpThreadSearchFocus focus) {
    final root = widget.entries.elementAtOrNull(focus.entryIndex);
    if (root is AcpStatusEntry &&
        root.body != null &&
        _expandedActivities.add(root.id)) {
      _refreshTranscriptDisclosure();
      _notifyExpandedActivitiesChanged();
    } else if (root is AcpUserPromptEntry) {
      var stackOpened = false;
      if (root.queued) {
        _ensureQueuedEntryVisible(entryId: root.id);
        if (!_queuedStackExpanded) {
          _queuedStackExpanded = true;
          stackOpened = true;
        }
      }
      var expanded = false;
      for (final key in acpUserPromptExpansionKeysForChildKey(
        root,
        focus.childKey,
      )) {
        if (_expandedActivities.add(key)) expanded = true;
      }
      if (expanded ||
          (stackOpened && _anyQueuedEntryHasExpandedVirtualText())) {
        _refreshTranscriptDisclosure();
      }
      if (expanded) {
        _notifyExpandedActivitiesChanged();
      }
    }
    final generation = ++_searchRevealGeneration;
    _userOwnsScrollPosition = true;
    _heldPromptStop = null;
    _letGoOfOpeningPrompt();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.searchFocus?.serial != focus.serial) return;
      if (focus.entryIndex < 0 || focus.entryIndex >= widget.entries.length) {
        return;
      }
      widget.onStickyPromptTap?.call();
      _searchRevealSeeking = true;
      unawaited(
        _scrollEntryIntoView(
          focus.entryIndex,
          childKey: focus.childKey,
          groupedEntryId: focus.entryId,
          topInset: _stickyPromptFits ? _stickyPromptHeight : 0,
          isCurrent: () => generation == _searchRevealGeneration,
        ).whenComplete(() {
          if (generation == _searchRevealGeneration) {
            _searchRevealSeeking = false;
          }
        }),
      );
    });
  }

  /// Ends a search reveal, halting its scroll animation if one is running.
  void _stopSearchReveal() {
    final generation = ++_searchRevealGeneration;
    if (!_searchRevealSeeking) return;
    _searchRevealSeeking = false;
    // After the frame: halting the animation dispatches scroll notifications,
    // which listeners must not receive during build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          generation == _searchRevealGeneration &&
          _controller.hasClients) {
        _controller.jumpTo(_controller.offset);
      }
    });
  }

  /// Jumps for a Jump request not handled yet. Requests are remembered here,
  /// not compared with the previous widget, so a divider that disappears and
  /// comes back never replays one.
  void _jumpToUnreadDividerIfAsked() {
    final divider = widget.unreadDivider;
    final serial = widget.unreadJumpSerial;
    if (serial == _handledUnreadJumpSerial) return;
    _handledUnreadJumpSerial = serial;
    if (divider == null) return;
    // Jumping is the user moving through the transcript, so it suspends
    // live-follow like a drag does.
    final generation = ++_searchRevealGeneration;
    _searchRevealSeeking = false;
    _userOwnsScrollPosition = true;
    _heldPromptStop = null;
    _letGoOfOpeningPrompt();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted ||
          divider.entryIndex < 0 ||
          divider.entryIndex >= widget.entries.length) {
        return;
      }
      widget.onStickyPromptTap?.call();
      // Leave room for the pinned prompt summary above the divider.
      await _scrollEntryIntoView(
        divider.entryIndex,
        topInset: _unreadDividerTopInset,
        isCurrent: () => generation == _searchRevealGeneration,
      );
      if (!mounted ||
          generation != _searchRevealGeneration ||
          !MediaQuery.supportsAnnounceOf(context)) {
        return;
      }
      unawaited(
        SemanticsService.sendAnnouncement(
          View.of(context),
          divider.earlierHistoryUnavailable
              ? 'Showing the oldest loaded message'
              : 'Showing the first unread message',
          Directionality.of(context),
        ),
      );
    });
  }

  @override
  void dispose() {
    _promptNavigationHideTimer?.cancel();
    _controller.removeListener(_scheduleStickyUpdate);
    _ownedController?.dispose();
    for (final node in _userPromptToggleFocusNodes.values) {
      node.dispose();
    }
    _userPromptToggleFocusNodes.clear();
    for (final node in _queuedStackHeaderFocusNodes.values) {
      node.dispose();
    }
    _queuedStackHeaderFocusNodes.clear();
    super.dispose();
  }

  /// Builds the thread's children where the entries changed. With [loadedAnew]
  /// a load of the earlier messages has ended, and may have replaced them all.
  bool _syncThreadChildren({bool loadedAnew = false}) {
    final nextSplit = widget.unreadDivider?.entryIndex;
    final opened = widget.history?.opened;
    final opensPrompt = opened != null && opened.serial != _handledOpenedSerial;
    final entriesChanged =
        !identical(_threadEntries, widget.entries) ||
        _splitBeforeEntryIndex != nextSplit;
    if (!entriesChanged && !opensPrompt) return false;
    final previousEntries = _threadEntries;
    final previousSplit = _splitBeforeEntryIndex;
    var previousAnchor = _scrollAnchor;
    final previousRunStart = _anchorRunStartEntryIndex;
    var lowestMaterializedEntryId = _earlierChildren.isEmpty
        ? null
        : _earlierChildren.last.entry.id;
    if (loadedAnew && previousEntries != null) {
      String? idNow(String? id) => id == null
          ? null
          : acpEntryIdAfterLoad(previousEntries, widget.entries, id);

      if (previousAnchor case final anchor?) {
        final id = idNow(anchor.entryId);
        previousAnchor = id == null
            ? null
            : AcpThreadScrollAnchor(
                entryId: id,
                childKey: anchor.childKey.replaceFirst(anchor.entryId, id),
              );
      }
      lowestMaterializedEntryId = idNow(lowestMaterializedEntryId);
    }
    _threadEntries = widget.entries;
    _splitBeforeEntryIndex = nextSplit;
    _updateQueueMarkers();
    _pruneUserPromptToggleFocusNodes();
    _pruneQueuedStackHeaderFocusNodes();

    if (widget.entries.isEmpty) {
      _hasInitializedAnchor = false;
      _anchorRunStartEntryIndex = 0;
      _forwardChildren = const [];
      _earlierChildren.clear();
      _earlierNextEntryIndex = 0;
      _estimatedUnmaterializedEarlierChildren = 0;
      _preAnchorFromRunCount = 0;
      _rebuildForwardIndexes();
      _rebuildEarlierIndexes();
      _reportScrollAnchor();
      return true;
    }

    if (widget.shrinkWrap) {
      _hasInitializedAnchor = true;
      _anchorRunStartEntryIndex = 0;
      _forwardChildren = buildAcpThreadChildren(
        widget.entries,
        startEntryIndex: 0,
        splitBeforeEntryIndex: nextSplit,
        expandedActivities: _expandedActivities,
        queuedStackExpanded: _queuedStackExpanded,
      );
      _earlierChildren.clear();
      _earlierNextEntryIndex = 0;
      _estimatedUnmaterializedEarlierChildren = 0;
      _preAnchorFromRunCount = 0;
      _rebuildForwardIndexes();
      _rebuildEarlierIndexes();
      _reportScrollAnchor();
      return true;
    }

    if (opensPrompt) {
      _handledOpenedSerial = opened.serial;
      if (_goToOpenedPrompt(opened.entryId)) {
        previousAnchor = _scrollAnchor;
        _startSliversOver();
      }
    } else if (previousAnchor != null &&
        previousEntries != null &&
        !widget.followTail &&
        !widget.entries.any((entry) => entry.id == previousAnchor!.entryId)) {
      previousAnchor =
          _anchorAtReader(previousEntries) ??
          _anchorNearReader(previousEntries);
      _startSliversOver();
    }

    if (previousAnchor != null) {
      final anchorId = previousAnchor.entryId;
      final retainedEntry = widget.entries.indexWhere(
        (entry) => entry.id == anchorId,
      );
      if (retainedEntry >= 0) {
        final runStart = acpGroupedRunStart(
          widget.entries,
          retainedEntry,
          splitBeforeEntryIndex: nextSplit,
        );
        final tailChildren = buildAcpThreadChildren(
          widget.entries,
          startEntryIndex: runStart,
          splitBeforeEntryIndex: nextSplit,
          expandedActivities: _expandedActivities,
          queuedStackExpanded: _queuedStackExpanded,
        );
        final splitAt = _resolveAnchorSplit(
          tailChildren,
          childKey: previousAnchor.childKey,
          entryIndex: retainedEntry,
        );
        _anchorRunStartEntryIndex = runStart;
        _forwardChildren = tailChildren.sublist(splitAt);
        final preAnchorFromRun = tailChildren.sublist(0, splitAt);
        final exactAnchorSurvived =
            _forwardChildren.isNotEmpty &&
            _forwardChildren.first.keyValue == previousAnchor.childKey;
        final canReuseEarlier =
            exactAnchorSurvived &&
            previousEntries != null &&
            previousSplit == nextSplit &&
            previousRunStart == runStart &&
            _preAnchorFromRunCount == preAnchorFromRun.length &&
            _entriesPrefixUnchanged(
              previousEntries,
              widget.entries,
              runStart,
            ) &&
            _earlierLeadingMatches(preAnchorFromRun);
        if (!canReuseEarlier) {
          _resetEarlierHistory(
            preAnchorFromRun: preAnchorFromRun,
            nextEntryIndex: runStart,
            materializeThroughEntryId: lowestMaterializedEntryId,
          );
        }
        _rebuildForwardIndexes();
        _reportScrollAnchor();
        return true;
      }
    }

    _initializeAnchor(nextSplit);
    return true;
  }

  /// Has both slivers count from the anchor, which is at another row now.
  void _startSliversOver() {
    _sliverOf(_earlierSliverKey)?.startOver();
    _sliverOf(_forwardSliverKey)?.startOver();
    // A jump on its way goes to where its target was before. Once stopped, it
    // looks for the target again. Not in a build, as it tells its listeners.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients || _userScroll.isUserScrolling) {
        return;
      }
      final position = _controller.position;
      if (position.isScrollingNotifier.value) position.jumpTo(position.pixels);
    });
  }

  /// Puts the prompt that was opened at the top of the viewport.
  bool _goToOpenedPrompt(String entryId) {
    _openingPrompt = null;
    if (!widget.entries.any((entry) => entry.id == entryId)) return false;
    // Takes over from a jump still seeking its prompt.
    _searchRevealGeneration++;
    _searchRevealSeeking = false;
    _awaitingInitialTailJump = false;
    _userOwnsScrollPosition = true;
    _heldPromptStop = entryId;
    _setTargetAtViewportTop(true);
    // No row has this key where the first of the prompt's is meant.
    _scrollAnchor = AcpThreadScrollAnchor(entryId: entryId, childKey: '');
    if (_controller.hasClients) {
      final position = _controller.position;
      if (position.hasPixels) position.correctBy(-position.pixels);
    }
    return true;
  }

  /// Makes the topmost row on screen that is among the entries the thread's
  /// anchor, when the one before is not, and keeps it where it is.
  AcpThreadScrollAnchor? _anchorAtReader(List<AcpTimelineEntry> previous) {
    if (!_controller.hasClients || !_controller.position.hasPixels) return null;
    final position = _controller.position;
    // Only a chat that loads its history in parts numbers its entries anew. In
    // another, a prompt that was sent twice must not be taken for the other.
    final ids = widget.history == null
        ? {for (final entry in widget.entries) entry.id}
        : null;
    for (final (row, box) in _rowsOnScreen()) {
      final id = ids == null
          ? acpEntryIdAfterLoad(
              previous,
              widget.entries,
              row.entry.id,
              sameContent: true,
            )
          : ids.lookup(row.entry.id);
      if (id == null) continue;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) return null;
      // The anchor is laid out at offset zero.
      final top = viewport.getOffsetToReveal(box, 0).offset - position.pixels;
      position.correctBy(-top - position.pixels);
      return AcpThreadScrollAnchor(
        entryId: id,
        childKey: row.keyValue.replaceFirst(row.entry.id, id),
      );
    }
    return null;
  }

  /// Makes the entry that came next after those on screen the thread's anchor
  /// when they are all gone, or the last one there is after a rewind.
  AcpThreadScrollAnchor? _anchorNearReader(List<AcpTimelineEntry> previous) {
    if (!_controller.hasClients || !_controller.position.hasPixels) return null;
    final row = _rowsOnScreen().firstOrNull?.$1;
    if (row == null) return null;
    final ids = {for (final entry in widget.entries) entry.id};
    final id = previous
        .skip(row.entryIndex)
        .map((entry) => entry.id)
        .firstWhere(ids.contains, orElse: () => widget.entries.last.id);
    final position = _controller.position;
    position.correctBy(-position.pixels);
    return AcpThreadScrollAnchor(entryId: id, childKey: '');
  }

  /// The rows on screen from the top down, as they were last laid out.
  Iterable<(AcpThreadChild, RenderBox)> _rowsOnScreen() sync* {
    final earlier = _earlierSliverKey.currentContext?.findRenderObject();
    if (earlier is RenderSliverMultiBoxAdaptor &&
        (earlier.geometry?.paintExtent ?? 0) > 0.5) {
      final bottom = earlier.constraints.scrollOffset;
      final top = bottom + earlier.constraints.remainingPaintExtent;
      for (
        var child = earlier.lastChild;
        child != null;
        child = earlier.childBefore(child)
      ) {
        final index = earlier.indexOf(child);
        final offset = earlier.childScrollOffset(child) ?? 0;
        if (offset < top - 0.5 &&
            offset + child.size.height > bottom + 0.5 &&
            index < _earlierChildren.length) {
          yield (_earlierChildren[index], child);
        }
      }
    }
    final forward = _forwardSliverKey.currentContext?.findRenderObject();
    if (forward is! RenderSliverMultiBoxAdaptor ||
        (forward.geometry?.paintExtent ?? 0) <= 0.5) {
      return;
    }
    final top = forward.constraints.scrollOffset;
    final bottom = top + forward.constraints.remainingPaintExtent;
    for (
      var child = forward.firstChild;
      child != null;
      child = forward.childAfter(child)
    ) {
      final index = forward.indexOf(child);
      final offset = forward.childScrollOffset(child) ?? 0;
      if (offset < bottom - 0.5 &&
          offset + child.size.height > top + 0.5 &&
          index < _forwardChildren.length) {
        yield (_forwardChildren[index], child);
      }
    }
  }

  void _initializeAnchor(int? nextSplit) {
    final initialAnchor = _hasInitializedAnchor || widget.followTail
        ? null
        : widget.initialScrollAnchor;
    _hasInitializedAnchor = true;
    if (initialAnchor != null) {
      final entryIndex = widget.entries.indexWhere(
        (entry) => entry.id == initialAnchor.entryId,
      );
      if (entryIndex >= 0) {
        final runStart = acpGroupedRunStart(
          widget.entries,
          entryIndex,
          splitBeforeEntryIndex: nextSplit,
        );
        final tailChildren = buildAcpThreadChildren(
          widget.entries,
          startEntryIndex: runStart,
          splitBeforeEntryIndex: nextSplit,
          expandedActivities: _expandedActivities,
          queuedStackExpanded: _queuedStackExpanded,
        );
        final splitAt = _resolveAnchorSplit(
          tailChildren,
          childKey: initialAnchor.childKey,
          entryIndex: entryIndex,
        );
        _anchorRunStartEntryIndex = runStart;
        _forwardChildren = tailChildren.sublist(splitAt);
        _resetEarlierHistory(
          preAnchorFromRun: tailChildren.sublist(0, splitAt),
          nextEntryIndex: runStart,
        );
        _rebuildForwardIndexes();
        _reportScrollAnchor();
        return;
      }
    }

    if (widget.followTail) {
      final tail = projectAcpThreadWindow(
        widget.entries,
        splitBeforeEntryIndex: nextSplit,
        expandedActivities: _expandedActivities,
        queuedStackExpanded: _queuedStackExpanded,
      );
      final splitAt = (tail.children.length - tail.initialVisibleChildren)
          .clamp(0, tail.children.length);
      _anchorRunStartEntryIndex = tail.startEntryIndex;
      _forwardChildren = tail.children.sublist(splitAt);
      _resetEarlierHistory(
        preAnchorFromRun: tail.children.sublist(0, splitAt),
        nextEntryIndex: tail.startEntryIndex,
      );
      if (_hasEarlierChildren) {
        _awaitingInitialTailJump = true;
      }
    } else {
      _anchorRunStartEntryIndex = 0;
      _forwardChildren = buildAcpThreadChildren(
        widget.entries,
        startEntryIndex: 0,
        splitBeforeEntryIndex: nextSplit,
        expandedActivities: _expandedActivities,
        queuedStackExpanded: _queuedStackExpanded,
      );
      _resetEarlierHistory(preAnchorFromRun: const [], nextEntryIndex: 0);
    }
    _rebuildForwardIndexes();
    _reportScrollAnchor();
  }

  int _resolveAnchorSplit(
    List<AcpThreadChild> tailChildren, {
    required String childKey,
    required int entryIndex,
  }) {
    final byKey = tailChildren.indexWhere(
      (child) => child.keyValue == childKey,
    );
    if (byKey >= 0) return byKey;
    final byEntry = tailChildren.indexWhere(
      (child) => child.entryIndex >= entryIndex,
    );
    return byEntry >= 0 ? byEntry : 0;
  }

  bool _entriesPrefixUnchanged(
    List<AcpTimelineEntry> previous,
    List<AcpTimelineEntry> next,
    int count,
  ) {
    if (previous.length < count || next.length < count) return false;
    for (var i = 0; i < count; i++) {
      if (!identical(previous[i], next[i])) return false;
    }
    return true;
  }

  bool _earlierLeadingMatches(List<AcpThreadChild> preAnchorFromRun) {
    if (_earlierChildren.length < preAnchorFromRun.length) return false;
    for (var i = 0; i < preAnchorFromRun.length; i++) {
      final expected = preAnchorFromRun[preAnchorFromRun.length - 1 - i];
      final existing = _earlierChildren[i];
      if (existing.keyValue != expected.keyValue ||
          !identical(existing.entry, expected.entry) ||
          existing.markdown != expected.markdown ||
          existing.userPartCount != expected.userPartCount ||
          existing.queuedStackSegment != expected.queuedStackSegment) {
        return false;
      }
    }
    return true;
  }

  void _resetEarlierHistory({
    required List<AcpThreadChild> preAnchorFromRun,
    required int nextEntryIndex,
    String? materializeThroughEntryId,
  }) {
    _earlierChildren
      ..clear()
      ..addAll(preAnchorFromRun.reversed);
    _preAnchorFromRunCount = preAnchorFromRun.length;
    _earlierNextEntryIndex = nextEntryIndex;
    _estimatedUnmaterializedEarlierChildren = nextEntryIndex == 0
        ? 0
        : estimateAcpThreadChildCount(
            widget.entries,
            startEntryIndex: 0,
            endEntryIndex: nextEntryIndex,
            splitBeforeEntryIndex: _splitBeforeEntryIndex,
            expandedActivities: _expandedActivities,
            queuedStackExpanded: _queuedStackExpanded,
          );
    _rebuildEarlierIndexes();
    if (materializeThroughEntryId != null && _earlierNextEntryIndex > 0) {
      final targetIndex = widget.entries.indexWhere(
        (entry) => entry.id == materializeThroughEntryId,
      );
      if (targetIndex >= 0 && targetIndex < _earlierNextEntryIndex) {
        _materializeEarlierThroughEntry(targetIndex);
      }
    }
  }

  void _refreshTranscriptDisclosure() {
    if (widget.entries.isEmpty) return;
    final anchor = _scrollAnchor;
    final lowestMaterializedEntryIndex = _earlierNextEntryIndex;
    final runStart = _anchorRunStartEntryIndex.clamp(0, widget.entries.length);
    final tailChildren = buildAcpThreadChildren(
      widget.entries,
      startEntryIndex: runStart,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
      expandedActivities: _expandedActivities,
      queuedStackExpanded: _queuedStackExpanded,
    );
    final anchorEntryIndex = anchor == null
        ? runStart
        : widget.entries.indexWhere((entry) => entry.id == anchor.entryId);
    final splitAt = anchor == null
        ? 0
        : _resolveAnchorSplit(
            tailChildren,
            childKey: anchor.childKey,
            entryIndex: anchorEntryIndex >= 0 ? anchorEntryIndex : runStart,
          );
    _forwardChildren = tailChildren.sublist(splitAt);
    _resetEarlierHistory(
      preAnchorFromRun: tailChildren.sublist(0, splitAt),
      nextEntryIndex: runStart,
    );
    if (lowestMaterializedEntryIndex < _earlierNextEntryIndex) {
      _materializeEarlierThroughEntry(lowestMaterializedEntryIndex);
    }
    _rebuildForwardIndexes();
    _reportScrollAnchor();
  }

  void _notifyExpandedActivitiesChanged() {
    widget.onExpandedActivitiesChanged?.call(
      Set<String>.unmodifiable(_expandedActivities),
    );
  }

  FocusNode _userPromptToggleFocusNode(String entryId, int partIndex) {
    final key = acpUserPromptPartExpansionKey(entryId, partIndex);
    return _userPromptToggleFocusNodes.putIfAbsent(
      key,
      () => FocusNode(debugLabel: 'acp-user-text-toggle-$key'),
    );
  }

  void _pruneUserPromptToggleFocusNodes() {
    if (_userPromptToggleFocusNodes.isEmpty) return;
    final entryIds = <String>{for (final entry in widget.entries) entry.id};
    final staleKeys = <String>[];
    for (final key in _userPromptToggleFocusNodes.keys) {
      final separator = key.lastIndexOf('#part-');
      final entryId = separator < 0 ? key : key.substring(0, separator);
      if (!entryIds.contains(entryId)) {
        staleKeys.add(key);
      }
    }
    for (final key in staleKeys) {
      _userPromptToggleFocusNodes.remove(key)?.dispose();
    }
  }

  Future<void> _restoreUserPromptToggleFocus(String key) async {
    if (!mounted) return;
    var node = _userPromptToggleFocusNodes[key];
    if (node == null) return;
    if (node.context == null) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      node = _userPromptToggleFocusNodes[key];
    }
    if (node != null && node.canRequestFocus && node.context != null) {
      node.requestFocus();
    }
  }

  FocusNode _queuedStackHeaderFocusNode(String firstEntryId) =>
      _queuedStackHeaderFocusNodes.putIfAbsent(
        firstEntryId,
        () => FocusNode(debugLabel: 'acp-queued-stack-header-$firstEntryId'),
      );

  void _pruneQueuedStackHeaderFocusNodes() {
    if (_queuedStackHeaderFocusNodes.isEmpty) return;
    final entryIds = <String>{for (final entry in widget.entries) entry.id};
    final staleKeys = <String>[
      for (final key in _queuedStackHeaderFocusNodes.keys)
        if (!entryIds.contains(key)) key,
    ];
    for (final key in staleKeys) {
      _queuedStackHeaderFocusNodes.remove(key)?.dispose();
    }
  }

  Future<void> _restoreQueuedStackHeaderFocus(String firstEntryId) async {
    if (!mounted) return;
    var node = _queuedStackHeaderFocusNodes[firstEntryId];
    if (node == null) return;
    if (node.context == null) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      node = _queuedStackHeaderFocusNodes[firstEntryId];
    }
    if (node != null && node.canRequestFocus && node.context != null) {
      node.requestFocus();
    }
  }

  void _toggleActivity(String id) {
    _userOwnsScrollPosition = true;
    widget.onStickyPromptTap?.call();
    setState(() {
      if (!_expandedActivities.remove(id)) _expandedActivities.add(id);
      _refreshTranscriptDisclosure();
    });
    _notifyExpandedActivitiesChanged();
    _scheduleStickyUpdate();
  }

  Set<int> _expandedUserPromptPartIndices(AcpUserPromptEntry entry) {
    Set<int>? indices;
    for (var i = 0; i < entry.parts.length; i++) {
      if (_expandedActivities.contains(
        acpUserPromptPartExpansionKey(entry.id, i),
      )) {
        (indices ??= <int>{}).add(i);
      }
    }
    return indices ?? const <int>{};
  }

  void _toggleUserPromptPart(
    AcpUserPromptEntry entry,
    int entryIndex,
    int partIndex, {
    bool scrollToEntryOnCollapse = false,
    bool restoreFocus = false,
  }) {
    final key = acpUserPromptPartExpansionKey(entry.id, partIndex);
    final partChildKey = acpUserPromptSegmentKey(
      entry.id,
      sourcePartIndex: partIndex,
      chunkIndex: 0,
    );
    double? preservedEarlierTopInset;
    final earlierIndex = _earlierChildIndexByKey[partChildKey];
    if (earlierIndex != null &&
        !scrollToEntryOnCollapse &&
        _controller.hasClients) {
      final minTop = _stickyPromptIndex != null && _stickyPromptFits
          ? _stickyPromptHeight
          : 0.0;
      final box = _findMaterializedSliverChild(_earlierSliverKey, earlierIndex);
      if (box != null && box.attached) {
        final viewport = RenderAbstractViewport.maybeOf(box);
        if (viewport != null) {
          final currentTop =
              viewport.getOffsetToReveal(box, 0).offset -
              _controller.position.pixels;
          final maxTop = math.max(
            minTop,
            _controller.position.viewportDimension - 120.0,
          );
          preservedEarlierTopInset = currentTop.clamp(minTop, maxTop);
        }
      }
      preservedEarlierTopInset ??= minTop;
    }
    _userOwnsScrollPosition = true;
    // Takes over from a jump still seeking its target.
    final generation = ++_searchRevealGeneration;
    _searchRevealSeeking = false;
    bool isCurrent() => generation == _searchRevealGeneration;
    widget.onStickyPromptTap?.call();
    var collapsed = false;
    setState(() {
      if (entry.queued) {
        _ensureQueuedEntryVisible(entryId: entry.id);
      }
      if (_expandedActivities.remove(key)) {
        collapsed = true;
      } else {
        _expandedActivities.add(key);
      }
      _refreshTranscriptDisclosure();
    });
    _notifyExpandedActivitiesChanged();
    _scheduleStickyUpdate();
    if (collapsed && scrollToEntryOnCollapse) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(() async {
          if (!mounted) return;
          if (entryIndex >= 0 &&
              entryIndex < widget.entries.length &&
              widget.entries[entryIndex].id == entry.id) {
            await _scrollEntryIntoView(
              entryIndex,
              childKey: partChildKey,
              groupedEntryId: entry.queued ? entry.id : null,
              topInset: _stickyPromptFits ? _stickyPromptHeight : 0,
              isCurrent: isCurrent,
            );
          }
          if (restoreFocus) {
            await _restoreUserPromptToggleFocus(key);
          }
        }());
      });
    } else if (preservedEarlierTopInset != null) {
      final targetTopInset = preservedEarlierTopInset;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(() async {
          if (!mounted) return;
          if (_controller.hasClients &&
              entryIndex >= 0 &&
              entryIndex < widget.entries.length &&
              widget.entries[entryIndex].id == entry.id) {
            final newEarlierIndex = _earlierChildIndexByKey[partChildKey];
            final box = newEarlierIndex == null
                ? null
                : _findMaterializedSliverChild(
                    _earlierSliverKey,
                    newEarlierIndex,
                  );
            if (box != null && box.attached) {
              final viewport = RenderAbstractViewport.maybeOf(box);
              if (viewport != null) {
                final position = _controller.position;
                final destination =
                    (viewport.getOffsetToReveal(box, 0).offset - targetTopInset)
                        .clamp(
                          position.minScrollExtent,
                          position.maxScrollExtent,
                        );
                if ((destination - position.pixels).abs() > 0.5) {
                  _controller.jumpTo(destination);
                }
              }
            } else {
              await _scrollEntryIntoView(
                entryIndex,
                childKey: partChildKey,
                topInset: targetTopInset,
                isCurrent: isCurrent,
              );
            }
          }
          if (restoreFocus) {
            await _restoreUserPromptToggleFocus(key);
          }
        }());
      });
    } else if (restoreFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_restoreUserPromptToggleFocus(key));
      });
    }
  }

  void _updateQueueMarkers() {
    final firstQueuedEntry =
        widget.entries.lastIndexWhere(
          (entry) => entry is! AcpUserPromptEntry || !entry.queued,
        ) +
        1;
    _firstQueuedEntryIndex = firstQueuedEntry;
    _historyBeforeQueueEndsWithUsage =
        firstQueuedEntry > 0 &&
        switch (widget.entries[firstQueuedEntry - 1]) {
          AcpUsageEntry(:final usage) => usage.hasData,
          _ => false,
        };
    if (!widget.entries.any(isQueuedAcpPrompt)) {
      _queuedStackExpanded = false;
      _queuedStackVisibleLimit = kAcpQueuedStackPageSize;
    }
  }

  // Search can locate a group by any member's ID. Flutter must only move
  // the row with the actual key, or multiple old rows can claim one slot.
  int? _sliverChildIndex(
    Key key,
    List<AcpThreadChild> children,
    Map<String, int> indexByKey,
  ) {
    if (key is! ValueKey<String>) return null;
    final index = indexByKey[key.value];
    return index != null && children[index].keyValue == key.value
        ? index
        : null;
  }

  void _rebuildForwardIndexes() {
    final firstChildIndexByEntry = <int, int>{};
    final childIndexByKey = <String, int>{};
    for (var index = 0; index < _forwardChildren.length; index++) {
      final child = _forwardChildren[index];
      if (child.toolGroupEntryIndices case final groupIndices?) {
        for (final entryIndex in groupIndices) {
          firstChildIndexByEntry.putIfAbsent(entryIndex, () => index);
        }
      } else if (child.queuedGroupEntryIndices case final groupIndices?) {
        for (final entryIndex in groupIndices) {
          firstChildIndexByEntry.putIfAbsent(entryIndex, () => index);
        }
      } else {
        firstChildIndexByEntry.putIfAbsent(child.entryIndex, () => index);
      }
      childIndexByKey[child.keyValue] = index;
      if (child.toolGroupEntries case final groupEntries?) {
        for (final groupEntry in groupEntries) {
          childIndexByKey[groupEntry.id] = index;
        }
      }
      if (child.queuedGroupEntries case final groupEntries?) {
        for (final groupEntry in groupEntries) {
          childIndexByKey[groupEntry.id] = index;
          childIndexByKey['queued-group-${groupEntry.id}'] = index;
        }
      }
    }
    _forwardFirstChildIndexByEntry = firstChildIndexByEntry;
    _forwardChildIndexByKey = childIndexByKey;
  }

  void _rebuildEarlierIndexes() {
    _earlierFirstChildIndexByEntry.clear();
    _earlierChildIndexByKey.clear();
    for (var index = 0; index < _earlierChildren.length; index++) {
      _indexEarlierChild(_earlierChildren[index], index);
    }
  }

  void _indexEarlierChild(AcpThreadChild child, int reverseIndex) {
    if (child.toolGroupEntryIndices case final groupIndices?) {
      for (final entryIndex in groupIndices) {
        _earlierFirstChildIndexByEntry[entryIndex] = reverseIndex;
      }
    } else if (child.queuedGroupEntryIndices case final groupIndices?) {
      for (final entryIndex in groupIndices) {
        _earlierFirstChildIndexByEntry[entryIndex] = reverseIndex;
      }
    } else {
      // Earlier children are added bottom-to-top, so overwriting keeps the
      // largest reverseIndex (the visually topmost child of that entry).
      _earlierFirstChildIndexByEntry[child.entryIndex] = reverseIndex;
    }
    _earlierChildIndexByKey[child.keyValue] = reverseIndex;
    if (child.toolGroupEntries case final groupEntries?) {
      for (final groupEntry in groupEntries) {
        _earlierChildIndexByKey[groupEntry.id] = reverseIndex;
      }
    }
    if (child.queuedGroupEntries case final groupEntries?) {
      for (final groupEntry in groupEntries) {
        _earlierChildIndexByKey[groupEntry.id] = reverseIndex;
        _earlierChildIndexByKey['queued-group-${groupEntry.id}'] = reverseIndex;
      }
    }
  }

  void _reportScrollAnchor() {
    final first = _forwardChildren.firstOrNull;
    final next = first == null
        ? null
        : AcpThreadScrollAnchor(
            entryId: first.entry.id,
            childKey: first.keyValue,
          );
    _scrollAnchor = next;
  }

  /// What stands below the last entry.
  Widget? get _footer =>
      !widget.shrinkWrap && (widget.history?.hasLater ?? false)
      ? _missingMessagesRow(widget.history!, 'later')
      : widget.footer;

  Widget _missingMessagesRow(AcpThreadHistory history, String which) {
    if (history.waitsForConnection) {
      final start = which[0].toUpperCase() + which.substring(1);
      return _LoadingMessagesRow('$start messages load once connected');
    }
    if (history.onAskAgain case final onAskAgain?) {
      return _LoadMessagesButton('Load $which messages', onAskAgain);
    }
    return _LoadingMessagesRow('Loading $which messages');
  }

  bool get _hasEarlierChildren =>
      _earlierChildren.isNotEmpty || _earlierNextEntryIndex > 0;

  int get _estimatedEarlierChildCount => _earlierNextEntryIndex == 0
      ? _earlierChildren.length
      : _earlierChildren.length +
            math.max(1, _estimatedUnmaterializedEarlierChildren);

  void _materializeNextEarlierRun() {
    if (_earlierNextEntryIndex <= 0) return;
    final previousEnd = _earlierNextEntryIndex;
    final runStart = acpGroupedRunStart(
      widget.entries,
      previousEnd - 1,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
    );
    final estimated = estimateAcpThreadChildCount(
      widget.entries,
      startEntryIndex: runStart,
      endEntryIndex: previousEnd,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
      expandedActivities: _expandedActivities,
      queuedStackExpanded: _queuedStackExpanded,
    );
    final built = buildAcpThreadChildren(
      widget.entries,
      startEntryIndex: runStart,
      endEntryIndex: previousEnd,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
      expandedActivities: _expandedActivities,
      queuedStackExpanded: _queuedStackExpanded,
    );
    _earlierNextEntryIndex = runStart;
    _estimatedUnmaterializedEarlierChildren = runStart == 0
        ? 0
        : math.max(0, _estimatedUnmaterializedEarlierChildren - estimated);
    for (var i = built.length - 1; i >= 0; i--) {
      final child = built[i];
      final reverseIndex = _earlierChildren.length;
      _earlierChildren.add(child);
      _indexEarlierChild(child, reverseIndex);
    }
    if (_estimatedEarlierChildCount != _builtEarlierSemanticCount &&
        !_semanticReindexScheduled) {
      _semanticReindexScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _semanticReindexScheduled = false;
        if (mounted &&
            _estimatedEarlierChildCount != _builtEarlierSemanticCount) {
          setState(() {});
        }
      });
    }
  }

  void _ensureEarlierChild(int reverseIndex) {
    while (_earlierChildren.length <= reverseIndex &&
        _earlierNextEntryIndex > 0) {
      _materializeNextEarlierRun();
    }
  }

  void _materializeEarlierThroughEntry(int targetEntryIndex) {
    while (_earlierNextEntryIndex > targetEntryIndex &&
        _earlierNextEntryIndex > 0) {
      _materializeNextEarlierRun();
    }
  }

  void _scheduleTailAnchor({bool reset = false}) {
    if (!widget.followTail || _slidingToLatest) return;
    if (reset) {
      _tailAnchorAttempts = 0;
      _tailAnchorStableFrames = 0;
      _lastTailMaxExtent = null;
    }
    if (_tailAnchorScheduled || _tailAnchorAttempts >= 24) return;
    _tailAnchorScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _tailAnchorScheduled = false;
      if (!mounted ||
          !widget.followTail ||
          _userOwnsScrollPosition ||
          _slidingToLatest ||
          !_controller.hasClients) {
        return;
      }
      final position = _controller.position;
      final target = position.maxScrollExtent;
      final jumped = (position.pixels - target).abs() > 0.5;
      if (jumped) {
        position.jumpTo(target);
      }
      final clearedInitialJump =
          _awaitingInitialTailJump && (target > 0.5 || !_hasEarlierChildren);
      if (clearedInitialJump) {
        setState(() => _awaitingInitialTailJump = false);
      }
      final priorExtent = _lastTailMaxExtent;
      final stable = priorExtent != null && (priorExtent - target).abs() <= 0.5;
      _lastTailMaxExtent = target;
      _tailAnchorStableFrames = stable ? _tailAnchorStableFrames + 1 : 0;
      _tailAnchorAttempts += 1;
      if ((jumped || clearedInitialJump) && _tailAnchorStableFrames < 2) {
        _scheduleTailAnchor();
      }
    });
  }

  bool _anchorsViewportEnd() => !_targetAtViewportTop;

  bool _followsContentEnd() =>
      widget.followTail && !_userOwnsScrollPosition && !_targetAtViewportTop;

  void _setTargetAtViewportTop(bool value) {
    if (_targetAtViewportTop == value) return;
    _targetAtViewportTop = value;
    widget.onTargetAtTopChanged?.call(value);
  }

  void _scheduleStickyUpdate() {
    if (_stickyUpdateScheduled) return;
    _stickyUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _stickyUpdateScheduled = false;
      if (!mounted) return;
      _updateStickyPrompt();
      if (_controller.hasClients) {
        _fillUnderfilledTranscript(_controller.position);
      }
    });
  }

  void _updateStickyPrompt() {
    if (!_controller.hasClients ||
        (_forwardChildren.isEmpty && !_hasEarlierChildren)) {
      _setViewportContext(
        stickyPromptIndex: null,
        firstEntryIndex: null,
        scrolls: false,
        atEnd: false,
      );
      _reportStickyPromptVisibility(false);
      _reportUnreadDividerPosition(null);
      return;
    }

    final topVisible = _findTopmostVisibleChild();
    if (topVisible == null) {
      _setViewportContext(
        stickyPromptIndex: null,
        firstEntryIndex: null,
        scrolls: false,
        atEnd: false,
      );
      _reportStickyPromptVisibility(false);
      _reportUnreadDividerPosition(null);
      return;
    }
    final (threadChild, firstVisibleIsTranscript) = topVisible;
    final entryIndex = threadChild.entryIndex;

    int? promptIndex;
    for (var index = entryIndex; index >= 0; index--) {
      final entry = widget.entries[index];
      if (entry is AcpUserPromptEntry && !entry.queued) {
        promptIndex = index;
        break;
      }
    }
    final promptIsVisible =
        firstVisibleIsTranscript &&
        promptIndex == entryIndex &&
        threadChild.entry is AcpUserPromptEntry &&
        !(threadChild.entry as AcpUserPromptEntry).queued;
    final nextStickyIndex = promptIsVisible ? null : promptIndex;
    final stickyVisible =
        _stickyPromptFits &&
        nextStickyIndex != null &&
        nextStickyIndex >= 0 &&
        nextStickyIndex < widget.entries.length &&
        widget.entries[nextStickyIndex] is AcpUserPromptEntry;
    _setViewportContext(
      stickyPromptIndex: nextStickyIndex,
      firstEntryIndex: entryIndex,
      scrolls:
          _controller.position.maxScrollExtent -
              _controller.position.minScrollExtent >
          1,
      // A line of slack, so a streaming reply does not flip it.
      atEnd: _controller.position.extentAfter < 40,
    );
    _reportStickyPromptVisibility(stickyVisible);
    _reportUnreadDividerPosition(
      _resolveUnreadDividerPosition(
        firstVisibleEntryIndex: entryIndex,
        stickyHeight: stickyVisible ? _stickyPromptHeight : 0,
      ),
    );
    _reportLastVisibleEntry();
    _reportVisibleRows();
    _reportPlace();
  }

  /// Tells the owner where the reader is.
  void _reportPlace() {
    final report = widget.onReaderMoved;
    if (report == null || widget.shrinkWrap) return;
    final (row, box) = _rowsOnScreen().firstOrNull ?? (null, null);
    final viewport = RenderAbstractViewport.maybeOf(box);
    if (row == null || box == null || viewport == null) return;
    // In a thread that starts at the first row, the padding is above it.
    final start = row.entryIndex == 0 && row.isFirstChildOfEntry
        ? widget.padding.resolve(Directionality.of(context)).top
        : 0.0;
    final place = (
      AcpThreadScrollAnchor(entryId: row.entry.id, childKey: row.keyValue),
      start +
          _controller.position.pixels -
          viewport.getOffsetToReveal(box, 0).offset,
    );
    if (place == _reportedPlace) return;
    _reportedPlace = place;
    report(place.$1, place.$2);
  }

  /// Rows between the reader and an end of the thread from which on more is
  /// asked for. A fling crosses tens of rows in the time that takes.
  static const _rowsAhead = 80;

  void _reportVisibleRows() {
    final history = widget.history;
    if (history == null ||
        widget.shrinkWrap ||
        _awaitingInitialTailJump ||
        !(history.hasEarlier || history.hasLater)) {
      return;
    }
    AcpThreadChild? first;
    AcpThreadChild? last;
    for (final (row, _) in _rowsOnScreen()) {
      first ??= row;
      last = row;
    }
    if (first == null || last == null) return;
    final position = _controller.position;
    final near = position.viewportDimension * 4;
    history.onVisibleRows(
      firstRow: first.entry.id,
      lastRow: last.lastEntry.id,
      nearStart: first.entryIndex < _rowsAhead || position.extentBefore < near,
      nearEnd:
          widget.entries.length - last.lastEntryIndex <= _rowsAhead ||
          position.extentAfter < near,
    );
  }

  void _reportStickyPromptVisibility(bool visible) {
    if (_reportedStickyPromptVisible == visible) return;
    _reportedStickyPromptVisible = visible;
    widget.onStickyPromptVisibilityChanged?.call(visible);
  }

  void _reportUnreadDividerPosition(AcpUnreadDividerPosition? position) {
    if (_hasReportedUnreadDividerPosition &&
        _reportedUnreadDividerPosition == position) {
      return;
    }
    _hasReportedUnreadDividerPosition = true;
    _reportedUnreadDividerPosition = position;
    widget.onUnreadDividerPositionChanged?.call(position);
  }

  AcpUnreadDividerPosition? _resolveUnreadDividerPosition({
    required int firstVisibleEntryIndex,
    required double stickyHeight,
  }) {
    final divider = widget.unreadDivider;
    if (divider == null) return null;
    final targetIndex = divider.entryIndex;
    final threadObject = context.findRenderObject();
    final threadBox = threadObject is RenderBox && threadObject.hasSize
        ? threadObject
        : null;
    final dividerObject = _unreadDividerKey.currentContext?.findRenderObject();
    if (threadBox != null &&
        dividerObject is RenderBox &&
        dividerObject.attached &&
        dividerObject.hasSize) {
      final top = dividerObject
          .localToGlobal(Offset.zero, ancestor: threadBox)
          .dy;
      final bottom = top + dividerObject.size.height;
      if (bottom <= stickyHeight + 4) {
        return AcpUnreadDividerPosition.aboveViewport;
      }
      if (top >= threadBox.size.height - 4) {
        return AcpUnreadDividerPosition.belowViewport;
      }
      return AcpUnreadDividerPosition.visible;
    }

    return targetIndex <= firstVisibleEntryIndex
        ? AcpUnreadDividerPosition.aboveViewport
        : AcpUnreadDividerPosition.belowViewport;
  }

  (AcpThreadChild, bool)? _findTopmostVisibleChild() {
    final earlierSliver = _earlierSliverKey.currentContext?.findRenderObject();
    if (earlierSliver is RenderSliverMultiBoxAdaptor &&
        earlierSliver.firstChild != null &&
        (earlierSliver.geometry?.paintExtent ?? 0) > 0.5) {
      final visibleTop =
          earlierSliver.constraints.scrollOffset +
          earlierSliver.constraints.remainingPaintExtent;
      var child = earlierSliver.lastChild;
      while (child != null) {
        final childBottom = earlierSliver.childScrollOffset(child) ?? 0;
        if (childBottom < visibleTop - 0.5) {
          final reverseIndex = earlierSliver.indexOf(child);
          if (reverseIndex >= 0 && reverseIndex < _earlierChildren.length) {
            return (_earlierChildren[reverseIndex], true);
          }
          break;
        }
        child = earlierSliver.childBefore(child);
      }
    }

    final forwardSliver = _forwardSliverKey.currentContext?.findRenderObject();
    if (forwardSliver is! RenderSliverMultiBoxAdaptor ||
        forwardSliver.firstChild == null ||
        _forwardChildren.isEmpty) {
      return null;
    }
    final viewportTop = forwardSliver.constraints.scrollOffset;
    var child = forwardSliver.firstChild;
    int? firstVisibleChildIndex;
    while (child != null) {
      final childTop = forwardSliver.childScrollOffset(child) ?? 0;
      final childBottom = childTop + child.size.height;
      if (childBottom > viewportTop + 0.5) {
        firstVisibleChildIndex = forwardSliver.indexOf(child);
        break;
      }
      child = forwardSliver.childAfter(child);
    }
    firstVisibleChildIndex ??= forwardSliver.indexOf(forwardSliver.lastChild!);
    final isTranscript =
        firstVisibleChildIndex >= 0 &&
        firstVisibleChildIndex < _forwardChildren.length;
    final clamped = firstVisibleChildIndex.clamp(
      0,
      _forwardChildren.length - 1,
    );
    return (_forwardChildren[clamped], isTranscript);
  }

  /// Tells the owner which row is the last one on screen.
  void _reportLastVisibleEntry() {
    final report = widget.onLastVisibleEntryChanged;
    if (report == null) return;
    (int, String)? lastVisible;
    final inset = widget.bottomOverlayInset;

    final forwardSliver = _forwardSliverKey.currentContext?.findRenderObject();
    var forwardRemainingPaint = 0.0;
    if (forwardSliver is RenderSliverMultiBoxAdaptor) {
      forwardRemainingPaint = forwardSliver.constraints.remainingPaintExtent;
      if (forwardSliver.firstChild != null &&
          (forwardSliver.geometry?.paintExtent ?? 0) > 0.5) {
        final unobscuredPaint = forwardRemainingPaint - inset;
        if (unobscuredPaint > 0.5) {
          final viewportBottom =
              forwardSliver.constraints.scrollOffset + unobscuredPaint;
          for (
            var child = forwardSliver.firstChild;
            child != null;
            child = forwardSliver.childAfter(child)
          ) {
            final top = forwardSliver.childScrollOffset(child) ?? 0;
            if (top >= viewportBottom) break;
            final index = forwardSliver.indexOf(child);
            if (index >= 0 && index < _forwardChildren.length) {
              final row = _forwardChildren[index];
              lastVisible = _lastVisibleEntryForRow(
                row,
                rowBox: child,
                rowTop: top,
                viewportBottom: viewportBottom,
              );
            }
          }
        }
      }
    }

    if (lastVisible == null) {
      final earlierSliver = _earlierSliverKey.currentContext
          ?.findRenderObject();
      if (earlierSliver is RenderSliverMultiBoxAdaptor &&
          earlierSliver.firstChild != null &&
          (earlierSliver.geometry?.paintExtent ?? 0) > 0.5) {
        final viewportBottom =
            earlierSliver.constraints.scrollOffset +
            math.max<double>(0, inset - forwardRemainingPaint);
        for (
          var child = earlierSliver.firstChild;
          child != null;
          child = earlierSliver.childAfter(child)
        ) {
          final bottom = earlierSliver.childScrollOffset(child) ?? 0;
          final top = bottom + child.size.height;
          if (top > viewportBottom + 0.5) {
            final index = earlierSliver.indexOf(child);
            if (index >= 0 && index < _earlierChildren.length) {
              final row = _earlierChildren[index];
              lastVisible = _lastVisibleEntryForRow(
                row,
                rowBox: child,
                rowTop: 0,
                viewportBottom: top - viewportBottom,
              );
            }
            break;
          }
        }
      }
    }

    if (lastVisible == null || lastVisible == _reportedLastVisibleRow) {
      return;
    }
    _reportedLastVisibleRow = lastVisible;
    report(lastVisible.$1, lastVisible.$2);
  }

  void _setViewportContext({
    required int? stickyPromptIndex,
    required int? firstEntryIndex,
    required bool scrolls,
    required bool atEnd,
  }) {
    if (_stickyPromptIndex == stickyPromptIndex &&
        _firstVisibleEntryIndex == firstEntryIndex &&
        _scrolls == scrolls &&
        _atEnd == atEnd) {
      return;
    }
    setState(() {
      _stickyPromptIndex = stickyPromptIndex;
      _firstVisibleEntryIndex = firstEntryIndex;
      _scrolls = scrolls;
      _atEnd = atEnd;
    });
  }

  bool _isSentPrompt(AcpTimelineEntry entry) =>
      entry is AcpUserPromptEntry && !entry.queued;

  /// The entries the prompt rail stops at: the start of the chat, then every
  /// sent prompt.
  List<int> _findPromptStops() => [
    if (widget.entries.isNotEmpty &&
        !_isSentPrompt(widget.entries.first) &&
        !(widget.history?.hasEarlier ?? false))
      0,
    for (final (index, entry) in widget.entries.indexed)
      if (_isSentPrompt(entry)) index,
  ];

  List<AcpHistoryPrompt> get _earlierPrompts =>
      widget.history?.earlierPrompts ?? const [];

  List<AcpHistoryPrompt> get _laterPrompts =>
      widget.history?.laterPrompts ?? const [];

  /// How many prompts the rail stops at: those among the entries and those of
  /// the conversation before and after them.
  int get _promptStopCount =>
      _earlierPrompts.length + _promptStops.length + _laterPrompts.length;

  /// The stop being read, the last one at or above the top of the viewport, or
  /// the one past them at the newest end of the chat.
  int _currentPromptStop() {
    final before = _earlierPrompts.length;
    if (_openingPrompt case final start?) {
      final earlier = _earlierPrompts.indexWhere((it) => it.start == start);
      if (earlier >= 0) return earlier;
      final later = _laterPrompts.indexWhere((it) => it.start == start);
      if (later >= 0) return before + _promptStops.length + later;
    }
    if (_heldPromptStop case final held?) {
      final stop = _promptStops.indexWhere(
        (entry) => widget.entries[entry].id == held,
      );
      if (stop >= 0) return before + stop;
    }
    if (_atEnd && !(widget.history?.hasLater ?? false)) return _promptStopCount;
    final at = _stickyPromptIndex ?? _firstVisibleEntryIndex ?? 0;
    // Entries above the first prompt answer the one before them.
    return math.max(
      0,
      before + _promptStops.lastIndexWhere((entry) => entry <= at),
    );
  }

  /// The prompt at [stop] if it is not among the entries.
  AcpHistoryPrompt? _unloadedPromptAt(int stop) {
    final before = _earlierPrompts.length;
    return stop < before
        ? _earlierPrompts.elementAtOrNull(stop)
        : _laterPrompts.elementAtOrNull(
            math.max(0, stop - before - _promptStops.length),
          );
  }

  bool _isLoadedStop(int stop) {
    final loaded = stop - _earlierPrompts.length;
    return loaded >= 0 && loaded < _promptStops.length;
  }

  String _promptStopLabel(int stop) {
    if (!_isLoadedStop(stop)) {
      final text = _unloadedPromptAt(stop)?.text ?? '';
      return text.isEmpty ? 'Your message' : text;
    }
    final entry = _promptStops[stop - _earlierPrompts.length];
    return switch (widget.entries.elementAtOrNull(entry)) {
      final AcpUserPromptEntry prompt => acpUserPromptSummary(prompt),
      _ => 'Start of chat',
    };
  }

  void _selectPromptStop(int stop) {
    if (!_controller.hasClients) return;
    // Ends a fling as the reader's own scroll. Left running, it would end with
    // the jump and pass for the reader stopping short of the latest.
    final position = _controller.position;
    if (position.isScrollingNotifier.value) position.jumpTo(position.pixels);
    if (stop >= _promptStopCount) {
      _scrollToLatest();
      return;
    }
    if (!_isLoadedStop(stop)) {
      if (_unloadedPromptAt(stop) case final prompt?) {
        unawaited(_openPrompt(prompt));
      }
      return;
    }
    final entryIndex = _promptStops[stop - _earlierPrompts.length];
    if (entryIndex == 0 && !(widget.history?.hasEarlier ?? false)) {
      _scrollToTop();
    } else {
      _navigateToPrompt(entryIndex);
    }
  }

  /// Goes to a prompt that has to be loaded first.
  Future<void> _openPrompt(AcpHistoryPrompt prompt) async {
    final history = widget.history;
    if (history == null) return;
    _showPromptNavigation();
    // Takes over from a jump still seeking its prompt.
    _searchRevealGeneration++;
    _searchRevealSeeking = false;
    _userOwnsScrollPosition = true;
    widget.onStickyPromptTap?.call();
    setState(() => _openingPrompt = prompt.start);
    await history.onOpenPrompt(prompt);
    if (mounted && _openingPrompt == prompt.start) {
      setState(() => _openingPrompt = null);
    }
  }

  /// Stays with where the reader went instead of the prompt that is loading.
  void _letGoOfOpeningPrompt() {
    if (_openingPrompt == null) return;
    _openingPrompt = null;
    widget.history?.onCancelOpen();
  }

  void _scrollToLatest() {
    if (!_controller.hasClients) return;
    _showPromptNavigation();
    // Takes over from a jump still seeking its prompt.
    _searchRevealGeneration++;
    _searchRevealSeeking = false;
    setState(() {
      _heldPromptStop = null;
      _letGoOfOpeningPrompt();
    });
    widget.onJumpToLatest?.call();
    _setTargetAtViewportTop(false);
    // The owner shows the newest messages in place of these.
    if (widget.history?.hasLater ?? false) return;
    final generation = _latestSlide = ++_searchRevealGeneration;
    unawaited(
      _seekEnd(
        latest: true,
        isCurrent: () => generation == _searchRevealGeneration,
      ).whenComplete(() {
        if (!mounted || generation != _searchRevealGeneration) return;
        _latestSlide = null;
        _scheduleTailAnchor(reset: true);
      }),
    );
  }

  /// How far a target slides to its place that was too far away to scroll to,
  /// which shows the reader the way it was in.
  static const double _slideExtent = 200;
  static const _slideDuration = Duration(milliseconds: 200);

  /// How many screens there are at most to a target that is scrolled to.
  static const _nearScreens = 3;

  bool _isFar(double distance) =>
      distance.abs() > _nearScreens * _controller.position.viewportDimension;

  RenderScrollAnchoringSliverList? _sliverOf(GlobalKey key) =>
      switch (key.currentContext?.findRenderObject()) {
        final RenderScrollAnchoringSliverList sliver => sliver,
        _ => null,
      };

  /// Scrolls to the [latest] message, or to the first one.
  Future<void> _seekEnd({
    required bool latest,
    required bool Function() isCurrent,
  }) async {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    // The end is learned on the way there when it is only estimated.
    for (var attempt = 0; attempt < 8; attempt++) {
      if (!mounted || !_controller.hasClients || !isCurrent()) return;
      final position = _controller.position;
      final destination = latest
          ? position.maxScrollExtent
          : position.minScrollExtent;
      final distance = destination - position.pixels;
      if (distance.abs() <= 0.5) return;
      if (_isFar(distance)) {
        if (latest || _hasEarlierChildren) {
          _sliverOf(latest ? _forwardSliverKey : _earlierSliverKey)
              ?.landOnLast();
        }
        if (!reduceMotion) {
          position.jumpTo(destination - distance.sign * _slideExtent);
        }
      }
      if (reduceMotion) {
        position.jumpTo(destination);
      } else {
        await _controller.animateTo(
          destination,
          duration: _slideDuration,
          curve: Curves.easeOutCubic,
        );
      }
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  void _handlePromptRailActive(bool active) {
    if (!mounted) return;
    if (!active) {
      _showPromptNavigation();
      return;
    }
    _promptNavigationHideTimer?.cancel();
    if (!_promptNavigationVisible) {
      setState(() => _promptNavigationVisible = true);
    }
  }

  void _fillUnderfilledTranscript(ScrollPosition position) {
    if (widget.shrinkWrap ||
        !_hasEarlierChildren ||
        !position.hasContentDimensions ||
        position.maxScrollExtent > 0.5 ||
        position.isScrollingNotifier.value) {
      return;
    }
    // A short final segment or collapsed thought leaves the forward sliver
    // shorter than the viewport, which would expose blank space at offset 0.
    // Promote one row at a time from the reverse sliver into the forward
    // sliver until the tail fills the viewport (or all earlier rows move over).
    _ensureEarlierChild(0);
    if (_earlierChildren.isEmpty) return;
    double? promotedHeight;
    final earlierSliver = _earlierSliverKey.currentContext?.findRenderObject();
    if (earlierSliver is RenderSliverMultiBoxAdaptor) {
      final first = earlierSliver.firstChild;
      if (first != null && earlierSliver.indexOf(first) == 0) {
        promotedHeight = first.size.height;
      }
    }
    final needsOffsetCorrection =
        (!widget.followTail || _userOwnsScrollPosition) &&
        position.pixels < -0.5;
    if (needsOffsetCorrection &&
        (promotedHeight == null || promotedHeight <= 0)) {
      return;
    }
    setState(() {
      final promoted = _earlierChildren.removeAt(0);
      if (_preAnchorFromRunCount > 0) {
        _preAnchorFromRunCount -= 1;
      }
      _forwardChildren = <AcpThreadChild>[promoted, ..._forwardChildren];
      if (promoted.entryIndex < _anchorRunStartEntryIndex) {
        _anchorRunStartEntryIndex = promoted.entryIndex;
      }
      _rebuildForwardIndexes();
      _rebuildEarlierIndexes();
      _reportScrollAnchor();
      _promotedRow = true;
    });
    if (needsOffsetCorrection) {
      position.correctPixels(position.pixels + promotedHeight!);
      // The row reaches above the viewport, where nothing else would lay it
      // out.
      if (position.pixels > 0) _sliverOf(_forwardSliverKey)?.startOver();
    }
    _scheduleStickyUpdate();
    _scheduleTailAnchor(reset: true);
  }

  void _showPromptNavigation() {
    if (widget.entries.isEmpty) return;
    _promptNavigationHideTimer?.cancel();
    if (!_promptNavigationVisible && mounted) {
      setState(() => _promptNavigationVisible = true);
    }
    _promptNavigationHideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted || !_promptNavigationVisible) return;
      if (_userScroll.isUserScrolling &&
          _controller.hasClients &&
          _controller.position.isScrollingNotifier.value) {
        // A held drag or a long fling. Its end starts the wait again.
        _showPromptNavigation();
        return;
      }
      setState(() => _promptNavigationVisible = false);
    });
  }

  /// Ends a jump under way when a finger is put on the list, which has stopped
  /// the list by then. Otherwise the jump would go on under the finger.
  void _handlePointerDown(PointerDownEvent event) {
    if (!ScrollConfiguration.of(context).dragDevices.contains(event.kind)) {
      return;
    }
    final wasSlidingToLatest = _slidingToLatest;
    _searchRevealGeneration++;
    _searchRevealSeeking = false;
    // The list takes a finger put on it during the slide, which ends following.
    // A row can only take it between two steps, and then the end is still due.
    if (wasSlidingToLatest) _scheduleTailAnchor(reset: true);
  }

  bool _handleThreadScroll(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final userInitiated =
        notification is ScrollStartNotification &&
            notification.dragDetails != null ||
        notification is ScrollUpdateNotification &&
            notification.dragDetails != null ||
        notification is OverscrollNotification &&
            notification.dragDetails != null ||
        notification is UserScrollNotification &&
            notification.direction != ScrollDirection.idle;
    // Scrolling by hand closes an open corner, like a tap elsewhere.
    if (userInitiated && _expandedCorner != null) {
      setState(() => _expandedCorner = null);
    }
    if (userInitiated) {
      // The user's own scroll wins over a search reveal still seeking.
      _searchRevealGeneration++;
      _searchRevealSeeking = false;
      _userOwnsScrollPosition = true;
      if (_awaitingInitialTailJump ||
          _heldPromptStop != null ||
          _openingPrompt != null) {
        setState(() {
          _awaitingInitialTailJump = false;
          _heldPromptStop = null;
          _letGoOfOpeningPrompt();
        });
      }
      _setTargetAtViewportTop(false);
      _showPromptNavigation();
    }
    final wasUserScrolling = _userScroll.isUserScrolling;
    _userScroll.followTailAfter(notification);
    if (wasUserScrolling && !_userScroll.isUserScrolling) {
      _showPromptNavigation();
    }
    return false;
  }

  void _navigateToPrompt(int entryIndex) {
    _showPromptNavigation();
    // A newer jump takes over from one still seeking its prompt.
    final generation = ++_searchRevealGeneration;
    _searchRevealSeeking = false;
    setState(() {
      _heldPromptStop = widget.entries.elementAtOrNull(entryIndex)?.id;
      _letGoOfOpeningPrompt();
    });
    unawaited(
      _scrollEntryIntoView(
        entryIndex,
        isCurrent: () => generation == _searchRevealGeneration,
      ),
    );
  }

  void _scrollToTop() {
    if (!_controller.hasClients) return;
    _showPromptNavigation();
    widget.onStickyPromptTap?.call();
    _setTargetAtViewportTop(true);
    final generation = ++_searchRevealGeneration;
    _userOwnsScrollPosition = true;
    setState(() {
      _awaitingInitialTailJump = false;
      _heldPromptStop = widget.entries.firstOrNull?.id;
      _letGoOfOpeningPrompt();
    });
    _materializeEarlierThroughEntry(0);
    unawaited(
      _seekEnd(
        latest: false,
        isCurrent: () => generation == _searchRevealGeneration,
      ),
    );
  }

  RenderBox? _findMaterializedSliverChild(
    GlobalKey sliverKey,
    int targetChildIndex,
  ) {
    final sliver = sliverKey.currentContext?.findRenderObject();
    if (sliver is! RenderSliverMultiBoxAdaptor) return null;
    var child = sliver.firstChild;
    while (child != null) {
      if (sliver.indexOf(child) == targetChildIndex) {
        return child;
      }
      child = sliver.childAfter(child);
    }
    return null;
  }

  Element? _findGroupElement(String groupKeyValue) {
    final groupKey = ValueKey<String>(groupKeyValue);
    Element? groupElement;

    void findGroupElement(Element element, int depth) {
      if (groupElement != null || depth > 10) return;
      final key = element.widget.key;
      if (key is ValueKey<String>) {
        if (key == groupKey) {
          groupElement = element;
        }
        return;
      }
      element.visitChildren((child) => findGroupElement(child, depth + 1));
    }

    for (final sliverKey in [_forwardSliverKey, _earlierSliverKey]) {
      final sliverElement = sliverKey.currentContext;
      if (sliverElement == null) continue;
      sliverElement.visitChildElements((child) => findGroupElement(child, 0));
      if (groupElement != null) return groupElement;
    }
    return null;
  }

  (int, String) _lastVisibleEntryForRow(
    AcpThreadChild row, {
    required RenderBox rowBox,
    required double rowTop,
    required double viewportBottom,
  }) {
    final List<AcpTimelineEntry>? groupEntries;
    final List<int>? groupIndices;
    final String itemKeyPrefix;
    if (row.toolGroupEntries != null && row.toolGroupEntryIndices != null) {
      groupEntries = row.toolGroupEntries;
      groupIndices = row.toolGroupEntryIndices;
      itemKeyPrefix = 'group-tool-';
    } else if (row.queuedGroupEntries != null &&
        row.queuedGroupEntryIndices != null &&
        row.queuedGroupEntries!.length >= 2) {
      groupEntries = row.queuedGroupEntries;
      groupIndices = row.queuedGroupEntryIndices;
      itemKeyPrefix = 'queued-stack-item-';
    } else {
      groupEntries = null;
      groupIndices = null;
      itemKeyPrefix = '';
    }
    if (groupEntries == null || groupIndices == null || !rowBox.attached) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    final root = _findGroupElement(row.keyValue);
    if (root == null) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    final mountedItems = <String, RenderBox>{};
    void collectItems(Element element) {
      final key = element.widget.key;
      if (key is ValueKey<String> && key.value.startsWith(itemKeyPrefix)) {
        final renderObject = element.renderObject;
        if (renderObject is RenderBox && renderObject.attached) {
          mountedItems[key.value.substring(itemKeyPrefix.length)] =
              renderObject;
        }
        return;
      }
      if (element.widget is AcpToolCallView) return;
      element.visitChildren(collectItems);
    }

    root.visitChildren(collectItems);
    if (mountedItems.isEmpty) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    (int, String)? visible;
    for (var i = 0; i < groupEntries.length; i++) {
      final childBox = mountedItems[groupEntries[i].id];
      if (childBox == null) break;
      final childTop =
          rowTop + childBox.localToGlobal(Offset.zero, ancestor: rowBox).dy;
      if (childTop < viewportBottom) {
        visible = (groupIndices[i], groupEntries[i].id);
      } else {
        break;
      }
    }
    return visible ?? (groupIndices.first, groupEntries.first.id);
  }

  RenderBox? _findGroupedItemRenderBox(
    String groupKeyValue,
    String entryId, {
    required String itemKeyPrefix,
    int? userPartSourceIndex,
  }) {
    final root = _findGroupElement(groupKeyValue);
    if (root == null) return null;

    final itemKey = ValueKey<String>('$itemKeyPrefix$entryId');
    Element? itemElement;

    void findItemElement(Element element) {
      if (itemElement != null) return;
      if (element.widget.key == itemKey) {
        itemElement = element;
        return;
      }
      if (element.widget is AcpToolCallView) return;
      element.visitChildren(findItemElement);
    }

    root.visitChildren(findItemElement);
    final foundItem = itemElement;
    if (foundItem == null) return null;

    if (userPartSourceIndex != null && userPartSourceIndex > 0) {
      final partKey = acpUserPromptPartAnchorKey(entryId, userPartSourceIndex);
      RenderBox? partBox;
      void findPartBox(Element element) {
        if (partBox != null) return;
        if (element.widget.key == partKey) {
          final renderObject = element.renderObject;
          if (renderObject is RenderBox && renderObject.attached) {
            partBox = renderObject;
          }
          return;
        }
        element.visitChildren(findPartBox);
      }

      foundItem.visitChildren(findPartBox);
      if (partBox != null) return partBox;
    }

    final renderObject = foundItem.renderObject;
    return renderObject is RenderBox && renderObject.attached
        ? renderObject
        : null;
  }

  Future<void> _revealGroupedItemTarget({
    required GlobalKey sliverKey,
    required int targetChildIndex,
    required String groupKeyValue,
    required String entryId,
    required String itemKeyPrefix,
    required double topInset,
    required bool reduceMotion,
    required bool Function() superseded,
    int? userPartSourceIndex,
  }) async {
    var groupBox = _findMaterializedSliverChild(sliverKey, targetChildIndex);
    var targetBox = _findGroupedItemRenderBox(
      groupKeyValue,
      entryId,
      itemKeyPrefix: itemKeyPrefix,
      userPartSourceIndex: userPartSourceIndex,
    );
    if (reduceMotion) {
      if (targetBox == null) {
        await WidgetsBinding.instance.endOfFrame;
        if (superseded()) return;
        groupBox = _findMaterializedSliverChild(sliverKey, targetChildIndex);
        targetBox = _findGroupedItemRenderBox(
          groupKeyValue,
          entryId,
          itemKeyPrefix: itemKeyPrefix,
          userPartSourceIndex: userPartSourceIndex,
        );
      }
    } else {
      double? priorGroupHeight;
      double? priorTargetHeight;
      double? priorTargetOffset;
      double? priorMaxExtent;
      var stableFrames = 0;
      for (var frame = 0; frame < 48; frame++) {
        if (superseded()) return;
        groupBox = _findMaterializedSliverChild(sliverKey, targetChildIndex);
        targetBox = _findGroupedItemRenderBox(
          groupKeyValue,
          entryId,
          itemKeyPrefix: itemKeyPrefix,
          userPartSourceIndex: userPartSourceIndex,
        );
        final currentTarget = targetBox;
        final currentViewport = currentTarget == null
            ? null
            : RenderAbstractViewport.maybeOf(currentTarget);
        if (groupBox != null &&
            groupBox.attached &&
            currentTarget != null &&
            currentTarget.attached &&
            currentViewport != null) {
          final groupHeight = groupBox.size.height;
          final targetHeight = currentTarget.size.height;
          final targetOffset = currentViewport
              .getOffsetToReveal(currentTarget, 0)
              .offset;
          final maxExtent = _controller.position.maxScrollExtent;
          final stable =
              priorGroupHeight != null &&
              priorTargetHeight != null &&
              priorTargetOffset != null &&
              priorMaxExtent != null &&
              (groupHeight - priorGroupHeight).abs() <= 0.5 &&
              (targetHeight - priorTargetHeight).abs() <= 0.5 &&
              (targetOffset - priorTargetOffset).abs() <= 0.5 &&
              (maxExtent - priorMaxExtent).abs() <= 0.5;
          stableFrames = stable ? stableFrames + 1 : 0;
          if (stableFrames >= 2) break;
          priorGroupHeight = groupHeight;
          priorTargetHeight = targetHeight;
          priorTargetOffset = targetOffset;
          priorMaxExtent = maxExtent;
        } else {
          stableFrames = 0;
        }
        await WidgetsBinding.instance.endOfFrame;
      }
      if (superseded()) return;
      groupBox = _findMaterializedSliverChild(sliverKey, targetChildIndex);
      targetBox = _findGroupedItemRenderBox(
        groupKeyValue,
        entryId,
        itemKeyPrefix: itemKeyPrefix,
        userPartSourceIndex: userPartSourceIndex,
      );
    }

    final revealTarget =
        (targetBox != null && targetBox.attached ? targetBox : null) ??
        (groupBox != null && groupBox.attached ? groupBox : null);
    if (revealTarget == null) return;
    final viewport = RenderAbstractViewport.maybeOf(revealTarget);
    if (viewport == null) return;
    final position = _controller.position;
    final reveal =
        viewport.getOffsetToReveal(revealTarget, 0).offset - topInset;
    final destination = reveal.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (reveal > position.maxScrollExtent + 0.5) {
      _setTargetAtViewportTop(false);
    }
    if (reduceMotion) {
      _controller.jumpTo(destination);
    } else {
      await _controller.animateTo(
        destination,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// Where [row] is among the earlier rows, which are made up to it when it is
  /// not among those there are any more.
  int? _earlierChildIndexOf(AcpThreadChild row) {
    final index = _earlierChildIndexByKey[row.keyValue];
    if (index != null || _earlierNextEntryIndex == 0) return index;
    final entryIndex = widget.entries.indexWhere(
      (entry) => entry.id == row.entry.id,
    );
    if (entryIndex < 0) return null;
    _materializeEarlierThroughEntry(entryIndex);
    return _earlierChildIndexByKey[row.keyValue];
  }

  /// Scrolls the first child of [entryIndex], or the child keyed [childKey]
  /// when given, to the viewport top, leaving [topInset] above it. Stops as
  /// soon as [isCurrent] reports that a newer scroll has superseded it.
  Future<void> _scrollEntryIntoView(
    int entryIndex, {
    required bool Function() isCurrent,
    String? childKey,
    String? groupedEntryId,
    double topInset = 0,
  }) async {
    bool superseded() => !mounted || !_controller.hasClients || !isCurrent();
    if (!_controller.hasClients) return;
    bool isEarlier;
    int? targetChildIndex;
    if (childKey != null) {
      final forwardMatch = _forwardChildIndexByKey[childKey];
      if (forwardMatch != null) {
        isEarlier = false;
        targetChildIndex = forwardMatch;
      } else {
        _materializeEarlierThroughEntry(entryIndex);
        final earlierMatch = _earlierChildIndexByKey[childKey];
        if (earlierMatch != null) {
          isEarlier = true;
          targetChildIndex = earlierMatch;
        } else {
          isEarlier = false;
        }
      }
    } else {
      isEarlier = false;
    }
    if (targetChildIndex == null) {
      // For entry-only jumps (or when a specific key is no longer present),
      // prefer the chronologically first child of the entry: any child in the
      // earlier sliver precedes children of the same entry in the forward one.
      _materializeEarlierThroughEntry(entryIndex);
      final earlierMatch = _earlierFirstChildIndexByEntry[entryIndex];
      if (earlierMatch != null) {
        isEarlier = true;
        targetChildIndex = earlierMatch;
      } else {
        isEarlier = false;
        targetChildIndex = _forwardFirstChildIndexByEntry[entryIndex];
      }
    }
    if (targetChildIndex == null) return;
    if (_awaitingInitialTailJump) {
      setState(() => _awaitingInitialTailJump = false);
      await WidgetsBinding.instance.endOfFrame;
      if (superseded()) return;
    }
    final targetRow = isEarlier
        ? _earlierChildren[targetChildIndex]
        : _forwardChildren[targetChildIndex];
    String? targetGroupEntryId;
    var targetGroupKeyPrefix = 'group-tool-';
    int? targetUserPartSourceIndex;
    if (targetRow.toolGroupEntries case final groupEntries?) {
      for (final groupEntry in groupEntries) {
        if ((groupedEntryId != null && groupEntry.id == groupedEntryId) ||
            (childKey != null && groupEntry.id == childKey)) {
          targetGroupEntryId = groupEntry.id;
          targetGroupKeyPrefix = 'group-tool-';
          break;
        }
      }
    } else if (targetRow.queuedGroupEntries case final groupEntries?) {
      for (final groupEntry in groupEntries) {
        final partSourceIndex = childKey == null
            ? null
            : acpUserPromptSourceIndexForChildKey(groupEntry.id, childKey);
        if ((groupedEntryId != null && groupEntry.id == groupedEntryId) ||
            partSourceIndex != null ||
            (childKey != null && 'queued-group-${groupEntry.id}' == childKey)) {
          targetGroupEntryId = groupEntry.id;
          targetGroupKeyPrefix = 'queued-stack-item-';
          targetUserPartSourceIndex = partSourceIndex;
          break;
        }
      }
    }
    widget.onStickyPromptTap?.call();
    _setTargetAtViewportTop(true);
    // A sticky prompt or search match can be many screens away and therefore
    // have no built element yet. Its row is scrolled to when it is near, and
    // laid out by itself close to its place when it is not. Then it moves to
    // its exact scroll offset.
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    Future<void> scrollTo(double destination, Duration duration) => reduceMotion
        ? Future.sync(() => _controller.jumpTo(destination))
        : _controller.animateTo(
            destination,
            duration: duration,
            curve: Curves.easeOutCubic,
          );
    var arrivals = 0;
    for (var attempt = 0; attempt < 16; attempt++) {
      if (superseded()) return;
      while (_promotedRow) {
        await WidgetsBinding.instance.endOfFrame;
        if (superseded()) return;
      }
      // Rows come and go meanwhile, and move between the slivers.
      final forwardIndex = _forwardChildIndexByKey[targetRow.keyValue];
      final targetChildIndex = forwardIndex ?? _earlierChildIndexOf(targetRow);
      if (targetChildIndex == null) return;
      final targetSliverKey = forwardIndex == null
          ? _earlierSliverKey
          : _forwardSliverKey;
      final position = _controller.position;
      double inRange(double offset) =>
          offset.clamp(position.minScrollExtent, position.maxScrollExtent);
      final child = _findMaterializedSliverChild(
        targetSliverKey,
        targetChildIndex,
      );
      if (child != null) {
        if (targetGroupEntryId != null) {
          await _revealGroupedItemTarget(
            sliverKey: targetSliverKey,
            targetChildIndex: targetChildIndex,
            groupKeyValue: targetRow.keyValue,
            entryId: targetGroupEntryId,
            itemKeyPrefix: targetGroupKeyPrefix,
            userPartSourceIndex: targetUserPartSourceIndex,
            topInset: topInset,
            reduceMotion: reduceMotion,
            superseded: superseded,
          );
          return;
        }
        final reveal =
            RenderAbstractViewport.of(child)
                .getOffsetToReveal(child, 0)
                .offset -
            topInset;
        final destination = inRange(reveal);
        // A target too near the end to reach the top leaves the view at the
        // end, where a resize keeps the newest lines.
        _setTargetAtViewportTop(reveal <= position.maxScrollExtent + 0.5);
        // What the rows around it measure can move it a little on the way.
        if ((destination - position.pixels).abs() <= 0.5 || arrivals == 3) {
          // An earlier jump can still be on its way from here, and the chat can
          // have come to end before where this one got to.
          if (arrivals == 3 || position.isScrollingNotifier.value) {
            position.jumpTo(destination);
          }
          return;
        }
        arrivals++;
        await scrollTo(destination, _slideDuration);
      } else {
        final sliver = _sliverOf(targetSliverKey);
        if (sliver == null) return;
        // Tall rows can keep the estimate off, on one side and the other.
        final estimate =
            sliver.landOn(targetChildIndex, always: attempt >= 3) - topInset;
        final distance = estimate - position.pixels;
        if (attempt < 3 && !_isFar(distance)) {
          final screens = distance.abs() / position.viewportDimension;
          await scrollTo(
            inRange(estimate),
            Duration(milliseconds: 140 + (screens * 20).round()),
          );
        } else {
          final slide = reduceMotion ? 0.0 : distance.sign * _slideExtent;
          position.jumpTo(inRange(estimate - slide));
        }
      }
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// The active search focus's serial when [entry] holds the match, so a
  /// collapsed tool call or reasoning block opens to show it.
  Object? _searchRevealToken(AcpTimelineEntry entry) {
    final focus = widget.searchFocus;
    return focus?.entryId == entry.id ? focus!.serial : null;
  }

  Widget _buildEntry(
    BuildContext context,
    AcpTimelineEntry entry, {
    required int entryIndex,
    Widget? usageTrailing,
    ({Widget toggle, Widget? icons})? corner,
  }) {
    switch (entry) {
      case AcpQuestionResponseEntry():
        return AcpQuestionResponseView(
          entry: entry,
          trailing: corner?.toggle,
          trailingActions: corner?.icons,
        );
      case AcpUserPromptEntry():
        return AcpUserPromptView(
          entry: entry,
          onSteer: widget.onSteerQueuedPrompt,
          steerEnabled: widget.canSteerQueuedPrompt,
          steering:
              widget.steeringMessageId != null &&
              widget.steeringMessageId == entry.localMessageId,
          onEdit: widget.onEditQueuedPrompt,
          onCancel: widget.onCancelQueuedPrompt,
          editing:
              widget.editingQueuedMessageId != null &&
              widget.editingQueuedMessageId == entry.localMessageId,
          imageResolver: widget.imageResolver,
          onTapImage: widget.onTapImage,
          onOpenResource: widget.onOpenResource,
          onCopyResource: widget.onCopyResource,
          onCopyText: widget.entryActions?.onCopy,
          onTapLink: widget.onTapLink,
          onCopyCode: widget.onCopyCode,
          expandedPartIndices: _expandedUserPromptPartIndices(entry),
          onTogglePartExpanded:
              (
                partIndex, {
                bool scrollToEntryOnCollapse = false,
                bool restoreFocus = false,
              }) => _toggleUserPromptPart(
                entry,
                entryIndex,
                partIndex,
                scrollToEntryOnCollapse: scrollToEntryOnCollapse,
                restoreFocus: restoreFocus,
              ),
          toggleFocusNodeForPart: (partIndex) =>
              _userPromptToggleFocusNode(entry.id, partIndex),
          trailing: corner?.toggle,
          trailingActions: corner?.icons,
        );
      case AcpAssistantMessageEntry():
        return _AssistantMessage(
          entry: entry,
          onTapLink: widget.onTapLink,
          imageResolver: widget.imageResolver,
          onTapImage: widget.onTapImage,
          onCopyCode: widget.onCopyCode,
        );
      case AcpThoughtEntry():
        return AcpThoughtView(
          entry: entry,
          revealToken: _searchRevealToken(entry),
          onTapLink: widget.onTapLink,
          imageResolver: widget.imageResolver,
          trailing: corner?.toggle,
          trailingActions: corner?.icons,
        );
      case AcpPlanEntry():
        return AcpPlanView(
          plan: entry.plan,
          onTapLink: widget.onTapLink,
          onOpenLocation: widget.onOpenLocation,
        );
      case AcpToolCallEntry():
        final tool = AcpResourceActions(
          onOpen: widget.onOpenResource,
          onCopy: widget.onCopyResource,
          child: AcpToolCallView(
            toolCall: entry.toolCall,
            revealToken: _searchRevealToken(entry),
            onOpenLocation: widget.onOpenLocation,
            onTapLink: widget.onTapLink,
          ),
        );
        final sessionResolver = AcpTerminalOutputScope.maybeOf(context)
            ?.forSession;
        if (entry.sessionId case final child? when sessionResolver != null) {
          return AcpTerminalOutputScope(
            resolver: sessionResolver(child),
            child: tool,
          );
        }
        return tool;
      case AcpSubagentTranscriptEntry():
        return AcpSubagentRow(
          agent: entry,
          onTap: widget.onOpenSubagent == null
              ? null
              : () => widget.onOpenSubagent!(entry),
        );
      case AcpUsageEntry():
        return AcpUsageView(usage: entry.usage, trailing: usageTrailing);
      case AcpStatusEntry():
        final body = entry.body;
        final link = entry.linkedMessage;
        final openLink = link == null || widget.onOpenLinkedMessage == null
            ? null
            : () => widget.onOpenLinkedMessage!(link);
        if (body == null && openLink == null) {
          return AcpStatusEntryView(entry: entry);
        }
        final open = body != null && _expandedActivities.contains(entry.id);
        return Semantics(
          expanded: body == null ? null : open,
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingSm,
            ),
            leading: const Icon(Icons.subject_outlined),
            title: Text(
              entry.message,
              style: Theme.of(context).textTheme.labelLarge,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (openLink != null)
                  IconButton(
                    tooltip: 'Show in ${link!.sessionName}',
                    onPressed: openLink,
                    icon: const Icon(Icons.open_in_new, size: 18),
                  ),
                if (body != null)
                  Icon(open ? Icons.expand_less : Icons.expand_more),
              ],
            ),
            onTap: body == null ? openLink : () => _toggleActivity(entry.id),
          ),
        );
      case AcpModelChangeEntry():
        return AcpModelChangeView(entry: entry);
      case AcpInlineTerminalEntry():
        return AcpInlineTerminalCard(entry: entry);
    }
  }

  Widget? _buildEarlierListChild(BuildContext context, int reverseIndex) {
    _ensureEarlierChild(reverseIndex);
    if (reverseIndex >= _earlierChildren.length) return null;
    return _buildThreadRow(context, _earlierChildren[reverseIndex]);
  }

  Widget _buildForwardListChild(BuildContext context, int forwardIndex) {
    if (forwardIndex == _forwardChildren.length) {
      return Padding(
        key: const ValueKey('acp-message-thread-footer'),
        padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
        child: Align(alignment: Alignment.centerLeft, child: _footer),
      );
    }
    return _buildThreadRow(context, _forwardChildren[forwardIndex]);
  }

  // Keep only recent nonzero pans. A disposed row must not keep its
  // controllers, text or recognizers alive.
  void _savePan(_FenceKey key, AcpCodeBlockScrollState state) {
    _savedPans.remove(key);
    if (state.offset == 0) return;
    _savedPans[key] = state;
    if (_savedPans.length > 32) _savedPans.remove(_savedPans.keys.first);
  }

  // The first split can move the code into a different sliver child when
  // prose precedes it. Seed the group from the reader's last horizontal pan.
  void _rememberFenceScroll(AcpThreadChild row, ScrollNotification event) {
    if (event is ScrollStartNotification) {
      final context = event.context;
      if (context == null ||
          context.findAncestorWidgetOfExactType<AcpCodeBlock>() == null ||
          !AcpMarkdownBody.isLastBlock(context)) {
        _scrollingFence = null;
        return;
      }
      final start = row.openFenceStart();
      _scrollingFence = start == null ? null : (row.entry.id, null, start);
    }
    final key = _scrollingFence;
    if (key != null && key.$1 == row.entry.id) {
      final metrics = event.metrics;
      _savePan(
        key,
        AcpCodeBlockScrollState(
          metrics.pixels.clamp(0.0, metrics.maxScrollExtent),
        ),
      );
      if (event is ScrollEndNotification) _scrollingFence = null;
    }
  }

  Widget _buildThreadRow(BuildContext context, AcpThreadChild threadChild) {
    final entry = threadChild.entry;
    final focus = widget.searchFocus;
    final corner = _entryCorner(threadChild);
    var highlightRow = focus != null && focus.childKey == threadChild.keyValue;
    Widget content;
    if (threadChild.isToolGroup) {
      final groupEntries = threadChild.toolGroupEntries!;
      String? matchingEntryId;
      if (focus != null) {
        for (final groupEntry in groupEntries) {
          if (focus.entryId == groupEntry.id ||
              focus.childKey == groupEntry.id) {
            matchingEntryId = groupEntry.id;
            break;
          }
        }
      }
      content = AcpResourceActions(
        onOpen: widget.onOpenResource,
        onCopy: widget.onCopyResource,
        child: AcpToolCallGroupView(
          entries: groupEntries,
          revealEntryId: matchingEntryId,
          revealToken: matchingEntryId != null ? focus!.serial : null,
          onOpenLocation: widget.onOpenLocation,
          onTapLink: widget.onTapLink,
        ),
      );
      final groupSession = groupEntries.first.sessionId;
      final sessionResolver = AcpTerminalOutputScope.maybeOf(context)
          ?.forSession;
      if (groupSession != null && sessionResolver != null) {
        content = AcpTerminalOutputScope(
          resolver: sessionResolver(groupSession),
          child: content,
        );
      }
    } else if (threadChild.isQueuedGroup) {
      final groupEntries = threadChild.queuedGroupEntries!;
      final groupIndices = threadChild.queuedGroupEntryIndices!;
      String? matchingEntryId;
      if (focus != null) {
        for (final groupEntry in groupEntries) {
          if (focus.entryId == groupEntry.id ||
              focus.childKey == groupEntry.id ||
              focus.childKey == 'queued-group-${groupEntry.id}' ||
              acpUserPromptSourceIndexForChildKey(
                    groupEntry.id,
                    focus.childKey,
                  ) !=
                  null) {
            matchingEntryId = groupEntry.id;
            break;
          }
        }
      }
      highlightRow = highlightRow || matchingEntryId != null;
      final headerFocusEntryId = groupEntries.first.id;
      content = AcpQueuedPromptStack(
        entries: groupEntries,
        expanded: _queuedStackExpanded,
        onExpandedChanged: (expanded) => _setQueuedStackExpanded(
          expanded,
          headerFocusEntryId: headerFocusEntryId,
        ),
        headerFocusNode: _queuedStackHeaderFocusNode(headerFocusEntryId),
        visibleLimit: _queuedStackVisibleLimit,
        onVisibleLimitChanged: _setQueuedStackVisibleLimit,
        revealEntryId: matchingEntryId,
        revealToken: matchingEntryId != null ? focus!.serial : null,
        onSteer: widget.onSteerQueuedPrompt,
        steerEnabled: widget.canSteerQueuedPrompt,
        steeringMessageId: widget.steeringMessageId,
        onEdit: widget.onEditQueuedPrompt,
        onCancel: widget.onCancelQueuedPrompt,
        editingMessageId: widget.editingQueuedMessageId,
        imageResolver: widget.imageResolver,
        onTapImage: widget.onTapImage,
        onOpenResource: widget.onOpenResource,
        onCopyResource: widget.onCopyResource,
        onCopyText: widget.entryActions?.onCopy,
        onTapLink: widget.onTapLink,
        onCopyCode: widget.onCopyCode,
        expandedPartIndicesForEntry: _expandedUserPromptPartIndices,
        onTogglePartExpanded:
            (
              queuedEntry,
              partIndex, {
              bool scrollToEntryOnCollapse = false,
              bool restoreFocus = false,
            }) {
              final idx = groupEntries.indexOf(queuedEntry);
              final entryIndex = idx >= 0
                  ? groupIndices[idx]
                  : threadChild.entryIndex;
              _toggleUserPromptPart(
                queuedEntry,
                entryIndex,
                partIndex,
                scrollToEntryOnCollapse: scrollToEntryOnCollapse,
                restoreFocus: restoreFocus,
              );
            },
        toggleFocusNodeForPart: (queuedEntry, partIndex) =>
            _userPromptToggleFocusNode(queuedEntry.id, partIndex),
      );
    } else if (threadChild.queuedStackSegment case final segment?) {
      if (segment.kind == AcpQueuedStackSegmentKind.header) {
        final headerFocusEntryId = segment.groupEntries.first.id;
        content = AcpQueuedPromptStackHeaderSegment(
          entries: segment.groupEntries,
          headerFocusNode: _queuedStackHeaderFocusNode(headerFocusEntryId),
          steeringMessageId: widget.steeringMessageId,
          editingMessageId: widget.editingQueuedMessageId,
          onCollapse: () => _setQueuedStackExpanded(
            false,
            headerFocusEntryId: headerFocusEntryId,
          ),
        );
      } else {
        final queuedEntry = entry as AcpUserPromptEntry;
        content = AcpQueuedPromptStackItemSegment(
          entry: queuedEntry,
          index: segment.itemIndex,
          totalCount: segment.groupEntries.length,
          paintBottom: segment.paintBottom,
          isFirstSegment: segment.isFirstSegmentOfItem,
          isLastSegment: segment.isLastSegmentOfItem,
          steering:
              widget.steeringMessageId != null &&
              widget.steeringMessageId == queuedEntry.localMessageId,
          editing:
              widget.editingQueuedMessageId != null &&
              widget.editingQueuedMessageId == queuedEntry.localMessageId,
          highlighted: highlightRow,
          parts: threadChild.userParts,
          partSourceIndex: threadChild.userPartSourceIndex,
          textChunkIndex: threadChild.userTextChunkIndex,
          textChunkCount: threadChild.userTextChunkCount,
          segmentIndex: threadChild.userPartIndex,
          segmentCount: threadChild.userPartCount,
          continuesPreviousText: threadChild.userContinuesPreviousText,
          continuesIntoNextText: threadChild.userContinuesIntoNextText,
          onSteer: widget.onSteerQueuedPrompt,
          steerEnabled: widget.canSteerQueuedPrompt,
          onEdit: widget.onEditQueuedPrompt,
          onCancel: widget.onCancelQueuedPrompt,
          imageResolver: widget.imageResolver,
          onTapImage: widget.onTapImage,
          onOpenResource: widget.onOpenResource,
          onCopyResource: widget.onCopyResource,
          onCopyText: widget.entryActions?.onCopy,
          onTapLink: widget.onTapLink,
          onCopyCode: widget.onCopyCode,
          expandedPartIndices: _expandedUserPromptPartIndices(queuedEntry),
          onTogglePartExpanded:
              (
                partIndex, {
                bool scrollToEntryOnCollapse = false,
                bool restoreFocus = false,
              }) => _toggleUserPromptPart(
                queuedEntry,
                threadChild.entryIndex,
                partIndex,
                scrollToEntryOnCollapse: scrollToEntryOnCollapse,
                restoreFocus: restoreFocus,
              ),
          toggleFocusNodeForPart: (partIndex) =>
              _userPromptToggleFocusNode(queuedEntry.id, partIndex),
        );
      }
    } else if (entry is AcpUserPromptEntry && threadChild.userParts != null) {
      content = AcpUserPromptView(
        entry: entry,
        onSteer: widget.onSteerQueuedPrompt,
        steerEnabled: widget.canSteerQueuedPrompt,
        steering:
            widget.steeringMessageId != null &&
            widget.steeringMessageId == entry.localMessageId,
        onEdit: widget.onEditQueuedPrompt,
        onCancel: widget.onCancelQueuedPrompt,
        editing:
            widget.editingQueuedMessageId != null &&
            widget.editingQueuedMessageId == entry.localMessageId,
        parts: threadChild.userParts,
        segmentIndex: threadChild.userPartIndex,
        segmentCount: threadChild.userPartCount,
        partSourceIndex: threadChild.userPartSourceIndex,
        textChunkIndex: threadChild.userTextChunkIndex,
        textChunkCount: threadChild.userTextChunkCount,
        continuesPreviousText: threadChild.userContinuesPreviousText,
        continuesIntoNextText: threadChild.userContinuesIntoNextText,
        expandedPartIndices: _expandedUserPromptPartIndices(entry),
        onTogglePartExpanded:
            (
              partIndex, {
              bool scrollToEntryOnCollapse = false,
              bool restoreFocus = false,
            }) => _toggleUserPromptPart(
              entry,
              threadChild.entryIndex,
              partIndex,
              scrollToEntryOnCollapse: scrollToEntryOnCollapse,
              restoreFocus: restoreFocus,
            ),
        toggleFocusNodeForPart: (partIndex) =>
            _userPromptToggleFocusNode(entry.id, partIndex),
        imageResolver: widget.imageResolver,
        onTapImage: widget.onTapImage,
        onOpenResource: widget.onOpenResource,
        onCopyResource: widget.onCopyResource,
        onCopyText: widget.entryActions?.onCopy,
        onTapLink: widget.onTapLink,
        onCopyCode: widget.onCopyCode,
        trailing: corner?.toggle,
        trailingActions: corner?.icons,
      );
    } else if (entry is AcpPlanEntry && threadChild.markdown != null) {
      content = AcpPlanView(
        plan: entry.plan,
        markdownSegment: threadChild.markdown,
        first: threadChild.markdownPartIndex == 0,
        last:
            threadChild.markdownPartIndex == threadChild.markdownPartCount! - 1,
        onTapLink: widget.onTapLink,
        onOpenLocation: widget.onOpenLocation,
      );
    } else if (threadChild.markdown != null &&
        (entry is AcpAssistantMessageEntry || entry is AcpStatusEntry)) {
      content = _AssistantMessage(
        entry: entry is AcpAssistantMessageEntry
            ? entry
            : (entry as AcpStatusEntry).body!,
        markdown: threadChild.markdown,
        partIndex: threadChild.markdownPartIndex,
        partCount: threadChild.markdownPartCount,
        onTapLink: widget.onTapLink,
        imageResolver: widget.imageResolver,
        onTapImage: widget.onTapImage,
        onCopyCode: widget.onCopyCode,
      );
    } else {
      content = _buildEntry(
        context,
        entry,
        entryIndex: threadChild.entryIndex,
        usageTrailing:
            threadChild.entryIndex == _firstQueuedEntryIndex - 1 &&
                _historyBeforeQueueEndsWithUsage
            ? _footer
            : null,
        corner: corner,
      );
    }
    final part = threadChild.fencePart;
    if (entry is AcpAssistantMessageEntry || part != null) {
      AcpCodeBlockScrollGroup? group;
      if (part != null) {
        final key = (
          entry.id,
          threadChild.userPartSourceIndex,
          part.sourceStart,
        );
        group = _fenceScroll.putIfAbsent(
          key,
          () => AcpCodeBlockScrollGroup((state) {
            _fenceScroll.remove(key);
            _savePan(key, state);
          }, initial: _savedPans.remove(key)),
        );
        if (key == _scrollingFence) _scrollingFence = null;
      }
      content = AcpCodeBlockSlice(
        part: part,
        scroll: group,
        onInsertCommand:
            entry is AcpAssistantMessageEntry &&
                entry.status == AcpStreamStatus.complete
            ? widget.onInsertCommand
            : null,
        child: NotificationListener<ScrollNotification>(
          onNotification: (event) {
            if (part == null &&
                entry is AcpAssistantMessageEntry &&
                entry.status == AcpStreamStatus.streaming &&
                event.metrics.axis == Axis.horizontal) {
              _rememberFenceScroll(threadChild, event);
            }
            return false;
          },
          child: content,
        ),
      );
    }
    // Keep the user's side of the conversation recognizable during fast
    // scrolling. Every virtualized segment keeps exactly the same width.
    // Leave queued controls and narrow split panes the full working width.
    if (entry is AcpUserPromptEntry && !entry.queued) {
      final prompt = content;
      content = LayoutBuilder(
        builder: (context, constraints) {
          final inset = (constraints.maxWidth - 300).clamp(0.0, 48.0);
          return Padding(
            padding: EdgeInsetsDirectional.only(start: inset),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: prompt,
            ),
          );
        },
      );
    }
    // User bubbles and thoughts place their corner inside their own box. Every
    // other top-level row keeps the wrapper, so a corner appearing never
    // remounts it.
    if (widget.entryActions != null &&
        entry is! AcpUserPromptEntry &&
        entry is! AcpQuestionResponseEntry &&
        entry is! AcpThoughtEntry &&
        entry is! AcpSubagentTranscriptEntry) {
      content = AcpTrailingCorner(
        corner: corner?.toggle,
        actions: corner?.icons,
        child: content,
      );
    }
    // Tool groups, individual tools and thoughts highlight their own frame.
    // Keep the wrapper stable on other rows as focus moves between matches.
    if (entry is! AcpToolCallEntry && entry is! AcpThoughtEntry) {
      content = _SearchMatchHighlight(active: highlightRow, child: content);
    }
    final isFirstInTranscript =
        threadChild.entryIndex == 0 && threadChild.isFirstChildOfEntry;
    final gap = isFirstInTranscript || threadChild.isEntryContinuation
        ? 0.0
        : FluttyTheme.spacingSm;
    // The corner's tap area can hang outside its row; the wrappers above
    // would drop taps there.
    return AcpTrailingCornerOverflow(
      key: ValueKey(threadChild.keyValue),
      child: Padding(
        padding: EdgeInsets.only(top: gap),
        child: _withUnreadDivider(threadChild, content),
      ),
    );
  }

  /// The time, or marker, for the corner of a top-level entry's last row,
  /// and the actions it shows while open; null when there is nothing to show.
  ({Widget toggle, Widget? icons})? _entryCorner(AcpThreadChild row) {
    final entryActions = widget.entryActions;
    if (entryActions == null ||
        row.entry is AcpSubagentTranscriptEntry ||
        row.isQueuedGroup ||
        row.isQueuedStackSegment) {
      return null;
    }
    if (!row.isLastChildOfEntry(_expandedActivities)) return null;
    final corner = entryActions.cornerFor(row.toolGroupEntries ?? [row.entry]);
    if (corner.isEmpty) return null;
    final id = row.entry.id;
    final group = ('acp-entry-corner', id);
    final expanded = corner.hasActions && _expandedCorner == id;
    void dismiss() {
      if (mounted && _expandedCorner == id) {
        setState(() => _expandedCorner = null);
      }
    }

    return (
      toggle: AcpEntryCornerToggle(
        corner: corner,
        actions: entryActions,
        expanded: expanded,
        group: group,
        onToggle: () => setState(() => _expandedCorner = expanded ? null : id),
        onDismiss: dismiss,
      ),
      icons: expanded
          ? AcpEntryCornerIcons(
              corner: corner,
              actions: entryActions,
              group: group,
              onDone: dismiss,
            )
          : null,
    );
  }

  /// Puts the unread divider above the first row of its entry. Every row
  /// keeps the same wrapper, so the divider coming or going never resets a
  /// row's state, such as an expanded tool call.
  Widget _withUnreadDivider(AcpThreadChild threadChild, Widget child) {
    final divider = widget.unreadDivider;
    final here =
        divider != null &&
        threadChild.entryIndex == divider.entryIndex &&
        threadChild.isFirstChildOfEntry;
    final showQueuedFooter =
        _footer != null &&
        threadChild.entryIndex == _firstQueuedEntryIndex &&
        threadChild.isFirstChildOfEntry &&
        !_historyBeforeQueueEndsWithUsage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showQueuedFooter)
          Padding(
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
            child: Align(alignment: Alignment.centerLeft, child: _footer),
          ),
        if (here)
          _UnreadDivider(
            key: _unreadDividerKey,
            earlierHistoryUnavailable: divider.earlierHistoryUnavailable,
          ),
        child,
      ],
    );
  }

  final _promptRailMemo = WidgetMemo();
  final _stickyPromptMemo = WidgetMemo();

  @override
  Widget build(BuildContext context) {
    _promotedRow = false;
    _syncThreadChildren();
    final stickyIndex = _stickyPromptIndex;
    final stickyCandidate =
        stickyIndex != null &&
            stickyIndex >= 0 &&
            stickyIndex < widget.entries.length
        ? widget.entries[stickyIndex]
        : null;
    final stickyPrompt =
        stickyCandidate is AcpUserPromptEntry && !stickyCandidate.queued
        ? stickyCandidate
        : null;
    _promptStops = _findPromptStops();
    final hasEarlierSliver = !widget.shrinkWrap && _hasEarlierChildren;
    final earlierMessages = widget.shrinkWrap ? null : widget.earlierMessages;
    final history = widget.shrinkWrap ? null : widget.history;
    final startRow = earlierMessages != null
        ? _EarlierMessagesRow(earlierMessages)
        : history != null && history.hasEarlier
        ? _missingMessagesRow(history, 'earlier')
        : null;
    final hasFooterRow =
        _footer != null &&
        _firstQueuedEntryIndex == widget.entries.length &&
        !_historyBeforeQueueEndsWithUsage;
    final forwardChildCount = _forwardChildren.length + (hasFooterRow ? 1 : 0);
    final earlierSemanticCount = hasEarlierSliver
        ? _estimatedEarlierChildCount
        : 0;
    _builtEarlierSemanticCount = earlierSemanticCount;
    final semanticChildCount = earlierSemanticCount + _forwardChildren.length;
    final direction = Directionality.of(context);
    bool railProminent(bool overContent) =>
        _promptNavigationVisible || (overContent && widget.awayFromLatest);
    final currentStop = _currentPromptStop();
    final stopCount = _promptStopCount;
    String? stopLabel(int stop) =>
        stop < 0 || stop >= stopCount ? null : _promptStopLabel(stop);
    Object stopId(int stop) => _isLoadedStop(stop)
        ? widget.entries[_promptStops[stop - _earlierPrompts.length]].id
        : _unloadedPromptAt(stop)!.start;
    Widget promptRail({
      bool overContent = false,
      double? dotInset,
      bool labelOnRight = false,
    }) => _promptRailMemo(
      (
        railProminent(overContent),
        currentStop,
        stopCount,
        // What a screen reader is told, which a message still arriving changes.
        stopLabel(currentStop - 1),
        stopLabel(currentStop),
        stopLabel(currentStop + 1),
        // Trimmed history can put other messages at the same stops, and
        // loaded history does the same without moving any.
        stopId(0),
        stopId(stopCount - 1),
        _earlierPrompts.length,
        overContent,
        dotInset,
        labelOnRight,
      ),
      () => AcpPromptRail(
        prominent: railProminent(overContent),
        count: stopCount,
        current: currentStop,
        labelAt: _promptStopLabel,
        onSelected: _selectPromptStop,
        onActiveChanged: _handlePromptRailActive,
        overContent: overContent,
        dotInset: dotInset,
        labelOnRight: labelOnRight,
      ),
    );
    final threadContent = AcpImageActions(
      resolver: widget.imageResolver,
      onTap: widget.onTapImage,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Listener(
            onPointerDown: _handlePointerDown,
            child: NotificationListener<ScrollNotification>(
              onNotification: _handleThreadScroll,
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  _scheduleStickyUpdate();
                  return false;
                },
                // The gutter follows the thread's width. A box LayoutBuilder
                // reruns only when that changes; a sliver one would rerun on
                // every scroll frame and rebuild every visible row with it.
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final gutter = _gutter(constraints.maxWidth);
                    final resolvedPadding = widget.padding.resolve(direction);
                    final effectiveBottomPadding =
                        resolvedPadding.bottom + widget.bottomOverlayInset;
                    final forwardPadding = hasEarlierSliver
                        ? EdgeInsets.fromLTRB(
                            resolvedPadding.left + gutter,
                            0,
                            resolvedPadding.right + gutter,
                            effectiveBottomPadding,
                          )
                        : EdgeInsets.fromLTRB(
                            resolvedPadding.left + gutter,
                            resolvedPadding.top,
                            resolvedPadding.right + gutter,
                            effectiveBottomPadding,
                          );
                    return CustomScrollView(
                      controller: _controller,
                      shrinkWrap: widget.shrinkWrap,
                      center: widget.shrinkWrap ? null : _centerKey,
                      // The keyboard or a panel opening below the thread pushes
                      // its newest lines up instead of covering them. A
                      // shrink-wrapped thread's viewport grows with its content,
                      // so it keeps the plain physics.
                      physics: widget.shrinkWrap
                          ? widget.physics
                          : ViewportEndAnchoredScrollPhysics(
                              parent: widget.physics,
                              anchorsEnd: _anchorsViewportEnd,
                              followsContentEnd: _followsContentEnd,
                              takeBottomInsetDelta: _takeBottomInsetDelta,
                              // The keyboard closing pulled the view back to the
                              // content's end, moving the target down from the
                              // top: the end is what to keep from then on.
                              onStartDisplaced: () =>
                                  _setTargetAtViewportTop(false),
                            ),
                      semanticChildCount: semanticChildCount,
                      slivers: [
                        if (startRow != null)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              resolvedPadding.left + gutter,
                              resolvedPadding.top,
                              resolvedPadding.right + gutter,
                              0,
                            ),
                            sliver: SliverToBoxAdapter(child: startRow),
                          ),
                        if (hasEarlierSliver)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              resolvedPadding.left + gutter,
                              resolvedPadding.top,
                              resolvedPadding.right + gutter,
                              0,
                            ),
                            sliver: _SliverRevealAboveBottomOverlay(
                              bottomInset: widget.bottomOverlayInset,
                              sliver: ScrollAnchoringSliverList(
                                key: _earlierSliverKey,
                                deferOffscreenReverseLayout: true,
                                deferLayout: _awaitingInitialTailJump,
                                holdsTop: () => _targetAtViewportTop,
                                delegate: _LazyEarlierSliverChildDelegate(
                                  _buildEarlierListChild,
                                  estimateChildCount: () =>
                                      _estimatedEarlierChildCount,
                                  findChildIndexCallback: (key) =>
                                      _sliverChildIndex(
                                        key,
                                        _earlierChildren,
                                        _earlierChildIndexByKey,
                                      ),
                                  semanticIndexCallback: (_, localIndex) {
                                    final chronological =
                                        _estimatedEarlierChildCount -
                                        1 -
                                        localIndex;
                                    return chronological >= 0
                                        ? chronological
                                        : null;
                                  },
                                ),
                              ),
                            ),
                          ),
                        SliverPadding(
                          key: widget.shrinkWrap ? null : _centerKey,
                          padding: forwardPadding,
                          // An image that loads above the viewport keeps the
                          // reader's place instead of pushing the lines down.
                          sliver: _SliverRevealAboveBottomOverlay(
                            bottomInset: widget.bottomOverlayInset,
                            sliver: ScrollAnchoringSliverList(
                              key: _forwardSliverKey,
                              delegate: SliverChildBuilderDelegate(
                                _buildForwardListChild,
                                childCount: forwardChildCount,
                                semanticIndexOffset: earlierSemanticCount,
                                semanticIndexCallback: (_, localIndex) =>
                                    localIndex < _forwardChildren.length
                                    ? localIndex
                                    : null,
                                findChildIndexCallback: (key) {
                                  if (key ==
                                      const ValueKey<String>(
                                        'acp-message-thread-footer',
                                      )) {
                                    return hasFooterRow
                                        ? forwardChildCount - 1
                                        : null;
                                  }
                                  return _sliverChildIndex(
                                    key,
                                    _forwardChildren,
                                    _forwardChildIndexByKey,
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final inset = widget.bottomOverlayInset.clamp(
                  0.0,
                  constraints.maxHeight,
                );
                final height = constraints.maxHeight - inset;
                final gutter = _gutter(constraints.maxWidth);
                final gutterBand = widget.shrinkWrap
                    ? null
                    : VerticalBarRailSpaceScope.maybeOf(context);
                final hasRail =
                    widget.showsPromptRail && _scrolls && stopCount > 0;
                final railInVerticalBar =
                    gutterBand != null &&
                    gutterBand.width >= verticalBarItemExtent &&
                    gutterBand.height >= AcpPromptRail.minHeight;
                final railInMargin = !_scrollControlFitsGutter(gutter);
                final stickyPromptFits =
                    height >= kAcpThreadStickyPromptMinHeight;
                if (_stickyPromptFits != stickyPromptFits) {
                  _stickyPromptFits = stickyPromptFits;
                  _scheduleStickyUpdate();
                }
                return Stack(
                  children: [
                    if (stickyPrompt != null && _stickyPromptFits)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: _stickyPromptMemo(
                          (stickyPrompt, stickyIndex, gutter),
                          () => _StickyUserPromptSummary(
                            summary: acpUserPromptSummary(stickyPrompt),
                            gutter: gutter,
                            onTap: () => _navigateToPrompt(stickyIndex!),
                          ),
                        ),
                      ),
                    if (hasRail && railInVerticalBar)
                      _buildVerticalBarPromptRail(gutterBand, promptRail)
                    else if (hasRail &&
                        height >= kAcpThreadPromptNavigationMinHeight)
                      Positioned(
                        // Keeps the keyboard focus when a prompt gets pinned.
                        key: const ValueKey('acp-prompt-rail'),
                        // Clear of the pinned prompt.
                        top: _stickyPromptHeight,
                        right: railInMargin
                            ? _promptRailMargin(context)
                            : acpScrollControlRightInset(gutter),
                        width: railInMargin
                            ? _marginPromptRailWidth
                            : kMinInteractiveDimension,
                        height: height - _stickyPromptHeight,
                        child: Center(
                          child: SizedBox(
                            height: AcpPromptRail.heightFor(
                              stopCount,
                              height - _stickyPromptHeight - 8,
                            ),
                            child: railInMargin
                                ? promptRail(
                                    overContent: true,
                                    // Midway between the text and the edge or
                                    // the scrollbar.
                                    dotInset:
                                        ((gutter +
                                                    kAcpMessageThreadPadding
                                                        .right -
                                                    _promptRailMargin(
                                                      context,
                                                    )) /
                                                2)
                                            .clamp(
                                              4,
                                              _marginPromptRailWidth / 2,
                                            ),
                                  )
                                : promptRail(),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
    final mcpActions = widget.mcpAppActions;
    if (mcpActions == null) return threadContent;
    return AcpMcpAppActions(data: mcpActions, child: threadContent);
  }

  Widget _buildVerticalBarPromptRail(
    Rect band,
    Widget Function({bool labelOnRight}) rail,
  ) {
    final height = AcpPromptRail.heightFor(_promptStopCount, band.height);
    return VerticalBarRailPortal(
      rail: (context) => Positioned(
        left: band.center.dx - verticalBarItemExtent / 2,
        width: verticalBarItemExtent,
        top: band.center.dy - height / 2,
        height: height,
        child: Material(
          type: MaterialType.transparency,
          child: rail(
            labelOnRight: band.center.dx < MediaQuery.sizeOf(context).width / 2,
          ),
        ),
      ),
      child: const SizedBox.shrink(),
    );
  }

  /// Whether the [gutter] beside the reading column holds a scroll control
  /// clear of the text.
  bool _scrollControlFitsGutter(double gutter) =>
      gutter + kAcpMessageThreadPadding.right >=
      acpScrollControlRightInset(gutter) + kMinInteractiveDimension;

  /// Where the prompt rail starts from the edge without a gutter to stand in:
  /// past the scrollbar, where the platform draws one.
  double _promptRailMargin(BuildContext context) =>
      switch (Theme.of(context).platform) {
        TargetPlatform.linux ||
        TargetPlatform.macOS ||
        TargetPlatform.windows => 10,
        _ => 0,
      };

  double _gutter(double width) => acpColumnGutter(
    width,
    maxContentWidth: widget.maxContentWidth,
    padding: widget.padding,
  );
}

/// A [SliverChildBuilderDelegate] whose builder lazily materializes children
/// and reports a live finite [estimatedChildCount] without cutting off fast
/// scrolls at an earlier estimate.
class _LazyEarlierSliverChildDelegate extends SliverChildBuilderDelegate {
  _LazyEarlierSliverChildDelegate(
    super.builder, {
    required this.estimateChildCount,
    super.findChildIndexCallback,
    super.semanticIndexCallback,
  }) : super(childCount: null);

  final int Function() estimateChildCount;

  @override
  int? get estimatedChildCount => estimateChildCount();
}

/// Shows a row its sliver holds clear of [bottomInset], the strip at the
/// viewport's end that floating chrome covers.
///
/// A screen reader asks for the row it focuses to be shown on screen, and so
/// does a text field that takes focus. The viewport counts its whole height
/// as showing, so the request grows by the covered strip before it gets
/// there.
class _SliverRevealAboveBottomOverlay extends SingleChildRenderObjectWidget {
  const _SliverRevealAboveBottomOverlay({
    required this.bottomInset,
    required Widget sliver,
  }) : super(child: sliver);

  final double bottomInset;

  @override
  _RenderSliverRevealAboveBottomOverlay createRenderObject(
    BuildContext context,
  ) => _RenderSliverRevealAboveBottomOverlay()..bottomInset = bottomInset;

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSliverRevealAboveBottomOverlay renderObject,
  ) {
    renderObject.bottomInset = bottomInset;
  }
}

class _RenderSliverRevealAboveBottomOverlay extends RenderProxySliver {
  double bottomInset = 0;

  @override
  void showOnScreen({
    RenderObject? descendant,
    Rect? rect,
    Duration duration = Duration.zero,
    Curve curve = Curves.ease,
  }) {
    final bounds = rect ?? (descendant ?? this).paintBounds;
    super.showOnScreen(
      descendant: descendant,
      rect: Rect.fromLTRB(
        bounds.left,
        bounds.top,
        bounds.right,
        bounds.bottom + bottomInset,
      ),
      duration: duration,
      curve: curve,
    );
  }
}

/// The prompt summary pinned across the top of the viewport. The strip spans
/// the viewport; [gutter] lines its text up with the transcript's column.
class _StickyUserPromptSummary extends StatelessWidget {
  const _StickyUserPromptSummary({
    required this.summary,
    required this.gutter,
    required this.onTap,
  });

  final String summary;
  final double gutter;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      container: true,
      header: true,
      button: true,
      onTap: onTap,
      label: 'Current user prompt: $summary. Show original message.',
      child: ExcludeSemantics(
        child: Material(
          color: Colors.transparent,
          child: Ink(
            decoration: BoxDecoration(
              color: scheme.surface,
              border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
            ),
            child: InkWell(
              onTap: onTap,
              child: SizedBox(
                key: const ValueKey('acp-sticky-user-prompt'),
                height: 44,
                child: Padding(
                  // The cards' icon and text columns, so the header reads
                  // as one more row of the transcript below it.
                  padding: EdgeInsets.symmetric(
                    horizontal:
                        kAcpMessageThreadPadding.left +
                        gutter +
                        AcpCardMetrics.inset,
                  ),
                  child: Row(
                    children: [
                      AcpCardLeading(
                        child: Icon(
                          Icons.person_outline_rounded,
                          size: 15,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Text(
                          'you · $summary',
                          key: const ValueKey('acp-sticky-user-prompt-text'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                            fontSize: 12.5,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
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

/// Outlines the transcript child holding the active search match.
///
/// The outline sits behind the content and outside its bounds, so turning it
/// on or off never changes layout or rebuilds the child.
class _SearchMatchHighlight extends StatelessWidget {
  const _SearchMatchHighlight({required this.active, required this.child});

  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          left: -6,
          right: -6,
          top: -4,
          bottom: -4,
          child: IgnorePointer(
            child: DecoratedBox(
              key: active ? const ValueKey('acp-search-match-highlight') : null,
              decoration: active
                  ? BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                      border: Border.all(color: scheme.primary, width: 1.5),
                    )
                  : const BoxDecoration(),
            ),
          ),
        ),
        child,
      ],
    );
  }
}

/// The button above the first message that loads the ones before it, or what
/// became of the request.
class _EarlierMessagesRow extends StatelessWidget {
  const _EarlierMessagesRow(this.earlier);

  final AcpThreadEarlierMessages earlier;

  @override
  Widget build(BuildContext context) {
    if (!earlier.loading) {
      return _LoadMessagesButton(
        'Load earlier messages',
        earlier.onLoad,
        key: const ValueKey('acp-load-earlier-messages'),
      );
    }
    return Semantics(
      key: const ValueKey('acp-loading-earlier-messages'),
      liveRegion: true,
      child: _LoadingMessagesRow(
        earlier.waitsForAgent
            ? 'Earlier messages load once the agent is done'
            : 'Loading earlier messages. New prompts wait until then.',
      ),
    );
  }
}

class _LoadMessagesButton extends StatelessWidget {
  const _LoadMessagesButton(this.label, this.onLoad, {super.key});

  final String label;
  final VoidCallback? onLoad;

  @override
  Widget build(BuildContext context) => Center(
    child: TextButton.icon(
      onPressed: onLoad,
      icon: const Icon(Icons.history, size: 18),
      label: Text(label),
    ),
  );
}

/// Says at an end of a thread that the conversation goes on there.
///
/// No spinner: a load can take minutes, and this is mostly out of sight.
class _LoadingMessagesRow extends StatelessWidget {
  const _LoadingMessagesRow(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 48),
    child: Center(
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: FluttyTheme.monoStyle.copyWith(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );
}

/// A labelled rule marking where unread history starts.
class _UnreadDivider extends StatelessWidget {
  const _UnreadDivider({required this.earlierHistoryUnavailable, super.key});

  final bool earlierHistoryUnavailable;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final color = earlierHistoryUnavailable
        ? scheme.onSurfaceVariant
        : scheme.primary;
    final label = earlierHistoryUnavailable
        ? 'earlier history not available'
        : 'unread since you left';
    final rule = Expanded(
      child: Divider(height: 1, color: color.withValues(alpha: 0.5)),
    );
    return Semantics(
      key: const ValueKey('acp-unread-divider'),
      container: true,
      label: earlierHistoryUnavailable
          ? 'Earlier history not available'
          : 'Unread since you left',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
          // The label may take most of the row and wraps beyond that, so a
          // large text size does not overflow; the rules take what is left.
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                rule,
                const SizedBox(width: FluttyTheme.spacingSm),
                Icon(
                  earlierHistoryUnavailable
                      ? Icons.history_toggle_off
                      : Icons.mark_chat_unread_outlined,
                  size: 14,
                  color: color,
                ),
                const SizedBox(width: FluttyTheme.spacingXs),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * 0.7,
                  ),
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: FluttyTheme.monoStyle.copyWith(
                      // A wide transcript gets a slightly larger label, so
                      // it does not shrink to a caption on a long rule.
                      fontSize: constraints.maxWidth >= _unreadDividerWideWidth
                          ? 12
                          : 11,
                      fontWeight: FontWeight.w600,
                      color: color,
                    ),
                  ),
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                rule,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AssistantMessage extends StatelessWidget {
  const _AssistantMessage({
    required this.entry,
    this.markdown,
    this.partIndex,
    this.partCount,
    this.onTapLink,
    this.imageResolver,
    this.onTapImage,
    this.onCopyCode,
  });

  final AcpAssistantMessageEntry entry;
  final String? markdown;
  final int? partIndex;
  final int? partCount;
  final MarkdownTapLinkCallback? onTapLink;
  final AcpImageResolver? imageResolver;
  final ValueChanged<AcpImageContent>? onTapImage;
  final ValueChanged<String>? onCopyCode;

  @override
  Widget build(BuildContext context) {
    final streaming = entry.status == AcpStreamStatus.streaming;
    final part = partIndex;
    final count = partCount;
    final partDescription = part != null && count != null
        ? ', part ${part + 1} of $count'
        : '';
    final isFinalPart = part == null || count == null || part == count - 1;
    final markdownView = AcpMarkdown(
      data: markdown ?? entry.markdown,
      onTapLink: onTapLink,
      imageResolver: imageResolver,
      onTapImage: onTapImage,
      onCopyCode: onCopyCode,
      isStreaming: streaming && isFinalPart,
    );
    // Audio clips and MCP App cards follow the message text, on its final
    // virtual segment only, so players and cards are built only once that
    // segment is laid out and disposed with it when scrolled away.
    final audio = isFinalPart ? entry.audio : const <AcpAudioClip>[];
    final mcpApps = isFinalPart
        ? entry.mcpUiAttachments
        : const <McpUiAttachment>[];
    final showMarkdown = (markdown ?? entry.markdown).isNotEmpty;
    return Semantics(
      container: true,
      liveRegion: !streaming && isFinalPart,
      label: streaming
          ? 'Agent response streaming$partDescription'
          : 'Agent response complete$partDescription',
      child: audio.isEmpty && mcpApps.isEmpty
          ? markdownView
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showMarkdown) markdownView,
                for (var index = 0; index < audio.length; index++)
                  Padding(
                    padding: EdgeInsets.only(
                      top: showMarkdown || index > 0
                          ? FluttyTheme.spacingSm
                          : 0,
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: AcpAudioPlayer(clip: audio[index]),
                    ),
                  ),
                for (var index = 0; index < mcpApps.length; index++)
                  Padding(
                    padding: EdgeInsets.only(
                      top: showMarkdown || audio.isNotEmpty || index > 0
                          ? FluttyTheme.spacingSm
                          : 0,
                    ),
                    child: AcpMcpAppCard(
                      key: ValueKey('msg-mcp-app-${mcpApps[index].id}'),
                      attachment: mcpApps[index],
                    ),
                  ),
              ],
            ),
    );
  }
}
