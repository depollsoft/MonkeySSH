import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

import 'markdown_front_matter_syntax.dart';

/// Tag of the block that holds what one HTML block converted to.
///
/// The document view registers a block builder for it, so its children lay
/// out like any other run of blocks.
const markdownDocumentHtmlBlockTag = 'monkeyssh-html-block';

/// Tag of a block whose HTML asked to be centered (`align="center"` or
/// `<center>`).
const markdownDocumentCenterTag = 'monkeyssh-center';

/// Inline tag of a GitHub alert's title (`> [!WARNING]`); its `type`
/// attribute holds `note`, `tip`, `important`, `warning` or `caution`.
const markdownDocumentAlertTitleTag = 'monkeyssh-alert-title';

/// Size an HTML `<img>` asked for with its `width` and `height` attributes.
typedef MarkdownDeclaredImageSize = ({double? width, double? height});

/// Heading tags in document order of importance.
const markdownHeadingTags = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};

/// One heading of a parsed document, for the contents sheet and `#` links.
@immutable
class MarkdownDocumentHeading {
  /// Creates a heading entry.
  const MarkdownDocumentHeading({
    required this.level,
    required this.text,
    required this.slug,
  });

  /// Heading level, 1 to 6.
  final int level;

  /// Plain text of the heading.
  final String text;

  /// GitHub-style anchor, unique within the document.
  final String slug;

  @override
  bool operator ==(Object other) =>
      other is MarkdownDocumentHeading &&
      other.level == level &&
      other.text == text &&
      other.slug == slug;

  @override
  int get hashCode => Object.hash(level, text, slug);

  @override
  String toString() => 'h$level "$text" #$slug';
}

/// One image in a parsed document.
@immutable
class MarkdownDocumentImage {
  /// Creates an image entry.
  const MarkdownDocumentImage({
    required this.src,
    required this.linked,
    this.declaredSize,
  });

  /// The `src` as written.
  final String src;

  /// Whether the image sits inside a link, so tapping it follows the link
  /// instead of opening the image.
  final bool linked;

  /// The size an HTML `<img>` asked for with `width` and `height`.
  final MarkdownDeclaredImageSize? declaredSize;

  @override
  bool operator ==(Object other) =>
      other is MarkdownDocumentImage &&
      other.src == src &&
      other.linked == linked &&
      other.declaredSize == declaredSize;

  @override
  int get hashCode => Object.hash(src, linked, declaredSize);

  @override
  String toString() => 'img $src${linked ? ' (linked)' : ''} $declaredSize';
}

/// What the document view needs to know about a document before it renders.
@immutable
class MarkdownDocumentOutline {
  /// Creates an outline.
  const MarkdownDocumentOutline({required this.headings, required this.images});

  /// Every heading, in document order.
  final List<MarkdownDocumentHeading> headings;

  /// Every image the renderer draws through its image builder, in document
  /// order, so each occurrence keeps its own link and size even when two
  /// share a `src`.
  final List<MarkdownDocumentImage> images;

  /// Index of the heading [fragment] names, or null when none matches.
  int? headingIndexForFragment(String fragment) {
    final wanted = fragment.trim().toLowerCase();
    if (wanted.isEmpty) {
      return null;
    }
    final exact = headings.indexWhere((heading) => heading.slug == wanted);
    if (exact >= 0) {
      return exact;
    }
    final slugged = slugifyMarkdownHeading(wanted);
    final loose = headings.indexWhere((heading) => heading.slug == slugged);
    return loose >= 0 ? loose : null;
  }
}

/// GitHub's heading anchor: lower case, punctuation dropped, spaces to `-`.
String slugifyMarkdownHeading(String text) => text
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}\p{M}\s_-]', unicode: true), '')
    .replaceAll(RegExp(r'\s'), '-');

/// Creates the parser syntaxes the document view and its outline share.
///
/// [onParseStart] runs as each parse of a document begins, before any of its
/// nodes exist, so a renderer can match images to the outline's occurrences.
({List<md.BlockSyntax> block, List<md.InlineSyntax> inline})
createMarkdownDocumentSyntaxes({VoidCallback? onParseStart}) {
  const converter = _HtmlToMarkdown();
  return (
    block: [
      if (onParseStart != null) _ParseStartSyntax(onParseStart),
      const MarkdownFrontMatterSyntax(),
      const _MarkdownDocumentHtmlBlockSyntax(converter),
      const _MarkdownDocumentAlertSyntax(),
    ],
    inline: [_MarkdownDocumentInlineHtmlSyntax(converter)],
  );
}

/// The `src` the renderer hands its image builder for [src], or null when
/// it skips the image. It drops a `#WxH` suffix and anything [Uri] rejects.
String? markdownImageBuilderKey(String src) {
  final path = src.split('#').first;
  return Uri.tryParse(path)?.toString();
}

/// Parses [data] the way the document view does and reads its outline.
MarkdownDocumentOutline parseMarkdownDocumentOutline(String data) {
  final syntaxes = createMarkdownDocumentSyntaxes();
  final document = md.Document(
    blockSyntaxes: syntaxes.block,
    inlineSyntaxes: syntaxes.inline,
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
  );
  // Split lines the way the renderer does (`\n`, `\r\n` and bare `\r`), so
  // both parses see the same blocks and heading indices line up.
  final nodes = document.parseLines(const LineSplitter().convert(data));
  final headings = <MarkdownDocumentHeading>[];
  // GitHub's slugger: a repeated slug takes the next free numeric suffix,
  // so `Step`, `Step`, `Step 1` become `step`, `step-1`, `step-1-1`.
  final slugOccurrences = <String, int>{};
  final images = <MarkdownDocumentImage>[];

  void visit(md.Node node, {required bool insideLink}) {
    if (node is! md.Element) {
      return;
    }
    final tag = node.tag;
    if (markdownHeadingTags.contains(tag)) {
      final text = node.textContent.trim();
      final base = slugifyMarkdownHeading(text);
      var slug = base;
      while (slugOccurrences.containsKey(slug)) {
        final next = slugOccurrences[base]! + 1;
        slugOccurrences[base] = next;
        slug = '$base-$next';
      }
      slugOccurrences[slug] = 0;
      headings.add(
        MarkdownDocumentHeading(
          level: int.parse(tag.substring(1)),
          text: text,
          slug: slug,
        ),
      );
    }
    final src = node.attributes['src'];
    if (tag == 'img' && src != null && markdownImageBuilderKey(src) != null) {
      final width = double.tryParse(node.attributes['width'] ?? '');
      final height = double.tryParse(node.attributes['height'] ?? '');
      images.add(
        MarkdownDocumentImage(
          src: src,
          linked: insideLink,
          declaredSize: width == null && height == null
              ? null
              : (width: width, height: height),
        ),
      );
    }
    for (final child in node.children ?? const <md.Node>[]) {
      visit(child, insideLink: insideLink || tag == 'a');
    }
  }

  for (final node in nodes) {
    visit(node, insideLink: false);
  }
  return MarkdownDocumentOutline(
    headings: List.unmodifiable(headings),
    images: List.unmodifiable(images),
  );
}

/// Never parses a line; it only notices that a new parse has begun. Every
/// parse makes a new [md.Document], and its first line is offered to the
/// syntaxes in order, this one first.
class _ParseStartSyntax extends md.BlockSyntax {
  _ParseStartSyntax(this._onParseStart);

  final VoidCallback _onParseStart;
  md.Document? _document;

  @override
  RegExp get pattern => RegExp('(?!)');

  @override
  bool canParse(md.BlockParser parser) {
    if (!identical(parser.document, _document)) {
      _document = parser.document;
      _onParseStart();
    }
    return false;
  }

  @override
  md.Node? parse(md.BlockParser parser) => null;
}

/// Renders the HTML blocks READMEs use (`<p align>`, `<img>`, `<details>`)
/// instead of dropping them, which is what the renderer does with raw HTML.
class _MarkdownDocumentHtmlBlockSyntax extends md.HtmlBlockSyntax {
  const _MarkdownDocumentHtmlBlockSyntax(this._converter);

  final _HtmlToMarkdown _converter;

  @override
  md.Node parse(md.BlockParser parser) {
    final source = parseChildLines(parser)
        .map((line) => line.content)
        .join('\n');
    final nodes = _converter.blocks(html_parser.parseFragment(source).nodes);
    if (nodes.isEmpty) {
      // Text directly under the document root renders nothing.
      return md.Text('');
    }
    return nodes.length == 1
        ? nodes.single
        : md.Element(markdownDocumentHtmlBlockTag, nodes);
  }
}

/// Turns GitHub alerts (`> [!NOTE]`) into a block quote led by a title that
/// keeps the alert's type, so a warning does not read like a note.
class _MarkdownDocumentAlertSyntax extends md.AlertBlockSyntax {
  const _MarkdownDocumentAlertSyntax();

  @override
  md.Node parse(md.BlockParser parser) {
    final alert = super.parse(parser) as md.Element;
    final children = alert.children ?? const <md.Node>[];
    if (children.isEmpty) {
      return md.Element('blockquote', const []);
    }
    final type =
        RegExp(r'markdown-alert-(\w+)')
            .firstMatch(alert.attributes['class'] ?? '')
            ?.group(1) ??
        'note';
    final title = md.Element(markdownDocumentAlertTitleTag, [
      md.Text(children.first.textContent),
    ])..attributes['type'] = type;
    return md.Element('blockquote', [
      md.Element('p', [title]),
      ...children.skip(1),
    ]);
  }
}

/// Inline HTML inside Markdown text: images, line breaks, links, emphasis and
/// keys become Markdown nodes, comments and layout tags disappear. Anything
/// else falls through to the stock syntax, which keeps it as text.
class _MarkdownDocumentInlineHtmlSyntax extends md.InlineSyntax {
  _MarkdownDocumentInlineHtmlSyntax(this._converter)
    : super(_pattern, startCharacter: 0x3C, caseSensitive: false);

  static const _pairedTags =
      'a|b|strong|i|em|code|kbd|sub|sup|span|small|ins|mark|s|del|strike|u|'
      'tt|samp|var|abbr|cite|q|picture|font';
  static const _voidTags = 'img|br|source|wbr';
  static const _strippedTags =
      'p|div|center|span|details|summary|picture|section|article|header|'
      'footer|figure|figcaption|font|small|sup|sub|ins|mark|u|nav|aside|main|'
      'table|thead|tbody|tr|td|th|ul|ol|li|h[1-6]|hr|a|b|strong|i|em|code|kbd';
  static const _pattern =
      r'<!--[\s\S]*?-->'
      '|<($_pairedTags)\\b[^>]*>[\\s\\S]*?</\\1\\s*>'
      '|<(?:$_voidTags)\\b[^>]*/?>'
      '|</?(?:$_strippedTags)\\b[^>]*>';

  final _HtmlToMarkdown _converter;

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final source = match[0]!;
    if (!source.startsWith('<!--')) {
      final nodes = _converter.inline(html_parser.parseFragment(source).nodes);
      for (final node in nodes) {
        parser.addNode(node);
      }
    }
    return true;
  }
}

class _HtmlToMarkdown {
  const _HtmlToMarkdown();

  static const _dropped = {
    'script',
    'style',
    'template',
    'head',
    'title',
    'meta',
    'link',
    'iframe',
    'video',
    'audio',
    'object',
    'embed',
    'noscript',
    'svg',
    'math',
    'form',
    'input',
    'button',
    'select',
    'textarea',
    'source',
    'track',
    'canvas',
  };

  static const _containers = {
    'div',
    'center',
    'section',
    'article',
    'header',
    'footer',
    'main',
    'nav',
    'aside',
    'figure',
    'details',
    'table',
    'thead',
    'tbody',
    'tfoot',
    'tr',
    'dl',
    'html',
    'body',
  };

  static const _paragraphs = {'p', 'figcaption', 'td', 'th', 'dt', 'dd'};

  static const _blockTags = {
    ..._containers,
    ..._paragraphs,
    ...markdownHeadingTags,
    'blockquote',
    'pre',
    'ul',
    'ol',
    'hr',
    'summary',
  };

  List<md.Node> blocks(Iterable<dom.Node> nodes) {
    final out = <md.Node>[];
    var run = <md.Node>[];
    void flush() {
      final trimmed = _trim(run);
      if (trimmed.isNotEmpty) {
        out.add(md.Element('p', trimmed));
      }
      run = <md.Node>[];
    }

    for (final node in nodes) {
      if (node is dom.Element) {
        final tag = node.localName ?? '';
        if (_dropped.contains(tag)) {
          continue;
        }
        if (_blockTags.contains(tag)) {
          flush();
          out.addAll(_block(node, tag));
          continue;
        }
      }
      run.addAll(_inlineNode(node));
    }
    flush();
    return out;
  }

  List<md.Node> inline(Iterable<dom.Node> nodes) => [
    for (final node in nodes) ..._inlineNode(node),
  ];

  List<md.Node> _block(dom.Element element, String tag) {
    final nodes = _blockContent(element, tag);
    final centered =
        tag == 'center' ||
        element.attributes['align']?.trim().toLowerCase() == 'center';
    return centered && nodes.isNotEmpty
        ? [md.Element(markdownDocumentCenterTag, nodes)]
        : nodes;
  }

  List<md.Node> _blockContent(dom.Element element, String tag) {
    if (markdownHeadingTags.contains(tag)) {
      final children = _trim(inline(element.nodes));
      return children.isEmpty ? const [] : [md.Element(tag, children)];
    }
    if (_paragraphs.contains(tag)) {
      // A paragraph that holds blocks (an HTML table cell with a list, say)
      // lays them out in order.
      return blocks(element.nodes);
    }
    switch (tag) {
      case 'pre':
        return [
          md.Element('pre', [md.Element.text('code', element.text)]),
        ];
      case 'blockquote':
        return [md.Element('blockquote', blocks(element.nodes))];
      case 'ul' || 'ol':
        final items = [
          for (final item in element.children)
            if (item.localName == 'li')
              md.Element('li', _trim(inline(item.nodes))),
        ];
        return items.isEmpty ? const [] : [md.Element(tag, items)];
      case 'hr':
        return [md.Element.empty('hr')];
      case 'summary':
        final children = _trim(inline(element.nodes));
        return children.isEmpty
            ? const []
            : [
                md.Element('p', [md.Element('strong', children)]),
              ];
    }
    return blocks(element.nodes);
  }

  List<md.Node> _inlineNode(dom.Node node) {
    if (node is dom.Text) {
      final text = node.text.replaceAll(RegExp(r'\s+'), ' ');
      return text.isEmpty ? const [] : [md.Text(text)];
    }
    if (node is! dom.Element) {
      return const [];
    }
    final tag = node.localName ?? '';
    if (_dropped.contains(tag)) {
      return const [];
    }
    final attributes = node.attributes;
    switch (tag) {
      case 'img':
        final src = attributes['src']?.trim();
        if (src == null || src.isEmpty) {
          return const [];
        }
        final width = _dimension(attributes['width']);
        final height = _dimension(attributes['height']);
        final image = md.Element.empty('img')..attributes['src'] = src;
        if (width != null) {
          image.attributes['width'] = '$width';
        }
        if (height != null) {
          image.attributes['height'] = '$height';
        }
        final alt = attributes['alt'];
        if (alt != null && alt.isNotEmpty) {
          image.attributes['alt'] = alt;
        }
        final title = attributes['title'];
        if (title != null && title.isNotEmpty) {
          image.attributes['title'] = title;
        }
        return [image];
      case 'br':
        return [md.Element.empty('br')];
      case 'a':
        final children = inline(node.nodes);
        final href = attributes['href']?.trim();
        if (href == null || href.isEmpty || children.isEmpty) {
          return children;
        }
        final link = md.Element('a', children)..attributes['href'] = href;
        final title = attributes['title'];
        if (title != null && title.isNotEmpty) {
          link.attributes['title'] = title;
        }
        return [link];
      case 'strong' || 'b':
        return _wrap('strong', node);
      case 'em' || 'i' || 'cite' || 'dfn':
        return _wrap('em', node);
      case 'del' || 's' || 'strike':
        return _wrap('del', node);
      case 'code' || 'kbd' || 'samp' || 'tt' || 'var':
        final text = node.text;
        return text.isEmpty ? const [] : [md.Element.text('code', text)];
    }
    return inline(node.nodes);
  }

  List<md.Node> _wrap(String tag, dom.Element element) {
    final children = inline(element.nodes);
    return children.isEmpty ? const [] : [md.Element(tag, children)];
  }

  static double? _dimension(String? value) {
    if (value == null) {
      return null;
    }
    final match = RegExp(r'^\s*(\d+(?:\.\d+)?)\s*(px)?\s*$').firstMatch(value);
    final parsed = match == null ? null : double.tryParse(match[1]!);
    return parsed == null || parsed <= 0 ? null : parsed;
  }

  /// Drops leading and trailing whitespace so a block's indentation does not
  /// become a visible space.
  static List<md.Node> _trim(List<md.Node> nodes) {
    final out = [...nodes];
    while (out.isNotEmpty && _isBlank(out.first)) {
      out.removeAt(0);
    }
    while (out.isNotEmpty && _isBlank(out.last)) {
      out.removeLast();
    }
    if (out.isNotEmpty && out.first is md.Text) {
      out[0] = md.Text((out.first as md.Text).text.trimLeft());
    }
    if (out.isNotEmpty && out.last is md.Text) {
      out[out.length - 1] = md.Text((out.last as md.Text).text.trimRight());
    }
    return out;
  }

  static bool _isBlank(md.Node node) =>
      node is md.Text && node.text.trim().isEmpty;
}
