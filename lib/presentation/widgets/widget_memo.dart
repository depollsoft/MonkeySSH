import 'package:flutter/widgets.dart';

/// Returns the widget it built last time for as long as its inputs are equal.
///
/// Flutter skips the subtree of a widget that is the same instance as before.
/// Use this where a parent rebuilds many times a second for something else,
/// such as a reply that streams in next to the composer.
class WidgetMemo {
  Object? _inputs;
  Widget? _widget;

  /// Returns [build]'s widget. [inputs], usually a record, must cover all that
  /// [build] reads except what the subtree itself listens to.
  Widget call(Object inputs, Widget Function() build) {
    if (_widget case final widget? when _inputs == inputs) return widget;
    _inputs = inputs;
    return _widget = build();
  }
}

/// Keeps the row a [State] built for as long as all that the row shows stays
/// equal, so a list that rebuilds for one row leaves the others alone.
///
/// The parent still hands over a new widget each time. Callbacks read from
/// [widget] when they are called are therefore never out of date.
mixin MemoizedRow<T extends StatefulWidget> on State<T> {
  WidgetMemo _memo = WidgetMemo();

  // A theme, text size or language that the row reads has changed.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _memo = WidgetMemo();
  }

  @override
  void reassemble() {
    super.reassemble();
    _memo = WidgetMemo();
  }

  /// Returns the row that [build] made for the last equal [view].
  ///
  /// Make [build] a static method that is given [view], so that it cannot show
  /// anything that [view] leaves out.
  @protected
  Widget memoizedRow(Object view, Widget Function() build) =>
      _memo(view, build);
}
