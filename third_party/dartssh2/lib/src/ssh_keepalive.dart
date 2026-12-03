import 'dart:async';

/// A wrapper around [Timer] that calls [ping] every [interval] while the
/// connection is silent, and can be started or stopped idempotently.
///
/// When [timeout] is set, each keepalive probe must either complete or see
/// inbound transport activity within [timeout]. Reaching [maxMissed]
/// consecutive timed-out probes invokes [onTimeout] and stops the timer.
class SSHKeepAlive {
  Timer? _timer;

  final Duration interval;

  final Duration? timeout;

  final int maxMissed;

  final Future Function() ping;

  /// Optional monotonic counter of authenticated inbound transport packets.
  /// Any increment since the previous check proves the peer is alive without
  /// needing to send (or fail) a keepalive probe.
  final int Function()? readInboundPacketCount;

  final void Function(Object error, StackTrace stackTrace)? onTimeout;

  bool _isChecking = false;

  bool _stopped = false;

  int _missedCount = 0;

  int? _lastObservedInboundPackets;

  Future<dynamic>? _inFlightPing;

  SSHKeepAlive({
    required this.ping,
    this.interval = const Duration(seconds: 10),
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
    _timer = Timer.periodic(interval, (_) => _tick());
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
