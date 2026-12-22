// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_body.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_paths.dart';

/// Has every kind of block and inline text that an agent sends.
const _reply = '''
# The plan

First **bold** and *leaning* words, then `inline code` and a
[link](https://example.com) in one paragraph.
A second line of it.

- one item
- another with `code`
  - a nested item

  - a loose nested item
- [ ] an open task
- [x] a finished task

1. first
2. second

   with its own paragraph

> A quote with **bold** text
>
> and a second paragraph

```dart
void main() {
  print('hello');
}
```

| Name | Value |
|------|------:|
| a    | 1     |
| b    | 22    |

<div>raw</div>

   <p>HTML</p>

---

See [the reference][ref] and lib/main.dart:12 for more.

## Last part

<b>more</b>

Text with a note[^1] and <i>inline</i> HTML.

Done. Two trailing spaces  
break this line.

[^1]: The note.

[ref]: https://example.com/ref
''';

class _Harness extends StatelessWidget {
  const _Harness({
    required this.data,
    this.paths,
    this.fontSize = 14,
    this.keepsBlocks = true,
    super.key,
  });

  final String data;
  final AcpMarkdownPathSyntax? paths;
  final double fontSize;
  final bool keepsBlocks;

  @override
  Widget build(BuildContext context) {
    final styleSheet = MarkdownStyleSheet(
      p: TextStyle(fontSize: fontSize),
      blockSpacing: 9,
    );
    final inlineSyntaxes = <md.InlineSyntax>[?paths];
    return keepsBlocks
        ? AcpMarkdownBody(
            data: data,
            styleSheet: styleSheet,
            blockInputs: 0,
            selectable: true,
            softLineBreak: true,
            blockSyntaxes: const [md.HorizontalRuleSyntax()],
            inlineSyntaxes: inlineSyntaxes,
          )
        : MarkdownBody(
            data: data,
            styleSheet: styleSheet,
            selectable: true,
            softLineBreak: true,
            blockSyntaxes: const [md.HorizontalRuleSyntax()],
            inlineSyntaxes: inlineSyntaxes,
          );
  }
}

Widget _app(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: Scaffold(
    body: SingleChildScrollView(
      child: RepaintBoundary(key: const ValueKey('picture'), child: child),
    ),
  ),
);

Future<(Size, Uint8List)> _picture(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('picture')),
  );
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData();
    image.dispose();
    return data!.buffer.asUint8List();
  });
  return (boundary.size, bytes!);
}

List<TapGestureRecognizer> _links(WidgetTester tester) {
  final links = <TapGestureRecognizer>[];
  for (final text in tester.widgetList<SelectableText>(
    find.byType(SelectableText),
  )) {
    text.textSpan?.visitChildren((span) {
      if (span case TextSpan(:final TapGestureRecognizer recognizer)) {
        links.add(recognizer);
      }
      return true;
    });
  }
  return links;
}

void registerWidgetAcpMarkdownBodyTests() {
  group('AcpMarkdownBody', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('draws a growing reply exactly as MarkdownBody does', (
      tester,
    ) async {
      // Seeded, so a failure names the same prefix every time.
      final random = Random(7);
      final ends = <int>[];
      for (var end = 0; end < _reply.length;) {
        ends.add(end = min(end + 1 + random.nextInt(28), _reply.length));
      }
      final paths = AcpMarkdownPathSyntax();
      final grown = <(Size, Uint8List)>[];
      for (final end in ends) {
        await tester.pumpWidget(
          _app(_Harness(data: _reply.substring(0, end), paths: paths)),
        );
        grown.add(await _picture(tester));
      }
      for (final (index, end) in ends.indexed) {
        await tester.pumpWidget(
          _app(
            _Harness(
              key: ValueKey(end),
              data: _reply.substring(0, end),
              paths: AcpMarkdownPathSyntax(),
              keepsBlocks: false,
            ),
          ),
        );
        final (size, bytes) = await _picture(tester);
        final reason = 'after ${_reply.substring(0, end)}';
        expect(grown[index].$1, size, reason: reason);
        expect(_sameBytes(grown[index].$2, bytes), isTrue, reason: reason);
      }
    });

    testWidgets('keeps finished blocks while the last one grows', (
      tester,
    ) async {
      await tester.pumpWidget(_app(const _Harness(data: 'One.\n\nTwo')));
      final finished = tester.element(find.text('One.'));
      final finishedWidget = finished.widget;
      final growing = tester.element(find.text('Two'));

      await tester.pumpWidget(
        _app(const _Harness(data: 'One.\n\nTwo words\n\nThree')),
      );

      expect(tester.element(find.text('One.')), same(finished));
      expect(finished.widget, same(finishedWidget));
      expect(growing.mounted, isFalse);
      expect(find.text('Two words'), findsOneWidget);
      expect(find.text('Three'), findsOneWidget);
    });

    testWidgets('keeps finished blocks with nothing in a cell or item', (
      tester,
    ) async {
      const table = '| Name | |\n|---|---|\n| a | |\n\n-\n- item\n\nBelow it.';
      await tester.pumpWidget(_app(const _Harness(data: '$table\n\nTwo')));
      final cell = tester.widget(find.text('a'));
      final below = tester.widget(find.text('Below it.'));

      await tester.pumpWidget(_app(const _Harness(data: '$table\n\nTwo wo')));

      expect(tester.widget(find.text('a')), same(cell));
      expect(tester.widget(find.text('Below it.')), same(below));
    });

    testWidgets('builds every block again for a new style', (tester) async {
      double? sizeOf(String text) => tester
          .widget<SelectableText>(
            find.byWidgetPredicate(
              (widget) =>
                  widget is SelectableText &&
                  widget.textSpan?.toPlainText() == text,
            ),
          )
          .textSpan
          ?.style
          ?.fontSize;
      await tester.pumpWidget(_app(const _Harness(data: 'One.\n\nTwo.')));
      expect(sizeOf('One.'), 14);
      await tester.pumpWidget(
        _app(const _Harness(data: 'One.\n\nTwo.', fontSize: 20)),
      );
      expect(sizeOf('One.'), 20);
      expect(sizeOf('Two.'), 20);
    });

    testWidgets('keeps the links of kept blocks working', (tester) async {
      final tapped = <String?>[];
      Widget reply(String data) => _app(
        AcpMarkdown(data: data, onTapLink: (text, href, _) => tapped.add(href)),
      );
      const first = 'Read [this](https://example.com/a).';
      await tester.pumpWidget(reply(first));
      final link = _links(tester).single;

      await tester.pumpWidget(
        reply('$first\n\nAnd [that](https://example.com/b).'),
      );
      final links = _links(tester);
      expect(links.first, same(link));
      for (final link in links) {
        link.onTap!();
      }
      expect(tapped, ['https://example.com/a', 'https://example.com/b']);
    });

    testWidgets('updates an earlier reference once it is defined', (
      tester,
    ) async {
      const text = 'See [the guide][g].';
      final paths = AcpMarkdownPathSyntax();
      await tester.pumpWidget(_app(_Harness(data: text, paths: paths)));
      expect(_links(tester), isEmpty);
      await tester.pumpWidget(
        _app(
          _Harness(
            data: '$text\n\n[g]: https://example.com/guide',
            paths: paths,
          ),
        ),
      );
      expect(_links(tester), hasLength(1));
    });
  });
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
