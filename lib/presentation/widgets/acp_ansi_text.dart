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
  var line = <_AnsiCell>[];
  var cursor = 0;
  var style = _AnsiCellStyle.plain;

  void writeRune(int rune) {
    while (line.length < cursor) {
      line.add(const _AnsiCell(0x20, _AnsiCellStyle.plain));
    }
    final cell = _AnsiCell(rune, style);
    if (cursor < line.length) {
      line[cursor] = cell;
    } else {
      line.add(cell);
    }
    cursor++;
  }

  List<_AnsiCell> trimLineRight(List<_AnsiCell> cells) {
    var end = cells.length;
    while (end > 0) {
      final rune = cells[end - 1].rune;
      if (rune == 0x20 || rune == 0x09) {
        end--;
      } else {
        break;
      }
    }
    return end == cells.length ? cells : cells.sublist(0, end);
  }

  for (final token in _ansiToken.allMatches(raw)) {
    final finalByte = token.group(2);
    if (finalByte != null) {
      final paramsText = token.group(1) ?? '';
      if (finalByte == 'm') {
        style = _applySgr(style, paramsText, palette);
        continue;
      }
      final count = int.tryParse(paramsText.split(';').first) ?? 0;
      switch (finalByte) {
        case 'K':
          switch (count) {
            case 0:
              if (cursor < line.length) line = line.sublist(0, cursor);
            case 1:
              for (var i = 0; i <= cursor && i < line.length; i++) {
                line[i] = const _AnsiCell(0x20, _AnsiCellStyle.plain);
              }
            case 2:
              line = <_AnsiCell>[];
          }
        case 'G':
          cursor = ((count < 1 ? 1 : count) - 1).clamp(0, _kMaxAnsiColumn);
        case 'C':
          cursor = (cursor + (count < 1 ? 1 : count)).clamp(0, _kMaxAnsiColumn);
        case 'D':
          cursor -= count < 1 ? 1 : count;
          if (cursor < 0) cursor = 0;
      }
    } else if (token.group(3) != null) {
      lines.add(trimLineRight(line));
      line = <_AnsiCell>[];
      cursor = 0;
    } else if (token.group(4) != null) {
      cursor = 0;
    } else if (token.group(5) != null) {
      if (cursor > 0) cursor--;
    } else if (token.group(6) case final text?) {
      text.runes.forEach(writeRune);
    }
  }
  lines.add(trimLineRight(line));

  if (trimTrailing) {
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
  }
  if (lines.isEmpty) return const <TextSpan>[];

  final resolvedCache = <_AnsiCellStyle, TextStyle>{};
  TextStyle resolveStyle(_AnsiCellStyle cellStyle) => resolvedCache.putIfAbsent(
    cellStyle,
    () => cellStyle.resolve(baseStyle, palette),
  );

  final spans = <TextSpan>[];
  var currentStyle = _AnsiCellStyle.plain;
  final run = StringBuffer();

  void flush() {
    if (run.isEmpty) return;
    spans.add(
      TextSpan(text: run.toString(), style: resolveStyle(currentStyle)),
    );
    run.clear();
  }

  for (var lineIndex = 0; lineIndex < lines.length; lineIndex++) {
    if (lineIndex > 0) {
      if (currentStyle != _AnsiCellStyle.plain) {
        flush();
        currentStyle = _AnsiCellStyle.plain;
      }
      run.write('\n');
    }
    for (final cell in lines[lineIndex]) {
      if (cell.style != currentStyle) {
        flush();
        currentStyle = cell.style;
      }
      run.writeCharCode(cell.rune);
    }
  }
  flush();
  return spans;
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
