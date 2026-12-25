import 'dart:math' as math;

/// Spaces out everything that takes in agent output as background work.
///
/// Each such pump works in short turns on the UI isolate with a pause after
/// each. That leaves the UI most of every frame while one or two of them run,
/// but not while several chats attach at once, so then each pauses longer:
/// together they take no more time than two alone would.
abstract final class BackgroundIngestPace {
  static var _running = 0;

  /// How many pumps are taking in background output now.
  static int get running => _running;

  /// How many times longer than alone each pump pauses now.
  static int get stretch => math.max(1, (_running + 1) ~/ 2);

  /// The pause after a turn, given the [alone] pause of a single pump.
  static Duration pause(Duration alone) => alone * stretch;

  /// Counts a pump until the returned function is called.
  static void Function() enter() {
    _running += 1;
    var left = false;
    return () {
      if (left) return;
      left = true;
      _running -= 1;
    };
  }
}
