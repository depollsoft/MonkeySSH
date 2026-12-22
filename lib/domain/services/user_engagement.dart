import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// How closely the user is following the app, from which the app decides how
/// often work that nobody asked for may run.
enum UserEngagement {
  /// Touching, typing or scrolling now: everything runs live.
  interacting,

  /// Looking at the app without touching it, such as reading along while an
  /// agent works.
  watching,

  /// The app is on screen but has not been touched for a while.
  idle,

  /// The app is not on screen.
  away,
}

/// How long terminal output may wait at [engagement] before it is delivered
/// and drawn, so that it arrives in batches.
///
/// [hidden] is whether the terminal itself is out of sight, for example behind
/// Home. Nothing that a program or the user waits for is ever held back: the
/// first input ends the wait, and MonkeyMux releases terminal queries at once.
Duration terminalOutputPace(UserEngagement engagement, {bool hidden = false}) =>
    switch (engagement) {
      UserEngagement.interacting =>
        hidden ? const Duration(milliseconds: 300) : Duration.zero,
      UserEngagement.watching =>
        hidden ? const Duration(seconds: 1) : const Duration(milliseconds: 200),
      UserEngagement.idle =>
        hidden ? const Duration(seconds: 3) : const Duration(seconds: 1),
      // Bounded so that a long absence is not replayed in one go.
      UserEngagement.away => const Duration(minutes: 2),
    };

/// How long updates that only add to a chat's transcript may wait at
/// [engagement]. Replies, permission requests and the end of a turn never
/// wait, so alerts stay prompt while the app is in the background.
Duration chatOutputPace(UserEngagement engagement) => switch (engagement) {
  UserEngagement.interacting => Duration.zero,
  UserEngagement.watching => const Duration(milliseconds: 200),
  UserEngagement.idle => const Duration(seconds: 1),
  UserEngagement.away => const Duration(seconds: 10),
};

/// Tracks [UserEngagement] for the whole app.
///
/// Output, animations and polling follow [level] so that a phone lying on a
/// desk with an agent working on it wakes its radio, CPU and display a few
/// times a minute instead of thousands. The first touch or key brings back
/// live updates at once.
///
/// The level stays at [UserEngagement.interacting] until [start] is called, so
/// code that never starts it, such as most tests, always runs live.
class UserEngagementMonitor with WidgetsBindingObserver {
  UserEngagementMonitor._();

  /// The process-wide monitor.
  static final instance = UserEngagementMonitor._();

  /// How long after the last interaction the user still counts as
  /// interacting. The end is noticed up to one more window later.
  static const interactionWindow = Duration(seconds: 3);

  /// How long the user counts as watching before the app settles into
  /// [UserEngagement.idle].
  static const watchingWindow = Duration(minutes: 1);

  final _level = ValueNotifier(UserEngagement.interacting);

  /// The current level.
  ValueNotifier<UserEngagement> get level => _level;

  bool _started = false;
  bool _interacted = false;
  Timer? _timer;

  /// Starts following input and the app's lifecycle.
  void start() {
    if (_started) return;
    _started = true;
    final binding = WidgetsBinding.instance..addObserver(this);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    HardwareKeyboard.instance.addHandler(_onKey);
    _apply(binding.lifecycleState ?? AppLifecycleState.resumed);
  }

  /// Stops following input and returns to [UserEngagement.interacting].
  void stop() {
    if (!_started) return;
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
    HardwareKeyboard.instance.removeHandler(_onKey);
    _timer?.cancel();
    _timer = null;
    _level.value = UserEngagement.interacting;
  }

  /// Notes that the user did something the monitor cannot see for itself,
  /// such as typing on the system keyboard.
  void recordInteraction() {
    if (!_started || _level.value == UserEngagement.away) return;
    _interacted = true;
    if (_level.value != UserEngagement.interacting) _beginInteraction();
  }

  void _onPointer(PointerEvent event) => recordInteraction();

  bool _onKey(KeyEvent event) {
    recordInteraction();
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _apply(state);

  void _apply(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _beginInteraction();
      case AppLifecycleState.inactive:
        // Still on screen under a system sheet or in split view.
        if (_level.value == UserEngagement.away) _beginInteraction();
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        _timer?.cancel();
        _timer = null;
        _level.value = UserEngagement.away;
    }
  }

  void _beginInteraction() {
    _interacted = false;
    _timer?.cancel();
    _timer = Timer(interactionWindow, _onInteractionWindowEnded);
    _level.value = UserEngagement.interacting;
  }

  // One timer per window rather than one per event: a scroll sends an event
  // every frame.
  void _onInteractionWindowEnded() {
    if (_interacted) {
      _beginInteraction();
      return;
    }
    _timer = Timer(watchingWindow, () {
      _timer = null;
      _level.value = UserEngagement.idle;
    });
    _level.value = UserEngagement.watching;
  }
}

/// How long until the next moment that every timer with this [interval]
/// shares. The tick that follows one [sinceLast] ago comes after between a
/// quarter more and three quarters less than the interval.
///
/// A phone's radio stays powered for seconds after each exchange. Polls that
/// go out together wake it once instead of one after the other.
Duration untilSharedTick(
  Duration interval, {
  Duration sinceLast = Duration.zero,
}) {
  final period = interval.inMilliseconds;
  final wait = period - clock.now().millisecondsSinceEpoch % period;
  final gap = wait + sinceLast.inMilliseconds;
  return Duration(milliseconds: gap * 4 < period ? wait + period : wait);
}

/// A repeating timer that slows down as the user turns away and, unless given
/// an [away] interval, stops while the app is off screen.
///
/// Becoming more engaged ticks at once when the shorter interval has already
/// passed, so what the user comes back to is current. While nobody interacts,
/// ticks fall on [untilSharedTick], together with those of other timers.
class EngagementTimer {
  /// Starts a timer that calls [onTick] at the interval for the current level.
  EngagementTimer({
    required this.interacting,
    required this.watching,
    required this.idle,
    required this.onTick,
    this.away,
  }) {
    _level.addListener(_apply);
    _start();
  }

  /// The interval while the user interacts.
  final Duration interacting;

  /// The interval while the user watches.
  final Duration watching;

  /// The interval once the app was left alone.
  final Duration idle;

  /// The interval while the app is off screen. Null stops the timer then, for
  /// polling whose result only matters on screen.
  final Duration? away;

  /// Called on each tick.
  final VoidCallback onTick;

  static final _level = UserEngagementMonitor.instance.level;

  Timer? _timer;
  DateTime _lastTick = clock.now();

  /// Stops the timer for good.
  void cancel() {
    _level.removeListener(_apply);
    _timer?.cancel();
    _timer = null;
  }

  Duration? get _interval => switch (_level.value) {
    UserEngagement.interacting => interacting,
    UserEngagement.watching => watching,
    UserEngagement.idle => idle,
    UserEngagement.away => away,
  };

  void _start() {
    final interval = _interval;
    _timer?.cancel();
    if (interval == null) {
      _timer = null;
    } else if (_level.value == UserEngagement.interacting) {
      _timer = Timer.periodic(interval, (_) {
        _lastTick = clock.now();
        onTick();
      });
    } else {
      final sinceLast = clock.now().difference(_lastTick);
      _timer = Timer(
        untilSharedTick(
          interval,
          sinceLast: sinceLast.isNegative ? Duration.zero : sinceLast,
        ),
        _tickAndRestart,
      );
    }
  }

  void _apply() {
    final interval = _interval;
    if (interval != null &&
        clock.now().difference(_lastTick).abs() >= interval) {
      _tickAndRestart();
    } else {
      _start();
    }
  }

  void _tickAndRestart() {
    _lastTick = clock.now();
    _start();
    onTick();
  }
}
