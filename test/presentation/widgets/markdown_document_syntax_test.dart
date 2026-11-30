// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:monkeyssh/presentation/widgets/markdown_document_syntax.dart';

/// Parses [data] the way the document view does.
List<md.Node> _parse(String data) {
  final syntaxes = createMarkdownDocumentSyntaxes();
  return md.Document(
    blockSyntaxes: syntaxes.block,
    inlineSyntaxes: syntaxes.inline,
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
  ).parseLines(data.split('\n'));
}

/// A compact, order-preserving description of [node]: `tag{attrs}[children]`
/// for elements and quoted text for text.
String _describe(md.Node node) {
  if (node is md.Text) {
    return jsonEncode(node.text);
  }
  if (node is! md.Element) {
    return '?';
  }
  final attributes = node.attributes.isEmpty
      ? ''
      : '{${node.attributes.entries.map((e) => '${e.key}=${e.value}').join(' ')}}';
  final children = node.children;
  return '${node.tag}$attributes'
      '${children == null ? '' : '[${children.map(_describe).join(', ')}]'}';
}

/// Describes the blocks of [data], leaving out the empty text an HTML block
/// that converts to nothing leaves behind.
List<String> _blocks(String data) => [
  for (final node in _parse(data))
    if (!(node is md.Text && node.text.isEmpty)) _describe(node),
];

String _plainText(List<md.Node> nodes) =>
    nodes.map((node) => node.textContent).join('\n');

void main() {
  group('front matter', () {
    test('renders leading YAML front matter as a yaml code block', () {
      expect(_blocks('---\ntitle: Notes\ntags: [a, b]\n---\n\n# Notes'), [
        r'pre[code{class=language-yaml}["title: Notes\ntags: [a, b]\n"]]',
        'h1["Notes"]',
      ]);
    });

    test('accepts a ... closing fence', () {
      expect(_blocks('---\ntitle: Notes\n...\nBody'), [
        r'pre[code{class=language-yaml}["title: Notes\n"]]',
        'p["Body"]',
      ]);
    });

    test('keeps its fields out of the outline', () {
      final outline = parseMarkdownDocumentOutline(
        '---\ntitle: Notes\n---\n\n# Notes',
      );
      expect(outline.headings.map((h) => h.text), ['Notes']);
    });

    test('splits outline lines like the renderer, bare CR included', () {
      final outline = parseMarkdownDocumentOutline(
        '---\rtitle: Notes\n# Metadata heading\r\n---\n\n# Visible',
      );
      expect(outline.headings.map((h) => h.text), ['Visible']);
    });

    test('leaves a rule that does not open the document alone', () {
      expect(_blocks('Intro\n\n---\ntitle: x\n---'), [
        'p["Intro"]',
        'hr',
        'h2["title: x"]',
      ]);
    });

    test('leaves Markdown between a leading rule and a divider alone', () {
      const data =
          '---\n\n# Introduction\n\n![Diagram](diagram.png)\n\n---\n\n'
          '# Details';
      expect(_blocks(data), [
        'hr',
        'h1["Introduction"]',
        'p[img{src=diagram.png alt=Diagram}]',
        'hr',
        'h1["Details"]',
      ]);
      expect(parseMarkdownDocumentOutline(data).headings.map((h) => h.text), [
        'Introduction',
        'Details',
      ]);
    });

    test('leaves a block that is not a YAML mapping alone', () {
      expect(_blocks('---\nJust a sentence.\n---'), [
        'hr',
        'h2["Just a sentence."]',
      ]);
      expect(_blocks('---\n---\nBody'), ['hr', 'hr', 'p["Body"]']);
    });

    test('leaves an unclosed leading rule alone', () {
      expect(_blocks('---\nJust text'), ['hr', 'p["Just text"]']);
    });
  });

  group('slugifyMarkdownHeading', () {
    for (final (text, slug) in [
      ('Installation', 'installation'),
      ('Hello, World!', 'hello-world'),
      ('C++ & Rust', 'c--rust'),
      ('  Trim me  ', 'trim-me'),
      ('snake_case-name', 'snake_case-name'),
      ('Version 2.0 (beta)', 'version-20-beta'),
      ('Café ünïcode', 'café-ünïcode'),
      ('日本語 見出し', '日本語-見出し'),
      ('🚀 Launch', '-launch'),
      ('Ελληνικά Κεφαλίδα', 'ελληνικά-κεφαλίδα'),
    ]) {
      test('"$text" becomes "$slug"', () {
        expect(slugifyMarkdownHeading(text), slug);
      });
    }
  });

  group('parseMarkdownDocumentOutline', () {
    test('lists every heading in document order with its level', () {
      final outline = parseMarkdownDocumentOutline('''
# tidewater

Intro.

## Install

Setext title
------------

#### Deep heading
''');
      expect(outline.headings, const [
        MarkdownDocumentHeading(level: 1, text: 'tidewater', slug: 'tidewater'),
        MarkdownDocumentHeading(level: 2, text: 'Install', slug: 'install'),
        MarkdownDocumentHeading(
          level: 2,
          text: 'Setext title',
          slug: 'setext-title',
        ),
        MarkdownDocumentHeading(
          level: 4,
          text: 'Deep heading',
          slug: 'deep-heading',
        ),
      ]);
    });

    test('numbers repeated headings the way GitHub does', () {
      final outline = parseMarkdownDocumentOutline(
        '## Usage\n\ntext\n\n## Usage\n\n### Usage\n',
      );
      expect(outline.headings.map((heading) => heading.slug), [
        'usage',
        'usage-1',
        'usage-2',
      ]);
    });

    test('keeps a numbered slug unique when a heading already uses it', () {
      // GitHub (github-slugger) gives `step`, `step-1`, `step-1-1`.
      final outline = parseMarkdownDocumentOutline(
        '## Step\n\n## Step\n\n## Step 1\n',
      );
      final slugs = outline.headings.map((heading) => heading.slug).toList();
      expect(slugs.toSet(), hasLength(slugs.length));
      expect(slugs, ['step', 'step-1', 'step-1-1']);
    });

    test('reads plain text from formatted headings', () {
      final outline = parseMarkdownDocumentOutline(
        '## The `tide` **CLI** [docs](x.md)\n',
      );
      expect(
        outline.headings.single,
        const MarkdownDocumentHeading(
          level: 2,
          text: 'The tide CLI docs',
          slug: 'the-tide-cli-docs',
        ),
      );
    });

    test('slugs unicode headings', () {
      final outline = parseMarkdownDocumentOutline('# Café ünïcode\n\n# 日本語\n');
      expect(outline.headings.map((heading) => heading.slug), [
        'café-ünïcode',
        '日本語',
      ]);
    });

    test('finds headings inside HTML blocks', () {
      final outline = parseMarkdownDocumentOutline(
        '<div align="center">\n<h1>tidewater</h1>\n</div>\n\n## Next\n',
      );
      expect(outline.headings.map((heading) => heading.text), [
        'tidewater',
        'Next',
      ]);
      expect(outline.headings.first.level, 1);
    });

    test('splits CRLF line endings', () {
      final outline = parseMarkdownDocumentOutline('# One\r\n\r\n# Two\r\n');
      expect(outline.headings.map((heading) => heading.text), ['One', 'Two']);
    });

    test('an empty document has no headings', () {
      final outline = parseMarkdownDocumentOutline('');
      expect(outline.headings, isEmpty);
      expect(outline.images, isEmpty);
    });

    group('headingIndexForFragment', () {
      final outline = parseMarkdownDocumentOutline('''
# Title

## Usage

## Usage

## Hello World
''');

      for (final (fragment, index) in [
        ('title', 0),
        ('usage', 1),
        ('usage-1', 2),
        ('USAGE', 1),
        ('  usage  ', 1),
        ('hello-world', 3),
        ('Hello World', 3),
        ('hello world!', 3),
      ]) {
        test('"$fragment" names heading $index', () {
          expect(outline.headingIndexForFragment(fragment), index);
        });
      }

      for (final fragment in ['', '   ', 'missing', 'usage-2']) {
        test('"$fragment" names no heading', () {
          expect(outline.headingIndexForFragment(fragment), isNull);
        });
      }
    });

    test('collects images that sit inside links', () {
      final outline = parseMarkdownDocumentOutline('''
[![build](https://img.shields.io/badge/build-passing-green.svg)](https://ci.example.com)

![screenshot](docs/shot.png)

See <a href="LICENSE"><img src="docs/license.svg" alt="license"></a> for terms.

<p align="center">
  <a href="https://example.com"><img src="docs/logo.png" width="88"></a>
</p>
''');
      expect(
        [for (final image in outline.images) (image.src, image.linked)],
        [
          ('https://img.shields.io/badge/build-passing-green.svg', true),
          ('docs/shot.png', false),
          ('docs/license.svg', true),
          ('docs/logo.png', true),
        ],
      );
    });

    test('records the sizes HTML images declare', () {
      final outline = parseMarkdownDocumentOutline('''
<p align="center">
  <img src="docs/logo.png" width="88" alt="logo">
</p>

Inline <img src="icon.png" width="16" height="16.5"> icon, a
<img src="tall.png" height="32px"> tall one, a
<img src="half.png" width="50%"> relative one, a
<img src="zero.png" width="0"> zero one, and ![md](plain.png).
''');
      expect(
        [for (final image in outline.images) (image.src, image.declaredSize)],
        [
          ('docs/logo.png', (width: 88.0, height: null)),
          ('icon.png', (width: 16.0, height: 16.5)),
          ('tall.png', (width: null, height: 32.0)),
          ('half.png', null),
          ('zero.png', null),
          ('plain.png', null),
        ],
      );
    });

    test('keeps link and size per occurrence of a shared source', () {
      final outline = parseMarkdownDocumentOutline('''
[![logo](logo.png)](guide.md)

![logo](logo.png)

<img src="logo.png" width="40">
''');
      expect(outline.images, const [
        MarkdownDocumentImage(src: 'logo.png', linked: true),
        MarkdownDocumentImage(src: 'logo.png', linked: false),
        MarkdownDocumentImage(
          src: 'logo.png',
          linked: false,
          declaredSize: (width: 40.0, height: null),
        ),
      ]);
    });
  });

  group('createMarkdownDocumentSyntaxes', () {
    test('puts the size an <img> declares on its element', () {
      expect(_blocks('<img src="a.png" width="10" height="20">'), [
        'p[img{src=a.png width=10.0 height=20.0}]',
      ]);
    });

    test('reports each parse start before any node is built', () {
      var starts = 0;
      final syntaxes = createMarkdownDocumentSyntaxes(
        onParseStart: () => starts++,
      );
      for (var i = 0; i < 2; i++) {
        md.Document(
          blockSyntaxes: syntaxes.block,
          inlineSyntaxes: syntaxes.inline,
          extensionSet: md.ExtensionSet.gitHubFlavored,
          encodeHtml: false,
        ).parseLines(['# One', '', '> quote', '', '- item']);
      }
      expect(starts, 2);
    });

    group('HTML blocks', () {
      test('a centered logo block becomes a centered paragraph', () {
        expect(
          _blocks('''
<p align="center">
  <img src="docs/logo.png" width="88" alt="tidewater logo">
</p>
'''),
          [
            [
              '$markdownDocumentCenterTag[p[img{src=docs/logo.png ',
              'width=88.0 alt=tidewater logo}]]',
            ].join(),
          ],
        );
      });

      test('a centered div keeps its heading and paragraphs', () {
        expect(
          _blocks('''
<div align="center">
<h1>tidewater</h1>
<p>Queue prompts <b>per repo</b>.</p>
</div>
'''),
          [
            [
              '$markdownDocumentCenterTag[',
              'h1["tidewater"], ',
              'p["Queue prompts ", strong["per repo"], "."]]',
            ].join(),
          ],
        );
      });

      test('<center> centers its content', () {
        expect(_blocks('<center>Hi there</center>'), [
          '$markdownDocumentCenterTag[p["Hi there"]]',
        ]);
      });

      test('several blocks share one container', () {
        expect(
          _blocks('<details><summary>More</summary>Hidden text</details>'),
          ['$markdownDocumentHtmlBlockTag[p[strong["More"]], p["Hidden text"]]'],
        );
      });

      test('<details> shows its summary in bold and its Markdown body', () {
        expect(
          _blocks('''
<details>
<summary>Show the flags</summary>

Use `--follow` to stream.

</details>
'''),
          [
            'p[strong["Show the flags"]]',
            'p["Use ", code["--follow"], " to stream."]',
          ],
        );
      });

      test('comments vanish', () {
        final nodes = _parse('''
<!-- badges: start -->

Text after.

<!--
TODO: secret plan
-->

Inline <!-- hidden note --> comment.
''');
        expect(_plainText(nodes), isNot(contains('badges')));
        expect(_plainText(nodes), isNot(contains('secret')));
        expect(_plainText(nodes), isNot(contains('hidden')));
        expect(_plainText(nodes), contains('Text after.'));
        expect(_plainText(nodes), contains('Inline'));
        expect(_plainText(nodes), contains('comment.'));
      });

      test('<pre> keeps its text as a code block', () {
        final nodes = _parse('<pre>\nline 1\n  line 2\n</pre>');
        final pre = nodes.whereType<md.Element>().single;
        expect(pre.tag, 'pre');
        expect((pre.children!.single as md.Element).tag, 'code');
        expect(pre.textContent, 'line 1\n  line 2\n');
      });

      test('scripts and other active content are dropped', () {
        final nodes = _parse('''
<script>alert(1)</script>

<div><style>p { color: red }</style><iframe src="x"></iframe>Visible</div>
''');
        expect(_plainText(nodes), isNot(contains('alert')));
        expect(_plainText(nodes), isNot(contains('color')));
        expect(_blocks('<div><script>x()</script>Visible</div>'), [
          'p["Visible"]',
        ]);
      });

      test('lists, quotes, rules and line breaks convert', () {
        expect(
          _blocks('''
<ul>
<li>one</li>
<li><b>two</b></li>
</ul>
'''),
          ['ul[li["one"], li[strong["two"]]]'],
        );
        expect(_blocks('<blockquote>Quoted</blockquote>'), [
          'blockquote[p["Quoted"]]',
        ]);
        expect(_blocks('<hr>'), ['hr']);
        expect(_blocks('<p>Line one<br>line two</p>'), [
          'p["Line one", br, "line two"]',
        ]);
      });

      test('HTML links keep their href and title', () {
        expect(
          _blocks('<p><a href="docs/guide.md" title="Guide">the guide</a></p>'),
          ['p[a{href=docs/guide.md title=Guide}["the guide"]]'],
        );
      });
    });

    group('inline HTML', () {
      test('<kbd> becomes inline code', () {
        expect(_blocks('Press <kbd>Ctrl</kbd>+<kbd>C</kbd> to copy.'), [
          'p["Press ", code["Ctrl"], "+", code["C"], " to copy."]',
        ]);
      });

      test('<br> breaks the line', () {
        expect(_blocks('one<br>two<br/>three'), [
          'p["one", br, "two", br, "three"]',
        ]);
      });

      test('<img> becomes an image that keeps its size', () {
        expect(_blocks('Logo <img src="docs/a.png" alt="A" width="16"> here'), [
          'p["Logo ", img{src=docs/a.png width=16.0 alt=A}, " here"]',
        ]);
      });

      test('<a> wraps its content in a link', () {
        expect(
          _blocks('Read <a href="docs/guide.md">the <em>guide</em></a>.'),
          ['p["Read ", a{href=docs/guide.md}["the ", em["guide"]], "."]'],
        );
      });

      test('an image inside <a> is a linked image', () {
        expect(
          _blocks('See <a href="LICENSE"><img src="docs/license.svg"></a>.'),
          ['p["See ", a{href=LICENSE}[img{src=docs/license.svg}], "."]'],
        );
        expect(
          parseMarkdownDocumentOutline(
            'See <a href="LICENSE"><img src="docs/license.svg"></a>.',
          ).images,
          const [MarkdownDocumentImage(src: 'docs/license.svg', linked: true)],
        );
      });

      test('emphasis tags become Markdown emphasis', () {
        expect(
          _blocks('Some <b>bold</b>, <i>italic</i> and <s>struck</s> text.'),
          [
            [
              'p["Some ", strong["bold"], ", ", em["italic"], " and ", ',
              'del["struck"], " text."]',
            ].join(),
          ],
        );
      });

      test('a link without an href keeps only its text', () {
        expect(_blocks('Go <a name="top">here</a>.'), ['p["Go here."]']);
      });
    });

    group('GitHub alerts', () {
      for (final (marker, title) in [
        ('NOTE', 'Note'),
        ('TIP', 'Tip'),
        ('IMPORTANT', 'Important'),
        ('WARNING', 'Warning'),
        ('CAUTION', 'Caution'),
      ]) {
        test('[!$marker] becomes a quote led by its typed "$title" title', () {
          final type = marker.toLowerCase();
          const tag = markdownDocumentAlertTitleTag;
          const body = 'p["Use Go 1.27."]';
          expect(_blocks('> [!$marker]\n> Use Go 1.27.'), [
            'blockquote[p[$tag{type=$type}["$title"]], $body]',
          ]);
        });
      }

      test('an alert with no body keeps its title', () {
        expect(_blocks('> [!TIP]'), [
          'blockquote[p[$markdownDocumentAlertTitleTag{type=tip}["Tip"]]]',
        ]);
      });

      test('a plain quote stays a plain quote', () {
        expect(_blocks('> just a quote'), ['blockquote[p["just a quote"]]']);
      });
    });
  });
}
