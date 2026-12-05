import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Scroll physics that keep the content at the end of the viewport where it
/// is when the viewport itself grows or shrinks.
///
/// A chat transcript reads from its end. When the keyboard, a panel or a
/// banner takes room from the viewport, the newest lines move with that edge
/// instead of disappearing behind it, and they come back down when the room
/// returns, as in a reversed list. Changes in the content's extent still keep
/// the start of the viewport, so output appended below it does not move what
/// the reader sees.
///
/// The parent physics decide instead when [anchorsEnd] returns false, while
/// a drag, fling or animation is moving the position, and when it is out of
/// range (overscrolled, or springing back).
class ViewportEndAnchoredScrollPhysics extends ScrollPhysics {
  /// Creates physics that anchor the end of the viewport, on top of [parent].
  const ViewportEndAnchoredScrollPhysics({
    super.parent,
    this.anchorsEnd,
    this.onStartDisplaced,
    this.takeBottomInsetDelta,
  });

  /// Whether to anchor the end of the viewport now. Null always anchors it.
  ///
  /// It is read at each resize, so it can follow state the physics do not
  /// own, such as a target placed at the top of the viewport.
  final ValueGetter<bool>? anchorsEnd;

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

  @override
  ViewportEndAnchoredScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      ViewportEndAnchoredScrollPhysics(
        parent: buildParent(ancestor),
        anchorsEnd: anchorsEnd,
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
    final viewportLost =
        oldPosition.viewportDimension - newPosition.viewportDimension;
    final viewportResized = viewportLost.abs() > precisionErrorTolerance;
    final insetDelta = takeBottomInsetDelta?.call() ?? 0.0;
    final lost = viewportLost + insetDelta;
    // A drag, fling or animation in progress owns the offset: a drag
    // reports no velocity, and may have pulled the offset past an edge.
    if (isScrolling ||
        velocity != 0 ||
        (!viewportResized && insetDelta.abs() <= precisionErrorTolerance) ||
        oldPosition.outOfRange ||
        oldPosition.axis != newPosition.axis) {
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
}
