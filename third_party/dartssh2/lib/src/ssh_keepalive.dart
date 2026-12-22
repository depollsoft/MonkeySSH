import 'dart:async';

import 'package:meta/meta.dart';

/// A wrapper around [Timer] that calls [ping] every [interval] while the
/// connection is silent, and can be started or stopped idempotently.
///
/// Every probe wakes a phone's radio, so [interval] can be long, and longer
/// still while nobody would notice a lost connection ([currentInterval]):
/// after an unanswered probe the next ones follow every [retryInterval], and
/// [checkNow] probes at once when it matters that the connection works. From
/// [sharedTickInterval] on, probes fall on multiples of the interval on the
/// wall clock, so those of several connections wake the radio once.
///
/// When [timeout] is set, each keepalive probe must either complete or see
/// inbound transport activity within [timeout]. Reaching [maxMissed]
/// consecutive timed-out probes invokes [onTimeout] and stops the timer.
class SSHKeepAlive {
  /// The shortest interval whose probes go out together with those of other
  /// connections.
  static const sharedTickInterval = Duration(seconds: 30);

  Timer? _timer;

  final Duration interval;

  /// The interval to use now, read before each probe is scheduled. Defaults to
  /// [interval].
  final Duration Function()? currentInterval;

  /// The interval after a missed probe. Defaults to [interval].
  final Duration? retryInterval;

  final Duration? timeout;

  final int maxMissed;

  final Future Function() ping;

  /// Optional monotonic counter of authenticated inbound transport packets.
  /// Any increment since the previous check proves the peer is alive without
  /// needing to send (or fail) a keepalive probe.
  final int Function()? readInboundPacketCount;

  final void Function(Object error, StackTrace stackTrace)? onTimeout;

  /// The wall clock that shared ticks follow.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  bool _isChecking = false;

  /// The check in progress, if any.
  Future<void>? _check;

  bool _stopped = false;

  int _missedCount = 0;

  int? _lastObservedInboundPackets;

  Future<dynamic>? _inFlightPing;

  SSHKeepAlive({
    required this.ping,
    this.interval = const Duration(seconds: 10),
    this.currentInterval,
    this.retryInterval,
    this.timeout,
    this.maxMissed = 3,
    this.readInboundPacketCount,
    this.onTimeout,
  }) : assert(maxMissed > 0, 'maxMissed must be positive');

  void start() {
    if (_timer != null) return;
    _stopped = false;
    _missedCount = 0;
    _lastObservedInboundPackets = readInboundPacketCount?.call();
    _schedule(_untilNextProbe());
  }

  /// At most a tenth more than the interval when it is shared.
  Duration _untilNextProbe() {
    final interval = currentInterval?.call() ?? this.interval;
    if (interval < sharedTickInterval) return interval;
    final period = interval.inMilliseconds;
    final wait = period - now().millisecondsSinceEpoch % period;
    return Duration(milliseconds: wait * 10 < period ? wait + period : wait);
  }

  /// Checks the connection now instead of waiting for the next interval.
  /// Completes when the probe was answered or timed out.
  ///
  /// Only sends a probe when nothing arrived since the last check, unless
  /// [thorough]. A thorough check always sends one, because a router may drop
  /// a connection that was silent for minutes, and repeats it at once until it
  /// is answered or the connection is given up. It is for a phone that sleeps
  /// again afterwards, which stops the timers here as well.
  Future<void> checkNow({bool thorough = false}) async {
    if (thorough) _lastObservedInboundPackets = readInboundPacketCount?.call();
    for (var probe = 0; probe < (thorough ? maxMissed : 1); probe++) {
      if (_timer == null || _stopped) return;
      await _run();
      if (_missedCount == 0) return;
    }
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = Timer(delay, _run);
  }

  Future<void> _run() =>
      _check ??= _checkAndReschedule().whenComplete(() => _check = null);

  Future<void> _checkAndReschedule() async {
    if (_stopped) return;
    await _tick();
    if (_stopped) return;
    _schedule(
      _missedCount > 0 ? retryInterval ?? interval : _untilNextProbe(),
    );
  }

  Future<void> _tick() async {
    if (_stopped || _isChecking) return;

    final readPackets = readInboundPacketCount;
    if (readPackets != null) {
      final currentPackets = readPackets();
      if (_lastObservedInboundPackets != null &&
          currentPackets != _lastObservedInboundPackets) {
        _lastObservedInboundPackets = currentPackets;
        _missedCount = 0;
        return;
      }
      _lastObservedInboundPackets = currentPackets;
    }

    _isChecking = true;
    final packetsBefore = readPackets?.call();
    try {
      var pingFuture = _inFlightPing;
      if (pingFuture == null) {
        final started = Future<dynamic>.sync(ping);
        _inFlightPing = started;
        // Keep at most one underlying probe outstanding until it actually
        // settles, and consume late errors so a timed-out probe never escapes
        // as an unhandled async exception.
        started.then<void>(
          (_) {
            if (identical(_inFlightPing, started)) {
              _inFlightPing = null;
            }
          },
          onError: (Object _, StackTrace __) {
            if (identical(_inFlightPing, started)) {
              _inFlightPing = null;
            }
          },
        );
        pingFuture = started;
      }

      final replyTimeout = timeout;
      if (replyTimeout == null) {
        await pingFuture;
      } else {
        try {
          await pingFuture.timeout(replyTimeout);
        } on TimeoutException catch (error, stackTrace) {
          if (_stopped) return;
          if (readPackets != null) {
            final currentPackets = readPackets();
            if (packetsBefore != null && currentPackets != packetsBefore) {
              _lastObservedInboundPackets = currentPackets;
              _missedCount = 0;
              return;
            }
          }
          _missedCount += 1;
          if (_missedCount >= maxMissed) {
            stop();
            onTimeout?.call(error, stackTrace);
          }
          return;
        }
      }
      _missedCount = 0;
      if (readPackets != null) {
        _lastObservedInboundPackets = readPackets();
      }
    } catch (_) {
      // Ignore errors, the client transport will handle disconnection.
    } finally {
      _isChecking = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}
