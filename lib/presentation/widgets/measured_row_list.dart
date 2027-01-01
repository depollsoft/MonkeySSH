import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Rows that follow each other in a [MeasuredRowList]. Each is as tall as
/// [prototype], or as tall as it likes when that is null.
typedef RowRun = ({int count, Widget? prototype});

/// Where a row of a [MeasuredRowList] starts and how tall it is. A guess, not
/// [exact], for a row without a prototype that isn't built.
typedef RowPlace = ({double top, double height, bool exact});

/// A scrolling list that measures one row of each kind instead of every row.
///
/// Without a known height, a jump down a list has to build and lay out all the
/// rows it passes. With one, only those on screen are built, and
/// [MeasuredRowListState.placeOf] says where any row is.
class MeasuredRowList extends StatefulWidget {
  /// Creates a [MeasuredRowList].
  const MeasuredRowList({
    required this.controller,
    required this.runs,
    required this.itemBuilder,
    this.onUserScroll,
    this.bottomPadding = 0,
    this.keyboardDismissBehavior,
    super.key,
  });

  /// Scrolls the list.
  final ScrollController controller;

  /// The kinds of rows, in order. Their number must stay the same; a kind
  /// without rows has a count of zero.
  final List<RowRun> runs;

  /// Builds the row at an index that counts through all [runs].
  final IndexedWidgetBuilder itemBuilder;

  /// Called when the user, not the app, starts to scroll or turns around.
  final VoidCallback? onUserScroll;

  /// Space below the last row.
  final double bottomPadding;

  /// How scrolling hides the keyboard.
  final ScrollViewKeyboardDismissBehavior? keyboardDismissBehavior;

  @override
  State<MeasuredRowList> createState() => MeasuredRowListState();
}

/// Finds the rows of a [MeasuredRowList].
class MeasuredRowListState extends State<MeasuredRowList> {
  late final _slivers = [for (final _ in widget.runs) GlobalKey()];

  /// Where row [index] is, or null before the first layout.
  RowPlace? placeOf(int index) {
    var top = 0.0;
    var exact = true;
    var row = index;
    for (final (i, run) in widget.runs.indexed) {
      final sliver = _slivers[i].currentContext?.findRenderObject();
      if (sliver is! RenderSliver || sliver.geometry == null) return null;
      if (row >= run.count) {
        row -= run.count;
        top += sliver.geometry!.scrollExtent;
        if (sliver is RenderSliverMultiBoxAdaptor && run.count > 0) {
          // Its extent is a guess until its last row is built.
          final last = sliver.lastChild;
          exact &= last != null && sliver.indexOf(last) == run.count - 1;
        }
        continue;
      }
      if (sliver is _RenderSteadyRows) {
        final height = sliver.rowHeight;
        if (height == null) return null;
        return (top: top + row * height, height: height, exact: exact);
      }
      final place = _placeIn(sliver as RenderSliverMultiBoxAdaptor, run, row);
      return (
        top: top + place.top,
        height: place.height,
        exact: exact && place.exact,
      );
    }
    return null;
  }

  RowPlace _placeIn(RenderSliverMultiBoxAdaptor rows, RowRun run, int row) {
    // Count from the nearest row that is built, at the average height.
    final height = rows.geometry!.scrollExtent / run.count;
    var nearest = 0;
    var start = 0.0;
    for (
      var child = rows.firstChild;
      child != null;
      child = rows.childAfter(child)
    ) {
      nearest = rows.indexOf(child);
      start = rows.childScrollOffset(child)!;
      if (nearest == row) {
        return (top: start, height: child.size.height, exact: true);
      }
      if (nearest > row) break;
    }
    return (
      top: start + (row - nearest) * height,
      height: height,
      exact: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final slivers = <Widget>[];
    var count = 0;
    for (final (i, run) in widget.runs.indexed) {
      final first = count;
      final rows = SliverChildBuilderDelegate(
        (context, row) => widget.itemBuilder(context, first + row),
        childCount: run.count,
        semanticIndexOffset: first,
      );
      slivers.add(switch (run.prototype) {
        null => SliverList(key: _slivers[i], delegate: rows),
        final prototype => _SteadyRows(
          key: _slivers[i],
          count: run.count,
          child: SliverPrototypeExtentList(
            delegate: rows,
            // Nobody sees the prototype, so its buttons must not take focus.
            prototypeItem: ExcludeFocus(child: prototype),
          ),
        ),
      });
      count += run.count;
    }
    return NotificationListener<UserScrollNotification>(
      onNotification: (scroll) {
        if (scroll.direction != ScrollDirection.idle) {
          widget.onUserScroll?.call();
        }
        return false;
      },
      child: CustomScrollView(
        controller: widget.controller,
        keyboardDismissBehavior: widget.keyboardDismissBehavior,
        semanticChildCount: count,
        // A screen reader is told the first row on screen in this order.
        paintOrder: SliverPaintOrder.lastIsTop,
        slivers: [
          ...slivers,
          SliverPadding(padding: EdgeInsets.only(bottom: widget.bottomPadding)),
        ],
      ),
    );
  }
}

/// Keeps the row at the top of the screen where it is when all rows change
/// height, as they do when files are being selected or text grows.
class _SteadyRows extends SingleChildRenderObjectWidget {
  const _SteadyRows({
    required this.count,
    required SliverPrototypeExtentList super.child,
    super.key,
  });

  final int count;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSteadyRows(count);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderSteadyRows renderObject,
  ) => renderObject.count = count;
}

class _RenderSteadyRows extends RenderProxySliver {
  _RenderSteadyRows(this._count);

  int get count => _count;
  int _count;
  set count(int value) {
    if (value == _count) return;
    _count = value;
    // The list itself only notices new rows once it scrolls.
    child?.markNeedsLayout();
  }

  /// The height of every row, or null when there are none.
  double? rowHeight;

  @override
  void performLayout() {
    super.performLayout();
    if (geometry!.scrollOffsetCorrection != null) return;
    final before = rowHeight;
    if (_count == 0) {
      rowHeight = null;
      return;
    }
    final now = rowHeight = geometry!.scrollExtent / _count;
    if (before == null || (now - before).abs() < 0.01) return;
    // This many rows are above the top of the screen, the last one in part.
    final above = math.min(constraints.scrollOffset / before, _count);
    if (above == 0) return;
    // The viewport moves by this much and lays out again in the same frame.
    geometry = SliverGeometry(scrollOffsetCorrection: above * (now - before));
  }
}
