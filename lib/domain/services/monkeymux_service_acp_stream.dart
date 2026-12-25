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
  /// closes, after an error if the server could not reach the bridge.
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

/// A bridge stream that can accept already-encoded UTF-16 JSON frame text
/// directly, avoiding a `utf8.encode` -> `utf8.decode` round-trip.
abstract interface class MonkeyMuxAcpTextInput {
  /// Sends whole bridge input frames already formatted as UTF-16 text.
  void writeText(String text);
}

/// A bridge stream that can hand its output over undecoded, for a reader
/// that decodes it away from the UI isolate.
abstract interface class MonkeyMuxAcpRawOutput {
  /// While set, this stream's output goes to the sink instead of
  /// [MonkeyMuxAcpStream.output], in order: each control line carrying it as
  /// it arrived (`raw`), or its decoded bytes when a line was not in the
  /// shape that can be routed undecoded. Either comes with the server credit
  /// it holds. Output already on its way to the stream's listener is
  /// delivered there first. A raw line is a view of the receive buffer: a
  /// sink that keeps one copies it.
  // ignore: avoid_setters_without_getters
  set outputSink(MonkeyMuxAcpOutputSink? sink);

  /// Returns the server [credit] of output the sink was given.
  void sinkConsumed(int credit);

  /// The bridge output a raw control line carries, or `null` if it is not
  /// one. Does not account for its credit.
  Uint8List? decodeRawLine(Uint8List line);
}

/// Takes a bridge stream's output. See [MonkeyMuxAcpRawOutput.outputSink].
typedef MonkeyMuxAcpOutputSink = void Function(
  Uint8List bytes,
  int credit, {
  required bool raw,
});

const _acpStreamDataPrefix = '{"type":"acp_stream_data","data":"';
const _acpStreamDataStreamKey = '","stream":"';
const _acpStreamDataBytesKey = '","bytes":';

/// Reads the stream id and credit off the end of an `acp_stream_data` control
/// line without decoding it, or returns `null` for any other line.
///
/// The server writes the fields in this order. Quotes inside the data are
/// escaped, so the keys cannot occur at the end of a line by accident. A line
/// in any other shape is decoded in full instead.
({String stream, int credit})? _acpStreamDataTail(Uint8List line) {
  var end = line.length - 1;
  if (end < _acpStreamDataPrefix.length + 24 || line[end] != 0x7d) return null;
  for (var i = 0; i < _acpStreamDataPrefix.length; i++) {
    if (line[i] != _acpStreamDataPrefix.codeUnitAt(i)) return null;
  }
  var credit = 0;
  var scale = 1;
  var digits = 0;
  for (end -= 1; digits < 9; end--, digits++) {
    final digit = line[end] - 0x30;
    if (digit < 0 || digit > 9) break;
    credit += digit * scale;
    scale *= 10;
  }
  if (digits == 0 || !_endsWith(line, end, _acpStreamDataBytesKey)) return null;
  end -= _acpStreamDataBytesKey.length;
  final idEnd = end + 1;
  while (end > 0 && idEnd - end <= 64) {
    final unit = line[end];
    if (unit == 0x22) break;
    // Stream ids are this client's own: a letter and a counter.
    final alphanumeric =
        (unit >= 0x30 && unit <= 0x39) || (unit >= 0x61 && unit <= 0x7a);
    if (!alphanumeric) return null;
    end -= 1;
  }
  // The quote found is the last unit of the stream key.
  if (idEnd - end <= 1 || !_endsWith(line, end, _acpStreamDataStreamKey)) {
    return null;
  }
  return (stream: String.fromCharCodes(line, end + 1, idEnd), credit: credit);
}

bool _endsWith(Uint8List line, int end, String text) {
  final start = end - text.length + 1;
  if (start < 0) return false;
  for (var i = 0; i < text.length; i++) {
    if (line[start + i] != text.codeUnitAt(i)) return false;
  }
  return true;
}

/// Splits the control channel's bytes into lines without decoding them.
final class _ControlLineSplitter {
  _ControlLineSplitter(this._onLine);

  final void Function(Uint8List line) _onLine;
  // Copied: a chunk is a view of the SSH receive buffer.
  final _partial = BytesBuilder();

  void add(Uint8List chunk) {
    var start = 0;
    while (true) {
      final newline = chunk.indexOf(0x0a, start);
      if (newline < 0) break;
      var end = newline;
      Uint8List line;
      if (_partial.isEmpty) {
        if (end > start && chunk[end - 1] == 0x0d) end -= 1;
        line = Uint8List.sublistView(chunk, start, end);
      } else {
        _partial.add(Uint8List.sublistView(chunk, start, end));
        line = _partial.takeBytes();
        if (line.isNotEmpty && line.last == 0x0d) {
          line = Uint8List.sublistView(line, 0, line.length - 1);
        }
      }
      start = newline + 1;
      _onLine(line);
    }
    if (start < chunk.length) {
      _partial.add(Uint8List.sublistView(chunk, start));
    }
  }
}

/// Output delivered to a stream's listener that it has not consumed yet, and
/// the server credit it returns once consumed.
final class _UnconsumedAcpOutput {
  _UnconsumedAcpOutput(this.remaining, this.credit);

  int remaining;
  final int credit;
}

final class _MonkeyMuxAcpControlStream
    implements
        MonkeyMuxAcpStream,
        MonkeyMuxAcpRawOutput,
        MonkeyMuxAcpTextInput {
  _MonkeyMuxAcpControlStream(this._observer, this.id) {
    _output = StreamController<Uint8List>(onCancel: close);
  }

  final _MonkeyMuxWindowChangeObserver _observer;
  final String id;
  late final StreamController<Uint8List> _output;
  SSHSession? _controlSession;
  var _ended = false;

  // Until the server answers the open. It drops the stream of a close it gets
  // before then without ever answering, and the control channel would be taken
  // for dead, so such a close waits.
  var _opening = true;
  final _unconsumed = Queue<_UnconsumedAcpOutput>();
  var _creditDue = 0;

  // Decoded output added to [_output] that its listener has not received.
  var _undeliveredOutput = 0;

  @override
  Stream<Uint8List> get output => _output.stream.map((bytes) {
    _undeliveredOutput -= 1;
    return bytes;
  });

  bool get _isLive =>
      !_ended &&
      _controlSession != null &&
      identical(_controlSession, _observer._controlSession);

  void _bind(SSHSession controlSession) {
    _controlSession = controlSession;
    _returnCredit();
  }

  MonkeyMuxAcpOutputSink? _outputSink;

  @override
  set outputSink(MonkeyMuxAcpOutputSink? sink) => _outputSink = sink;

  /// The sink, once decoded output still on its way to the listener has
  /// arrived there: what follows it must not overtake it.
  MonkeyMuxAcpOutputSink? get _readySink =>
      _ended || _undeliveredOutput > 0 ? null : _outputSink;

  bool _takeRawLine(Uint8List line, int credit) {
    final sink = _readySink;
    if (sink == null) return false;
    sink(line, credit, raw: true);
    return true;
  }

  @override
  void sinkConsumed(int credit) {
    _creditDue += credit;
    _returnCredit();
  }

  @override
  Uint8List? decodeRawLine(Uint8List line) {
    final String text;
    try {
      text = utf8.decode(line);
    } on FormatException {
      return null;
    }
    final response = _MonkeyMuxControlResponse.tryParse(text);
    if (response == null || response.type != 'acp_stream_data') return null;
    return utf8.encode(response.data ?? '');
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
    if (_readySink case final sink?) {
      sink(output, bytes, raw: false);
      return;
    }
    _unconsumed.add(_UnconsumedAcpOutput(output.length, bytes));
    _undeliveredOutput += 1;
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

  /// While nobody touches the app, credit below this is kept until more is
  /// due, so a streaming reply does not send a packet for every batch it
  /// receives. The server lets a stream run 512 KiB ahead, so holding back an
  /// eighth never delays what is on screen.
  static const _restingCreditBytes = 64 * 1024;

  void _returnCredit() {
    final bytes = _creditDue;
    if (bytes <= 0 || !_isLive) return;
    if (bytes < _restingCreditBytes &&
        UserEngagementMonitor.instance.level.value !=
            UserEngagement.interacting) {
      return;
    }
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
    writeText(utf8.decode(bytes, allowMalformed: true));
  }

  @override
  void writeText(String text) {
    if (!_isLive) {
      throw const MonkeyMuxInstallException('MonkeyMux ACP stream closed.');
    }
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
    if (_opening && _isLive) {
      // Stays registered until the answer comes.
      _endOutput();
      return;
    }
    _tellServerClosed();
    _end();
  }

  void _tellServerClosed() {
    final controlSession = _controlSession;
    if (controlSession == null ||
        !identical(controlSession, _observer._controlSession)) {
      return;
    }
    try {
      _writeFrame({'type': 'acp_stream_close', 'stream': id});
    } on Object {
      // The server closes every stream of a control connection that ends.
    }
  }

  void _openAnswered({Object? error}) {
    _opening = false;
    if (_ended) {
      if (error == null) _tellServerClosed();
    } else if (error != null) {
      _output.addError(error);
    } else {
      return;
    }
    _end();
  }

  /// Ends the stream without telling the server, which already knows.
  void _end() {
    _observer._removeAcpStream(this);
    _endOutput();
  }

  void _endOutput() {
    if (_ended) return;
    _ended = true;
    if (!_output.isClosed) unawaited(_output.close());
  }
}
