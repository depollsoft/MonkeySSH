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
/// A position that is animating, or that is out of range (overscrolled, or
/// springing back), is left to the parent physics.
class ViewportEndAnchoredScrollPhysics extends ScrollPhysics {
  /// Creates physics that anchor the end of the viewport, on top of [parent].
  const ViewportEndAnchoredScrollPhysics({super.parent});

  @override
  ViewportEndAnchoredScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      ViewportEndAnchoredScrollPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final lost = oldPosition.viewportDimension - newPosition.viewportDimension;
    if (velocity != 0 ||
        lost.abs() <= precisionErrorTolerance ||
        oldPosition.outOfRange ||
        oldPosition.axis != newPosition.axis) {
      return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      );
    }
    return clampDouble(
      newPosition.pixels + lost,
      newPosition.minScrollExtent,
      newPosition.maxScrollExtent,
    );
  }
}
