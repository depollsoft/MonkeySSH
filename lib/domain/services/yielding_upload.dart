import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

/// Feeds an upload to SFTP in small pieces, so that it stays behind whatever
/// else uses the same SSH connection.
///
/// Everything on one SSH connection shares one queue. An ordinary upload keeps
/// up to 2 MiB in it, and on a slow link a typed key then waits seconds for its
/// turn. This one starts with a single piece in flight, adds more while replies
/// stay prompt, and falls back as soon as they take [maxDelay] longer than a
/// piece that did not have to queue.
class YieldingUpload {
  /// Prepares [bytes] for upload. [elapsed] is the clock, replaced in tests.
  YieldingUpload(this._bytes, {Duration Function()? elapsed})
    : _elapsed = elapsed ?? _stopwatch();

  /// Size of one piece. At 1 Mbit/s it takes about 60 ms.
  static const pieceBytes = 16 * 1024;

  /// Most bytes in flight, reached only on links that stay prompt.
  static const maxWindowBytes = 32 * pieceBytes;

  /// How long pieces may queue before the upload slows down.
  static const maxDelay = Duration(milliseconds: 100);

  final Uint8List _bytes;
  final Duration Function() _elapsed;
  final _inFlight = Queue<({int end, Duration sentAt, bool alone})>();
  late final _pieces = StreamController<Uint8List>(
    onListen: _send,
    onResume: _send,
    onCancel: () => _cancelled = true,
  );
  int _window = pieceBytes;
  int _sent = 0;
  int _received = 0;
  int _slowedAt = 0;
  bool _ramping = true;
  bool _cancelled = false;
  Duration? _quickest;

  /// The pieces, each sent when the ones before it leave room.
  Stream<Uint8List> get stream => _pieces.stream;

  /// Records that the host has written the first [total] bytes.
  void received(int total) {
    final now = _elapsed();
    _received = max(_received, total);
    while (_inFlight.isNotEmpty && _inFlight.first.end <= total) {
      final piece = _inFlight.removeFirst();
      _adjust(piece.end, now - piece.sentAt, alone: piece.alone);
    }
    _send();
  }

  void _adjust(int end, Duration reply, {required bool alone}) {
    // A piece with none before it measures the link as it is now. Without
    // that, a link that became slower for good would look full for good.
    final quickest = _quickest;
    if (alone || quickest == null || reply < quickest) _quickest = reply;
    if (reply - _quickest! <= maxDelay) {
      // Double per round trip until the first delay, then add one piece per
      // round trip.
      final step = _ramping ? pieceBytes : pieceBytes * pieceBytes ~/ _window;
      _window = min(_window + step, maxWindowBytes);
    } else if (end > _slowedAt) {
      // Pieces already on their way when the window shrank are late too. Count
      // them once.
      _ramping = false;
      _slowedAt = _sent;
      _window = max(_window * 3 ~/ 4, pieceBytes);
    }
  }

  void _send() {
    while (!_cancelled &&
        !_pieces.isClosed &&
        !_pieces.isPaused &&
        _pieces.hasListener) {
      if (_sent == _bytes.length) {
        unawaited(_pieces.close());
        return;
      }
      final end = min(_sent + pieceBytes, _bytes.length);
      final waiting = _sent - _received;
      if (waiting > 0 && waiting + end - _sent > _window) return;
      _pieces.add(Uint8List.sublistView(_bytes, _sent, end));
      _sent = end;
      _inFlight.add((end: end, sentAt: _elapsed(), alone: waiting == 0));
    }
  }

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }
}
