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
