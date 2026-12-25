import 'dart:collection';
import 'dart:math' as math;

/// Whether [codeUnit] is the first half of a UTF-16 surrogate pair.
bool isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

/// Terminal output waiting to be parsed, handed out in slices so that a large
/// burst does not block the UI thread.
class TerminalParseBacklog {
  final _chunks = Queue<String>();
  int _headOffset = 0;
  int _pendingChars = 0;

  /// Characters still to be taken.
  int get pendingChars => _pendingChars;

  /// Whether everything has been taken.
  bool get isEmpty => _chunks.isEmpty;

  /// Whether some output has not been taken yet.
  bool get isNotEmpty => _chunks.isNotEmpty;

  /// Queues [text] after the output already waiting.
  void add(String text) {
    _chunks.add(text);
    _pendingChars += text.length;
  }

  /// Takes at most [maxChars] of the oldest chunk, without splitting a UTF-16
  /// surrogate pair across two terminal writes.
  String takeSlice(int maxChars) {
    final start = _headOffset;
    final head = _chunks.first;
    var end = math.min(start + maxChars, head.length);
    if (end < head.length && isHighSurrogate(head.codeUnitAt(end - 1))) {
      end--;
    }
    if (end == head.length) {
      _chunks.removeFirst();
      _headOffset = 0;
    } else {
      _headOffset = end;
    }
    _pendingChars -= end - start;
    return head.substring(start, end);
  }

  /// Drops everything that is waiting.
  void clear() {
    _chunks.clear();
    _headOffset = 0;
    _pendingChars = 0;
  }
}
