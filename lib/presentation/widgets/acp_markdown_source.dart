import 'package:markdown/markdown.dart' as md;

final _fencePattern = RegExp('^ {0,3}(`{3,}|~{3,})');

/// Tracks fenced code in both the editable draft and virtual transcript.
/// A closing fence may be longer than its opener, but may have no info string.
String? acpMarkdownFenceAfterLine(String line, String? current) {
  final match = _fencePattern.firstMatch(line);
  if (match == null) return current;
  final marker = match[1]!;
  if (current != null) {
    return marker.startsWith(current) &&
            line.substring(match.end).trim().isEmpty
        ? null
        : current;
  }
  if (marker.startsWith('`') && line.contains('`', match.end)) return null;
  return marker;
}

/// Parses inline Markdown while retaining delimiters, escapes and link targets.
/// The composer and the virtual splitter both need exact source offsets.
List<md.Node> parseAcpMarkdownSourceInlines(String source) =>
    _inline.parseInline(source);

// Only enable inline rules that preserve every source character. In
// particular, escapes and HTML entities must never be unescaped in the source.
final _inline = md.Document(
  encodeHtml: false,
  withDefaultInlineSyntaxes: false,
  inlineSyntaxes: [
    md.TextSyntax(r'[^\\`*~_!\[\]]+'),
    md.TextSyntax(r'\\.'),
    _SourceCode(),
    _SourceLink(image: true),
    _SourceLink(image: false),
    _SourceEmphasis('*'),
    _SourceEmphasis('_'),
    _SourceEmphasis('~'),
  ],
);

class _SourceCode extends md.CodeSyntax {
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('code', match[0]!));
    return true;
  }
}

class _SourceLink extends md.LinkSyntax {
  _SourceLink({required bool image})
    : super(
        pattern: image ? r'!\[' : r'\[',
        startCharacter: (image ? '!' : '[').codeUnitAt(0),
      );

  @override
  Iterable<md.Node>? close(
    md.InlineParser parser,
    md.SimpleDelimiter opener,
    md.Delimiter? closer, {
    required List<md.Node> Function() getChildren,
    String? tag,
  }) {
    final link = super.close(
      parser,
      opener,
      closer,
      tag: tag,
      getChildren: getChildren,
    );
    if (link == null) return null;
    final raw = parser.source.substring(
      opener.endPos - opener.length,
      parser.pos + 1,
    );
    return [md.Element.text('link', raw)];
  }
}

// Use the Markdown parser's delimiter pairing so nested emphasis works and
// underscores in identifiers stay literal. Put the markers back in the tree.
class _SourceEmphasis extends md.DelimiterSyntax {
  _SourceEmphasis(String marker)
    : super(
        '${RegExp.escape(marker)}+',
        startCharacter: marker.codeUnitAt(0),
        requiresDelimiterRun: true,
        allowIntraWord: marker != '_',
        tags: marker == '~'
            ? [md.DelimiterTag('del', 2)]
            : [md.DelimiterTag('em', 1), md.DelimiterTag('strong', 2)],
      );

  @override
  Iterable<md.Node> close(
    md.InlineParser parser,
    md.Delimiter opener,
    md.Delimiter closer, {
    required String tag,
    required List<md.Node> Function() getChildren,
  }) {
    final marker = md.Element.text(
      'marker',
      String.fromCharCode(opener.char) * (tag == 'em' ? 1 : 2),
    );
    return [
      md.Element('span', [marker, md.Element(tag, getChildren()), marker]),
    ];
  }
}
