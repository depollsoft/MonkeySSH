import 'package:flutter/widgets.dart';
import 'package:highlight/highlight.dart' show Node, highlight;

/// Called with the text that [parseHighlightNodes] gives to the highlighter.
@visibleForTesting
void Function(String text)? debugOnHighlightParse;

/// Runs of words up to this length, in characters, are always read whole.
const _shortRun = 100;

/// What longer runs of words may cost in one text, as the sum of the squares of
/// their lengths: one run of 1,000 characters, or four of 500.
///
/// Many grammars look for a name in front of a mark, such as a YAML key in
/// front of its colon. Without the mark, the highlighter reads the words to
/// their end, then does the same from the next character on, so the time grows
/// with the square of the length. A token of 8 KB in YAML took 0.3 seconds, one
/// of 32 KB took 5.
const _runAllowance = 1000 * 1000;

/// The longest line, in characters, that is highlighted. VS Code has the same
/// limit.
///
/// Some grammars read on to the end of the line from every mark that opens
/// something and is not closed, such as the brackets of a link in Markdown.
const _lineLimit = 20 * 1000;

/// Highlights [code] and returns nodes that hold every character of it, or null
/// if there is no result.
///
/// The highlighter does not see the middle of a very long run of words, nor a
/// very long line. What it does not see gets the color of the character in
/// front of it, and what follows a very long line looks as if that line were
/// empty.
List<Node>? parseHighlightNodes(String code, {required String language}) {
  final words = _middlesOfLongRuns(
    code,
    isYaml: const {'yaml', 'yml'}.contains(language.toLowerCase()),
  );
  final short = _without(code, words);
  final lines = _longLines(short);
  final text = _without(short, lines);
  if (text.isEmpty) return null;
  debugOnHighlightParse?.call(text);
  final nodes = highlight.parse(text, language: language).nodes;
  if (nodes == null || nodes.isEmpty) return null;
  return _putBack(nodes, short, lines) && _putBack(nodes, code, words)
      ? nodes
      : null;
}

/// Parts of a text in their order, each up to [end], not included.
typedef _Parts = List<({int start, int end})>;

bool _isSpace(int unit) => unit == 0x20 || unit == 0x09;

bool _isLineEnd(int unit) => unit == 0x0a || unit == 0x0d;

/// Letters, digits and `_`, in any script. The quotes and line ends of other
/// scripts (up to U+00BF and from U+2000 to U+206F) are marks. Emoji are not
/// words either, so that no part ends inside one.
bool _isWord(int unit) =>
    unit >= 0x61 && unit <= 0x7a ||
    unit >= 0x41 && unit <= 0x5a ||
    unit >= 0x30 && unit <= 0x39 ||
    unit == 0x5f ||
    unit >= 0xc0 && unit < 0x2000 ||
    unit > 0x206f && unit < 0xd800 ||
    unit > 0xdfff;

/// Whether YAML would read on over the mark at [i] in search of the colon that
/// ends a key, as in `a/b-c:d. e: 1`.
bool _isInYamlKey(String code, int i) {
  final unit = code.codeUnitAt(i);
  if (unit >= 0x2d && unit <= 0x2f) return true; // `-`, `.` and `/`
  if (unit != 0x3a || i + 1 == code.length) return false;
  final next = code.codeUnitAt(i + 1);
  return !_isSpace(next) && !_isLineEnd(next);
}

/// What to leave out of runs of words that are too long.
///
/// A run has no mark that could open or close a string or a comment, so leaving
/// a part of it out changes nothing for what comes after it. In YAML it can have
/// the marks that YAML reads on over. They open and close nothing there.
_Parts _middlesOfLongRuns(String code, {required bool isYaml}) {
  final parts = <({int start, int end})>[];
  var allowance = _runAllowance;

  void endRun(int start, int end) {
    final length = end - start;
    if (length <= _shortRun) return;
    if (length * length <= allowance) {
      allowance -= length * length;
    } else {
      _addMiddle(code, start, end, parts);
    }
  }

  var start = 0;
  // A run goes on over the end of a line, unless there is a mark in it.
  // Otherwise a whole list of paths would be one.
  var hasMark = false;
  for (var i = 0; i < code.length; i++) {
    final unit = code.codeUnitAt(i);
    if (_isWord(unit) || _isSpace(unit)) continue;
    if (_isLineEnd(unit)) {
      if (hasMark) {
        endRun(start, i);
        start = i;
        hasMark = false;
      }
    } else if (isYaml && _isInYamlKey(code, i)) {
      hasMark = true;
    } else {
      endRun(start, i);
      start = i + 1;
      hasMark = false;
    }
  }
  endRun(start, code.length);
  return parts;
}

/// Adds the middle of the run from [start] to [end], without cutting words in
/// two if there are spaces nearby.
void _addMiddle(String code, int start, int end, _Parts parts) {
  const reach = _shortRun ~/ 4;
  var from = start + _shortRun ~/ 2;
  var to = end - _shortRun ~/ 2;
  for (var i = from; i > from - reach; i--) {
    if (_startsWord(code, i)) {
      from = i;
      break;
    }
  }
  for (var i = to; i < to + reach; i++) {
    if (_startsWord(code, i)) {
      to = i;
      break;
    }
  }
  // A colon in front of a space or the end of the line would end a YAML key.
  while (from > start && code.codeUnitAt(from - 1) == 0x3a) {
    from--;
  }

  // Keep one end of a line and the indentation after it: a comment in front of
  // the part must not go on behind it.
  var lineEnd = to - 1;
  while (lineEnd >= from && !_isLineEnd(code.codeUnitAt(lineEnd))) {
    lineEnd--;
  }
  if (lineEnd >= from) {
    if (lineEnd > from) parts.add((start: from, end: lineEnd));
    from = lineEnd + 1;
    while (from < to &&
        from <= lineEnd + _shortRun &&
        _isSpace(code.codeUnitAt(from))) {
      from++;
    }
  }
  if (from < to) parts.add((start: from, end: to));
}

bool _startsWord(String code, int i) =>
    !_isWord(code.codeUnitAt(i - 1)) && _isWord(code.codeUnitAt(i));

_Parts _longLines(String code) {
  final parts = <({int start, int end})>[];
  var start = 0;
  for (var i = 0; i <= code.length; i++) {
    if (i < code.length && !_isLineEnd(code.codeUnitAt(i))) continue;
    if (i - start > _lineLimit) parts.add((start: start, end: i));
    start = i + 1;
  }
  return parts;
}

String _without(String code, _Parts parts) {
  if (parts.isEmpty) return code;
  final text = StringBuffer();
  var position = 0;
  for (final part in parts) {
    text.write(code.substring(position, part.start));
    position = part.end;
  }
  text.write(code.substring(position));
  return text.toString();
}

/// Puts [parts] of [code] back into [nodes], which hold the text without them.
///
/// Returns false if the highlighter lost characters of that text.
bool _putBack(List<Node> nodes, String code, _Parts parts) {
  if (parts.isEmpty) return true;
  var next = 0;
  // The position in [code] up to which the nodes hold everything.
  var position = 0;

  void visit(List<Node> nodes) {
    for (final node in nodes) {
      final value = node.value;
      if (value == null) {
        visit(node.children ?? const []);
      } else if (value.isNotEmpty) {
        final start = position;
        position += value.length;
        while (next < parts.length && parts[next].start <= position) {
          position += parts[next].end - parts[next].start;
          next++;
        }
        if (position - start > value.length) {
          node.value = code.substring(start, position);
        }
      }
    }
  }

  visit(nodes);
  return position == code.length;
}

/// Converts highlight.js [Node]s into styled [TextSpan]s using a highlight.js
/// class-name → [TextStyle] [theme] map.
List<TextSpan> convertHighlightNodes(
  List<Node> nodes,
  Map<String, TextStyle> theme,
) {
  final spans = <TextSpan>[];
  for (final node in nodes) {
    final className = node.className;
    final style = className != null ? theme[className] : null;
    if (node.value != null) {
      spans.add(TextSpan(text: node.value, style: style));
    } else if (node.children != null) {
      spans.add(
        TextSpan(
          style: style,
          children: convertHighlightNodes(node.children!, theme),
        ),
      );
    }
  }
  return spans;
}
