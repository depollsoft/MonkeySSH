import 'dart:math' as math;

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
/// Vertical lists that grow either down or up anchor along their growth
/// direction. One that grows up keeps the lower end of the viewport that way,
/// or the upper end while [holdsTop] returns true. Size changes caused by new
/// constraints, such as a width change, are left to the scroll physics.
///
/// A [SliverList] also lays out every child between where it was and where it
/// is scrolled to, which takes seconds in a long list. This one lets go of its
/// children when it is scrolled far away from them, and starts anew with the
/// child that is about there. Offsets are estimates from then on, and become
/// exact again without moving what is on screen when the start of the list
/// comes near.
class ScrollAnchoringSliverList extends SliverList {
  /// Creates a sliver list that anchors the scroll offset.
  ///
  /// When [deferOffscreenReverseLayout] is true on a reverse-growing list,
  /// building its initial child is skipped until the list enters the viewport's
  /// cache extent (or [deferLayout] becomes false), returning an estimated
  /// extent instead.
  const ScrollAnchoringSliverList({
    required super.delegate,
    this.deferOffscreenReverseLayout = false,
    this.deferLayout = false,
    this.holdsTop,
    super.key,
  });

  /// Whether a reverse-growing list skips building its initial child while
  /// completely outside the viewport and cache extent.
  final bool deferOffscreenReverseLayout;

  /// Whether a reverse-growing list defers building its initial child until
  /// the surrounding scroll position finishes its initial jump.
  final bool deferLayout;

  /// Whether a reverse-growing list keeps what is at the top of the viewport in
  /// place now, such as the target of a jump. Read at each layout.
  final ValueGetter<bool>? holdsTop;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      RenderScrollAnchoringSliverList(
        childManager: context as SliverMultiBoxAdaptorElement,
        deferOffscreenReverseLayout: deferOffscreenReverseLayout,
        deferLayout: deferLayout,
        holdsTop: holdsTop,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderSliverList renderObject,
  ) {
    (renderObject as RenderScrollAnchoringSliverList)
      ..deferOffscreenReverseLayout = deferOffscreenReverseLayout
      ..deferLayout = deferLayout
      ..holdsTop = holdsTop
      ..noteChildCount(delegate.estimatedChildCount);
  }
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
  const ScrollAnchoredBox({super.key, this.onPositionMayChange, super.child});

  /// Called after the list lays out its rows and during paint when the box
  /// moves within its own layer. Check its final position after the frame.
  final VoidCallback? onPositionMayChange;

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _RenderScrollAnchoredBox()..onPositionMayChange = onPositionMayChange;

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxyBox renderObject,
  ) {
    (renderObject as _RenderScrollAnchoredBox).onPositionMayChange =
        onPositionMayChange;
  }
}

class _RenderScrollAnchoredBox extends RenderProxyBox {
  VoidCallback? onPositionMayChange;
  Offset? _lastPaintOffset;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (onPositionMayChange != null && offset != _lastPaintOffset) {
      _lastPaintOffset = offset;
      onPositionMayChange!();
    }
    super.paint(context, offset);
  }

  BoxConstraints? _laidOutConstraints;
  Size? _laidOutSize;

  /// The list this box is registered with while attached.
  RenderScrollAnchoringSliverList? _list;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _list = RenderScrollAnchoringSliverList._enclosing(this)?.list;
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
    RenderScrollAnchoringSliverList._report(this, previous);
  }
}

/// The block the list keeps in place, and where it was before a layout.
final class _Anchor {
  const _Anchor({
    required this.box,
    required this.item,
    required this.itemOffset,
    required this.edge,
  });

  final RenderBox box;

  /// The list child that holds [box], or [box] itself.
  final RenderBox item;

  /// The scroll offset of [item].
  final double itemOffset;

  /// The scroll offset of [box]'s leading edge in sliver coordinates.
  final double edge;
}

/// A child to start a layout with, and the offset of its [trailing] or leading
/// edge.
typedef _Start = ({int index, double edge, bool trailing});

/// The render object of a [ScrollAnchoringSliverList].
class RenderScrollAnchoringSliverList extends RenderSliverList {
  /// Creates the render object of a [ScrollAnchoringSliverList].
  RenderScrollAnchoringSliverList({
    required super.childManager,
    bool deferOffscreenReverseLayout = false,
    bool deferLayout = false,
    this.holdsTop,
  }) : _deferOffscreenReverseLayout = deferOffscreenReverseLayout,
       _deferLayout = deferLayout;

  static const double _defaultOffscreenChildExtent = 80;

  /// How many children the list lays out on its way to its start, where it
  /// learns their real offsets, rather than starting anew there.
  static const _childrenNearStart = 20;

  bool _deferOffscreenReverseLayout;

  /// See [ScrollAnchoringSliverList.deferOffscreenReverseLayout].
  bool get deferOffscreenReverseLayout => _deferOffscreenReverseLayout;
  set deferOffscreenReverseLayout(bool value) {
    if (_deferOffscreenReverseLayout == value) return;
    _deferOffscreenReverseLayout = value;
    markNeedsLayout();
  }

  bool _deferLayout;

  /// See [ScrollAnchoringSliverList.deferLayout].
  bool get deferLayout => _deferLayout;
  set deferLayout(bool value) {
    if (_deferLayout == value) return;
    _deferLayout = value;
    markNeedsLayout();
  }

  /// See [ScrollAnchoringSliverList.holdsTop].
  ValueGetter<bool>? holdsTop;

  /// How many children the extent of a deferred layout stands for.
  int? _deferredChildCount;

  /// Has a deferred layout estimated again for [count] children. No child of
  /// it is there to ask for that.
  void noteChildCount(int? count) {
    if (_deferredChildCount != null && count != _deferredChildCount) {
      markNeedsLayout();
    }
  }

  /// The scroll extent of the last layout that had one.
  double? _extent;

  /// The child to start with if the next layout starts anew.
  _Start? _landing;

  /// Whether the next layout starts anew with [_landing] however close it is.
  bool _landsAlways = false;

  /// Where the first child of the list was found to start in the layout in
  /// progress, if that was not at the start of the list.
  double? _startFoundAt;

  /// Whether offsets are counted anew from the start of the list.
  bool _startsOver = false;

  /// Has the next layout count offsets from the first child again.
  ///
  /// For an owner that starts the list at another child and scrolls to it.
  /// Where the children were in the list before says nothing about their
  /// places in this one.
  void startOver() {
    _startsOver = true;
    markNeedsLayout();
  }

  /// The scroll offset of the viewport that has the top of child [index] at
  /// its top, which is an estimate unless the child is laid out.
  ///
  /// If the next layout is far from the children there are, or [always], it
  /// puts the child right there, whatever the children around it measure.
  double landOn(int index, {bool always = false}) {
    // The top of a list that grows up is where its children end.
    final edge = _estimateStart(_isReverse ? index + 1 : index);
    _landing = (index: index, edge: edge, trailing: _isReverse);
    _landsAlways = always;
    markNeedsLayout();
    final offset = constraints.precedingScrollExtent + edge;
    return _isReverse ? -offset : offset;
  }

  /// Has the next layout, if it is far from the children there are, start with
  /// the last child, and keep the end of the list where it is.
  void landOnLast() {
    final count = childManager.estimatedChildCount;
    final extent = _extent;
    if (count == null || count == 0 || extent == null) return;
    _landing = (index: count - 1, edge: extent, trailing: true);
    _landsAlways = false;
    markNeedsLayout();
  }

  /// The children that have been laid out, first and last.
  (RenderBox, RenderBox)? get _laidOut {
    bool isLaidOut(RenderBox child) =>
        child.hasSize && childScrollOffset(child) != null;
    var first = firstChild;
    while (first != null && !isLaidOut(first)) {
      first = childAfter(first);
    }
    if (first == null) return null;
    var last = lastChild!;
    while (!isLaidOut(last)) {
      last = childBefore(last)!;
    }
    return (first, last);
  }

  double _endOf(RenderBox child) =>
      childScrollOffset(child)! + paintExtentOf(child);

  /// Where child [index] starts. Children that are not laid out are taken to
  /// share the room there is for them equally.
  double _estimateStart(int index) {
    final count = childManager.estimatedChildCount ?? 0;
    final extent = _extent ?? count * _defaultOffscreenChildExtent;
    final laidOut = _laidOut;
    if (laidOut == null) return count == 0 ? 0 : extent * index / count;
    final (first, last) = laidOut;
    final firstIndex = indexOf(first);
    final lastIndex = indexOf(last);
    if (index < firstIndex) {
      return childScrollOffset(first)! * index / firstIndex;
    }
    if (index > lastIndex) {
      final end = _endOf(last);
      final following = count - lastIndex - 1;
      if (following <= 0) return end;
      return end +
          math.max(0, extent - end) * (index - lastIndex - 1) / following;
    }
    for (RenderBox? child = first; child != null; child = childAfter(child)) {
      if (indexOf(child) >= index) {
        return childScrollOffset(child) ?? _endOf(last);
      }
    }
    return _endOf(last);
  }

  /// The last child that starts at or before [offset].
  int _estimateIndex(double offset) {
    var low = 0;
    var high = (childManager.estimatedChildCount ?? 1) - 1;
    while (low < high) {
      final middle = (low + high + 1) ~/ 2;
      if (_estimateStart(middle) <= offset) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return low;
  }

  /// The child to start anew with, when what is to be laid out is far from the
  /// children there are.
  _Start? _startElsewhere(
    _Start? landing, {
    required bool wasDeferred,
    required bool startsOver,
  }) {
    final extent = _extent;
    final count = childManager.estimatedChildCount;
    // The first layout of all starts where the list does, as every offset it
    // can be given is counted from there.
    if (extent == null || count == null || count == 0) return null;
    final from = constraints.scrollOffset + constraints.cacheOrigin;
    final to = from + constraints.remainingCacheExtent;
    final laidOut = _laidOut;
    if (startsOver) {
      return laidOut == null || indexOf(laidOut.$1) == 0
          ? null
          : (index: 0, edge: 0, trailing: false);
    }
    if (laidOut == null) {
      if (firstChild != null || from <= _farFrom) return null;
      if (!wasDeferred) {
        // All there were have been removed, and what came after them too.
        final end = constraints.scrollOffset + constraints.remainingPaintExtent;
        return (index: count - 1, edge: end, trailing: true);
      }
    } else {
      final (first, last) = laidOut;
      final distance = math.max(
        childScrollOffset(first)! - to,
        from - _endOf(last),
      );
      if (distance <= _farFrom &&
          !(landing != null && _landsAlways) &&
          (!_isAtStart || indexOf(first) <= _childrenNearStart)) {
        return null;
      }
    }
    if (_isAtStart) return (index: 0, edge: 0, trailing: false);
    if (landing != null && landing.edge >= from && landing.edge <= to) {
      return landing;
    }
    if (constraints.scrollOffset + constraints.remainingPaintExtent >=
        extent - 1) {
      return (index: count - 1, edge: extent, trailing: true);
    }
    final index = _estimateIndex(constraints.scrollOffset);
    return (index: index, edge: _estimateStart(index), trailing: false);
  }

  /// How far from what is to be laid out children are of no use for it.
  double get _farFrom => math.max(1600, 2 * constraints.viewportMainAxisExtent);

  /// Whether the viewport starts at or before the start of the list.
  bool get _isAtStart => constraints.scrollOffset <= precisionErrorTolerance;

  /// Moves the children, or only those after the first one.
  void _moveChildren(double by, {bool butFirst = false}) {
    var child = butFirst ? childAfter(firstChild!) : firstChild;
    while (child != null) {
      final parentData = child.parentData! as SliverMultiBoxAdaptorParentData;
      if (parentData.layoutOffset case final offset?) {
        parentData.layoutOffset = offset + by;
      }
      child = childAfter(child);
    }
  }

  /// The room to keep for the children before the first one there is.
  double get _roomBeforeFirst {
    final first = firstChild!;
    final (from, to) = _laidOut!;
    final mean =
        (_endOf(to) - childScrollOffset(from)!) /
        (indexOf(to) - indexOf(from) + 1);
    return indexOf(first) * mean;
  }

  /// Lets go of the children there are and lays out the one to [start] with,
  /// and those before it that are on screen or close to it.
  ///
  /// Returns whether the offsets had to change, which [geometry] then asks for.
  bool _startAnew(_Start start) {
    childManager
      ..didStartLayout()
      ..setDidUnderflow(false);
    collectGarbage(childCount, 0);
    var index = start.index;
    while (!addInitialChild(index: index)) {
      if (index == 0) return false;
      // There are fewer children than estimated, which is known now.
      index = math.min(index, childManager.childCount) - 1;
      childManager.setDidUnderflow(false);
    }
    final childConstraints = constraints.asBoxConstraints();
    final child = firstChild!..layout(childConstraints, parentUsesSize: true);
    var offset = start.trailing
        ? start.edge - paintExtentOf(child)
        : start.edge;
    void place(RenderBox child) =>
        (child.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset =
            offset;
    place(child);
    final from = constraints.scrollOffset + constraints.cacheOrigin;
    // Close to the start of the list its real offsets are learned right away,
    // unless tall children are on the way, which take long to lay out.
    final to = index <= _childrenNearStart ? from - _farFrom : from;
    while (indexOf(firstChild!) > 0 && offset > to) {
      final before = insertAndLayoutLeadingChild(
        childConstraints,
        parentUsesSize: true,
      );
      if (before == null) break;
      offset -= paintExtentOf(before);
      place(before);
    }
    final double settled;
    if (indexOf(firstChild!) == 0) {
      settled = 0;
    } else if (offset < constraints.viewportMainAxisExtent) {
      settled = math.max(offset, _roomBeforeFirst);
    } else {
      settled = offset;
    }
    final moved = settled - offset;
    if (moved.abs() <= precisionErrorTolerance) return false;
    _moveChildren(moved);
    // The next layout may start from there again.
    if (_extent case final extent?) _extent = extent + moved;
    geometry = SliverGeometry(scrollOffsetCorrection: moved);
    childManager.didFinishLayout();
    return true;
  }

  @override
  RenderBox? insertAndLayoutLeadingChild(
    BoxConstraints childConstraints, {
    bool parentUsesSize = false,
  }) {
    final offset = childScrollOffset(firstChild!);
    final child = super.insertAndLayoutLeadingChild(
      childConstraints,
      parentUsesSize: parentUsesSize,
    );
    if (child == null) _startFoundAt = offset;
    return child;
  }

  /// Keeps what is on screen in place when the layout reached the first child
  /// of the list, or found no room left for the children before those laid out.
  ///
  /// The list itself then moves the scroll offset by less than it moves the
  /// children, or leaves no room for the next one either.
  void _settleStart() {
    final first = firstChild;
    if (first == null) return;
    final correction = geometry?.scrollOffsetCorrection;
    final double moved;
    if (_startFoundAt case final offset?) {
      moved = -offset;
      // Without a correction, the children after it follow it already.
      if (correction != null) _moveChildren(moved, butFirst: true);
    } else if (indexOf(first) == 0) {
      if (correction != null) return;
      moved = -childScrollOffset(first)!;
      if (moved.abs() <= precisionErrorTolerance) return;
      _moveChildren(moved);
    } else {
      if (correction == null) return;
      _moveChildren(correction, butFirst: true);
      final room = _roomBeforeFirst;
      _moveChildren(room);
      moved = correction + room;
    }
    geometry = SliverGeometry(scrollOffsetCorrection: moved);
  }

  /// Attached [ScrollAnchoredBox]es under this list. Without any, a layout
  /// skips picking an anchor.
  final _boxes = <_RenderScrollAnchoredBox>{};
  bool _layingOut = false;

  /// Whether a box that started above the leading edge of the viewport
  /// changed size in this layout.
  bool _resizedAboveEdge = false;

  /// Whether the layout in progress keeps the top of the viewport in place.
  bool _holdingTop = false;

  /// The scroll offset of the edge of the viewport that is kept in place.
  double get _edge =>
      constraints.scrollOffset +
      (_holdingTop ? constraints.remainingPaintExtent : 0);

  /// The anchor of the layout in progress, and how far it moved.
  _Anchor? _anchor;
  double? _anchorShift;

  /// The nearest anchoring list above [box], with the list child that holds
  /// it. A box under a nested scrollable has none: that scrollable may absorb
  /// the change, and its own offset is not this list's to keep.
  static ({RenderScrollAnchoringSliverList list, RenderObject item})?
  _enclosing(RenderObject box) {
    var item = box;
    var node = box.parent;
    while (node != null) {
      if (node is RenderScrollAnchoringSliverList) {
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
  static void _report(RenderBox box, Size previousSize) {
    final enclosing = _enclosing(box);
    if (enclosing == null) return;
    enclosing.list._noteResize(box, enclosing.item, previousSize);
  }

  void _noteResize(RenderBox box, RenderObject item, Size previousSize) {
    if (!_layingOut || _resizedAboveEdge || item is! RenderBox) return;
    if (!item.hasSize) return;
    final itemOffset = childScrollOffset(item);
    final inItem = _offsetWithin(box, item);
    if (itemOffset == null || inItem == null) return;
    if (_holdingTop) {
      // One that reaches above the top grows out of the viewport.
      final top = itemOffset + item.size.height - inItem;
      if (top <= _edge + 0.5) _resizedAboveEdge = true;
      return;
    }
    final leadingEdge = _isReverse
        ? itemOffset + item.size.height - (inItem + previousSize.height)
        : itemOffset + inItem;
    if (leadingEdge < constraints.scrollOffset) {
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

  bool get _isReverse => constraints.growthDirection == GrowthDirection.reverse;

  bool get _anchors =>
      _edge > precisionErrorTolerance &&
      constraints.axisDirection == AxisDirection.down &&
      (constraints.growthDirection == GrowthDirection.forward ||
          constraints.growthDirection == GrowthDirection.reverse);

  @override
  void performLayout() {
    if (_isReverse &&
        firstChild == null &&
        constraints.remainingPaintExtent <= 0.0 &&
        constraints.scrollOffset <= 0.0 &&
        (_deferLayout ||
            (_deferOffscreenReverseLayout &&
                constraints.remainingCacheExtent <= 0.0))) {
      childManager
        ..didStartLayout()
        ..setDidUnderflow(false);
      final count = _deferredChildCount = childManager.estimatedChildCount ?? 0;
      final extent = count * _defaultOffscreenChildExtent;
      geometry = SliverGeometry(scrollExtent: extent, maxPaintExtent: extent);
      _extent = extent;
      childManager.didFinishLayout();
      return;
    }
    final landing = _landing;
    _landing = null;
    final startsOver = _startsOver;
    _startsOver = false;
    final wasDeferred = _deferredChildCount != null;
    _deferredChildCount = null;
    _anchor = null;
    _anchorShift = null;
    _resizedAboveEdge = false;
    _startFoundAt = null;
    final start = _startElsewhere(
      landing,
      wasDeferred: wasDeferred,
      startsOver: startsOver,
    );
    if (start != null && _startAnew(start)) return;
    _startFoundAt = null;
    _holdingTop =
        _isReverse &&
        constraints.remainingPaintExtent > precisionErrorTolerance &&
        (holdsTop?.call() ?? false);
    if (_boxes.isNotEmpty && _anchors) {
      // Reading the sizes of descendants is allowed in a layout callback.
      invokeLayoutCallback<SliverConstraints>((_) => _anchor = _findAnchor());
    }
    _layingOut = true;
    try {
      super.performLayout();
      if (startsOver) {
        while (geometry?.scrollOffsetCorrection != null) {
          super.performLayout();
        }
      } else if (_isAtStart) {
        _correctAtStart();
      } else {
        _settleStart();
      }
      if (geometry case SliverGeometry(
        scrollOffsetCorrection: null,
        :final scrollExtent,
      )) {
        _extent = scrollExtent;
      }
    } finally {
      _layingOut = false;
      _anchor = null;
    }
    // A sibling can move a cached row without repainting its contents.
    // Missing pictures queue one visibility check after the frame.
    if (_boxes.isNotEmpty && geometry?.scrollOffsetCorrection == null) {
      for (final box in _boxes) {
        box.onPositionMayChange?.call();
      }
    }
    final shift = _anchorShift;
    _anchorShift = null;
    // The list asked for its own correction before placing every child.
    if (shift == null || geometry?.scrollOffsetCorrection != null) return;
    if (shift.abs() > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: shift);
    }
  }

  /// Settles the corrections of a layout with none of the list above the edge.
  ///
  /// The list asks for one for each child at its start that it lays out again
  /// and that takes other room than before. The viewport would lay out
  /// everything again for each, and give up after some. On screen, one
  /// correction for all of them keeps the children in place. Off screen it
  /// would move what the reader does see. It would not end either: the
  /// constraints stay the same, so the viewport would not lay the list out
  /// again and would be given the same correction every time.
  void _correctAtStart() {
    var moved = 0.0;
    while (geometry?.scrollOffsetCorrection != null) {
      moved += geometry!.scrollOffsetCorrection!;
      super.performLayout();
    }
    moved -= _startFoundAt ?? 0;
    if (moved.abs() > precisionErrorTolerance &&
        constraints.remainingPaintExtent > precisionErrorTolerance) {
      geometry = SliverGeometry(scrollOffsetCorrection: moved);
    }
  }

  /// Measures the anchor once every child is placed and before the children
  /// outside the cache area are dropped, which a large shrink above the
  /// anchor can do to the anchor itself.
  ///
  /// The children before the cache area stay when such a shrink moved them
  /// there, as the correction that follows moves them back. One made anew
  /// instead would start with the size it has while it loads, and shrink
  /// again, without end.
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
    final shift = _anchorShift ?? 0;
    final comesBack =
        shift < -precisionErrorTolerance &&
        // Those without a place are never of use.
        childScrollOffset(firstChild!) != null &&
        // The list keeps only its last child when none reaches the cache area.
        (trailingGarbage > 0 ||
            _endOf(lastChild!) >=
                constraints.scrollOffset + constraints.cacheOrigin);
    super.collectGarbage(comesBack ? 0 : leadingGarbage, trailingGarbage);
  }

  /// The first block that starts at or past the leading edge of the viewport
  /// along the growth direction, in the layout the list has before this one.
  _Anchor? _findAnchor() {
    final edge = _edge;
    _Anchor? holder;
    for (var item = firstChild; item != null; item = childAfter(item)) {
      final offset = childScrollOffset(item);
      if (offset == null || !item.hasSize) return null;
      if (offset >= edge - precisionErrorTolerance) {
        return _anchorAt(item, item, offset);
      }
      if (offset + paintExtentOf(item) > edge) {
        if (_isReverse) {
          final localEdge = item.size.height - (edge - offset);
          final inner = _blockAtReverse(item, Matrix4.identity(), localEdge);
          if (inner != null && inner.inside) {
            return _anchorAt(
              inner.box,
              item,
              offset + item.size.height - inner.bottom,
            );
          }
          holder ??= inner == null
              ? _anchorAt(item, item, offset)
              : _anchorAt(
                  inner.box,
                  item,
                  offset + item.size.height - inner.bottom,
                );
        } else {
          final inner = _blockAt(item, Matrix4.identity(), edge - offset);
          if (inner != null && inner.below) {
            return _anchorAt(inner.box, item, offset + inner.top);
          }
          holder ??= inner == null
              ? _anchorAt(item, item, offset)
              : _anchorAt(inner.box, item, offset + inner.top);
        }
      }
    }
    // Nothing starts past the edge, as when it falls in the last paragraph
    // of the list: keep the innermost block that holds it, which moves with
    // whatever changes before it.
    if (holder != null || !_holdingTop) return holder;
    // At the end of a list that grows up, nothing is above the viewport.
    final last = lastChild;
    return last == null || childScrollOffset(last) == null
        ? null
        : _anchorAt(last, last, childScrollOffset(last)!);
  }

  _Anchor _anchorAt(RenderBox box, RenderBox item, double edge) => _Anchor(
    box: box,
    item: item,
    itemOffset: childScrollOffset(item)!,
    edge: edge,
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

  /// Reverse-growth mirror of [_blockAt]: the lowest descendant block of [node]
  /// whose bottom, relative to the list child's top, is at or above [localEdge]
  /// (`inside` set), or the innermost block holding [localEdge] (`inside`
  /// unset).
  static ({RenderBox box, double bottom, bool inside})? _blockAtReverse(
    RenderBox node,
    Matrix4 toItem,
    double localEdge, {
    int depth = 0,
  }) {
    if (depth > 64 || node is RenderAbstractViewport) return null;
    final children = <(RenderBox, Matrix4, double, double)>[];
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
      final bottom = top + child.size.height;
      previousBottom = bottom;
      children.add((child, childToItem, top, bottom));
    });
    if (sharesLine) return null;
    for (var index = children.length - 1; index >= 0; index--) {
      final (child, childToItem, _, bottom) = children[index];
      if (bottom <= localEdge + precisionErrorTolerance) {
        return (box: child, bottom: bottom, inside: true);
      }
      final holdsEdge =
          index == 0 ||
          children[index - 1].$4 <= localEdge + precisionErrorTolerance;
      if (holdsEdge) {
        final inner = _blockAtReverse(
          child,
          childToItem,
          localEdge,
          depth: depth + 1,
        );
        if (inner != null && (inner.inside || index == 0)) {
          return inner;
        }
        if (index == 0) {
          return (box: child, bottom: bottom, inside: false);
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
          final edge = _leadingEdgeOf(anchor.box, anchor.item);
          return edge == null ? null : edge - anchor.edge;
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

  /// The scroll offset of [box]'s leading edge in sliver coordinates, when
  /// [item] is still laid out in this list and still holds it.
  double? _leadingEdgeOf(RenderBox box, RenderBox item) {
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
    if (!top.isFinite) return null;
    if (_isReverse) {
      return itemOffset + item.size.height - (top + box.size.height);
    }
    return itemOffset + top;
  }
}
