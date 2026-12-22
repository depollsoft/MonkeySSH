import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/services/user_engagement.dart';

/// The beat that all blinking cursors share, so that any number of them cost
/// one frame per blink, and none at all while the app is off screen.
class AmbientClock {
  AmbientClock._();

  /// The process-wide clock.
  static final instance = AmbientClock._();

  /// The time between beats.
  static const beat = Duration(milliseconds: 530);

  final _listeners = ObserverList<VoidCallback>();
  Timer? _timer;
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
    final runs =
        _listeners.isNotEmpty &&
        UserEngagementMonitor.instance.level.value != UserEngagement.away;
    if (runs == (_timer != null)) return;
    _timer?.cancel();
    _timer = runs ? Timer.periodic(beat, (_) => _tick()) : null;
  }

  void _tick() {
    _beats++;
    for (final listener in _listeners.toList(growable: false)) {
      if (_listeners.contains(listener)) listener();
    }
  }
}
