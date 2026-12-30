import 'dart:async';
import 'dart:math' show min;

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Whether the user is using the app, looking at it, or neither.
///
/// [interacting] and [watching] must look the same: whatever is on screen
/// stays as live and moves as smoothly for someone who only watches an agent
/// work as for someone typing. The difference is for work whose result cannot
/// be seen before the next touch.
enum UserEngagement {
  /// Touching, typing or scrolling now, or a moment ago.
  interacting,

  /// The app is on screen and nobody is touching it.
  watching,

  /// The app is not on screen.
  away,
}

/// How long terminal output may wait before it is delivered and drawn, so
/// that it arrives in batches. A terminal on screen never waits, touched or
/// not.
///
/// [hidden] is whether something covers the terminal, and [previewed] whether
/// a preview of it is on screen, such as its card on Home. A preview is drawn
/// at most every [terminalPreviewInterval], and needs output no more often.
///
/// Nothing that a program or the user waits for is ever held back: showing the
/// terminal or typing ends the wait, and MonkeyMux releases terminal queries
/// at once.
Duration terminalOutputPace(
  UserEngagement engagement, {
  required bool hidden,
  required bool previewed,
}) {
  // Bounded so that a long absence is not replayed in one go.
  if (engagement == UserEngagement.away) return const Duration(minutes: 2);
  if (!hidden) return Duration.zero;
  return previewed ? terminalPreviewInterval : const Duration(seconds: 1);
}

/// How often a preview of a busy terminal is drawn.
const terminalPreviewInterval = Duration(milliseconds: 150);

/// How long updates that only add to a chat's transcript may wait at
/// [engagement]. Replies, permission requests and the end of a turn never
/// wait, so alerts stay prompt while the app is in the background.
Duration chatOutputPace(UserEngagement engagement) =>
    engagement == UserEngagement.away
    ? const Duration(seconds: 10)
    : Duration.zero;

/// How long they may wait while the app is away and the agent works on a
/// prompt.
///
/// Only the prompt's end matters then, and MonkeyMux sends that at once. An
/// agent that works by itself reports no end: a pause in its output means that
/// it finished, so that output keeps to [chatOutputPace].
const chatPromptOutputPace = Duration(minutes: 2);

/// Tracks [UserEngagement] for the whole app.
///
/// Work that nobody can see follows [level], so that it does not keep the
/// phone's radio and CPU awake.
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
      // Leaving the app begins with inactive, and so do system sheets and
      // split view. What the user takes along, such as the clipboard, catches
      // up then.
      case AppLifecycleState.resumed || AppLifecycleState.inactive:
        _beginInteraction();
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
    _timer = null;
    _level.value = UserEngagement.watching;
  }
}

/// How long until the next moment that every timer with this [interval]
/// shares, for a timer that last ticked [sinceLast] ago. It is never longer
/// than until the interval after that tick ends.
///
/// A phone's radio stays powered for seconds after each exchange. Polls that
/// go out together wake it once instead of one after the other.
Duration untilSharedTick(
  Duration interval, {
  Duration sinceLast = Duration.zero,
}) {
  final period = interval.inMilliseconds;
  var wait = period - clock.now().millisecondsSinceEpoch % period;
  // The timer may just have fired for this moment, a little early.
  if (wait * 100 < period) wait += period;
  return Duration(milliseconds: min(wait, period - sinceLast.inMilliseconds));
}

/// A repeating timer for work that is only needed while the app is on screen.
/// Unless given an [away] interval, it stops while the app is not.
///
/// It ticks every [interval], touched or not, so what the user sees is always
/// as current as while they interact. Only work whose result cannot be seen
/// before the next touch may set a longer [untouched] interval.
///
/// The touch or return that shortens the interval ticks at once when the
/// shorter one has already passed. While nobody interacts, ticks fall on
/// [untilSharedTick], together with those of other timers.
class EngagementTimer {
  /// Starts a timer that calls [onTick] at the interval for the current level.
  EngagementTimer({
    required this.interval,
    required this.onTick,
    Duration? untouched,
    this.away,
  }) : untouched = untouched ?? interval {
    _level.addListener(_apply);
    _start();
  }

  /// The interval while the user interacts.
  final Duration interval;

  /// The interval while nobody touches the app.
  final Duration untouched;

  /// The interval while the app is off screen, or null to stop then.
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

  Duration? get _current => switch (_level.value) {
    UserEngagement.interacting => interval,
    UserEngagement.watching => untouched,
    UserEngagement.away => away,
  };

  void _start({Duration sinceLast = Duration.zero}) {
    final current = _current;
    _timer?.cancel();
    if (current == null) {
      _timer = null;
    } else if (_level.value != UserEngagement.interacting) {
      _timer = Timer(
        untilSharedTick(current, sinceLast: sinceLast),
        _tickAndRestart,
      );
    } else if (sinceLast > Duration.zero) {
      _timer = Timer(current - sinceLast, _tickAndRestart);
    } else {
      _timer = Timer.periodic(current, (_) {
        _lastTick = clock.now();
        onTick();
      });
    }
  }

  void _apply() {
    final current = _current;
    // Negative when the clock was set back.
    final sinceLast = clock.now().difference(_lastTick).abs();
    if (current != null && sinceLast >= current) {
      _tickAndRestart();
    } else {
      _start(sinceLast: sinceLast);
    }
  }

  void _tickAndRestart() {
    _lastTick = clock.now();
    _start();
    onTick();
  }
}
