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
/// anchoring does: the first block that starts at or below the leading edge
/// of the viewport. When a [ScrollAnchoredBox] that started above that edge
/// changes size, the list moves the scroll offset by however far the anchor
/// moved. Measuring the anchor, rather than adding up the size changes,
/// keeps the place when a change moves nothing after it, such as an image
/// growing beside a taller one in the same line, or moves it without changing
/// height, such as images that now fit on one line. A box that started at or
/// below the edge moves the content after it as before, since the reader sees
/// it.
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
    // A width change alone can move what follows: boxes that share a line
    // may now fit on one, or no longer do.
    if (previous == null || !sameConstraints || previous == size) return;
    _RenderScrollAnchoringSliverList._report(this);
  }
}

/// The block the list keeps in place, and where it was before a layout.
final class _Anchor {
  const _Anchor({
    required this.box,
    required this.item,
    required this.itemOffset,
    required this.top,
  });

  final RenderBox box;

  /// The list child that holds [box], or [box] itself.
  final RenderBox item;

  /// The scroll offset of [item].
  final double itemOffset;

  /// The scroll offset of the top of [box].
  final double top;
}

class _RenderScrollAnchoringSliverList extends RenderSliverList {
  _RenderScrollAnchoringSliverList({required super.childManager});

  /// Attached [ScrollAnchoredBox]es under this list. Without any, a layout
  /// skips picking an anchor.
  final _boxes = <_RenderScrollAnchoredBox>{};
  bool _layingOut = false;

  /// Whether a box that started above the leading edge of the viewport
  /// changed size in this layout.
  bool _resizedAboveEdge = false;

  /// The anchor of the layout in progress, and how far it moved.
  _Anchor? _anchor;
  double? _anchorShift;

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

  /// Records a resize of [box] for the list laying it out, if any.
  ///
  /// It runs in the box's own layout, before the box's ancestors place it
  /// again, so the offsets read here are where the box was: what the reader
  /// saw, not where centring in a line or other changes move it now.
  static void _report(RenderBox box) {
    final enclosing = _enclosing(box);
    if (enclosing == null) return;
    enclosing.list._noteResize(box, enclosing.item);
  }

  void _noteResize(RenderBox box, RenderObject item) {
    if (!_layingOut || _resizedAboveEdge || item is! RenderBox) return;
    final itemOffset = childScrollOffset(item);
    final inItem = _offsetWithin(box, item);
    if (itemOffset == null || inItem == null) return;
    if (itemOffset + inItem < constraints.scrollOffset) {
      _resizedAboveEdge = true;
    }
  }

  /// How far down [box] is placed inside [ancestor], from the offsets its
  /// parents last gave it. It reads no sizes, so it is safe in a layout.
  static double? _offsetWithin(RenderObject box, RenderObject ancestor) {
    var dy = 0.0;
    var node = box;
    while (node != ancestor) {
      switch (node.parentData) {
        case final BoxParentData parentData:
          dy += parentData.offset.dy;
        case final TextParentData parentData:
          final offset = parentData.offset;
          if (offset == null) return null;
          dy += offset.dy;
        default:
          // Proxies paint their child where they paint themselves.
          break;
      }
      final parent = node.parent;
      if (parent == null) return null;
      node = parent;
    }
    return dy;
  }

  bool get _anchors =>
      constraints.scrollOffset > precisionErrorTolerance &&
      constraints.axisDirection == AxisDirection.down &&
      constraints.growthDirection == GrowthDirection.forward;

  @override
  void performLayout() {
    _anchor = null;
    _anchorShift = null;
    _resizedAboveEdge = false;
    if (_boxes.isNotEmpty && _anchors) {
      // Reading the sizes of descendants is allowed in a layout callback.
      invokeLayoutCallback<SliverConstraints>((_) => _anchor = _findAnchor());
    }
    _layingOut = true;
    try {
      super.performLayout();
    } finally {
      _layingOut = false;
      _anchor = null;
    }
    final shift = _anchorShift;
    _anchorShift = null;
    // The list asked for its own correction before placing every child.
    if (shift == null || geometry?.scrollOffsetCorrection != null) return;
    if (shift.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: shift);
    }
  }

  /// Measures the anchor once every child is placed and before the children
  /// outside the cache area are dropped, which a large shrink above the
  /// anchor can do to the anchor itself.
  @override
  void collectGarbage(int leadingGarbage, int trailingGarbage) {
    final anchor = _anchor;
    if (_layingOut &&
        _resizedAboveEdge &&
        anchor != null &&
        _anchorShift == null) {
      invokeLayoutCallback<SliverConstraints>((_) {
        _anchorShift = _displacement(anchor, trailingGarbage);
      });
    }
    super.collectGarbage(leadingGarbage, trailingGarbage);
  }

  /// The first block that starts at or below the leading edge of the
  /// viewport, in the layout the list has before this one.
  _Anchor? _findAnchor() {
    final edge = constraints.scrollOffset;
    _Anchor? holder;
    for (var item = firstChild; item != null; item = childAfter(item)) {
      final offset = childScrollOffset(item);
      if (offset == null || !item.hasSize) return null;
      if (offset >= edge - precisionErrorTolerance) {
        return _anchorAt(item, item, offset);
      }
      if (offset + paintExtentOf(item) > edge) {
        final inner = _blockAt(item, Matrix4.identity(), edge - offset);
        if (inner != null && inner.below) {
          return _anchorAt(inner.box, item, offset + inner.top);
        }
        holder ??= inner == null
            ? _anchorAt(item, item, offset)
            : _anchorAt(inner.box, item, offset + inner.top);
      }
    }
    // Nothing starts below the edge, as when it falls in the last paragraph
    // of the list: keep the innermost block that holds it, which moves with
    // whatever changes above it.
    return holder;
  }

  _Anchor _anchorAt(RenderBox box, RenderBox item, double top) => _Anchor(
    box: box,
    item: item,
    itemOffset: childScrollOffset(item)!,
    top: top,
  );

  /// The first descendant block of [node] whose top, relative to the list
  /// child, is at or below [edge], with that top and `below` set. Without
  /// one, the innermost block that holds the edge, with `below` unset.
  /// [toItem] maps [node] into the list child.
  ///
  /// Content inside the child that holds the edge comes before the children
  /// after it, so that child is searched first. A node whose children share
  /// a line, such as images side by side, is one block: where each sits in
  /// the line depends on its neighbours, not on the content above. Children
  /// a stack positions over the others, such as a highlight, are not part of
  /// the flow and are skipped.
  static ({RenderBox box, double top, bool below})? _blockAt(
    RenderBox node,
    Matrix4 toItem,
    double edge, {
    int depth = 0,
  }) {
    if (depth > 64 || node is RenderAbstractViewport) return null;
    final children = <(RenderBox, Matrix4, double)>[];
    var sharesLine = false;
    var previousBottom = double.negativeInfinity;
    node.visitChildren((child) {
      if (sharesLine || child is! RenderBox || !child.hasSize) return;
      if (child.parentData case StackParentData(isPositioned: true)) return;
      final childToItem = toItem.clone();
      node.applyPaintTransform(child, childToItem);
      final top = MatrixUtils.transformPoint(childToItem, Offset.zero).dy;
      if (!top.isFinite) return;
      if (top < previousBottom - precisionErrorTolerance) {
        sharesLine = true;
        return;
      }
      previousBottom = top + child.size.height;
      children.add((child, childToItem, top));
    });
    if (sharesLine) return null;
    for (var index = 0; index < children.length; index++) {
      final (child, childToItem, top) = children[index];
      if (top >= edge - precisionErrorTolerance) {
        return (box: child, top: top, below: true);
      }
      final holdsEdge =
          index + 1 == children.length ||
          children[index + 1].$3 >= edge - precisionErrorTolerance;
      if (holdsEdge) {
        final inner = _blockAt(child, childToItem, edge, depth: depth + 1);
        // A child after this one starts below the edge; prefer it to a
        // block that only holds the edge.
        if (inner != null && (inner.below || index + 1 == children.length)) {
          return inner;
        }
        if (index + 1 == children.length) {
          return (box: child, top: top, below: false);
        }
      }
    }
    return null;
  }

  /// How far [anchor] moved in this layout.
  ///
  /// The last [trailingGarbage] children lie past the cache area, which a
  /// large growth above the anchor can push it into. The layout did not
  /// reach them, so they keep their old offsets and sizes; they follow the
  /// last child it placed.
  double? _displacement(_Anchor anchor, int trailingGarbage) {
    final reached = childCount - trailingGarbage;
    var index = 0;
    double? reachedEnd;
    var skipped = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      if (index < reached) {
        if (identical(child, anchor.item)) {
          final top = _topOf(anchor.box, anchor.item);
          return top == null ? null : top - anchor.top;
        }
        final offset = childScrollOffset(child);
        if (offset == null) return null;
        reachedEnd = offset + paintExtentOf(child);
      } else {
        if (reachedEnd == null) return null;
        if (identical(child, anchor.item)) {
          return reachedEnd + skipped - anchor.itemOffset;
        }
        skipped += paintExtentOf(child);
      }
      index++;
    }
    return null;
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
}
