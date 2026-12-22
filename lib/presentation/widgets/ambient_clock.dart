import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/services/user_engagement.dart';

/// The one slow beat behind everything that moves on its own: blinking
/// cursors, indeterminate progress and running-time labels.
///
/// Sharing the beat means any number of these cost one frame per beat, and
/// none at all while the app is off screen. A repeating animation would
/// instead draw at the display's full refresh rate, up to 120 frames a second,
/// for as long as an agent works.
class AmbientClock {
  AmbientClock._();

  /// The process-wide clock.
  static final instance = AmbientClock._();

  /// The time between beats, that of a terminal cursor's blink.
  static const beat = Duration(milliseconds: 530);

  /// The time between beats once the app has been left alone for a while.
  static const restingBeat = Duration(milliseconds: 1590);

  final _listeners = ObserverList<VoidCallback>();
  Timer? _timer;
  Duration? _interval;
  int _beats = 0;

  /// Beats since the clock last started.
  int get beats => _beats;

  /// Calls [listener] on every beat until it is removed.
  void addListener(VoidCallback listener) {
    if (_listeners.isEmpty) {
      _beats = 0;
      UserEngagementMonitor.instance.level.addListener(_sync);
    }
    _listeners.add(listener);
    _sync();
  }

  /// Stops calling [listener]. The clock stops with its last listener.
  void removeListener(VoidCallback listener) {
    if (!_listeners.remove(listener) || _listeners.isNotEmpty) return;
    UserEngagementMonitor.instance.level.removeListener(_sync);
    _sync();
  }

  void _sync() {
    final interval = _listeners.isEmpty
        ? null
        : switch (UserEngagementMonitor.instance.level.value) {
            UserEngagement.interacting || UserEngagement.watching => beat,
            UserEngagement.idle => restingBeat,
            UserEngagement.away => null,
          };
    if (interval == _interval) return;
    _interval = interval;
    _timer?.cancel();
    _timer = interval == null ? null : Timer.periodic(interval, (_) => _tick());
  }

  void _tick() {
    _beats++;
    for (final listener in _listeners.toList(growable: false)) {
      if (_listeners.contains(listener)) listener();
    }
  }
}
