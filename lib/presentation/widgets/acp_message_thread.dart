import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_timeline.dart' show acpChildSessionId;
import '../../domain/models/mcp_ui.dart';
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_entry_actions.dart';
import 'acp_inline_image.dart';
import 'acp_markdown.dart';
import 'acp_markdown_paths.dart';
import 'acp_mcp_app_actions.dart';
import 'acp_mcp_app_card.dart';
import 'acp_plan.dart';
import 'acp_resource_chip.dart';
import 'acp_status_entry.dart';
import 'acp_subagent_controls.dart';
import 'acp_terminal_output.dart';
import 'acp_thought.dart';
import 'acp_thread_projection.dart';
import 'acp_tool_call.dart';
import 'acp_tool_call_group.dart';
import 'acp_trailing_corner.dart';
import 'acp_usage.dart';
import 'acp_user_prompt.dart';
import 'scroll_anchoring_sliver_list.dart';
import 'viewport_end_anchored_scroll_physics.dart';

export 'acp_thread_projection.dart' show acpUserPromptSummary;

const int _earlierTranscriptPageChildren = 8;

/// Navigation callbacks bound to one ACP workspace.
typedef AcpThreadNavigation = ({
  MarkdownTapLinkCallback? onTapLink,
  ValueChanged<AcpResourceRef>? onOpenResource,
  ValueChanged<AcpToolLocation>? onOpenLocation,
});

/// Height of the pinned prompt summary that can cover the viewport top.
const double _stickyPromptHeight = 44;

/// Shortest viewport that shows the sticky prompt summary. A shorter one,
/// such as a phone in landscape with its keyboard and find bar up, is left
/// to the transcript, which the summary would mostly cover.
const double kAcpThreadStickyPromptMinHeight = 2 * _stickyPromptHeight;

/// Shortest viewport that shows the prompt navigation, which is three
/// 48 pt buttons tall.
const double kAcpThreadPromptNavigationMinHeight = 160;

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
    this.steeringMessageId,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.mcpAppActions,
    this.onTapLink,
    this.onCopyCode,
    this.onOpenLocation,
    this.followTail = false,
    this.searchFocus,
    this.unreadDivider,
    this.unreadJumpSerial = 0,
    this.onLastVisibleEntryChanged,
    this.onCollapsedTranscriptsChanged,
    this.childNavigation,
    this.initialTargetAtTop = false,
    this.onTargetAtTopChanged,
    this.entryActions,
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
  /// pinned prompt summary and the prompt navigation keep to that column.
  /// Null fills the width.
  final double? maxContentWidth;

  /// Whether the list shrink-wraps its content.
  final bool shrinkWrap;

  /// Optional scroll physics.
  final ScrollPhysics? physics;

  /// Optional live indicator shown inline with a final usage entry, or below
  /// the last history entry, above any queued prompts.
  final Widget? footer;

  /// Called synchronously before a sticky prompt starts navigating upward.
  ///
  /// Containers can use this to suspend live-follow behavior before the scroll
  /// animation begins.
  final VoidCallback? onStickyPromptTap;

  /// Offers one local queued prompt to the active turn.
  final ValueChanged<String>? onSteerQueuedPrompt;

  /// Prompt currently awaiting acknowledgement from the agent.
  final String? steeringMessageId;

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

  /// Reports which subagent descendants are hidden from the reader.
  final ValueChanged<Set<String>>? onCollapsedTranscriptsChanged;

  /// Supplies file navigation relative to a nested session's working directory.
  final AcpThreadNavigation Function(String sessionId)? childNavigation;

  /// Called when a tool-call file location is opened.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Keeps only a bounded tail mounted while the conversation follows live
  /// output. Older children are revealed in pages when the user scrolls up.
  final bool followTail;

  /// The active transcript search match, revealed and highlighted.
  final AcpThreadSearchFocus? searchFocus;

  /// The "unread since you left" divider, when there is unread history.
  final AcpThreadUnreadDivider? unreadDivider;

  /// Grows each time the user asks to jump to [unreadDivider]. It is passed
  /// apart from the divider so a thread built without one still knows which
  /// requests were already handled.
  final int unreadJumpSerial;

  /// Reports the last row at least partly on screen, as the user scrolls:
  /// the index of its top-level entry, and the id of the entry the row
  /// shows, which is a nested entry or header inside a subagent block.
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

  /// The actions menu under top-level entries: copy, time and fork points.
  final AcpEntryActions? entryActions;

  @override
  State<AcpMessageThread> createState() => _AcpMessageThreadState();
}

class _AcpMessageThreadState extends State<AcpMessageThread> {
  final GlobalKey _sliverListKey = GlobalKey();
  ScrollController? _ownedController;
  List<AcpTimelineEntry>? _threadEntries;
  int? _splitBeforeEntryIndex;
  List<AcpThreadChild> _threadChildren = const [];
  final _collapsedTranscripts = <String>{};
  final _expandedActivities = <String>{};
  int _loadedStartEntryIndex = 0;
  int _initialVisibleChildCount = 1;
  Map<int, int> _firstChildIndexByEntry = const {};
  int _queueStartChildIndex = 0;
  Map<String, int> _childIndexByKey = const {};
  int _renderStartChildIndex = 0;
  bool _earlierTranscriptLoadScheduled = false;
  int _earlierTranscriptAnchorGeneration = 0;
  int? _stickyPromptIndex;

  /// The entry whose corner shows its actions; at most one at a time.
  String? _expandedCorner;
  int? _firstVisibleEntryIndex;
  Timer? _promptNavigationHideTimer;
  bool _promptNavigationVisible = false;
  bool _awayFromTop = false;
  bool _stickyUpdateScheduled = false;
  bool _tailAnchorScheduled = false;
  bool _userOwnsScrollPosition = false;

  /// Whether the thread last scrolled a target to the top of the viewport
  /// (a search match, a prompt, the unread divider, the first message). A
  /// resize then keeps the top, so the target stays in view, until the
  /// reader scrolls or follows the live tail again.
  late bool _targetAtViewportTop =
      widget.initialTargetAtTop && !widget.followTail;
  int _tailAnchorAttempts = 0;
  int _tailAnchorStableFrames = 0;
  double? _lastTailMaxExtent;
  int _searchRevealGeneration = 0;
  bool _searchRevealSeeking = false;

  /// Whether the last layout had room for the sticky prompt summary.
  bool _stickyPromptFits = true;
  int _handledUnreadJumpSerial = 0;
  (int, String)? _reportedLastVisibleRow;

  ScrollController get _controller =>
      widget.controller ?? (_ownedController ??= ScrollController());

  @override
  void initState() {
    super.initState();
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
    _syncThreadChildren();
    if (!oldWidget.followTail && widget.followTail) {
      _userOwnsScrollPosition = false;
      _setTargetAtViewportTop(false);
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
    if (root != null) {
      final previousCount = (
        _collapsedTranscripts.length,
        _expandedActivities.length,
      );
      _openAncestorsOf(root, focus.entryId);
      if (previousCount !=
          (_collapsedTranscripts.length, _expandedActivities.length)) {
        _refreshTranscriptDisclosure();
      }
    }
    final generation = ++_searchRevealGeneration;
    _userOwnsScrollPosition = true;
    _earlierTranscriptAnchorGeneration += 1;
    _earlierTranscriptLoadScheduled = false;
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
    _userOwnsScrollPosition = true;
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
      );
      if (!mounted || !MediaQuery.supportsAnnounceOf(context)) return;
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
    super.dispose();
  }

  void _syncThreadChildren() {
    final nextSplit = widget.unreadDivider?.entryIndex;
    final entriesChanged =
        !identical(_threadEntries, widget.entries) ||
        _splitBeforeEntryIndex != nextSplit;
    if (!entriesChanged) return;
    final initialProjection = _threadEntries == null;
    final firstLoadedEntryId = _threadEntries
        ?.elementAtOrNull(_loadedStartEntryIndex)
        ?.id;
    _threadEntries = widget.entries;
    _splitBeforeEntryIndex = nextSplit;
    if (widget.followTail) {
      final tail = projectAcpThreadWindow(
        widget.entries,
        splitBeforeEntryIndex: nextSplit,
        collapsedTranscripts: _collapsedTranscripts,
        expandedActivities: _expandedActivities,
      );
      _loadedStartEntryIndex = tail.startEntryIndex;
      _initialVisibleChildCount = tail.initialVisibleChildren;
      _threadChildren = tail.children;
    } else if (initialProjection || firstLoadedEntryId == null) {
      _loadedStartEntryIndex = 0;
      _threadChildren = buildAcpThreadChildren(
        widget.entries,
        startEntryIndex: 0,
        splitBeforeEntryIndex: nextSplit,
        collapsedTranscripts: _collapsedTranscripts,
        expandedActivities: _expandedActivities,
      );
    } else {
      final retainedStart = widget.entries.indexWhere(
        (entry) => entry.id == firstLoadedEntryId,
      );
      _loadedStartEntryIndex = retainedStart < 0
          ? _loadedStartEntryIndex.clamp(0, widget.entries.length)
          : acpToolRunStart(
              widget.entries,
              retainedStart,
              splitBeforeEntryIndex: nextSplit,
            );
      _threadChildren = buildAcpThreadChildren(
        widget.entries,
        startEntryIndex: _loadedStartEntryIndex,
        splitBeforeEntryIndex: nextSplit,
        collapsedTranscripts: _collapsedTranscripts,
        expandedActivities: _expandedActivities,
      );
    }
    _rebuildThreadChildIndexes();
    if (widget.followTail) {
      _renderStartChildIndex =
          (_threadChildren.length - _initialVisibleChildCount).clamp(
            0,
            _threadChildren.length,
          );
    } else {
      final maxStart = _threadChildren.isEmpty ? 0 : _threadChildren.length - 1;
      _renderStartChildIndex = _renderStartChildIndex.clamp(0, maxStart);
    }
  }

  void _refreshTranscriptDisclosure() {
    widget.onCollapsedTranscriptsChanged?.call(
      Set.unmodifiable(_collapsedTranscripts),
    );
    // Keep the current history window, including pages the reader opened.
    final firstKey = _threadChildren
        .elementAtOrNull(_renderStartChildIndex)
        ?.keyValue;
    _earlierTranscriptAnchorGeneration++;
    _earlierTranscriptLoadScheduled = false;
    _threadChildren = buildAcpThreadChildren(
      widget.entries,
      startEntryIndex: _loadedStartEntryIndex,
      splitBeforeEntryIndex: _splitBeforeEntryIndex,
      collapsedTranscripts: _collapsedTranscripts,
      expandedActivities: _expandedActivities,
    );
    _rebuildThreadChildIndexes();
    _renderStartChildIndex = _childIndexByKey[firstKey] ?? 0;
  }

  void _toggleDisclosure(Set<String> toggled, String id) {
    _userOwnsScrollPosition = true;
    widget.onStickyPromptTap?.call();
    setState(() {
      if (!toggled.remove(id)) toggled.add(id);
      _refreshTranscriptDisclosure();
    });
    _scheduleStickyUpdate();
  }

  bool _openAncestorsOf(AcpTimelineEntry entry, String target) {
    if (entry.id == target) {
      if (entry is AcpStatusEntry && entry.body != null) {
        _expandedActivities.add(entry.id);
      }
      return true;
    }
    if (entry is AcpSubagentTranscriptEntry &&
        entry.allEntries.any((child) => _openAncestorsOf(child, target))) {
      _collapsedTranscripts.remove(entry.id);
      return true;
    }
    return false;
  }

  void _rebuildThreadChildIndexes() {
    final firstChildIndexByEntry = <int, int>{};
    final childIndexByKey = <String, int>{};
    for (var index = 0; index < _threadChildren.length; index++) {
      final child = _threadChildren[index];
      if (child.toolGroupEntryIndices case final groupIndices?) {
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
    }
    _firstChildIndexByEntry = firstChildIndexByEntry;
    _childIndexByKey = childIndexByKey;
    final firstQueuedEntry =
        widget.entries.lastIndexWhere(
          (entry) => entry is! AcpUserPromptEntry || !entry.queued,
        ) +
        1;
    // A tail window can start in the middle of the queue. Its first loaded
    // prompt gets the cursor only when it is also the first waiting prompt.
    _queueStartChildIndex = firstQueuedEntry == widget.entries.length
        ? _threadChildren.length
        : firstChildIndexByEntry[firstQueuedEntry] ?? -1;
  }

  void _scheduleTailAnchor({bool reset = false}) {
    if (!widget.followTail) return;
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
          !_controller.hasClients) {
        return;
      }
      final position = _controller.position;
      final target = position.maxScrollExtent;
      if ((position.pixels - target).abs() > 0.5) {
        position.jumpTo(target);
      }
      final priorExtent = _lastTailMaxExtent;
      final stable = priorExtent != null && (priorExtent - target).abs() <= 0.5;
      _lastTailMaxExtent = target;
      _tailAnchorStableFrames = stable ? _tailAnchorStableFrames + 1 : 0;
      _tailAnchorAttempts += 1;
      if (_tailAnchorStableFrames < 2) _scheduleTailAnchor();
    });
  }

  bool _anchorsViewportEnd() => !_targetAtViewportTop;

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
    final renderObject = _sliverListKey.currentContext?.findRenderObject();
    if (!_controller.hasClients ||
        renderObject is! RenderSliverMultiBoxAdaptor ||
        renderObject.firstChild == null ||
        _threadChildren.isEmpty) {
      _setViewportContext(
        stickyPromptIndex: null,
        firstEntryIndex: null,
        awayFromTop: false,
      );
      return;
    }

    final viewportTop = renderObject.constraints.scrollOffset;
    var child = renderObject.firstChild;
    int? firstVisibleChildIndex;
    while (child != null) {
      final childTop = renderObject.childScrollOffset(child) ?? 0;
      final childBottom = childTop + child.size.height;
      if (childBottom > viewportTop + 0.5) {
        firstVisibleChildIndex = renderObject.indexOf(child);
        break;
      }
      child = renderObject.childAfter(child);
    }
    firstVisibleChildIndex ??= renderObject.indexOf(renderObject.lastChild!);
    final threadChildIndex = _absoluteChildIndex(firstVisibleChildIndex);
    final entryIndex = _threadChildren[threadChildIndex].entryIndex;

    int? promptIndex;
    for (var index = entryIndex; index >= 0; index--) {
      if (widget.entries[index] is AcpUserPromptEntry) {
        promptIndex = index;
        break;
      }
    }
    final firstVisibleIsTranscript =
        firstVisibleChildIndex >= _leadingWindowChildCount &&
        firstVisibleChildIndex <
            _leadingWindowChildCount +
                (_threadChildren.length - _renderStartChildIndex);
    final promptIsVisible =
        firstVisibleIsTranscript &&
        promptIndex == entryIndex &&
        _threadChildren[threadChildIndex].entry is AcpUserPromptEntry;
    _setViewportContext(
      stickyPromptIndex: promptIsVisible ? null : promptIndex,
      firstEntryIndex: entryIndex,
      awayFromTop:
          _controller.position.pixels >
          _controller.position.minScrollExtent + 1,
    );
    _reportLastVisibleEntry(renderObject);
  }

  /// Tells the owner which row is the last one on screen.
  void _reportLastVisibleEntry(RenderSliverMultiBoxAdaptor sliver) {
    final report = widget.onLastVisibleEntryChanged;
    if (report == null) return;
    final viewportBottom =
        sliver.constraints.scrollOffset +
        sliver.constraints.remainingPaintExtent;
    (int, String)? lastVisible;
    for (
      var child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final top = sliver.childScrollOffset(child) ?? 0;
      if (top >= viewportBottom) break;
      final index = sliver.indexOf(child);
      final absolute =
          index - _leadingWindowChildCount + _renderStartChildIndex;
      if (absolute >= 0 && absolute < _threadChildren.length) {
        final row = _threadChildren[absolute];
        lastVisible = _lastVisibleEntryForRow(
          row,
          rowBox: child,
          rowTop: top,
          viewportBottom: viewportBottom,
        );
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
    required bool awayFromTop,
  }) {
    if (_stickyPromptIndex == stickyPromptIndex &&
        _firstVisibleEntryIndex == firstEntryIndex &&
        _awayFromTop == awayFromTop) {
      return;
    }
    setState(() {
      _stickyPromptIndex = stickyPromptIndex;
      _firstVisibleEntryIndex = firstEntryIndex;
      _awayFromTop = awayFromTop;
    });
  }

  int? _previousUserPromptIndex() {
    final firstVisible = _firstVisibleEntryIndex;
    if (firstVisible == null || widget.entries.isEmpty) return null;
    final start = _stickyPromptIndex ?? firstVisible - 1;
    if (start < 0) return null;
    for (
      var index = start.clamp(0, widget.entries.length - 1);
      index >= 0;
      index--
    ) {
      if (widget.entries[index] is AcpUserPromptEntry) return index;
    }
    return null;
  }

  int? _nextUserPromptIndex() {
    final firstVisible = _firstVisibleEntryIndex;
    if (firstVisible == null || widget.entries.isEmpty) return null;
    final start = (_stickyPromptIndex ?? firstVisible) + 1;
    if (start >= widget.entries.length) return null;
    for (
      var index = start.clamp(0, widget.entries.length - 1);
      index < widget.entries.length;
      index++
    ) {
      if (widget.entries[index] is AcpUserPromptEntry) return index;
    }
    return null;
  }

  bool get _hasEarlierTranscript =>
      _loadedStartEntryIndex > 0 || _renderStartChildIndex > 0;

  int get _leadingWindowChildCount => _hasEarlierTranscript ? 1 : 0;

  int _absoluteChildIndex(int sliverChildIndex) =>
      (sliverChildIndex - _leadingWindowChildCount + _renderStartChildIndex)
          .clamp(_renderStartChildIndex, _threadChildren.length - 1);

  void _revealEarlierTranscriptPage({
    int pageChildren = _earlierTranscriptPageChildren,
  }) {
    final currentVisible = _threadChildren.length - _renderStartChildIndex;
    final desiredVisible = currentVisible + pageChildren;
    final prefix = <AcpThreadChild>[];
    while (_loadedStartEntryIndex > 0 &&
        _threadChildren.length + prefix.length < desiredVisible) {
      final previousEnd = _loadedStartEntryIndex;
      final runStart = acpToolRunStart(
        widget.entries,
        previousEnd - 1,
        splitBeforeEntryIndex: _splitBeforeEntryIndex,
      );
      _loadedStartEntryIndex = runStart;
      prefix.insertAll(
        0,
        buildAcpThreadChildren(
          widget.entries,
          startEntryIndex: runStart,
          endEntryIndex: previousEnd,
          splitBeforeEntryIndex: _splitBeforeEntryIndex,
          collapsedTranscripts: _collapsedTranscripts,
          expandedActivities: _expandedActivities,
        ),
      );
    }
    if (prefix.isNotEmpty) {
      _threadChildren = <AcpThreadChild>[...prefix, ..._threadChildren];
      _rebuildThreadChildIndexes();
    }
    _renderStartChildIndex = (_threadChildren.length - desiredVisible).clamp(
      0,
      _threadChildren.length,
    );
  }

  void _fillUnderfilledTranscript(ScrollPosition position) {
    if (widget.shrinkWrap ||
        !_hasEarlierTranscript ||
        _earlierTranscriptLoadScheduled ||
        !position.hasContentDimensions ||
        position.maxScrollExtent > position.minScrollExtent + 1) {
      return;
    }
    // A short final segment or collapsed tool can leave no room to drag.
    // Lay out one more row per frame until the restored thread can scroll.
    setState(() => _revealEarlierTranscriptPage(pageChildren: 1));
    _scheduleStickyUpdate();
    _scheduleTailAnchor(reset: true);
  }

  void _revealEarlierMessagesFromButton() {
    if (!_hasEarlierTranscript) return;
    widget.onStickyPromptTap?.call();
    _setTargetAtViewportTop(true);
    // A button promises navigation, not an invisible anchor-preserving prepend.
    // Cancel any pending automatic page and expose the newly materialized
    // history at the top of the viewport immediately.
    _earlierTranscriptAnchorGeneration += 1;
    _earlierTranscriptLoadScheduled = false;
    setState(_revealEarlierTranscriptPage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      _controller.jumpTo(_controller.position.minScrollExtent);
      _scheduleStickyUpdate();
    });
  }

  void _scheduleEarlierTranscriptPage({
    bool force = false,
    int pageChildren = _earlierTranscriptPageChildren,
  }) {
    if (!_hasEarlierTranscript ||
        _earlierTranscriptLoadScheduled ||
        (widget.followTail && !force)) {
      return;
    }
    _earlierTranscriptLoadScheduled = true;
    final generation = ++_earlierTranscriptAnchorGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (generation != _earlierTranscriptAnchorGeneration) return;
      if (!mounted || !_controller.hasClients || !_hasEarlierTranscript) {
        _earlierTranscriptLoadScheduled = false;
        return;
      }
      final position = _controller.position;
      final distanceFromBottom = position.maxScrollExtent - position.pixels;
      setState(() => _revealEarlierTranscriptPage(pageChildren: pageChildren));
      _settleEarlierTranscriptAnchor(
        generation: generation,
        distanceFromBottom: distanceFromBottom,
      );
    });
  }

  void _settleEarlierTranscriptAnchor({
    required int generation,
    required double distanceFromBottom,
    double? priorMaxExtent,
    int stableFrames = 0,
    int attempt = 0,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _earlierTranscriptAnchorGeneration ||
          !_controller.hasClients) {
        _earlierTranscriptLoadScheduled = false;
        return;
      }
      final position = _controller.position;
      final maxExtent = position.maxScrollExtent;
      final target = (maxExtent - distanceFromBottom).clamp(
        position.minScrollExtent,
        maxExtent,
      );
      if ((position.pixels - target).abs() > 0.5) position.jumpTo(target);
      final extentStable =
          priorMaxExtent != null && (priorMaxExtent - maxExtent).abs() <= 0.5;
      final nextStableFrames = extentStable ? stableFrames + 1 : 0;
      if (nextStableFrames >= 2 || attempt >= 23) {
        _earlierTranscriptLoadScheduled = false;
        _scheduleStickyUpdate();
        return;
      }
      _settleEarlierTranscriptAnchor(
        generation: generation,
        distanceFromBottom: distanceFromBottom,
        priorMaxExtent: maxExtent,
        stableFrames: nextStableFrames,
        attempt: attempt + 1,
      );
    });
  }

  void _showPromptNavigation() {
    if (widget.entries.isEmpty) return;
    _promptNavigationHideTimer?.cancel();
    if (!_promptNavigationVisible && mounted) {
      setState(() => _promptNavigationVisible = true);
    }
    _promptNavigationHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _promptNavigationVisible) {
        setState(() => _promptNavigationVisible = false);
      }
    });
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
      _setTargetAtViewportTop(false);
      _earlierTranscriptAnchorGeneration += 1;
      _earlierTranscriptLoadScheduled = false;
      _showPromptNavigation();
      if (notification.metrics.pixels <=
          notification.metrics.minScrollExtent + 64) {
        _scheduleEarlierTranscriptPage(force: true);
      }
    }
    return false;
  }

  void _navigateToPrompt(int? entryIndex) {
    if (entryIndex == null) return;
    _showPromptNavigation();
    unawaited(_scrollEntryIntoView(entryIndex));
  }

  void _scrollToTop() {
    if (!_controller.hasClients) return;
    _showPromptNavigation();
    widget.onStickyPromptTap?.call();
    _setTargetAtViewportTop(true);
    if (_hasEarlierTranscript) {
      setState(_revealEarlierTranscriptPage);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _scrollToTop();
      });
      return;
    }
    final position = _controller.position;
    final destination = position.minScrollExtent;
    if (MediaQuery.maybeOf(context)?.disableAnimations ?? false) {
      _controller.jumpTo(destination);
      return;
    }
    unawaited(
      _controller.animateTo(
        destination,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  RenderBox? _findMaterializedSliverChild(int targetChildIndex) {
    final sliver = _sliverListKey.currentContext?.findRenderObject();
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
    final sliverElement = _sliverListKey.currentContext;
    if (sliverElement == null) return null;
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

    sliverElement.visitChildElements((child) => findGroupElement(child, 0));
    return groupElement;
  }

  (int, String) _lastVisibleEntryForRow(
    AcpThreadChild row, {
    required RenderBox rowBox,
    required double rowTop,
    required double viewportBottom,
  }) {
    final groupEntries = row.toolGroupEntries;
    final groupIndices = row.toolGroupEntryIndices;
    if (groupEntries == null || groupIndices == null || !rowBox.attached) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    final root = _findGroupElement(row.keyValue);
    if (root == null) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    final mountedTools = <String, RenderBox>{};
    void collectTools(Element element) {
      final key = element.widget.key;
      if (key is ValueKey<String> && key.value.startsWith('group-tool-')) {
        final renderObject = element.renderObject;
        if (renderObject is RenderBox && renderObject.attached) {
          mountedTools[key.value.substring('group-tool-'.length)] =
              renderObject;
        }
      }
      if (element.widget is AcpToolCallView) return;
      element.visitChildren(collectTools);
    }

    root.visitChildren(collectTools);
    if (mountedTools.isEmpty) {
      return (row.lastEntryIndex, row.lastEntry.id);
    }
    (int, String)? visible;
    for (var i = 0; i < groupEntries.length; i++) {
      final childBox = mountedTools[groupEntries[i].id];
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

  RenderBox? _findGroupedToolRenderBox(String groupKeyValue, String entryId) {
    final root = _findGroupElement(groupKeyValue);
    if (root == null) return null;

    final targetKey = ValueKey<String>('group-tool-$entryId');
    RenderBox? targetBox;

    void findTargetBox(Element element) {
      if (targetBox != null) return;
      if (element.widget.key == targetKey) {
        final renderObject = element.renderObject;
        if (renderObject is RenderBox && renderObject.attached) {
          targetBox = renderObject;
        }
        return;
      }
      if (element.widget is AcpToolCallView) return;
      element.visitChildren(findTargetBox);
    }

    root.visitChildren(findTargetBox);
    return targetBox;
  }

  Future<void> _revealGroupedToolTarget({
    required int targetChildIndex,
    required String groupKeyValue,
    required String entryId,
    required double topInset,
    required bool reduceMotion,
    required bool Function() superseded,
  }) async {
    var groupBox = _findMaterializedSliverChild(targetChildIndex);
    var targetBox = _findGroupedToolRenderBox(groupKeyValue, entryId);
    if (reduceMotion) {
      if (targetBox == null) {
        await WidgetsBinding.instance.endOfFrame;
        if (superseded()) return;
        groupBox = _findMaterializedSliverChild(targetChildIndex);
        targetBox = _findGroupedToolRenderBox(groupKeyValue, entryId);
      }
    } else {
      double? priorGroupHeight;
      double? priorTargetHeight;
      double? priorMaxExtent;
      var stableFrames = 0;
      for (var frame = 0; frame < 48; frame++) {
        if (superseded()) return;
        groupBox = _findMaterializedSliverChild(targetChildIndex);
        targetBox = _findGroupedToolRenderBox(groupKeyValue, entryId);
        final currentTarget = targetBox;
        if (groupBox != null &&
            groupBox.attached &&
            currentTarget != null &&
            currentTarget.attached) {
          final groupHeight = groupBox.size.height;
          final targetHeight = currentTarget.size.height;
          final maxExtent = _controller.position.maxScrollExtent;
          final stable =
              priorGroupHeight != null &&
              priorTargetHeight != null &&
              priorMaxExtent != null &&
              (groupHeight - priorGroupHeight).abs() <= 0.5 &&
              (targetHeight - priorTargetHeight).abs() <= 0.5 &&
              (maxExtent - priorMaxExtent).abs() <= 0.5;
          stableFrames = stable ? stableFrames + 1 : 0;
          if (stableFrames >= 2) break;
          priorGroupHeight = groupHeight;
          priorTargetHeight = targetHeight;
          priorMaxExtent = maxExtent;
        } else {
          stableFrames = 0;
        }
        await WidgetsBinding.instance.endOfFrame;
      }
      if (superseded()) return;
      groupBox = _findMaterializedSliverChild(targetChildIndex);
      targetBox = _findGroupedToolRenderBox(groupKeyValue, entryId);
    }

    final revealTarget =
        (targetBox != null && targetBox.attached ? targetBox : null) ??
        (groupBox != null && groupBox.attached ? groupBox : null);
    if (revealTarget == null) return;
    final viewport = RenderAbstractViewport.maybeOf(revealTarget);
    if (viewport == null) return;
    final position = _controller.position;
    final destination =
        (viewport.getOffsetToReveal(revealTarget, 0).offset - topInset).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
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

  /// Scrolls the first child of [entryIndex], or the child keyed [childKey]
  /// when given, to the viewport top, leaving [topInset] above it. Stops as
  /// soon as [isCurrent] reports that a newer scroll has superseded it.
  Future<void> _scrollEntryIntoView(
    int entryIndex, {
    String? childKey,
    String? groupedEntryId,
    double topInset = 0,
    bool Function()? isCurrent,
  }) async {
    bool superseded() =>
        !mounted || !_controller.hasClients || !(isCurrent?.call() ?? true);
    if (!_controller.hasClients) return;
    int? resolveTarget() =>
        (childKey == null ? null : _childIndexByKey[childKey]) ??
        _firstChildIndexByEntry[entryIndex];
    var absoluteTargetChildIndex = resolveTarget();
    if (absoluteTargetChildIndex == null &&
        entryIndex < _loadedStartEntryIndex) {
      final runStart = acpToolRunStart(
        widget.entries,
        entryIndex,
        splitBeforeEntryIndex: _splitBeforeEntryIndex,
      );
      setState(() {
        final prefix = buildAcpThreadChildren(
          widget.entries,
          startEntryIndex: runStart,
          endEntryIndex: _loadedStartEntryIndex,
          splitBeforeEntryIndex: _splitBeforeEntryIndex,
          collapsedTranscripts: _collapsedTranscripts,
          expandedActivities: _expandedActivities,
        );
        _threadChildren = <AcpThreadChild>[...prefix, ..._threadChildren];
        _loadedStartEntryIndex = runStart;
        _renderStartChildIndex = 0;
        _rebuildThreadChildIndexes();
      });
      await WidgetsBinding.instance.endOfFrame;
      if (superseded()) return;
      absoluteTargetChildIndex = resolveTarget();
    }
    final absoluteTarget = absoluteTargetChildIndex;
    if (absoluteTarget == null) return;
    final targetRow = _threadChildren[absoluteTarget];
    String? targetGroupEntryId;
    if (targetRow.toolGroupEntries case final groupEntries?) {
      for (final groupEntry in groupEntries) {
        if ((groupedEntryId != null && groupEntry.id == groupedEntryId) ||
            (childKey != null && groupEntry.id == childKey)) {
          targetGroupEntryId = groupEntry.id;
          break;
        }
      }
    }
    widget.onStickyPromptTap?.call();
    _setTargetAtViewportTop(true);
    if (absoluteTarget < _renderStartChildIndex) {
      setState(() => _renderStartChildIndex = absoluteTarget);
      await WidgetsBinding.instance.endOfFrame;
      if (superseded()) return;
    }
    final targetChildIndex =
        absoluteTarget - _renderStartChildIndex + _leadingWindowChildCount;
    // A sticky prompt can be many screens above the viewport and therefore no
    // longer have a built element. Seek until SliverList materializes it, then
    // animate to its exact scroll offset. RenderObject.showOnScreen is not
    // reliable here because a cached off-screen child may be considered
    // revealed without moving the outer CustomScrollView to its beginning.
    if (!mounted) return;
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    for (var attempt = 0; attempt < 12; attempt++) {
      if (superseded()) return;
      final sliver = _sliverListKey.currentContext?.findRenderObject();
      if (sliver is! RenderSliverMultiBoxAdaptor ||
          sliver.firstChild == null ||
          sliver.lastChild == null) {
        return;
      }
      final position = _controller.position;
      final sliverOrigin = position.pixels - sliver.constraints.scrollOffset;
      var child = sliver.firstChild;
      while (child != null) {
        if (sliver.indexOf(child) == targetChildIndex) {
          if (targetGroupEntryId != null) {
            await _revealGroupedToolTarget(
              targetChildIndex: targetChildIndex,
              groupKeyValue: targetRow.keyValue,
              entryId: targetGroupEntryId,
              topInset: topInset,
              reduceMotion: reduceMotion,
              superseded: superseded,
            );
            return;
          }
          final viewport = RenderAbstractViewport.of(child);
          final reveal = viewport.getOffsetToReveal(child, 0).offset - topInset;
          final destination = reveal.clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          );
          // A target too near the end to reach the top leaves the view at
          // the end, where a resize keeps the newest lines.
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
          return;
        }
        child = sliver.childAfter(child);
      }

      final first = sliver.firstChild!;
      final last = sliver.lastChild!;
      final firstIndex = sliver.indexOf(first);
      final lastIndex = sliver.indexOf(last);
      final firstOffset = sliver.childScrollOffset(first) ?? 0;
      final lastOffset = sliver.childScrollOffset(last) ?? firstOffset;
      final visibleSpan = (lastOffset + last.size.height - firstOffset).abs();
      final averageExtent = (visibleSpan / (lastIndex - firstIndex + 1)).clamp(
        44.0,
        position.viewportDimension * 24,
      );
      final estimate = targetChildIndex < firstIndex
          ? sliverOrigin +
                firstOffset -
                (firstIndex - targetChildIndex) * averageExtent
          : sliverOrigin +
                lastOffset +
                last.size.height +
                (targetChildIndex - lastIndex - 1) * averageExtent;
      final destination = estimate.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((destination - position.pixels).abs() < 1) return;
      if (reduceMotion) {
        _controller.jumpTo(destination);
      } else {
        final screens =
            ((destination - position.pixels).abs() / position.viewportDimension)
                .clamp(0, 6);
        await _controller.animateTo(
          destination,
          duration: Duration(milliseconds: 140 + (screens * 20).round()),
          curve: Curves.easeInOutCubic,
        );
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
    required AcpThreadNavigation navigation,
    AcpSubagentTranscriptEntry? subagent,
    Widget? usageTrailing,
    ({Widget toggle, Widget? icons})? corner,
  }) {
    final expanded = subagent == null
        ? null
        : !_collapsedTranscripts.contains(subagent.id);
    switch (entry) {
      case AcpUserPromptEntry():
        return AcpUserPromptView(
          entry: entry,
          onSteer: widget.onSteerQueuedPrompt,
          steering:
              widget.steeringMessageId != null &&
              widget.steeringMessageId == entry.localMessageId,
          imageResolver: widget.imageResolver,
          onTapImage: widget.onTapImage,
          onOpenResource: navigation.onOpenResource,
          onCopyResource: widget.onCopyResource,
          onTapPath: acpPathTapHandler(navigation.onTapLink),
          trailing: corner?.toggle,
          trailingActions: corner?.icons,
        );
      case AcpAssistantMessageEntry():
        return _AssistantMessage(
          entry: entry,
          onTapLink: navigation.onTapLink,
          imageResolver: widget.imageResolver,
          onTapImage: widget.onTapImage,
          onCopyCode: widget.onCopyCode,
        );
      case AcpThoughtEntry():
        return AcpThoughtView(
          entry: entry,
          revealToken: _searchRevealToken(entry),
          onTapLink: navigation.onTapLink,
          imageResolver: widget.imageResolver,
          trailing: corner?.toggle,
          trailingActions: corner?.icons,
        );
      case AcpPlanEntry():
        return AcpPlanView(
          plan: entry.plan,
          onTapLink: navigation.onTapLink,
          onOpenLocation: navigation.onOpenLocation,
        );
      case AcpToolCallEntry():
        final tool = AcpResourceActions(
          onOpen: navigation.onOpenResource,
          onCopy: widget.onCopyResource,
          child: AcpToolCallView(
            key: subagent == null
                ? null
                : ValueKey(
                    'acp-subagent-transcript-${subagent.launchToolCallId}',
                  ),
            toolCall: entry.toolCall,
            subagentExpanded: expanded,
            onToggleSubagent: subagent == null
                ? null
                : () => _toggleDisclosure(_collapsedTranscripts, subagent.id),
            revealToken: _searchRevealToken(entry),
            onOpenLocation: navigation.onOpenLocation,
            onTapLink: navigation.onTapLink,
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
        return _SubagentHeader(
          key: ValueKey('acp-subagent-transcript-${entry.launchToolCallId}'),
          name: 'Subagent',
          expanded: !_collapsedTranscripts.contains(entry.id),
          onTap: () => _toggleDisclosure(_collapsedTranscripts, entry.id),
        );
      case AcpStatusEntry() when subagent != null:
        return _SubagentHeader(
          key: ValueKey('acp-subagent-transcript-${subagent.launchToolCallId}'),
          name: entry.message,
          detail: entry.detail,
          sessionId: acpChildSessionId(entry.groupId),
          stop: entry.stop,
          expanded: expanded!,
          onTap: () => _toggleDisclosure(_collapsedTranscripts, subagent.id),
        );
      case AcpUsageEntry():
        return AcpUsageView(usage: entry.usage, trailing: usageTrailing);
      case AcpStatusEntry():
        final body = entry.body;
        if (body == null) return AcpStatusEntryView(entry: entry);
        final open = _expandedActivities.contains(entry.id);
        return Semantics(
          expanded: open,
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingSm,
            ),
            leading: const Icon(Icons.subject_outlined),
            title: Text(
              entry.message,
              style: Theme.of(context).textTheme.labelLarge,
            ),
            trailing: Icon(open ? Icons.expand_less : Icons.expand_more),
            onTap: () => _toggleDisclosure(_expandedActivities, entry.id),
          ),
        );
    }
  }

  bool get _historyEndsWithUsage =>
      _queueStartChildIndex > 0 &&
      switch (_threadChildren[_queueStartChildIndex - 1]) {
        AcpThreadChild(depth: 0, entry: AcpUsageEntry(:final usage)) =>
          usage.hasData,
        _ => false,
      };

  Widget _buildListChild(BuildContext context, int index) {
    if (_hasEarlierTranscript && index == 0) {
      final stickyInset = _stickyPromptIndex == null ? 0.0 : 44.0;
      return SizedBox(
        key: const ValueKey('acp-earlier-transcript'),
        height: 44 + stickyInset,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: TextButton.icon(
            onPressed: _revealEarlierMessagesFromButton,
            icon: const Icon(Icons.expand_less_rounded, size: 18),
            label: const Text('Earlier messages'),
          ),
        ),
      );
    }
    final absoluteIndex =
        index - _leadingWindowChildCount + _renderStartChildIndex;
    if (absoluteIndex == _threadChildren.length) {
      return Padding(
        key: const ValueKey('acp-message-thread-footer'),
        padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
        child: Align(alignment: Alignment.centerLeft, child: widget.footer),
      );
    }
    final threadChild = _threadChildren[absoluteIndex];
    final entry = threadChild.entry;
    final focus = widget.searchFocus;
    final childSession = threadChild.sessionId;
    final navigation =
        (childSession == null
            ? null
            : widget.childNavigation?.call(childSession)) ??
        (
          onTapLink: widget.onTapLink,
          onOpenResource: widget.onOpenResource,
          onOpenLocation: widget.onOpenLocation,
        );
    final corner = threadChild.depth == 0
        ? _entryCorner(absoluteIndex, threadChild)
        : null;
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
        onOpen: navigation.onOpenResource,
        onCopy: widget.onCopyResource,
        child: AcpToolCallGroupView(
          entries: groupEntries,
          revealEntryId: matchingEntryId,
          revealToken: matchingEntryId != null ? focus!.serial : null,
          onOpenLocation: navigation.onOpenLocation,
          onTapLink: navigation.onTapLink,
        ),
      );
      final groupSession = childSession ?? groupEntries.first.sessionId;
      final sessionResolver = AcpTerminalOutputScope.maybeOf(context)
          ?.forSession;
      if (groupSession != null && sessionResolver != null) {
        content = AcpTerminalOutputScope(
          resolver: sessionResolver(groupSession),
          child: content,
        );
      }
    } else if (entry is AcpUserPromptEntry && threadChild.userParts != null) {
      content = AcpUserPromptView(
        entry: entry,
        onSteer: widget.onSteerQueuedPrompt,
        steering:
            widget.steeringMessageId != null &&
            widget.steeringMessageId == entry.localMessageId,
        parts: threadChild.userParts,
        segmentIndex: threadChild.userPartIndex,
        segmentCount: threadChild.userPartCount,
        imageResolver: widget.imageResolver,
        onTapImage: widget.onTapImage,
        onOpenResource: navigation.onOpenResource,
        onCopyResource: widget.onCopyResource,
        onTapPath: acpPathTapHandler(navigation.onTapLink),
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
        onTapLink: navigation.onTapLink,
        onOpenLocation: navigation.onOpenLocation,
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
        onTapLink: navigation.onTapLink,
        imageResolver: widget.imageResolver,
        onTapImage: widget.onTapImage,
        onCopyCode: widget.onCopyCode,
      );
    } else {
      content = _buildEntry(
        context,
        entry,
        navigation: navigation,
        subagent: threadChild.subagent,
        usageTrailing:
            absoluteIndex == _queueStartChildIndex - 1 && _historyEndsWithUsage
            ? widget.footer
            : null,
        corner: corner,
      );
    }
    // Prompts and thoughts place their corner inside their own box. Every
    // other top-level row keeps the wrapper, so a corner appearing never
    // remounts it.
    if (threadChild.depth == 0 &&
        widget.entryActions != null &&
        entry is! AcpUserPromptEntry &&
        entry is! AcpThoughtEntry) {
      content = AcpTrailingCorner(
        corner: corner?.toggle,
        actions: corner?.icons,
        child: content,
      );
    }
    // Always wrapped so moving the highlight never remounts a child's state.
    final highlightActive =
        focus != null &&
        (focus.childKey == threadChild.keyValue ||
            (threadChild.toolGroupEntries?.any(
                  (groupEntry) =>
                      groupEntry.id == focus.entryId ||
                      groupEntry.id == focus.childKey,
                ) ??
                false));
    content = _SearchMatchHighlight(active: highlightActive, child: content);
    var gap = absoluteIndex == 0 || threadChild.isEntryContinuation
        ? 0.0
        : FluttyTheme.spacingSm;
    if (threadChild.depth == 0) {
      return Padding(
        key: ValueKey(threadChild.keyValue),
        padding: EdgeInsets.only(top: gap),
        child: _withUnreadDivider(absoluteIndex, content),
      );
    }
    final previous = absoluteIndex > 0
        ? _threadChildren[absoluteIndex - 1]
        : null;
    // A descendant directly below its transcript header sits closer to it.
    if (gap > 0 &&
        !(previous?.subagent != null &&
            previous!.depth + 1 == threadChild.depth)) {
      gap = FluttyTheme.spacingMd;
    }
    return KeyedSubtree(
      key: ValueKey(threadChild.keyValue),
      child: _withUnreadDivider(
        absoluteIndex,
        _SubagentRails(depth: threadChild.depth, gap: gap, child: content),
      ),
    );
  }

  /// The time, or marker, for the corner of a top-level entry's last row,
  /// and the actions it shows while open; null when there is nothing to show.
  ({Widget toggle, Widget? icons})? _entryCorner(
    int absoluteIndex,
    AcpThreadChild row,
  ) {
    final entryActions = widget.entryActions;
    if (entryActions == null || row.subagent != null) return null;
    final next = absoluteIndex + 1 < _threadChildren.length
        ? _threadChildren[absoluteIndex + 1]
        : null;
    if (next != null && next.entryIndex <= row.lastEntryIndex) return null;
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
  Widget _withUnreadDivider(int absoluteIndex, Widget child) {
    final divider = widget.unreadDivider;
    final here =
        divider != null &&
        _firstChildIndexByEntry[divider.entryIndex] == absoluteIndex;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.footer != null &&
            absoluteIndex == _queueStartChildIndex &&
            !_historyEndsWithUsage)
          Padding(
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
            child: Align(alignment: Alignment.centerLeft, child: widget.footer),
          ),
        if (here)
          _UnreadDivider(
            earlierHistoryUnavailable: divider.earlierHistoryUnavailable,
          ),
        child,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _syncThreadChildren();
    final stickyIndex = _stickyPromptIndex;
    final stickyPrompt =
        stickyIndex != null &&
            stickyIndex >= 0 &&
            stickyIndex < widget.entries.length &&
            widget.entries[stickyIndex] is AcpUserPromptEntry
        ? widget.entries[stickyIndex] as AcpUserPromptEntry
        : null;
    final previousPromptIndex = _previousUserPromptIndex();
    final nextPromptIndex = _nextUserPromptIndex();
    final userPromptCount = widget.entries
        .whereType<AcpUserPromptEntry>()
        .length;
    final visibleTranscriptChildCount =
        _threadChildren.length - _renderStartChildIndex;
    final hasFooterRow =
        widget.footer != null &&
        _queueStartChildIndex == _threadChildren.length &&
        !_historyEndsWithUsage;
    final childCount =
        visibleTranscriptChildCount +
        _leadingWindowChildCount +
        (hasFooterRow ? 1 : 0);
    final threadContent = AcpImageActions(
      resolver: widget.imageResolver,
      onTap: widget.onTapImage,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          NotificationListener<ScrollNotification>(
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
                builder: (context, constraints) => CustomScrollView(
                  controller: _controller,
                  shrinkWrap: widget.shrinkWrap,
                  // The keyboard or a panel opening below the thread pushes
                  // its newest lines up instead of covering them. A
                  // shrink-wrapped thread's viewport grows with its content,
                  // so it keeps the plain physics.
                  physics: widget.shrinkWrap
                      ? widget.physics
                      : ViewportEndAnchoredScrollPhysics(
                          parent: widget.physics,
                          anchorsEnd: _anchorsViewportEnd,
                          // The keyboard closing pulled the view back to the
                          // content's end, moving the target down from the
                          // top: the end is what to keep from then on.
                          onStartDisplaced: () =>
                              _setTargetAtViewportTop(false),
                        ),
                  semanticChildCount: visibleTranscriptChildCount,
                  slivers: [
                    SliverPadding(
                      padding: widget.padding.add(
                        EdgeInsets.symmetric(
                          horizontal: _gutter(constraints.maxWidth),
                        ),
                      ),
                      // An image that loads above the viewport keeps the
                      // reader's place instead of pushing the lines down.
                      sliver: ScrollAnchoringSliverList(
                        key: _sliverListKey,
                        delegate: SliverChildBuilderDelegate(
                          _buildListChild,
                          childCount: childCount,
                          findChildIndexCallback: (key) {
                            if (key ==
                                const ValueKey<String>(
                                  'acp-earlier-transcript',
                                )) {
                              return _hasEarlierTranscript ? 0 : null;
                            }
                            if (key ==
                                const ValueKey<String>(
                                  'acp-message-thread-footer',
                                )) {
                              return hasFooterRow ? childCount - 1 : null;
                            }
                            if (key is! ValueKey<String>) return null;
                            final absoluteIndex = _childIndexByKey[key.value];
                            if (absoluteIndex == null ||
                                absoluteIndex < _renderStartChildIndex) {
                              return null;
                            }
                            return absoluteIndex -
                                _renderStartChildIndex +
                                _leadingWindowChildCount;
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final height = constraints.maxHeight;
                final gutter = _gutter(constraints.maxWidth);
                _stickyPromptFits = height >= kAcpThreadStickyPromptMinHeight;
                return Stack(
                  children: [
                    if (stickyPrompt != null && _stickyPromptFits)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: _StickyUserPromptSummary(
                          summary: acpUserPromptSummary(stickyPrompt),
                          gutter: gutter,
                          onTap: () => _navigateToPrompt(stickyIndex),
                        ),
                      ),
                    if ((userPromptCount > 1 || _awayFromTop) &&
                        height >= kAcpThreadPromptNavigationMinHeight)
                      Positioned.fill(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: Padding(
                            padding: EdgeInsets.only(
                              right: FluttyTheme.spacingSm + gutter,
                            ),
                            child: _UserPromptNavigation(
                              visible: _promptNavigationVisible,
                              topEnabled: _awayFromTop,
                              previousEnabled: previousPromptIndex != null,
                              nextEnabled: nextPromptIndex != null,
                              onTop: _scrollToTop,
                              onPrevious: () =>
                                  _navigateToPrompt(previousPromptIndex),
                              onNext: () => _navigateToPrompt(nextPromptIndex),
                            ),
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

  double _gutter(double width) => acpColumnGutter(
    width,
    maxContentWidth: widget.maxContentWidth,
    padding: widget.padding,
  );
}

class _UserPromptNavigation extends StatelessWidget {
  const _UserPromptNavigation({
    required this.visible,
    required this.topEnabled,
    required this.previousEnabled,
    required this.nextEnabled,
    required this.onTop,
    required this.onPrevious,
    required this.onNext,
  });

  final bool visible;
  final bool topEnabled;
  final bool previousEnabled;
  final bool nextEnabled;
  final VoidCallback onTop;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    return AnimatedOpacity(
      key: const ValueKey('acp-user-prompt-navigation'),
      opacity: visible ? 1 : 0,
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      child: IgnorePointer(
        ignoring: !visible,
        child: ExcludeSemantics(
          excluding: !visible,
          child: Material(
            color: scheme.surfaceContainerHigh.withValues(alpha: 0.96),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(FluttyTheme.radiusLg),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _UserPromptNavigationButtonSlot(
                  key: const ValueKey('acp-scroll-to-top-slot'),
                  visible: topEnabled,
                  buttonKey: const ValueKey('acp-scroll-to-top'),
                  tooltip: 'Scroll to top',
                  onPressed: onTop,
                  icon: const Icon(Icons.vertical_align_top_rounded, size: 19),
                ),
                SizedBox(
                  width: 28,
                  child: Divider(height: 1, color: scheme.outlineVariant),
                ),
                _UserPromptNavigationButtonSlot(
                  key: const ValueKey('acp-previous-user-message-slot'),
                  visible: previousEnabled,
                  buttonKey: const ValueKey('acp-previous-user-message'),
                  tooltip: 'Previous user message',
                  onPressed: onPrevious,
                  icon: const Icon(Icons.keyboard_arrow_up_rounded, size: 20),
                ),
                SizedBox(
                  width: 28,
                  child: Divider(height: 1, color: scheme.outlineVariant),
                ),
                _UserPromptNavigationButtonSlot(
                  key: const ValueKey('acp-next-user-message-slot'),
                  visible: nextEnabled,
                  buttonKey: const ValueKey('acp-next-user-message'),
                  tooltip: 'Next user message',
                  onPressed: onNext,
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 20),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _UserPromptNavigationButtonSlot extends StatelessWidget {
  const _UserPromptNavigationButtonSlot({
    required this.visible,
    required this.buttonKey,
    required this.tooltip,
    required this.onPressed,
    required this.icon,
    super.key,
  });

  final bool visible;
  final Key buttonKey;
  final String tooltip;
  final VoidCallback onPressed;
  final Widget icon;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 48,
    height: 48,
    child: visible
        ? IconButton(
            key: buttonKey,
            tooltip: tooltip,
            onPressed: onPressed,
            constraints: const BoxConstraints.tightFor(width: 48, height: 48),
            padding: EdgeInsets.zero,
            icon: icon,
          )
        : null,
  );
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
                  padding: EdgeInsets.symmetric(horizontal: 12 + gutter),
                  child: Row(
                    children: [
                      Icon(
                        Icons.person_outline_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 7),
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

/// A labelled rule marking where unread history starts.
class _UnreadDivider extends StatelessWidget {
  const _UnreadDivider({required this.earlierHistoryUnavailable});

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

/// Indents a descendant row inside one rail per enclosing subagent.
class _SubagentRails extends StatelessWidget {
  const _SubagentRails({
    required this.depth,
    required this.gap,
    required this.child,
  });

  final int depth;
  final double gap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final rail = BoxDecoration(
      border: Border(
        left: BorderSide(
          color: Theme.of(context).colorScheme.primary,
          width: 2,
        ),
      ),
    );
    var nested = child;
    for (var level = depth; level >= 1; level--) {
      nested = Container(
        margin: const EdgeInsets.only(left: FluttyTheme.spacingSm),
        padding: EdgeInsets.only(
          left: FluttyTheme.spacingMd,
          top: level == depth ? gap : 0,
        ),
        decoration: rail,
        child: nested,
      );
    }
    return nested;
  }
}

class _SubagentHeader extends StatelessWidget {
  const _SubagentHeader({
    required this.name,
    required this.expanded,
    required this.onTap,
    this.detail,
    this.sessionId,
    this.stop = AcpSubagentStop.unavailable,
    super.key,
  });
  final String name;
  final String? detail;
  final bool expanded;
  final VoidCallback onTap;
  final String? sessionId;
  final AcpSubagentStop stop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Semantics(
      button: true,
      expanded: expanded,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: kMinInteractiveDimension,
          ),
          child: Row(
            children: [
              Icon(Icons.smart_toy_outlined, size: 14, color: scheme.primary),
              const SizedBox(width: FluttyTheme.spacingXs),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name == 'Subagent' ? name : '$name (subagent)',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (expanded && detail != null && detail!.isNotEmpty)
                      Text(
                        detail!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              if (sessionId case final child?)
                AcpSubagentStopButton(
                  name: name,
                  stop: stop,
                  onStop: switch (AcpSubagentActions.maybeOf(context)?.onStop) {
                    final onStop? => () => onStop(child),
                    null => null,
                  },
                ),
              Icon(
                expanded ? Icons.expand_less : Icons.expand_more,
                color: scheme.onSurfaceVariant,
                size: 20,
              ),
              const SizedBox(width: FluttyTheme.spacingSm),
            ],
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
    final markdownView = AcpMarkdown(
      data: markdown ?? entry.markdown,
      onTapLink: onTapLink,
      imageResolver: imageResolver,
      onTapImage: onTapImage,
      onCopyCode: onCopyCode,
    );
    final part = partIndex;
    final count = partCount;
    final partDescription = part != null && count != null
        ? ', part ${part + 1} of $count'
        : '';
    final isFinalPart = part == null || count == null || part == count - 1;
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
