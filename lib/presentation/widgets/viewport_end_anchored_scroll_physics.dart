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
/// The parent physics decide instead when [anchorsEnd] returns false, and
/// when the position is animating or out of range (overscrolled, or
/// springing back).
class ViewportEndAnchoredScrollPhysics extends ScrollPhysics {
  /// Creates physics that anchor the end of the viewport, on top of [parent].
  const ViewportEndAnchoredScrollPhysics({super.parent, this.anchorsEnd});

  /// Whether to anchor the end of the viewport now. Null always anchors it.
  ///
  /// It is read at each resize, so it can follow state the physics do not
  /// own, such as a target placed at the top of the viewport.
  final ValueGetter<bool>? anchorsEnd;

  @override
  ViewportEndAnchoredScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      ViewportEndAnchoredScrollPhysics(
        parent: buildParent(ancestor),
        anchorsEnd: anchorsEnd,
      );

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    if (_anchoredFor[oldPosition] ?? false) {
      // A retry of the layout this resize was anchored in, which a lazy
      // list's new extent estimate or a sliver's offset correction causes.
      // The offset already holds the lost height; adding it again would
      // jump past the lines the anchor keeps.
      return clampDouble(
        newPosition.pixels,
        newPosition.minScrollExtent,
        newPosition.maxScrollExtent,
      );
    }
    final lost = oldPosition.viewportDimension - newPosition.viewportDimension;
    if (velocity != 0 ||
        lost.abs() <= precisionErrorTolerance ||
        oldPosition.outOfRange ||
        // A drag has pulled the offset past an edge since the last layout:
        // the overscroll stays the user's.
        newPosition.pixels <
            oldPosition.minScrollExtent - precisionErrorTolerance ||
        newPosition.pixels >
            oldPosition.maxScrollExtent + precisionErrorTolerance ||
        oldPosition.axis != newPosition.axis ||
        !(anchorsEnd?.call() ?? true)) {
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    _anchoredFor[oldPosition] = true;
    // Relative to the current offset, which a jump since the last layout or
    // a sliver's correction earlier in this one may have moved.
    return clampDouble(
      newPosition.pixels + lost,
      newPosition.minScrollExtent,
      newPosition.maxScrollExtent,
    );
  }

  /// The old metrics each resize has been anchored for.
  ///
  /// A scroll position reports the metrics of its last completed layout as
  /// the old position, the same object for every retry of a layout. A
  /// completed layout that anchored a resize changes the metrics, since the
  /// viewport's extent inside the content changed with its height, so the
  /// position records a new object. A resize is thus anchored once however
  /// often its layout runs, and the next resize is anchored again.
  static final Expando<bool> _anchoredFor = Expando('anchoredFor');
}
