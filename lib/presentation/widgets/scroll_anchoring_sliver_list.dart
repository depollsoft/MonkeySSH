import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A [SliverList] that keeps what the reader sees in place when a
/// [ScrollAnchoredBox] above the viewport changes size by itself.
///
/// A list lays its children out from the first one it keeps, so a child that
/// grows above the viewport pushes everything after it down, and the lines on
/// screen jump. Content that sizes itself late, such as an image that has to
/// be fetched and decoded, would do that whenever it loads above the reader,
/// including mid-drag. The list moves the scroll offset by the size change of
/// each [ScrollAnchoredBox] whose top is above the leading edge of the
/// viewport, the way a browser's scroll anchoring does. A box at or below the
/// edge moves the content after it as before, since the reader sees it.
///
/// Only a vertical list that grows down anchors. Size changes caused by new
/// constraints, such as a width change, are left to the scroll physics.
class ScrollAnchoringSliverList extends SliverList {
  /// Creates a sliver list that anchors the scroll offset.
  const ScrollAnchoringSliverList({required super.delegate, super.key});

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _RenderScrollAnchoringSliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
      );
}

/// Reports changes in its size that its own content causes to the nearest
/// [ScrollAnchoringSliverList], which keeps the reader's place when the box
/// is above the viewport.
///
/// Wrap content whose size settles after it first lays out, such as an image
/// that loads asynchronously. Outside a [ScrollAnchoringSliverList] it lays
/// out like its child.
class ScrollAnchoredBox extends SingleChildRenderObjectWidget {
  /// Creates a box that reports its content-driven size changes.
  const ScrollAnchoredBox({super.key, super.child});

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _RenderScrollAnchoredBox();
}

class _RenderScrollAnchoredBox extends RenderProxyBox {
  BoxConstraints? _laidOutConstraints;
  Size? _laidOutSize;

  @override
  void performLayout() {
    super.performLayout();
    final previous = _laidOutSize;
    final sameConstraints = constraints == _laidOutConstraints;
    _laidOutConstraints = constraints;
    _laidOutSize = size;
    if (previous == null || !sameConstraints) return;
    final delta = size.height - previous.height;
    if (delta.abs() <= precisionErrorTolerance) return;
    _RenderScrollAnchoringSliverList._report(this, delta);
  }
}

/// A size change one [ScrollAnchoredBox] reported during a list layout.
final class _Resize {
  const _Resize({
    required this.box,
    required this.item,
    required this.index,
    required this.delta,
  });

  final RenderBox box;

  /// The list child that holds [box].
  final RenderBox item;

  /// The index [item] had when [box] reported.
  final int index;

  final double delta;
}

class _RenderScrollAnchoringSliverList extends RenderSliverList {
  _RenderScrollAnchoringSliverList({required super.childManager});

  bool _layingOut = false;
  final _resizes = <_Resize>[];

  /// Records a resize for the list that is laying out [box], if any.
  ///
  /// A box under a nested scrollable is not reported: that scrollable may
  /// absorb the change, and its own offset is not this list's to keep.
  static void _report(RenderBox box, double delta) {
    RenderObject item = box;
    var node = box.parent;
    while (node != null) {
      if (node is _RenderScrollAnchoringSliverList) {
        final parentData = item.parentData;
        if (node._layingOut &&
            item is RenderBox &&
            parentData is SliverMultiBoxAdaptorParentData) {
          node._resizes.add(
            _Resize(
              box: box,
              item: item,
              index: parentData.index ?? 0,
              delta: delta,
            ),
          );
        }
        return;
      }
      if (node is RenderAbstractViewport) return;
      item = node;
      node = node.parent;
    }
  }

  @override
  void performLayout() {
    _layingOut = true;
    try {
      super.performLayout();
    } finally {
      _layingOut = false;
    }
    if (_resizes.isEmpty) return;
    // The list asked for its own correction before placing every child; the
    // retry it causes places them, and the resizes are resolved then.
    if (geometry?.scrollOffsetCorrection != null) return;
    final correction = _anchoringCorrection();
    _resizes.clear();
    if (correction.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: correction);
    }
  }

  @override
  void detach() {
    _resizes.clear();
    super.detach();
  }

  /// How far to move the scroll offset so the content at the leading edge of
  /// the viewport stays where it was.
  double _anchoringCorrection() {
    final leadingEdge = constraints.scrollOffset;
    final first = firstChild;
    if (first == null ||
        leadingEdge <= precisionErrorTolerance ||
        constraints.axisDirection != AxisDirection.down ||
        constraints.growthDirection != GrowthDirection.forward) {
      return 0;
    }
    final firstIndex = indexOf(first);
    final tops = <(double, double)>[];
    for (final resize in _resizes) {
      final top = _topOf(resize);
      if (top != null) {
        tops.add((top, resize.delta));
      } else if (resize.index < firstIndex) {
        // Laid out before the cache area, then dropped: entirely above.
        tops.add((double.negativeInfinity, resize.delta));
      }
    }
    // Lay the boxes out in order: a box above the edge pushes the ones after
    // it down, and the edge moves with the correction so far.
    tops.sort((a, b) => a.$1.compareTo(b.$1));
    var correction = 0.0;
    for (final (top, delta) in tops) {
      if (top < leadingEdge + correction - precisionErrorTolerance) {
        correction += delta;
      }
    }
    return correction;
  }

  /// The scroll offset of the top of a resized box that is still laid out in
  /// this list, or null when it is not.
  double? _topOf(_Resize resize) {
    final item = resize.item;
    final parentData = item.parentData;
    if (item.parent != this ||
        parentData is! SliverMultiBoxAdaptorParentData ||
        parentData.keptAlive) {
      return null;
    }
    final itemOffset = parentData.layoutOffset;
    if (itemOffset == null) return null;
    RenderObject? node = resize.box;
    while (node != item) {
      if (node == null) return null;
      node = node.parent;
    }
    final top = MatrixUtils.transformPoint(
      resize.box.getTransformTo(item),
      Offset.zero,
    ).dy;
    return top.isFinite ? itemOffset + top : null;
  }
}
