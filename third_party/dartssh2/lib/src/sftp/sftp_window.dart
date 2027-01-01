part of 'sftp_client.dart';

/// A read or write of file data that waits for its turn in a
/// [_TransferWindow].
class _Transfer {
  _Transfer(this.id, this.file, this.bytes, this.onCut, {this.restOf});

  final int id;

  final SftpFile file;

  int bytes;

  /// The id of the first piece, which is being sent, if this is the rest.
  final int? restOf;

  /// Adds the rest of a request that is sent for its first [bytes] only.
  final void Function(int bytes) onCut;

  /// Whether it was sent as a piece of a long transfer that leaves room.
  var _isPiece = false;

  /// How long this request can wait without progress, including in the queue.
  Duration? _timeout;

  late final void Function() _send;

  /// When it was sent, what the window had delivered until then, and, for a
  /// piece, how much of long transfers was under way.
  ({Duration at, int delivered, int before})? _sent;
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
///
/// Everything else on the connection still waits for up to a second then, or
/// longer on a very slow link. While [_leavesRoom] says so, long transfers get
/// by with less: they move in small pieces, and only as much at a time as the
/// link does in a round trip and a moment more. A link that changes its speed is
/// not always busy then.
class _TransferWindow {
  _TransferWindow(this._clock, this._most, this._leavesRoom, {int? small})
      : _small = small ?? _most;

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

  // From here on, a file is a long transfer.
  static const _long = 1024 * 1024;

  static const _smallestPiece = 8 * 1024;

  // Bridges the gaps between the pieces of a long transfer.
  static const _reserve = Duration(milliseconds: 60);

  // A round trip can have been measured behind other data.
  static const _measureAgain = Duration(seconds: 20);

  final Stopwatch _clock;

  final int _most;

  final bool Function()? _leavesRoom;

  /// The first limit after a pause while [_leavesRoom] says so.
  final int _small;

  late var _limit = min(_first, _most);

  /// What [_small] has grown to since the last pause.
  late var _smallLimit = _small;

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

  /// How long the way to the server and back takes, or null while a single
  /// piece of a long transfer is under way to find out.
  Duration? _roundTrip;

  var _measured = Duration.zero;

  double get _bestRate => max(_rate, _rateBefore);

  /// How much of long transfers may be under way while they leave room, once
  /// [_roundTrip] is known. The link can have become slower since then.
  int get _roomForLong => min(
        _most,
        (_bestRate * (_roundTrip! + _reserve).inMicroseconds).round(),
      );

  int get _piece => _roundTrip == null
      ? _smallestPiece
      : max(_smallestPiece, _roomForLong ~/ 4);

  bool _shouldSplit(int bytes) {
    final trip = _roundTrip;
    if (trip == null) return true;

    // If a small piece took almost as long as the quickest ordinary
    // request, splitting may just multiply the work on a slow server.
    // Keep the request whole only if it fits in the current window.
    final quick = _quickest;
    if (trip > _reserve &&
        quick != null &&
        quick >= trip &&
        quick - trip <= _reserve) {
      return bytes > _roomForLong;
    }
    return bytes >
        _bestRate * min(trip.inMicroseconds, _reserve.inMicroseconds);
  }

  /// Learns from the answer to a piece of a long transfer.
  void _answeredPiece(_Transfer piece, Duration now, Duration took) {
    final known = _roundTrip;
    if (piece._sent!.before == 0) {
      _roundTrip = took;
      _measured = now;
    } else if (now - _measured > _measureAgain) {
      _roundTrip = null;
    } else if (known != null && took < known) {
      // The link may have stood still while it was measured.
      _roundTrip = took;
    }
    // A fast transfer may have slowed down during a long interaction.
    // Do not fill the old window as soon as the user stops touching the app.
    if (_roundTrip case final trip?) {
      final enough = (_bestRate * (trip + _late).inMicroseconds).round();
      _limit = min(_limit, max(_least, enough));
    }
  }

  /// Calls [send] once there is room for [transfer].
  ///
  /// Files take turns, so a picture doesn't wait for the end of a long
  /// transfer.
  void add(_Transfer transfer, void Function() send) {
    transfer._send = send;
    // What came before a pause says nothing about the link now.
    if (_underWay.isEmpty) {
      _lastQuick = _clock.elapsed;
      // Not between small files that move one after the other.
      if (_lastQuick - _rateSince > _rateAge * 2) {
        _smallLimit = _small;
        // The way may have become longer. A try for more has to wait.
        if (_leavesRoom?.call() ?? false) _quickest = null;
      }
    }
    final queue = _waiting[transfer.file] ??= Queue();
    if (transfer.restOf != null) {
      queue.addFirst(transfer);
    } else {
      queue.add(transfer);
      _sendWaiting();
    }
  }

  /// Learns from the answer to [transfer], with which [moved] bytes went over
  /// the link.
  void answered(_Transfer transfer, int moved) {
    final now = _clock.elapsed;
    final (:at, :delivered, before: _) = transfer._sent!;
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
    // A try for more would hold up the next touch.
    if (_leavesRoom?.call() ?? false) _nextTry = now + _retry;
    if (transfer._isPiece) return _answeredPiece(transfer, now, took);
    final rate = _bestRate;
    var before = _before;
    if (before != null && rate > before.rate * 1.25) before = _before = null;
    final quickest = _quickest;
    var best =
        _quickest = quickest == null || took < quickest ? took : quickest;
    if (took - best < _late) {
      _lastQuick = now;
      _limit = min(_most, _limit + transfer.bytes);
      _smallLimit += transfer.bytes;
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
      final leavesRoom = _leavesRoom?.call() ?? false;
      final isPiece = leavesRoom && file._moved >= _long;
      // Equal parts, because a small rest can take as long as a whole piece.
      final parts = isPiece && _shouldSplit(transfer.bytes)
          ? (transfer.bytes / _piece).round()
          : 1;
      final bytes = transfer.bytes ~/ max(1, parts);
      // Other files count towards the shared ceiling even while a long
      // transfer is using its own, smaller window.
      if (_underWay.isNotEmpty && _bytesUnderWay + bytes > _most) return;
      final before = isPiece ? _longUnderWay : 0;
      // The more a piece brings, the less is under way after its answer. So
      // large ones may exceed the room by up to a half of themselves.
      final hasRoom = isPiece
          ? before == 0 ||
              _roundTrip != null &&
                  before + (bytes + _smallestPiece) ~/ 2 <=
                      max(2 * _piece, _roomForLong)
          : _underWay.isEmpty ||
              _bytesUnderWay + bytes <=
                  (leavesRoom ? min(_smallLimit, _limit) : _limit);
      if (!hasRoom) return;
      // Another timeout can free room before this request's own timer
      // runs. Leave it for that timer to remove instead of sending it
      // or giving the remainder a new timeout.
      if (transfer._timeout case final limit?) {
        final at = file._client._movedUpAt[transfer.id];
        if (at == null || _clock.elapsed - at >= limit) return;
      }
      waiting.removeFirst();
      _waiting.remove(file);
      if (waiting.isNotEmpty) _waiting[file] = waiting;
      if (bytes < transfer.bytes) {
        transfer.bytes = bytes;
        transfer.onCut(bytes);
      }
      transfer._isPiece = isPiece;
      _underWay.add(transfer);
      _bytesUnderWay += bytes;
      transfer._sent = (
        at: _clock.elapsed,
        delivered: _delivered,
        before: before,
      );
      transfer._send();
    }
  }

  /// How much of long transfers is under way.
  int get _longUnderWay => _underWay
      .where((transfer) => transfer.file._moved >= _long)
      .fold(0, (bytes, transfer) => bytes + transfer.bytes);
}
