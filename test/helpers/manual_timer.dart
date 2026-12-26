import 'dart:async';

/// A timer that runs only when the test fires it.
final class ManualTimer implements Timer {
  /// Creates a pending timer that was asked to wait for [delay].
  ManualTimer(this.delay, this.callback);

  /// The delay the code under test asked for.
  final Duration delay;

  /// Runs once, on [fire].
  final void Function() callback;

  var _active = true;

  /// Runs [callback] unless the timer has fired or was cancelled.
  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}
