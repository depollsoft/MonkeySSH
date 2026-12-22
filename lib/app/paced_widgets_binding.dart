import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../domain/services/user_engagement.dart';

/// Decides how soon the next frame may be drawn.
///
/// While the user touches the app every frame is drawn as soon as the display
/// can show it. Otherwise that holds for the first [burst] of a run of frames,
/// so transitions stay smooth. What is still moving after that is a spinner or
/// the like, which would keep the CPU, the GPU and the display at up to 120
/// frames a second for as long as it is on screen.
@visibleForTesting
class FramePacer {
  /// How long a run of frames may go at full rate.
  static const burst = Duration(milliseconds: 1500);

  /// A request this long after the last frame starts a new run.
  static const _pause = Duration(milliseconds: 100);

  // A little under the intended time, because the frame then still waits for
  // the display: about 30 and 10 frames a second.
  static const _watchingInterval = Duration(milliseconds: 28);
  static const _idleInterval = Duration(milliseconds: 95);

  /// When the latest frame was requested from the engine.
  Duration? lastFrame;

  Duration _runStart = Duration.zero;

  /// How long a frame requested at [now] has to wait at [engagement].
  Duration waitFor(Duration now, UserEngagement engagement) {
    final last = lastFrame;
    if (last == null || now - last > _pause) {
      _runStart = now;
      return Duration.zero;
    }
    final interval = switch (engagement) {
      UserEngagement.interacting => Duration.zero,
      UserEngagement.watching => _watchingInterval,
      UserEngagement.idle || UserEngagement.away => _idleInterval,
    };
    if (interval == Duration.zero) {
      // A run that outlasts the touch gets a full burst from its end.
      _runStart = now;
      return Duration.zero;
    }
    if (now - _runStart < burst) return Duration.zero;
    final wait = last + interval - now;
    return wait.isNegative ? Duration.zero : wait;
  }
}

/// The app's binding: draws endless animations at a lower rate while nobody
/// touches the app ([FramePacer]).
class PacedWidgetsBinding extends WidgetsFlutterBinding {
  PacedWidgetsBinding._() {
    UserEngagementMonitor.instance.level.addListener(_onEngagementChanged);
  }

  /// Creates the binding, unless a test already created its own. Call it
  /// first thing in `main`.
  static void ensureInitialized() {
    if (BindingBase.debugBindingType() == null) PacedWidgetsBinding._();
  }

  final _pacer = FramePacer();
  final _elapsed = Stopwatch()..start();
  Timer? _waiting;

  @override
  void scheduleFrame() {
    if (hasScheduledFrame || _waiting != null) return;
    final now = _elapsed.elapsed;
    final wait = _pacer.waitFor(
      now,
      UserEngagementMonitor.instance.level.value,
    );
    if (wait > Duration.zero && framesEnabled) {
      _waiting = Timer(wait, _requestFrame);
      return;
    }
    _requestFrame();
  }

  void _requestFrame() {
    _waiting?.cancel();
    _waiting = null;
    super.scheduleFrame();
    if (hasScheduledFrame) _pacer.lastFrame = _elapsed.elapsed;
  }

  // The first touch must not wait for the frame after next.
  void _onEngagementChanged() {
    if (_waiting != null) _requestFrame();
  }
}
