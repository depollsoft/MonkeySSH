import 'dart:math' as math;

import 'package:xterm/xterm.dart';

/// Plays command output through a terminal, so a spinner or progress bar that
/// redraws its line in place shows as its latest frame instead of every frame
/// it drew. Show [terminal] in a terminal view, or read [text] back.
///
/// Output from a command run without a PTY never had `\n` turned into `\r\n`,
/// so [write] does that the way a PTY's ONLCR setting would.
///
/// The grid stays [columns] wide and [rows] tall. The command never learns
/// another size, so a redraw is only interpreted right at the size it
/// assumed; a view showing [terminal] should clip it, not resize it. Resize
/// requests in the output are ignored too, since they could ask for a grid
/// of any size.
class TerminalTranscript {
  /// Creates an empty transcript with a [rows]-row grid that keeps at most
  /// [maxLines] rows, and never fewer than [rows].
  TerminalTranscript({int maxLines = 200, this.rows = defaultRows})
    : terminal = _FixedGridTerminal(
        columns,
        rows,
        maxLines: math.max(maxLines, rows),
      );

  /// Plays [output] in one go and returns all of its plain text.
  static String render(String output) {
    // Only line breaks, wraps and escapes add rows. A wrap takes half a row
    // of printed text, a tab, or an escape that moves the cursor. Each of
    // those adds a row at most, except a scroll (CSI n S), which adds up to a
    // screen. So this bounds the rows the output can need.
    var breaks = 0;
    for (final unit in output.codeUnits) {
      if (unit == 0x09 || (unit >= 0x0a && unit <= 0x0c) || unit == 0x1b) {
        breaks++;
      }
    }
    for (final scroll in _scrollUp.allMatches(output)) {
      final count = int.tryParse(scroll.group(1)!.split(';').first) ?? 1;
      breaks += count.clamp(1, defaultRows) - 1;
    }
    final maxLines = defaultRows + breaks + 2 * output.length ~/ columns + 1;
    return (TerminalTranscript(maxLines: maxLines)..write(output)).text;
  }

  static final _scrollUp = RegExp(r'\x1b\[([0-9;]*)S');

  /// Grid width. Tools without a TTY assume 80 columns; a wider grid keeps a
  /// long line they redraw in place from wrapping and leaving its first row
  /// behind on every frame.
  static const columns = 120;

  /// The 24 rows tools assume without a TTY.
  static const defaultRows = 24;

  /// Grid height.
  final int rows;

  /// The terminal the output plays through.
  final Terminal terminal;

  bool _hasText = false;

  /// Feeds [chunk] to the terminal. Escape sequences may span chunks.
  ///
  /// The cursor stays hidden even if the output shows it: nobody types here,
  /// and an idle block cursor reads as a missing glyph.
  void write(String chunk) {
    if (chunk.isEmpty) return;
    terminal
      ..write(chunk.replaceAll('\n', '\r\n'))
      ..setCursorVisibleMode(false);
    if (!_hasText) _hasText = text.isNotEmpty;
  }

  /// Whether the output has shown any text yet. It stays true once it has, so
  /// a spinner clearing its line between frames does not hide the output.
  bool get hasText => _hasText;

  /// Scrollback and screen as plain text, with soft-wrapped rows joined,
  /// trailing spaces removed and blank lines at either end dropped.
  String get text {
    final lines = terminal.lines;
    final logical = <String>[];
    final current = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (i > 0 && !line.isWrapped) {
        logical.add(current.toString().trimRight());
        current.clear();
      }
      current.write(line.getText());
      if (i + 1 < lines.length && lines[i + 1].isWrapped) {
        current.write(' ' * _gapBeforeWrap(line, lines[i + 1]));
      }
    }
    logical.add(current.toString().trimRight());
    final start = logical.indexWhere((line) => line.isNotEmpty);
    if (start < 0) return '';
    final end = logical.lastIndexWhere((line) => line.isNotEmpty);
    return logical.sublist(start, end + 1).join('\n');
  }

  /// Empty cells at the end of [line], which [BufferLine.getText] drops. When
  /// the line continues on [next] they are a gap inside the text, left by a
  /// tab or an erase.
  ///
  /// The exception is the last column a wide character that did not fit
  /// there left blank: a single empty cell before a wide character on [next].
  /// A tab past the last stop waits to wrap instead, so a wide character
  /// after it leaves no such cell. A tab from the last column to the wrap
  /// reads the same as that blank cell, and loses its one space.
  static int _gapBeforeWrap(BufferLine line, BufferLine next) {
    var end = line.length;
    while (end > 0 &&
        line.getCodePoint(end - 1) == 0 &&
        !(end > 1 && line.getWidth(end - 2) == 2)) {
      end--;
    }
    final gap = line.length - end;
    return gap == 1 && next.length > 0 && next.getWidth(0) == 2 ? 0 : gap;
  }
}

/// A terminal whose grid keeps the size it was created with.
class _FixedGridTerminal extends Terminal {
  _FixedGridTerminal(int columns, int rows, {required super.maxLines}) {
    kittyGraphicsEnabled = false;
    setCursorVisibleMode(false);
    super.resize(columns, rows);
  }

  @override
  void resize(
    int newWidth,
    int newHeight, [
    int? pixelWidth,
    int? pixelHeight,
  ]) {}
}
