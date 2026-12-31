part of 'sftp_client.dart';

/// A read or write of file data that waits for its turn in a
/// [_TransferWindow].
class _Transfer {
  _Transfer(this.id, this.file, this.bytes);

  final int id;

  final SftpFile file;

  final int bytes;

  late final void Function() _send;

  /// When it was sent, and what the window had delivered until then.
  ({Duration at, int delivered})? _sent;
}

/// Keeps no more file data under way, in one direction, than the link moves in
/// a moment.
///
/// A server answers the requests of a client one after the other. A folder
/// listing therefore waits for all file data that was asked for before it, and
/// [SftpFile] asks for megabytes ahead. A fast link to a distant server needs
/// that, but a slow one is busy with it for many seconds.
///
/// So the window grows as long as answers come nearly as soon as the quickest
/// one did. Once they have been late for a while, it shrinks to what the link
/// delivers in that time. If they are still late when hardly anything is under
/// way, the way to the server may have become longer. The window then grows
/// again, but goes back if more under way brings no more speed.
class _TransferWindow {
  _TransferWindow(this._clock, this._most);

  // Less slows down the first transfer to a distant server.
  static const _first = 1024 * 1024;

  // Keeps the link busy when the delay has another cause, such as a download
  // in another app, and while a phone on a bad network can receive but not send.
  static const _least = 192 * 1024;

  // How long data may wait for the link. It bridges the gaps between answers.
  static const _late = Duration(milliseconds: 200);

  static const _patience = Duration(seconds: 1);

  static const _rateAge = Duration(seconds: 2);

  static const _retry = Duration(seconds: 30);

  final Stopwatch _clock;

  final int _most;

  late var _limit = min(_first, _most);

  final _underWay = <_Transfer>{};

  var _bytesUnderWay = 0;

  var _delivered = 0;

  /// The files whose data waits, the one whose turn is next in front.
  final _waiting = <SftpFile, Queue<_Transfer>>{};

  /// The request that was sent last of those without an answer.
  int? get newestId => _underWay.lastOrNull?.id;

  Iterable<int> get waitingIds =>
      _waiting.values.expand((transfers) => transfers).map((t) => t.id);

  Duration? _quickest;

  var _lastQuick = Duration.zero;

  var _lastShrunk = Duration.zero;

  /// What was the quickest, and the best rate, before a late answer took its
  /// place. Null once that has brought more speed.
  ({Duration quickest, double rate})? _before;

  var _nextTry = Duration.zero;

  // The best rates, in bytes per microsecond, of this period and the last one.
  var _rate = 0.0;
  var _rateBefore = 0.0;
  var _rateSince = Duration.zero;

  /// Calls [send] once there is room for [transfer].
  ///
  /// Files take turns, so a picture doesn't wait for the end of a long
  /// download.
  void add(_Transfer transfer, void Function() send) {
    transfer._send = send;
    // What came before a pause says nothing about the link now.
    if (_underWay.isEmpty) _lastQuick = _clock.elapsed;
    (_waiting[transfer.file] ??= Queue()).add(transfer);
    _sendWaiting();
  }

  /// Learns from the answer to [transfer], with which [moved] bytes went over
  /// the link.
  void answered(_Transfer transfer, int moved) {
    final now = _clock.elapsed;
    final (:at, :delivered) = transfer._sent!;
    final took = now - at;
    _delivered += moved;
    if (now - _rateSince > _rateAge) {
      _rateBefore = now - _rateSince > _rateAge * 2 ? 0 : _rate;
      _rate = 0;
      _rateSince = now;
    }
    _rate = max(
      _rate,
      (_delivered - delivered) / max(1, took.inMicroseconds),
    );
    final rate = max(_rate, _rateBefore);
    var before = _before;
    if (before != null && rate > before.rate * 1.25) before = _before = null;
    final quickest = _quickest;
    var best = _quickest =
        quickest == null || took < quickest ? took : quickest;
    if (took - best < _late) {
      _lastQuick = now;
      _limit = min(_most, _limit + transfer.bytes);
    } else if (now - _lastQuick > _patience) {
      if (before != null) {
        // The link is slow, not long.
        if (before.quickest < best) best = _quickest = before.quickest;
        _before = null;
        _nextTry = now + _retry;
      }
      final enough = rate * (best + _late).inMicroseconds;
      if (_limit > max(_least, enough)) {
        _limit = max(_least, enough.round());
        _lastShrunk = now;
      } else if (_limit == _least && at > _lastShrunk && now >= _nextTry) {
        _before = (quickest: best, rate: rate);
        _quickest = took;
      }
    }
  }

  /// Takes out what [file] still waits to send.
  Iterable<_Transfer> dropWaiting(SftpFile file) =>
      _waiting.remove(file) ?? const [];

  /// What was sent for [file] and has no answer yet.
  Iterable<_Transfer> underWay(SftpFile file) =>
      _underWay.where((transfer) => transfer.file == file);

  /// Gives the room of [transfer] to others, or forgets it if it still waits.
  void remove(_Transfer transfer) {
    if (_underWay.remove(transfer)) {
      _bytesUnderWay -= transfer.bytes;
    } else {
      final waiting = _waiting[transfer.file];
      waiting?.remove(transfer);
      if (waiting?.isEmpty ?? false) _waiting.remove(transfer.file);
    }
    _sendWaiting();
  }

  void _sendWaiting() {
    while (_waiting.isNotEmpty) {
      final MapEntry(key: file, value: waiting) = _waiting.entries.first;
      final transfer = waiting.first;
      if (_underWay.isNotEmpty && _bytesUnderWay + transfer.bytes > _limit) {
        return;
      }
      waiting.removeFirst();
      _waiting.remove(file);
      if (waiting.isNotEmpty) _waiting[file] = waiting;
      _underWay.add(transfer);
      _bytesUnderWay += transfer.bytes;
      transfer._sent = (at: _clock.elapsed, delivered: _delivered);
      transfer._send();
    }
  }
}
