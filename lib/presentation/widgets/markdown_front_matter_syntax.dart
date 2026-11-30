import 'package:markdown/markdown.dart' as md;
import 'package:yaml/yaml.dart';

/// Renders YAML front matter as a `yaml` code block.
///
/// CommonMark has no front matter: it reads the opening `---` as a rule and
/// the fields plus the closing `---` as a setext heading, so the metadata
/// shows as a large bold heading. This syntax claims a `---` on the first
/// line of the document, through the next `---` or `...` line, and emits the
/// same `pre > code` element a fenced block does.
///
/// It only claims a block that parses as a YAML mapping. A document that
/// opens with a rule and has another divider further down keeps its stock
/// parse, as does a leading rule with no closing fence.
class MarkdownFrontMatterSyntax extends md.BlockSyntax {
  /// Creates the front matter syntax.
  const MarkdownFrontMatterSyntax();

  static final _open = RegExp(r'^---[ \t]*$');
  static final _close = RegExp(r'^(?:---|\.\.\.)[ \t]*$');

  @override
  RegExp get pattern => _open;

  @override
  bool canParse(md.BlockParser parser) {
    if (parser.parentSyntax != null ||
        !identical(parser.current, parser.lines.first) ||
        !_open.hasMatch(parser.current.content)) {
      return false;
    }
    final fields = _fields(parser.lines);
    return fields != null && _isMapping(fields);
  }

  @override
  md.Node parse(md.BlockParser parser) {
    final fields = _fields(parser.lines)!;
    // The opening fence, the fields and the closing fence.
    for (var i = 0; i < fields.length + 2; i++) {
      parser.advance();
    }
    final code = md.Element.text('code', '${fields.join('\n')}\n')
      ..attributes['class'] = 'language-yaml';
    return md.Element('pre', [code]);
  }

  /// The lines between the opening fence and the first closing fence, or
  /// null when the block never closes.
  static List<String>? _fields(List<md.Line> lines) {
    final fields = <String>[];
    for (final line in lines.skip(1)) {
      if (_close.hasMatch(line.content)) {
        return fields;
      }
      fields.add(line.content);
    }
    return null;
  }

  static bool _isMapping(List<String> fields) {
    try {
      return loadYaml(fields.join('\n')) is YamlMap;
    } on YamlException {
      return false;
    }
  }
}
