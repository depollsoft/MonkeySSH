part of 'monkeymux_service.dart';

/// Capability a MonkeyMux server reports when it relays native chat bridge
/// streams over the workspace control connection.
const monkeyMuxAcpStreamCapability = 'acp-stream-v1';

/// Longest UTF-16 run sent in one `acp_stream_write`. Escaping at most doubles
/// JSON bridge text, which keeps each request under the server's 1 MiB control
/// line limit.
const _acpStreamWriteChunkCodeUnits = 128 * 1024;

/// One native chat bridge connection carried by the workspace control channel
/// instead of an SSH channel of its own.
abstract interface class MonkeyMuxAcpStream {
  /// Bridge output. It ends when the bridge, the stream or its control channel
  /// closes.
  Stream<Uint8List> get output;

  /// Reports that the next [bytes] of [output] were processed. The server
  /// sends more only as output is reported consumed, so output that has been
  /// delivered but not consumed never exceeds its window.
  void consumed(int bytes);

  /// Sends whole UTF-8 bridge input frames. Throws once the stream has ended,
  /// so the caller can keep the input for its next connection.
  void write(Uint8List bytes);

  /// Closes the stream. The bridge sees this client leave.
  void close();
}

/// Output delivered to a stream's listener that it has not consumed yet, and
/// the server credit it returns once consumed.
final class _UnconsumedAcpOutput {
  _UnconsumedAcpOutput(this.remaining, this.credit);

  int remaining;
  final int credit;
}

final class _MonkeyMuxAcpControlStream implements MonkeyMuxAcpStream {
  _MonkeyMuxAcpControlStream(this._observer, this.id) {
    _output = StreamController<Uint8List>(onCancel: close);
  }

  final _MonkeyMuxWindowChangeObserver _observer;
  final String id;
  late final StreamController<Uint8List> _output;
  SSHSession? _controlSession;
  var _ended = false;
  final _unconsumed = Queue<_UnconsumedAcpOutput>();
  var _creditDue = 0;

  @override
  Stream<Uint8List> get output => _output.stream;

  bool get _isLive =>
      !_ended &&
      _controlSession != null &&
      identical(_controlSession, _observer._controlSession);

  void _bind(SSHSession controlSession) {
    _controlSession = controlSession;
    _returnCredit();
  }

  void _deliver(String data, int bytes) {
    if (_ended) return;
    final output = utf8.encode(data);
    if (output.isEmpty) {
      // Nothing for the listener to consume, so the credit is due now.
      _creditDue += bytes;
      _returnCredit();
      return;
    }
    _unconsumed.add(_UnconsumedAcpOutput(output.length, bytes));
    _output.add(output);
  }

  @override
  void consumed(int bytes) {
    var left = bytes;
    while (left > 0 && _unconsumed.isNotEmpty) {
      final head = _unconsumed.first;
      if (head.remaining > left) {
        head.remaining -= left;
        break;
      }
      left -= head.remaining;
      _creditDue += head.credit;
      _unconsumed.removeFirst();
    }
    _returnCredit();
  }

  void _returnCredit() {
    final bytes = _creditDue;
    if (bytes <= 0 || !_isLive) return;
    _creditDue = 0;
    try {
      _writeFrame({'type': 'acp_stream_ack', 'stream': id, 'bytes': bytes});
    } on Object {
      // A failed write ends the control channel, and this stream with it.
    }
  }

  void _writeFrame(Map<String, Object?> frame) {
    _controlSession!.write(utf8.encode('${jsonEncode(frame)}\n'));
  }

  @override
  void write(Uint8List bytes) {
    if (!_isLive) {
      throw const MonkeyMuxInstallException('MonkeyMux ACP stream closed.');
    }
    // Frames come from jsonEncode, so they are valid UTF-8. Decoding
    // leniently keeps a malformed one from failing every reconnect.
    final text = utf8.decode(bytes, allowMalformed: true);
    var start = 0;
    while (start < text.length) {
      var end = start + _acpStreamWriteChunkCodeUnits;
      if (end >= text.length) {
        end = text.length;
      } else if (_isLeadSurrogate(text.codeUnitAt(end - 1))) {
        end -= 1;
      }
      _writeFrame({
        'type': 'acp_stream_write',
        'stream': id,
        'data': text.substring(start, end),
      });
      start = end;
    }
  }

  static bool _isLeadSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  @override
  void close() {
    if (_ended) return;
    if (_isLive) {
      try {
        _writeFrame({'type': 'acp_stream_close', 'stream': id});
      } on Object {
        // The server closes every stream of a control connection that ends.
      }
    }
    _end();
  }

  /// Ends the stream without telling the server, which already knows.
  void _end() {
    if (_ended) return;
    _ended = true;
    _observer._removeAcpStream(this);
    if (!_output.isClosed) unawaited(_output.close());
  }
}
