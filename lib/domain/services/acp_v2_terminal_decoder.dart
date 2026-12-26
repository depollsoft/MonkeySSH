import 'dart:convert';

/// Default UTF-16 code unit cap retained by [AcpV2TerminalDecoder] (64 KiB).
const int kAcpV2TerminalDecoderDefaultMaxChars = 64 * 1024;

/// Stateful incremental decoder for ACP v2 `terminal_output_chunk` and
/// `terminal_update` base64 output streams.
///
/// Each base64 chunk is decoded independently into raw bytes and fed into a
/// chunked [Utf8Decoder] so multi-byte UTF-8 sequences split across chunk
/// boundaries decode cleanly without corruption. Retained output is tail-bounded
/// to [maxChars] UTF-16 code units without splitting UTF-16 surrogate pairs.
final class AcpV2TerminalDecoder {
  /// Creates a terminal output decoder bounded to [maxChars] UTF-16 code units.
  AcpV2TerminalDecoder({this.maxChars = kAcpV2TerminalDecoderDefaultMaxChars})
    : assert(maxChars >= 0) {
    _resetSink();
  }

  /// How many bytes of a character can follow its first.
  static const maxStrayBytes = 3;

  /// How many bytes a character of several has that starts with [firstByte], or
  /// 0 when none does.
  static int characterLength(int firstByte) => switch (firstByte) {
    >= 0xC2 && < 0xE0 => 2,
    >= 0xE0 && < 0xF0 => 3,
    >= 0xF0 && < 0xF5 => 4,
    _ => 0,
  };

  /// Maximum UTF-16 code units retained in [output].
  final int maxChars;

  late ByteConversionSink _byteSink;
  String _output = '';
  bool _truncated = false;
  // The last bytes fed to [_byteSink], enough to hold an unfinished character.
  List<int> _lastBytes = const <int>[];
  List<int> _strayBytes = const <int>[];
  // Whether anything but [_strayBytes] has come.
  bool _begun = false;

  /// Current bounded decoded output (never logged).
  String get output => _output;

  /// Whether earlier characters were dropped to stay within [maxChars].
  bool get truncated => _truncated;

  /// The bytes of a character whose rest has yet to arrive.
  List<int> get pendingBytes {
    for (var start = 0; start < _lastBytes.length; start++) {
      final bytes = _lastBytes.sublist(start);
      if (bytes.length >= characterLength(bytes.first)) continue;
      // Bytes that cannot start a character were decoded as an error already.
      var decoded = false;
      const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(_CallbackStringSink((_) => decoded = true))
          .add(bytes);
      if (!decoded) return bytes;
    }
    return const <int>[];
  }

  /// The bytes at the start that go on with a character from before it, when
  /// [output] still has its start. Each of them reads as U+FFFD there.
  List<int> get strayBytes => _truncated ? const <int>[] : _strayBytes;

  /// Goes on with [bytes].
  void addBytes(List<int> bytes) {
    if (!_begun) {
      final stray = bytes
          .takeWhile((byte) => byte & 0xC0 == 0x80)
          .take(maxStrayBytes - _strayBytes.length)
          .toList();
      _strayBytes = List.unmodifiable([..._strayBytes, ...stray]);
      _begun =
          stray.length < bytes.length || _strayBytes.length == maxStrayBytes;
    }
    _byteSink.add(bytes);
    final last = bytes.length < 3 ? [..._lastBytes, ...bytes] : bytes;
    _lastBytes = last.sublist(last.length > 3 ? last.length - 3 : 0);
  }

  /// Decodes one RFC 4648 base64 chunk independently and feeds its bytes into
  /// the incremental UTF-8 decoder.
  ///
  /// Malformed base64 chunks are ignored rather than throwing so a misbehaving
  /// agent cannot crash the session timeline.
  void addBase64Chunk(String base64Data) {
    if (base64Data.isEmpty) return;
    final bytes = _decodeBase64Safe(base64Data);
    if (bytes == null || bytes.isEmpty) return;
    addBytes(bytes);
  }

  /// Replaces all accumulated output with a full base64 snapshot from
  /// `terminal_update.output`.
  ///
  /// Passing `null` or an empty string clears all accumulated output and resets
  /// decoder state.
  void replaceBase64Snapshot(String? base64Data) {
    reset();
    if (base64Data == null || base64Data.isEmpty) return;
    addBase64Chunk(base64Data);
  }

  /// Flushes any trailing incomplete UTF-8 byte sequence (for example when the
  /// terminal reports `exitStatus`), emitting replacement characters if needed,
  /// and resets the UTF-8 chunk state for any subsequent chunks.
  void flush() {
    _byteSink.close();
    _resetSink();
  }

  /// Goes on from the [output], [strayBytes] and [pendingBytes] of an earlier
  /// decoder.
  void restore(
    String output, {
    required bool truncated,
    List<int> strayBytes = const <int>[],
    List<int> pendingBytes = const <int>[],
  }) {
    reset();
    _strayBytes = strayBytes;
    _begun =
        output.length > strayBytes.length || strayBytes.length == maxStrayBytes;
    _appendDecoded(output);
    _truncated = _truncated || truncated;
    if (pendingBytes.isNotEmpty) addBytes(pendingBytes);
  }

  /// Clears all retained output and resets UTF-8 decoder state.
  void reset() {
    _output = '';
    _truncated = false;
    _strayBytes = const <int>[];
    _begun = false;
    _resetSink();
  }

  void _resetSink() {
    _lastBytes = const <int>[];
    _byteSink = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_CallbackStringSink(_appendDecoded));
  }

  void _appendDecoded(String piece) {
    if (piece.isEmpty) return;
    if (maxChars == 0) {
      _output = '';
      _truncated = true;
      return;
    }
    final combined = _output.isEmpty ? piece : '$_output$piece';
    if (combined.length > maxChars) {
      _output = _tailSubstring(combined, maxChars);
      _truncated = true;
    } else {
      _output = combined;
    }
  }

  static List<int>? _decodeBase64Safe(String raw) {
    final stripped = raw.replaceAll(RegExp(r'\s+'), '');
    if (stripped.isEmpty) return const <int>[];
    final remainder = stripped.length % 4;
    if (remainder == 1) return null;
    final normalized = remainder == 0
        ? stripped
        : stripped.padRight(stripped.length + (4 - remainder), '=');
    try {
      return base64.decode(normalized);
    } on FormatException {
      return null;
    }
  }

  static String _tailSubstring(String value, int maxCodeUnits) {
    if (value.length <= maxCodeUnits) return value;
    var start = value.length - maxCodeUnits;
    if (start > 0 &&
        start < value.length &&
        (value.codeUnitAt(start) & 0xFC00) == 0xDC00) {
      start++;
    }
    return value.substring(start);
  }
}

final class _CallbackStringSink extends StringConversionSinkBase {
  _CallbackStringSink(this._onChunk);

  final void Function(String chunk) _onChunk;

  @override
  void addSlice(String str, int start, int end, bool isLast) {
    if (end > start) {
      _onChunk(str.substring(start, end));
    }
  }

  @override
  void close() {}
}
