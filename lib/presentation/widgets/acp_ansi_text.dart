import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show contrastRatio;

/// Upper bound on cursor columns from CSI `G` / `C` escapes so malformed
/// sequences cannot allocate unbounded line buffers.
const int _kMaxAnsiColumn = 4096;

final _ansiToken = RegExp(
  // CSI with its parameters and final byte, other escapes (OSC ... BEL/ST,
  // then charset and two-byte ones), line breaks, carriage return, backspace,
  // then plain text.
  '\x1B\\[([0-?]*)[ -/]*([@-~])'
  '|\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)|\x1B[ -/]*[0-Z\\\\-~]|\x1B'
  '|(\r\n|\n)|(\r)|(\x08)'
  '|([^\x1B\r\n\x08]+)',
);

/// Theme-aware 16-color ANSI palette calibrated for dark and light surfaces.
///
/// Colors are paired with [surface] contrast enforcement so ANSI output from
/// test runners, linters, and build tools remains legible on dark, light, and
/// terminal-driven themes.
@immutable
final class AcpAnsiPalette {
  /// Builds an ANSI palette adapted to [scheme] and [brightness].
  factory AcpAnsiPalette.of(
    ColorScheme scheme, {
    required Brightness brightness,
    Color? surface,
  }) {
    final isDark = brightness == Brightness.dark;
    final bg = surface ?? scheme.surfaceContainerHighest;
    if (isDark) {
      return AcpAnsiPalette._(
        surface: bg,
        foreground: scheme.onSurface,
        normal: <Color>[
          const Color(0xFF4A4E5A), // 0 black (lifted for legibility on dark)
          scheme.error, // 1 red
          const Color(0xFF3FB950), // 2 green
          scheme.tertiary, // 3 yellow
          const Color(0xFF58A6FF), // 4 blue
          const Color(0xFFBC8CFF), // 5 magenta
          const Color(0xFF39C5CF), // 6 cyan
          const Color(0xFFD0D4DE), // 7 white
        ],
        bright: const <Color>[
          Color(0xFF8B949E), // 8 bright black (gray)
          Color(0xFFFF7B72), // 9 bright red
          Color(0xFF56D364), // 10 bright green
          Color(0xFFE3B341), // 11 bright yellow
          Color(0xFF79C0FF), // 12 bright blue
          Color(0xFFD2A8FF), // 13 bright magenta
          Color(0xFF56D4DD), // 14 bright cyan
          Color(0xFFF0F6FC), // 15 bright white
        ],
      );
    }
    return AcpAnsiPalette._(
      surface: bg,
      foreground: scheme.onSurface,
      normal: <Color>[
        const Color(0xFF24292F), // 0 black
        scheme.error, // 1 red
        const Color(0xFF1A7F37), // 2 green
        const Color(0xFF9A6700), // 3 yellow
        const Color(0xFF0969DA), // 4 blue
        const Color(0xFF8250DF), // 5 magenta
        const Color(0xFF1B7C83), // 6 cyan
        const Color(0xFF57606A), // 7 white (darkened for light ground)
      ],
      bright: const <Color>[
        Color(0xFF6E7781), // 8 bright black
        Color(0xFFCF222E), // 9 bright red
        Color(0xFF2DA44E), // 10 bright green
        Color(0xFFBF8700), // 11 bright yellow
        Color(0xFF218BFF), // 12 bright blue
        Color(0xFFA475F9), // 13 bright magenta
        Color(0xFF3192AA), // 14 bright cyan
        Color(0xFF424A53), // 15 bright white
      ],
    );
  }

  const AcpAnsiPalette._({
    required this.surface,
    required this.foreground,
    required this.normal,
    required this.bright,
  });

  /// Surface behind the terminal text, used for WCAG contrast nudging.
  final Color surface;

  /// Default foreground ink.
  final Color foreground;

  /// Standard ANSI 0–7 colors.
  final List<Color> normal;

  /// Bright ANSI 8–15 colors.
  final List<Color> bright;

  /// Resolves an xterm 256-color index (`0`..`255`).
  Color color256(int index) {
    if (index < 0) return foreground;
    if (index < 8) return normal[index];
    if (index < 16) return bright[index - 8];
    if (index < 232) {
      final cube = index - 16;
      final r = cube ~/ 36;
      final g = (cube % 36) ~/ 6;
      final b = cube % 6;
      int channel(int v) => v == 0 ? 0 : 55 + v * 40;
      return Color.fromARGB(255, channel(r), channel(g), channel(b));
    }
    if (index <= 255) {
      final level = 8 + (index - 232) * 10;
      return Color.fromARGB(255, level, level, level);
    }
    return foreground;
  }

  /// Nudges [fg] toward a contrasting ink color until it reaches at least 4.5:1
  /// contrast against [background].
  Color legibleForeground(Color fg, {required Color background}) {
    const minimumContrast = 4.5;
    if (contrastRatio(fg, background) >= minimumContrast) {
      return fg;
    }
    final preferredInk =
        contrastRatio(foreground, background) >=
            contrastRatio(surface, background)
        ? foreground
        : surface;
    final targetInk = contrastRatio(preferredInk, background) >= minimumContrast
        ? preferredInk
        : (contrastRatio(Colors.black, background) >=
                  contrastRatio(Colors.white, background)
              ? Colors.black
              : Colors.white);
    for (var step = 1; step <= 8; step++) {
      final candidate = Color.lerp(fg, targetInk, step / 8)!;
      if (contrastRatio(candidate, background) >= minimumContrast) {
        return candidate;
      }
    }
    return targetInk;
  }
}

@immutable
final class _AnsiCellStyle {
  const _AnsiCellStyle({
    this.fg,
    this.bg,
    this.bold = false,
    this.dim = false,
    this.italic = false,
    this.underline = false,
    this.inverse = false,
    this.strikethrough = false,
  });

  static const plain = _AnsiCellStyle();

  final Color? fg;
  final Color? bg;
  final bool bold;
  final bool dim;
  final bool italic;
  final bool underline;
  final bool inverse;
  final bool strikethrough;

  bool get isPlain =>
      fg == null &&
      bg == null &&
      !bold &&
      !dim &&
      !italic &&
      !underline &&
      !inverse &&
      !strikethrough;

  _AnsiCellStyle copyWith({
    Color? fg,
    bool clearFg = false,
    Color? bg,
    bool clearBg = false,
    bool? bold,
    bool? dim,
    bool? italic,
    bool? underline,
    bool? inverse,
    bool? strikethrough,
  }) => _AnsiCellStyle(
    fg: clearFg ? null : (fg ?? this.fg),
    bg: clearBg ? null : (bg ?? this.bg),
    bold: bold ?? this.bold,
    dim: dim ?? this.dim,
    italic: italic ?? this.italic,
    underline: underline ?? this.underline,
    inverse: inverse ?? this.inverse,
    strikethrough: strikethrough ?? this.strikethrough,
  );

  TextStyle resolve(TextStyle base, AcpAnsiPalette palette) {
    if (isPlain) return base;
    var effectiveFg = fg;
    var effectiveBg = bg;
    if (inverse) {
      effectiveFg = bg ?? palette.surface;
      effectiveBg = fg ?? palette.foreground;
    }
    final resolvedBg = effectiveBg ?? palette.surface;
    if (effectiveFg != null) {
      effectiveFg = palette.legibleForeground(
        effectiveFg,
        background: resolvedBg,
      );
      if (dim) {
        final muted = Color.lerp(effectiveFg, resolvedBg, 0.25)!;
        effectiveFg = palette.legibleForeground(muted, background: resolvedBg);
      }
    } else if (effectiveBg != null || dim) {
      var inherited = palette.legibleForeground(
        base.color ?? palette.foreground,
        background: resolvedBg,
      );
      if (dim) {
        inherited = palette.legibleForeground(
          Color.lerp(inherited, resolvedBg, 0.35)!,
          background: resolvedBg,
        );
      }
      effectiveFg = inherited;
    }
    final decorations = <TextDecoration>[
      if (underline) TextDecoration.underline,
      if (strikethrough) TextDecoration.lineThrough,
    ];
    return base.copyWith(
      color: effectiveFg ?? base.color,
      backgroundColor: effectiveBg,
      fontWeight: bold ? FontWeight.w700 : base.fontWeight,
      fontStyle: italic ? FontStyle.italic : base.fontStyle,
      decoration: decorations.isEmpty
          ? base.decoration
          : TextDecoration.combine(decorations),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _AnsiCellStyle &&
          fg == other.fg &&
          bg == other.bg &&
          bold == other.bold &&
          dim == other.dim &&
          italic == other.italic &&
          underline == other.underline &&
          inverse == other.inverse &&
          strikethrough == other.strikethrough;

  @override
  int get hashCode =>
      Object.hash(fg, bg, bold, dim, italic, underline, inverse, strikethrough);
}

final class _AnsiCell {
  const _AnsiCell(this.rune, this.style);

  final int rune;
  final _AnsiCellStyle style;
}

/// Parses raw terminal output into styled [TextSpan]s while replaying
/// carriage returns, backspaces, horizontal cursor moves, erase-in-line, and
/// ANSI SGR color/style escapes.
///
/// The resulting visible text matches `acpPlainTerminalText(raw)` (trimmed on
/// the right when [trimTrailing] is true).
List<TextSpan> acpStyledTerminalSpans(
  String raw, {
  required TextStyle baseStyle,
  required AcpAnsiPalette palette,
  bool trimTrailing = true,
}) {
  if (raw.isEmpty) return const <TextSpan>[];
  // Fast path: plain text with no escape sequences or line-overwrite controls.
  if (!raw.contains('\x1B') && !raw.contains('\r') && !raw.contains('\x08')) {
    final text = trimTrailing ? raw.trimRight() : raw;
    if (text.isEmpty) return const <TextSpan>[];
    return <TextSpan>[TextSpan(text: text, style: baseStyle)];
  }

  final lines = <List<_AnsiCell>>[];
  final replay = _LineReplay(palette);
  for (final token in _ansiToken.allMatches(raw)) {
    if (token.group(3) != null) {
      lines.add(replay.endLine());
    } else {
      replay.add(token);
    }
  }
  lines.add(replay.endLine());

  if (trimTrailing) {
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
  }
  if (lines.isEmpty) return const <TextSpan>[];

  final writer = _SpanWriter(
    resolve: _AnsiStyleCache(baseStyle, palette).resolve,
  );
  for (var lineIndex = 0; lineIndex < lines.length; lineIndex++) {
    if (lineIndex > 0) writer.lineFeed();
    lines[lineIndex].forEach(writer.add);
  }
  return writer.finish();
}

/// Resolves each distinct cell style once.
final class _AnsiStyleCache {
  _AnsiStyleCache(this.baseStyle, this.palette);

  final TextStyle baseStyle;
  final AcpAnsiPalette palette;
  final _resolved = <_AnsiCellStyle, TextStyle>{};

  TextStyle resolve(_AnsiCellStyle style) {
    // Output with ever new colors, such as a gradient, does not fill memory.
    if (_resolved.length >= 1024) _resolved.clear();
    return _resolved.putIfAbsent(
      style,
      () => style.resolve(baseStyle, palette),
    );
  }
}

/// Joins cells of the same style into spans.
final class _SpanWriter {
  _SpanWriter({required this.resolve});

  final TextStyle Function(_AnsiCellStyle) resolve;
  final _spans = <TextSpan>[];
  final _run = StringBuffer();
  var _style = _AnsiCellStyle.plain;

  void _flush() {
    if (_run.isEmpty) return;
    _spans.add(TextSpan(text: _run.toString(), style: resolve(_style)));
    _run.clear();
  }

  void _use(_AnsiCellStyle style) {
    if (identical(style, _style) || style == _style) return;
    _flush();
    _style = style;
  }

  void add(_AnsiCell cell) {
    _use(cell.style);
    _run.writeCharCode(cell.rune);
  }

  void addText(String text, _AnsiCellStyle style) {
    if (text.isEmpty) return;
    _use(style);
    _run.write(text);
  }

  void lineFeed() {
    _use(_AnsiCellStyle.plain);
    _run.write('\n');
  }

  List<TextSpan> finish() {
    _flush();
    return _spans;
  }
}

/// One line of terminal output while its cursor moves and erases are played
/// back. The style carries over to the next line.
final class _LineReplay {
  _LineReplay(this._palette, [this.style = _AnsiCellStyle.plain]);

  final AcpAnsiPalette _palette;
  _AnsiCellStyle style;
  var _line = <_AnsiCell>[];
  var _cursor = 0;

  void _writeRune(int rune) {
    while (_line.length < _cursor) {
      _line.add(const _AnsiCell(0x20, _AnsiCellStyle.plain));
    }
    final cell = _AnsiCell(rune, style);
    if (_cursor < _line.length) {
      _line[_cursor] = cell;
    } else {
      _line.add(cell);
    }
    _cursor++;
  }

  /// Plays [token], a match of [_ansiToken] other than a line feed.
  void add(RegExpMatch token) {
    final finalByte = token.group(2);
    if (finalByte != null) {
      final paramsText = token.group(1) ?? '';
      if (finalByte == 'm') {
        style = _applySgr(style, paramsText, _palette);
        return;
      }
      final count = int.tryParse(paramsText.split(';').first) ?? 0;
      switch (finalByte) {
        case 'K':
          switch (count) {
            case 0:
              if (_cursor < _line.length) _line = _line.sublist(0, _cursor);
            case 1:
              for (var i = 0; i <= _cursor && i < _line.length; i++) {
                _line[i] = const _AnsiCell(0x20, _AnsiCellStyle.plain);
              }
            case 2:
              _line = <_AnsiCell>[];
          }
        case 'G':
          _cursor = ((count < 1 ? 1 : count) - 1).clamp(0, _kMaxAnsiColumn);
        case 'C':
          _cursor = (_cursor + (count < 1 ? 1 : count)).clamp(
            0,
            _kMaxAnsiColumn,
          );
        case 'D':
          _cursor -= count < 1 ? 1 : count;
          if (_cursor < 0) _cursor = 0;
      }
    } else if (token.group(4) != null) {
      _cursor = 0;
    } else if (token.group(5) != null) {
      if (_cursor > 0) _cursor--;
    } else if (token.group(6) case final text?) {
      text.runes.forEach(_writeRune);
    }
  }

  /// The finished line without the blanks that end it. Starts the next one.
  List<_AnsiCell> endLine() {
    final line = _line;
    while (line.isNotEmpty &&
        (line.last.rune == 0x20 || line.last.rune == 0x09)) {
      line.removeLast();
    }
    _line = <_AnsiCell>[];
    _cursor = 0;
    return line;
  }
}

final class _TerminalLine {
  const _TerminalLine({
    required this.rawLength,
    required this.entryStyle,
    required this.exitStyle,
    required this.text,
    required this.runs,
    required this.hasControls,
    this.hasOpenOsc = false,
  });

  /// Raw characters, the line feed included.
  final int rawLength;
  final _AnsiCellStyle entryStyle;
  final _AnsiCellStyle exitStyle;
  final String text;

  /// [text] in stretches of one style.
  final List<(String, _AnsiCellStyle)> runs;

  /// Whether the raw line has an escape, carriage return or backspace.
  final bool hasControls;

  /// Whether an OSC string that starts here may end on a later line.
  final bool hasOpenOsc;
}

/// Some consecutive lines of terminal output, drawn as one paragraph.
///
/// The same instance means the same lines, so that a widget built for one can
/// be kept while other output changes.
@immutable
final class AcpTerminalParagraph {
  const AcpTerminalParagraph._(this.id, this.text, this.spans);

  /// Stays the same while lines are added to or dropped from the paragraph.
  final int id;

  /// The lines, without a line feed at the end.
  final String text;

  /// [text] with its styles.
  final List<TextSpan> spans;
}

/// All of [raw] as at most one paragraph, for output that no longer changes.
List<AcpTerminalParagraph> acpWholeTerminalOutput(
  String raw, {
  required TextStyle baseStyle,
  required AcpAnsiPalette palette,
}) {
  final spans = acpStyledTerminalSpans(
    raw,
    baseStyle: baseStyle,
    palette: palette,
  );
  if (spans.isEmpty) return const [];
  final text = spans.length == 1
      ? spans.single.text!
      : spans.map((span) => span.text).join();
  return text.isEmpty ? const [] : [AcpTerminalParagraph._(0, text, spans)];
}

final class _TerminalBlock {
  _TerminalBlock(this.id);

  final int id;
  final lines = <_TerminalLine>[];
  int rawLength = 0;

  AcpTerminalParagraph? paragraph;
  int _shown = 0;
  int _leadingBreaks = 0;
  bool _last = false;

  bool get isFull =>
      lines.length >= AcpTerminalLines._blockLines ||
      rawLength >= AcpTerminalLines._blockChars;
}

/// Parses terminal output that grows, and at its size limit also loses its
/// start, by reading only what changed.
///
/// [paragraphs] put below one another show what [acpStyledTerminalSpans]
/// returns for the same output.
final class AcpTerminalLines {
  /// Creates a parser that has read nothing.
  AcpTerminalLines({
    required TextStyle baseStyle,
    required AcpAnsiPalette palette,
  }) : _palette = palette,
       _styles = _AnsiStyleCache(baseStyle, palette);

  // A paragraph is laid out again as a whole when one of its lines changes.
  // Few lines keep that cheap; more keep down the number of paragraphs.
  static const _blockLines = 16;
  static const _blockChars = 2048;

  /// Characters that find where the last output goes on in the next.
  static const _probeLength = 256;

  final AcpAnsiPalette _palette;
  final _AnsiStyleCache _styles;
  final _blocks = <_TerminalBlock>[];
  var _raw = '';

  /// Whether [_blocks] belong to [_raw], so that they can be continued.
  var _continues = false;
  var _nextId = 0;
  var _controlLines = 0;
  var _openOscLines = 0;

  // Blanks at the end of a line go once the output has any control character.
  var _trimsLines = false;

  /// The output as paragraphs, without the blank lines that end it.
  List<AcpTerminalParagraph> get paragraphs => _paragraphs;
  var _paragraphs = const <AcpTerminalParagraph>[];

  /// The visible text of all [paragraphs].
  String get text => _paragraphs.map((paragraph) => paragraph.text).join('\n');

  /// Reads [raw], all the output there is now.
  void update(String raw) {
    if (raw == _raw) return;
    final dropped = _continues ? _droppedFrom(_raw, raw) : null;
    if (dropped == null) {
      _readAll(raw);
    } else {
      final kept = _raw.length - dropped;
      _raw = raw;
      if (dropped > 0) _dropStart(dropped);
      // The last line may go on.
      final last = _takeLastLine();
      _readFrom(kept - last.rawLength, last.entryStyle);
      if (_trimsLines != _controlLines > 0) _readAll(raw);
    }
    if (_openOscLines > 0) _readWithOpenOsc(raw);
    _paragraphs = _buildParagraphs();
  }

  /// How many characters at the start of [before] are gone from [after], or
  /// null when [after] does not continue [before].
  static int? _droppedFrom(String before, String after) {
    if (after.startsWith(before)) return 0;
    if (after.length < _probeLength) return null;
    final probe = after.substring(0, _probeLength);
    var from = 0;
    // Any place where all the rest agrees is right. Repetitive output can
    // have some where it does not.
    for (var attempt = 0; attempt < 8; attempt++) {
      final at = before.indexOf(probe, from);
      if (at < 0) return null;
      if (after.startsWith(before.substring(at))) return at;
      from = at + 1;
    }
    return null;
  }

  void _readAll(String raw) {
    _blocks.clear();
    _controlLines = 0;
    _openOscLines = 0;
    _raw = raw;
    _continues = true;
    _trimsLines = _hasControls(raw);
    _readFrom(0, _AnsiCellStyle.plain);
  }

  /// An OSC string can hold line feeds, which only reading all the output at
  /// once tells from those that end a line.
  void _readWithOpenOsc(String raw) {
    _blocks.clear();
    _controlLines = 0;
    _openOscLines = 0;
    _continues = false;
    final replay = _LineReplay(_palette);
    void endLine() {
      final runs = _runsOf(replay.endLine());
      final text = _textOf(runs);
      _addLine(
        _TerminalLine(
          rawLength: text.length,
          entryStyle: _AnsiCellStyle.plain,
          exitStyle: _AnsiCellStyle.plain,
          text: text,
          runs: runs,
          hasControls: true,
        ),
      );
    }

    for (final token in _ansiToken.allMatches(raw)) {
      if (token.group(3) != null) {
        endLine();
      } else {
        replay.add(token);
      }
    }
    endLine();
  }

  void _dropStart(int dropped) {
    var left = dropped;
    while (true) {
      final block = _blocks.first;
      final isOnly = _blocks.length == 1;
      var gone = 0;
      while (gone < block.lines.length - (isOnly ? 1 : 0) &&
          left >= block.lines[gone].rawLength) {
        final line = block.lines[gone++];
        left -= line.rawLength;
        block.rawLength -= line.rawLength;
        _forget(line);
      }
      if (gone < block.lines.length) {
        if (gone > 0) {
          block.lines.removeRange(0, gone);
          block.paragraph = null;
        }
        break;
      }
      _blocks.removeAt(0);
    }
    // The first line may have lost its start, and a style set in what is gone
    // no longer reaches the lines that follow.
    var start = 0;
    var cut = left;
    var style = _AnsiCellStyle.plain;
    for (final block in _blocks) {
      for (var i = 0; i < block.lines.length; i++) {
        final old = block.lines[i];
        if (cut == 0 && old.entryStyle == style) return;
        final end = start + old.rawLength - cut;
        final line = _readLine(start, end, style);
        _forget(old);
        _count(line);
        block
          ..lines[i] = line
          ..rawLength -= cut
          ..paragraph = null;
        cut = 0;
        start = end;
        style = line.exitStyle;
      }
    }
  }

  _TerminalLine _takeLastLine() {
    final block = _blocks.last;
    final line = block.lines.removeLast();
    block
      ..rawLength -= line.rawLength
      ..paragraph = null;
    _forget(line);
    if (block.lines.isEmpty) {
      _blocks.removeLast();
      // Its line comes back, and the paragraph with it.
      _nextId = block.id;
    }
    return line;
  }

  void _addLine(_TerminalLine line) {
    if (_blocks.isEmpty || _blocks.last.isFull) {
      _blocks.add(_TerminalBlock(_nextId++));
    }
    _blocks.last
      ..lines.add(line)
      ..rawLength += line.rawLength
      ..paragraph = null;
    _count(line);
  }

  void _count(_TerminalLine line) {
    if (line.hasControls) _controlLines++;
    if (line.hasOpenOsc) _openOscLines++;
  }

  void _forget(_TerminalLine line) {
    if (line.hasControls) _controlLines--;
    if (line.hasOpenOsc) _openOscLines--;
  }

  void _readFrom(int offset, _AnsiCellStyle entryStyle) {
    var start = offset;
    var style = entryStyle;
    while (true) {
      final feed = _raw.indexOf('\n', start);
      final end = feed < 0 ? _raw.length : feed + 1;
      final line = _readLine(start, end, style);
      _addLine(line);
      if (feed < 0) return;
      start = end;
      style = line.exitStyle;
    }
  }

  _TerminalLine _readLine(int start, int end, _AnsiCellStyle entryStyle) {
    final ended = end > start && _raw.codeUnitAt(end - 1) == 0x0A;
    final raw = _raw.substring(start, ended ? end - 1 : end);
    if (!_hasControls(raw)) {
      final text = _trimsLines ? _withoutEndingBlanks(raw) : raw;
      return _TerminalLine(
        rawLength: end - start,
        entryStyle: entryStyle,
        exitStyle: entryStyle,
        text: text,
        runs: [(text, entryStyle)],
        hasControls: false,
      );
    }
    final replay = _LineReplay(_palette, entryStyle);
    _ansiToken.allMatches(raw).forEach(replay.add);
    final runs = _runsOf(replay.endLine());
    return _TerminalLine(
      rawLength: end - start,
      entryStyle: entryStyle,
      exitStyle: replay.style,
      text: _textOf(runs),
      runs: runs,
      hasControls: true,
      hasOpenOsc: ended && _endsInOsc(raw),
    );
  }

  List<AcpTerminalParagraph> _buildParagraphs() {
    // Blank lines at the end of the output are not shown.
    var last = _blocks.length - 1;
    var lastShown = 0;
    for (; last >= 0; last--) {
      final lines = _blocks[last].lines;
      lastShown = lines.length;
      while (lastShown > 0 && _isBlank(lines[lastShown - 1].text)) {
        lastShown--;
      }
      if (lastShown > 0) break;
    }
    final result = <AcpTerminalParagraph>[];
    var leadingBreaks = 0;
    for (var i = 0; i <= last; i++) {
      final block = _blocks[i];
      // Trimming old output can leave a block with just one empty line.
      // Flutter has no selectable fragment for empty text. Give its line
      // break to the next paragraph so Select All and Copy output agree.
      if (i < last &&
          block.lines.length == 1 &&
          block.lines.single.text.isEmpty) {
        leadingBreaks++;
        continue;
      }
      result.add(
        _paragraphOf(
          block,
          i == last ? lastShown : block.lines.length,
          isLast: i == last,
          leadingBreaks: leadingBreaks,
        ),
      );
      leadingBreaks = 0;
    }
    return List.unmodifiable(result);
  }

  bool _isBlank(String text) =>
      _trimsLines ? text.isEmpty : text.trimRight().isEmpty;

  AcpTerminalParagraph _paragraphOf(
    _TerminalBlock block,
    int shown, {
    required bool isLast,
    required int leadingBreaks,
  }) {
    final built = block.paragraph;
    if (built != null &&
        block._shown == shown &&
        block._last == isLast &&
        block._leadingBreaks == leadingBreaks) {
      return built;
    }
    final text = StringBuffer();
    final writer = _SpanWriter(resolve: _styles.resolve);
    for (var i = 0; i < leadingBreaks; i++) {
      text.write('\n');
      writer.lineFeed();
    }
    for (var i = 0; i < shown; i++) {
      if (i > 0) {
        text.write('\n');
        writer.lineFeed();
      }
      final line = block.lines[i];
      for (final (run, style) in line.runs) {
        // The output ends without blanks, as each line of styled output does.
        final shownRun = isLast && i == shown - 1 && !_trimsLines
            ? run.trimRight()
            : run;
        text.write(shownRun);
        writer.addText(shownRun, style);
      }
    }
    block
      .._leadingBreaks = leadingBreaks
      .._shown = shown
      .._last = isLast;
    return block.paragraph = AcpTerminalParagraph._(
      block.id,
      text.toString(),
      writer.finish(),
    );
  }

  static bool _hasControls(String text) =>
      text.contains('\x1B') || text.contains('\r') || text.contains('\x08');

  static bool _endsInOsc(String line) {
    final start = line.lastIndexOf('\x1B]');
    return start >= 0 &&
        line.indexOf('\x07', start + 2) < 0 &&
        line.indexOf('\x1B', start + 2) < 0;
  }

  static List<(String, _AnsiCellStyle)> _runsOf(List<_AnsiCell> cells) {
    final runs = <(String, _AnsiCellStyle)>[];
    for (var start = 0; start < cells.length;) {
      final style = cells[start].style;
      final runes = <int>[];
      var i = start;
      for (; i < cells.length && cells[i].style == style; i++) {
        runes.add(cells[i].rune);
      }
      runs.add((String.fromCharCodes(runes), style));
      start = i;
    }
    return runs;
  }

  static String _textOf(List<(String, _AnsiCellStyle)> runs) =>
      runs.length == 1 ? runs.single.$1 : runs.map((run) => run.$1).join();

  static String _withoutEndingBlanks(String text) {
    var end = text.length;
    while (end > 0) {
      final unit = text.codeUnitAt(end - 1);
      if (unit != 0x20 && unit != 0x09) break;
      end--;
    }
    return text.substring(0, end);
  }
}

_AnsiCellStyle _applySgr(
  _AnsiCellStyle current,
  String paramsText,
  AcpAnsiPalette palette,
) {
  if (paramsText.isEmpty) return _AnsiCellStyle.plain;
  // A private sequence, such as xterm's `CSI > 4 ; 2 m`, sets no style.
  if (paramsText.startsWith(RegExp('[<-?]'))) return current;
  final rawParts = paramsText.split(';');
  final codes = <int>[for (final part in rawParts) int.tryParse(part) ?? 0];
  var style = current;
  var i = 0;
  while (i < codes.length) {
    if (rawParts[i].contains(':')) {
      style = _applySubParameters(style, rawParts[i], palette);
      i++;
      continue;
    }
    final code = codes[i];
    switch (code) {
      case 0:
        style = _AnsiCellStyle.plain;
      case 1:
        style = style.copyWith(bold: true);
      case 2:
        style = style.copyWith(dim: true);
      case 3:
        style = style.copyWith(italic: true);
      case 4:
        style = style.copyWith(underline: true);
      case 7:
        style = style.copyWith(inverse: true);
      case 9:
        style = style.copyWith(strikethrough: true);
      case 22:
        style = style.copyWith(bold: false, dim: false);
      case 23:
        style = style.copyWith(italic: false);
      case 24:
        style = style.copyWith(underline: false);
      case 27:
        style = style.copyWith(inverse: false);
      case 29:
        style = style.copyWith(strikethrough: false);
      case >= 30 && <= 37:
        style = style.copyWith(fg: palette.normal[code - 30]);
      case 38:
        final parsed = _parseExtendedColor(codes, i + 1, palette);
        if (parsed != null) {
          style = style.copyWith(fg: parsed.$1);
          i += parsed.$2;
        }
      case 39:
        style = style.copyWith(clearFg: true);
      case >= 40 && <= 47:
        style = style.copyWith(bg: palette.normal[code - 40]);
      case 48:
        final parsed = _parseExtendedColor(codes, i + 1, palette);
        if (parsed != null) {
          style = style.copyWith(bg: parsed.$1);
          i += parsed.$2;
        }
      case 49:
        style = style.copyWith(clearBg: true);
      case >= 90 && <= 97:
        style = style.copyWith(fg: palette.bright[code - 90]);
      case >= 100 && <= 107:
        style = style.copyWith(bg: palette.bright[code - 100]);
    }
    i++;
  }
  return style;
}

/// Applies one attribute that carries its values after colons: `4:3` for a
/// curly underline, or `38:5:n` and `38:2:[space]:r:g:b` for a color.
_AnsiCellStyle _applySubParameters(
  _AnsiCellStyle current,
  String part,
  AcpAnsiPalette palette,
) {
  final values = <int>[
    for (final value in part.split(':')) int.tryParse(value) ?? 0,
  ];
  final code = values.first;
  if (code == 4) return current.copyWith(underline: values[1] != 0);
  if (code != 38 && code != 48) return current;
  // The color space is optional, and nothing here depends on it.
  if (values[1] == 2 && values.length > 5) values.removeAt(2);
  final color = _parseExtendedColor(values, 1, palette)?.$1;
  if (color == null) return current;
  return code == 38 ? current.copyWith(fg: color) : current.copyWith(bg: color);
}

(Color, int)? _parseExtendedColor(
  List<int> codes,
  int start,
  AcpAnsiPalette palette,
) {
  if (start >= codes.length) return null;
  final mode = codes[start];
  if (mode == 5 && start + 1 < codes.length) {
    return (palette.color256(codes[start + 1]), 2);
  }
  if (mode == 2 && start + 3 < codes.length) {
    final r = codes[start + 1].clamp(0, 255);
    final g = codes[start + 2].clamp(0, 255);
    final b = codes[start + 3].clamp(0, 255);
    return (Color.fromARGB(255, r, g, b), 4);
  }
  return null;
}
