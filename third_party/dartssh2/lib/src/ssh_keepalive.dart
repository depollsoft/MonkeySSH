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

  bool _isPinging = false;

  bool _stopped = false;

  int _missedCount = 0;

  int? _lastObservedInboundPackets;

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
    if (_stopped || _isPinging) return;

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

    _isPinging = true;
    final packetsBefore = readPackets?.call();
    try {
      final pingFuture = ping();
      final replyTimeout = timeout;
      if (replyTimeout == null) {
        await pingFuture;
      } else {
        try {
          await pingFuture.timeout(replyTimeout);
        } on TimeoutException catch (error, stackTrace) {
          // Consume any late completion/error on the abandoned ping future so
          // it never escapes as an unhandled async error.
          pingFuture.then<void>((_) {}, onError: (Object _, StackTrace __) {});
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
      _isPinging = false;
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}
