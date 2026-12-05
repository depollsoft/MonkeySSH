import 'package:xterm/xterm.dart';

/// Plays command output through a terminal, so a spinner or progress bar that
/// redraws its line in place shows as its latest frame instead of every frame
/// it drew. Show [terminal] in a terminal view, or read [text] back.
///
/// Output from a command run without a PTY never had `\n` turned into `\r\n`,
/// so [write] does that the way a PTY's ONLCR setting would.
class TerminalTranscript {
  /// Creates an empty transcript that keeps at most [maxLines] rows.
  TerminalTranscript({int maxLines = 200})
    : terminal = Terminal(maxLines: maxLines)
        ..kittyGraphicsEnabled = false
        ..setCursorVisibleMode(false)
        ..resize(columns, rows);

  /// Plays [output] in one go and returns its plain text.
  static String render(String output, {int maxLines = 1000}) =>
      (TerminalTranscript(maxLines: maxLines)..write(output)).text;

  /// Initial grid width. Tools without a TTY assume 80 columns; a wider grid
  /// keeps a long line they redraw in place from wrapping and leaving its
  /// first row behind on every frame. A view showing [terminal] resizes it.
  static const columns = 120;

  /// Initial grid height, the 24 rows tools assume without a TTY.
  static const rows = 24;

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
  }

  /// Whether the output has shown any text yet. It stays true once it has, so
  /// a spinner clearing its line between frames does not hide the output.
  bool get hasText => _hasText = _hasText || text.isNotEmpty;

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
    }
    logical.add(current.toString().trimRight());
    final start = logical.indexWhere((line) => line.isNotEmpty);
    if (start < 0) return '';
    final end = logical.lastIndexWhere((line) => line.isNotEmpty);
    return logical.sublist(start, end + 1).join('\n');
  }
}
