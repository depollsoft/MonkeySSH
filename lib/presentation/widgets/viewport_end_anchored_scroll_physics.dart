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
/// The parent physics decide instead when [anchorsEnd] returns false, when
/// the position is animating or out of range (overscrolled, or springing
/// back), and when something else has moved the offset since the last
/// layout.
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
    final lost = oldPosition.viewportDimension - newPosition.viewportDimension;
    if (velocity != 0 ||
        lost.abs() <= precisionErrorTolerance ||
        oldPosition.outOfRange ||
        oldPosition.axis != newPosition.axis ||
        // A drag or a jump moved the offset since the last layout, or this
        // is a layout retry after the correction below: the scroll position
        // keeps reporting the old metrics until a layout completes, so
        // anchoring again would add the same height a second time.
        (newPosition.pixels - oldPosition.pixels).abs() >
            precisionErrorTolerance ||
        !(anchorsEnd?.call() ?? true)) {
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
