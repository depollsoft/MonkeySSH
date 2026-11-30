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
/// including mid-drag.
///
/// Before each layout the list picks an anchor, the way a browser's scroll
/// anchoring does: the first box, in paint order, that starts at or below the
/// leading edge of the viewport. When a [ScrollAnchoredBox] whose top is
/// above that edge changes size, the list moves the scroll offset by however
/// far the anchor moved. Measuring the anchor, rather than adding up the size
/// changes, keeps the place when a change moves nothing after it, such as an
/// image growing beside a taller one in the same row. A box at or below the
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

  /// The list this box is registered with while attached.
  _RenderScrollAnchoringSliverList? _list;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _list = _RenderScrollAnchoringSliverList._enclosing(this)?.list;
    _list?._boxes.add(this);
  }

  @override
  void detach() {
    _list?._boxes.remove(this);
    _list = null;
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    final previous = _laidOutSize;
    final sameConstraints = constraints == _laidOutConstraints;
    _laidOutConstraints = constraints;
    _laidOutSize = size;
    if (previous == null || !sameConstraints) return;
    if ((size.height - previous.height).abs() <= precisionErrorTolerance) {
      return;
    }
    _RenderScrollAnchoringSliverList._report(this);
  }
}

/// A box that one [ScrollAnchoredBox] resized during a list layout.
final class _Resize {
  const _Resize({required this.box, required this.item, required this.index});

  final RenderBox box;

  /// The list child that holds [box].
  final RenderBox item;

  /// The index [item] had when [box] reported.
  final int index;
}

/// The box the list keeps in place, and where it was before a layout.
final class _Anchor {
  const _Anchor({required this.box, required this.item, required this.top});

  final RenderBox box;

  /// The list child that holds [box], or [box] itself.
  final RenderBox item;

  /// The scroll offset of the top of [box].
  final double top;
}

class _RenderScrollAnchoringSliverList extends RenderSliverList {
  _RenderScrollAnchoringSliverList({required super.childManager});

  /// Attached [ScrollAnchoredBox]es under this list. Without any, a layout
  /// skips picking an anchor.
  final _boxes = <_RenderScrollAnchoredBox>{};
  bool _layingOut = false;
  final _resizes = <_Resize>[];

  /// The nearest anchoring list above [box], with the list child that holds
  /// it. A box under a nested scrollable has none: that scrollable may absorb
  /// the change, and its own offset is not this list's to keep.
  static ({_RenderScrollAnchoringSliverList list, RenderObject item})?
  _enclosing(RenderObject box) {
    var item = box;
    var node = box.parent;
    while (node != null) {
      if (node is _RenderScrollAnchoringSliverList) {
        return (list: node, item: item);
      }
      if (node is RenderAbstractViewport) return null;
      item = node;
      node = node.parent;
    }
    return null;
  }

  /// Records a resize for the list that is laying out [box], if any.
  static void _report(RenderBox box) {
    final enclosing = _enclosing(box);
    if (enclosing == null) return;
    final (:list, :item) = enclosing;
    final parentData = item.parentData;
    if (!list._layingOut ||
        item is! RenderBox ||
        parentData is! SliverMultiBoxAdaptorParentData) {
      return;
    }
    list._resizes.add(
      _Resize(box: box, item: item, index: parentData.index ?? 0),
    );
  }

  bool get _anchors =>
      constraints.scrollOffset > precisionErrorTolerance &&
      constraints.axisDirection == AxisDirection.down &&
      constraints.growthDirection == GrowthDirection.forward;

  @override
  void performLayout() {
    _Anchor? anchor;
    if (_boxes.isNotEmpty && _anchors) {
      // Reading the positions of descendants is allowed in a layout callback.
      invokeLayoutCallback<SliverConstraints>((_) => anchor = _findAnchor());
    }
    _layingOut = true;
    try {
      super.performLayout();
    } finally {
      _layingOut = false;
    }
    if (_resizes.isEmpty) return;
    final resizes = List.of(_resizes);
    _resizes.clear();
    final kept = anchor;
    // The list asked for its own correction before placing every child.
    if (kept == null || geometry?.scrollOffsetCorrection != null) return;
    var correction = 0.0;
    invokeLayoutCallback<SliverConstraints>((_) {
      if (!resizes.any(_isAboveEdge)) return;
      final top = _topOf(kept.box, kept.item);
      if (top != null) correction = top - kept.top;
    });
    if (correction.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: correction);
    }
  }

  @override
  void detach() {
    _resizes.clear();
    super.detach();
  }

  /// The first box that starts at or below the leading edge of the viewport,
  /// in the layout the list has before this one.
  _Anchor? _findAnchor() {
    final edge = constraints.scrollOffset;
    for (var item = firstChild; item != null; item = childAfter(item)) {
      final offset = childScrollOffset(item);
      if (offset == null || !item.hasSize) return null;
      if (offset >= edge - precisionErrorTolerance) {
        return _Anchor(box: item, item: item, top: offset);
      }
      if (offset + paintExtentOf(item) > edge) {
        final inner = _firstBoxBelow(
          item,
          item,
          Matrix4.identity(),
          edge - offset,
        );
        if (inner != null) {
          return _Anchor(box: inner.$1, item: item, top: offset + inner.$2);
        }
      }
    }
    return null;
  }

  /// The first descendant of [node] whose top, relative to [item], is at or
  /// below [edge], with that top. [toItem] maps [node] into [item].
  ///
  /// Content inside the child that holds the edge comes before the children
  /// after it, so that child is searched first.
  static (RenderBox, double)? _firstBoxBelow(
    RenderBox item,
    RenderBox node,
    Matrix4 toItem,
    double edge, {
    int depth = 0,
  }) {
    if (depth > 64 || node is RenderAbstractViewport) return null;
    RenderBox? holder;
    Matrix4? holderToItem;
    var holderTop = double.negativeInfinity;
    RenderBox? next;
    var nextTop = double.infinity;
    node.visitChildren((child) {
      if (child is! RenderBox || !child.hasSize) return;
      final childToItem = toItem.clone();
      node.applyPaintTransform(child, childToItem);
      final top = MatrixUtils.transformPoint(childToItem, Offset.zero).dy;
      if (!top.isFinite) return;
      if (top >= edge - precisionErrorTolerance) {
        if (next == null || top < nextTop) {
          next = child;
          nextTop = top;
        }
      } else if (top >= holderTop) {
        holder = child;
        holderToItem = childToItem;
        holderTop = top;
      }
    });
    final edgeHolder = holder;
    if (edgeHolder != null) {
      final inner = _firstBoxBelow(
        item,
        edgeHolder,
        holderToItem!,
        edge,
        depth: depth + 1,
      );
      if (inner != null) return inner;
    }
    final after = next;
    return after == null ? null : (after, nextTop);
  }

  /// The scroll offset of the top of [box], which [item] holds, when [item]
  /// is still laid out in this list and still holds it.
  double? _topOf(RenderBox box, RenderBox item) {
    final parentData = item.parentData;
    if (item.parent != this ||
        parentData is! SliverMultiBoxAdaptorParentData ||
        parentData.keptAlive) {
      return null;
    }
    final itemOffset = parentData.layoutOffset;
    if (itemOffset == null) return null;
    if (identical(box, item)) return itemOffset;
    RenderObject? node = box;
    while (node != item) {
      if (node == null) return null;
      node = node.parent;
    }
    final top = MatrixUtils.transformPoint(
      box.getTransformTo(item),
      Offset.zero,
    ).dy;
    return top.isFinite ? itemOffset + top : null;
  }

  /// Whether a resized box starts above the leading edge of the viewport.
  bool _isAboveEdge(_Resize resize) {
    final top = _topOf(resize.box, resize.item);
    if (top != null) return top < constraints.scrollOffset;
    // Laid out before the cache area, then dropped: entirely above.
    final first = firstChild;
    return first != null && resize.index < indexOf(first);
  }
}
