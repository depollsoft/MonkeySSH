import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Scroll physics that keep the content at the end of the viewport where it
/// is when the viewport itself grows or shrinks.
///
/// A chat transcript reads from its end. When the keyboard, a panel or a
/// banner takes room from the viewport, the newest lines move with that edge
/// instead of disappearing behind it, and they come back down when the room
/// returns, as in a reversed list. Changes in the content's extent keep the
/// start of the viewport by default, so output appended below it does not move
/// what the reader sees; when [followsContentEnd] returns true and the offset
/// was already at the end, the offset moves with [ScrollMetrics.maxScrollExtent]
/// during layout so appended output lands in place on the same frame.
///
/// A jump that went past the ends, because it went by an estimate of a lazy
/// list, comes back within them in the same layout.
///
/// The parent physics decide instead when [anchorsEnd] returns false (for
/// resizes), while a drag, fling or animation is moving the position, and when
/// it is out of range (overscrolled, or springing back).
class ViewportEndAnchoredScrollPhysics extends ScrollPhysics {
  /// Creates physics that anchor the end of the viewport, on top of [parent].
  const ViewportEndAnchoredScrollPhysics({
    super.parent,
    this.anchorsEnd,
    this.followsContentEnd,
    this.onStartDisplaced,
    this.takeBottomInsetDelta,
  });

  /// Whether to anchor the end of the viewport now. Null always anchors it.
  ///
  /// It is read at each resize, so it can follow state the physics do not
  /// own, such as a target placed at the top of the viewport.
  final ValueGetter<bool>? anchorsEnd;

  /// Whether to keep the offset pinned to [ScrollMetrics.maxScrollExtent] when
  /// content dimensions change while the offset was already at the end.
  ///
  /// Correcting the offset inside layout keeps streaming output above a
  /// floating bottom overlay on the same frame instead of painting past it and
  /// snapping back after the frame. Null disables tail pinning.
  final ValueGetter<bool>? followsContentEnd;

  /// Called when a resize that keeps the start (because [anchorsEnd] returned
  /// false) cannot: the viewport grew past the content's end, so the offset
  /// moves back and what was at the top moves down. The view then ends at the
  /// content's end. It is called during layout.
  final VoidCallback? onStartDisplaced;

  /// Returns and consumes the change in bottom overlay inset since the
  /// previous layout (`newInset - oldInset`), so a floating bottom dock
  /// growing or shrinking anchors the unobscured bottom edge just like a
  /// viewport resize.
  final double Function()? takeBottomInsetDelta;

  static const double _tailFollowTolerance = 2;
  static const int _maxTailFollowRetries = 4;

  @override
  ViewportEndAnchoredScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      ViewportEndAnchoredScrollPhysics(
        parent: buildParent(ancestor),
        anchorsEnd: anchorsEnd,
        followsContentEnd: followsContentEnd,
        onStartDisplaced: onStartDisplaced,
        takeBottomInsetDelta: takeBottomInsetDelta,
      );

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final insetDelta = takeBottomInsetDelta?.call() ?? 0.0;
    final viewportLost =
        oldPosition.viewportDimension - newPosition.viewportDimension;
    final viewportResized = viewportLost.abs() > precisionErrorTolerance;
    // A drag, fling or animation in progress owns the offset: a drag
    // reports no velocity, and may have pulled the offset past an edge.
    if (isScrolling ||
        velocity != 0 ||
        oldPosition.outOfRange ||
        oldPosition.axis != newPosition.axis) {
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    if (followsContentEnd?.call() ?? false) {
      if (oldPosition.maxScrollExtent - newPosition.pixels <=
          _tailFollowTolerance) {
        if (viewportResized) _resolvedFor[oldPosition] = true;
        final target = newPosition.maxScrollExtent;
        final retries = _tailFollowRetries[oldPosition] ?? 0;
        if (target > newPosition.pixels + precisionErrorTolerance &&
            retries < _maxTailFollowRetries) {
          _tailFollowRetries[oldPosition] = retries + 1;
          // Advance at most one viewport per layout cycle so an extrapolated
          // maxScrollExtent (when a tall growing card pushes trailing rows out
          // of the cache window) never jumps past the card and evicts its state.
          final step = newPosition.viewportDimension > 0
              ? math.min(
                  target,
                  newPosition.pixels + newPosition.viewportDimension,
                )
              : target;
          return step;
        }
        return clampDouble(
          newPosition.pixels,
          newPosition.minScrollExtent,
          newPosition.maxScrollExtent,
        );
      }
    }
    if (_resolvedFor[oldPosition] ?? false) {
      // A retry of the layout this resize was resolved in, which a lazy
      // list's new extent estimate or a sliver's offset correction causes.
      // The offset already holds the lost height, or the start was
      // displaced; adjusting again would jump past the lines kept.
      return clampDouble(
        newPosition.pixels,
        newPosition.minScrollExtent,
        newPosition.maxScrollExtent,
      );
    }
    final lost = viewportLost + insetDelta;
    if (!viewportResized && insetDelta.abs() <= precisionErrorTolerance) {
      if (oldPosition.pixels != newPosition.pixels) {
        return clampDouble(
          newPosition.pixels,
          newPosition.minScrollExtent,
          newPosition.maxScrollExtent,
        );
      }
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    if (viewportResized) _resolvedFor[oldPosition] = true;
    if (lost.abs() <= precisionErrorTolerance) {
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    if (!(anchorsEnd?.call() ?? true)) {
      if (lost < 0 &&
          newPosition.pixels >
              newPosition.maxScrollExtent + precisionErrorTolerance) {
        onStartDisplaced?.call();
      }
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    // Relative to the current offset, which a jump since the last layout or
    // a sliver's correction earlier in this one may have moved.
    return clampDouble(
      newPosition.pixels + lost,
      newPosition.minScrollExtent,
      newPosition.maxScrollExtent,
    );
  }

  /// The old metrics each resize has been resolved for: anchored at the end,
  /// or found to displace the start.
  ///
  /// A scroll position reports the metrics of its last completed layout as
  /// the old position, the same object for every retry of a layout. A
  /// completed layout that resolved a resize changes the metrics, since the
  /// viewport's extent inside the content changed with its height, so the
  /// position records a new object. A resize is thus resolved once however
  /// often its layout runs, and the next resize is resolved again.
  ///
  /// A change in the bottom inset alone is not recorded. Its delta is
  /// consumed when it is read, so a retry finds none. It can also leave the
  /// metrics as they were, and the record would then outlive its layout and
  /// swallow the next resize.
  static final Expando<bool> _resolvedFor = Expando('resolvedFor');

  /// Bounds layout-time tail-follow retries for a single [oldPosition] so a
  /// lazily estimated list that shifts several times cannot exceed
  /// `RenderViewport`'s layout cycle limit.
  static final Expando<int> _tailFollowRetries = Expando('tailFollowRetries');
}
