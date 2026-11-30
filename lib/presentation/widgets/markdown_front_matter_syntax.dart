import 'package:markdown/markdown.dart' as md;

/// Renders YAML front matter as a `yaml` code block.
///
/// CommonMark has no front matter: it reads the opening `---` as a rule and
/// the fields plus the closing `---` as a setext heading, so the metadata
/// shows as a large bold heading. This syntax claims a `---` on the first
/// line of the document, through the next `---` or `...` line, and emits the
/// same `pre > code` element a fenced block does. Without a closing fence it
/// leaves the text to the stock syntaxes.
class MarkdownFrontMatterSyntax extends md.BlockSyntax {
  /// Creates the front matter syntax.
  const MarkdownFrontMatterSyntax();

  static final _open = RegExp(r'^---[ \t]*$');
  static final _close = RegExp(r'^(?:---|\.\.\.)[ \t]*$');

  @override
  RegExp get pattern => _open;

  @override
  bool canParse(md.BlockParser parser) =>
      parser.parentSyntax == null &&
      identical(parser.current, parser.lines.first) &&
      _open.hasMatch(parser.current.content) &&
      parser.lines.skip(1).any((line) => _close.hasMatch(line.content));

  @override
  md.Node parse(md.BlockParser parser) {
    parser.advance();
    final fields = <String>[];
    while (!parser.isDone && !_close.hasMatch(parser.current.content)) {
      fields.add(parser.current.content);
      parser.advance();
    }
    if (!parser.isDone) {
      parser.advance();
    }
    final code = md.Element.text('code', '${fields.join('\n')}\n')
      ..attributes['class'] = 'language-yaml';
    return md.Element('pre', [code]);
  }
}
