import 'package:xterm/xterm.dart';

/// Plays command output through a headless terminal and reads back what the
/// screen shows, so a spinner or progress bar that redraws its line in place
/// reads as its latest frame instead of every frame it drew.
///
/// Output from a command run without a PTY never had `\n` turned into `\r\n`,
/// so [write] does that the way a PTY's ONLCR setting would.
class TerminalTranscript {
  /// Creates an empty transcript that keeps at most [maxLines] rows.
  TerminalTranscript({int maxLines = 200})
    : _terminal = Terminal(maxLines: maxLines)
        ..kittyGraphicsEnabled = false
        ..resize(columns, rows);

  /// Plays [output] in one go and returns its plain text.
  static String render(String output, {int maxLines = 1000}) =>
      (TerminalTranscript(maxLines: maxLines)..write(output)).text;

  /// Grid width. Tools without a TTY assume 80 columns; a wider grid keeps a
  /// long line they redraw in place from wrapping and leaving its first row
  /// behind on every frame.
  static const columns = 120;

  /// Grid height, the 24 rows tools assume without a TTY.
  static const rows = 24;

  final Terminal _terminal;
  String? _text;

  /// Feeds [chunk] to the terminal. Escape sequences may span chunks.
  void write(String chunk) {
    if (chunk.isEmpty) return;
    _terminal.write(chunk.replaceAll('\n', '\r\n'));
    _text = null;
  }

  /// Scrollback and screen as plain text, with soft-wrapped rows joined,
  /// trailing spaces removed and blank lines at either end dropped.
  String get text => _text ??= _readText();

  String _readText() {
    final lines = _terminal.lines;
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
