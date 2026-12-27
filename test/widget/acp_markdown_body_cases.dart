// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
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

/// Makes Markdown of every kind that an agent sends, lists and tables above
/// all.
class _RandomMarkdown {
  _RandomMarkdown(this.random);

  final Random random;

  bool _once(int outOf) => random.nextInt(outOf) == 0;

  T _any<T>(List<T> values) => values[random.nextInt(values.length)];

  String text() => [
    for (var i = random.nextInt(4); i >= 0; i--)
      _any([
        'plain words',
        'word${random.nextInt(100)}',
        '**bold** text',
        '*leaning*',
        '~~gone~~',
        '`code $i`',
        '[a link](https://example.com/${random.nextInt(100)})',
        '[another **bold** one](https://example.com "Title")',
        '![a picture](https://example.com/p.png)',
        '[the reference][ref]',
        'a note[^1]',
        'lib/main.dart:${random.nextInt(100)}',
        '漢字とかなの文',
        '✅ 👩‍💻 done',
        '<b>raw</b>',
        r'an \*escape\* and 2 < 3 & 4',
        'https://example.com/bare',
      ]),
  ].join(' ');

  String block() => switch (random.nextInt(12)) {
    0 || 1 || 2 => list(),
    3 || 4 || 5 => table(),
    6 => '${'#' * (1 + random.nextInt(6))} ${text()}\n',
    7 => fence(),
    8 => _any([
      list,
      () => '${text()}\n${text()}\n',
      () => '> ${text()}\n\n${text()}\n',
    ])().replaceAllMapped(RegExp('^', multiLine: true), (_) => '> '),
    9 => _any(['---\n', '<div>raw</div>\n', '    indented code\n']),
    _ => '${text()}\n${_once(2) ? '${text()}\n' : ''}',
  };

  String fence() =>
      '```${_any(['', 'dart', 'sh'])}\nfinal a = 1;\n\n- not a list\n```\n';

  String list([int depth = 0]) {
    final ordered = _once(2);
    final marker = _any(['-', '*', '+']);
    final loose = _once(4);
    var number = _any([1, 1, 3, 98]);
    final result = StringBuffer();
    for (var i = random.nextInt(6); i >= 0; i--) {
      final bullet = ordered ? '${number++}.' : marker;
      final task = _once(5) ? _any(['[ ] ', '[x] ']) : '';
      var body = _once(12) ? '\n' : '$task${text()}\n';
      if (_once(6)) body += '${text()}\n';
      if (_once(8)) body += '\n${text()}\n';
      if (_once(8)) body += fence();
      if (_once(10)) body += '> ${text()}\n';
      if (depth < 3 && _once(4)) body += list(depth + 1);
      final indent = ' ' * (bullet.length + 1);
      result
        ..write('$bullet ')
        ..write(
          body
              .trimRight()
              .split('\n')
              .indexed
              .map((line) => line.$1 == 0 ? line.$2 : '$indent${line.$2}')
              .join('\n'),
        )
        ..write(loose || _once(20) ? '\n\n' : '\n');
    }
    return '$result';
  }

  String table() {
    final columns = 1 + random.nextInt(4);
    String row(String Function() cell) =>
        '|${[for (var i = 0; i < columns; i++) ' ${cell()} |'].join()}\n';
    return [
      row(text),
      row(() => _any(['---', ':--', '--:', ':-:'])),
      for (var i = random.nextInt(8); i > 0; i--)
        if (_once(8))
          '| one cell only\n'
        else
          row(() => _once(6) ? '' : text().replaceAll('|', r'\|')),
    ].join();
  }

  String document() => [
    for (var i = 1 + random.nextInt(3); i > 0; i--)
      '${block()}${_once(5) ? '' : '\n'}',
    // Both change what stands above them.
    if (_once(2)) '[ref]: https://example.com/ref\n\nText after it.\n',
    if (_once(2)) '[^1]: The note.\n',
  ].join();
}

class _Harness extends StatelessWidget {
  const _Harness({
    required this.data,
    this.paths,
    this.fontSize = 14,
    this.columns = const FlexColumnWidth(),
    this.keepsBlocks = true,
    this.onTapLink,
    super.key,
  });

  final String data;
  final AcpMarkdownPathSyntax? paths;
  final double fontSize;
  final TableColumnWidth columns;
  final bool keepsBlocks;
  final MarkdownTapLinkCallback? onTapLink;

  static Widget _image(Uri uri, String? title, String? alt) =>
      const SizedBox(width: 30, height: 20);

  @override
  Widget build(BuildContext context) {
    // The look of a text shows which block it is in.
    final styleSheet = MarkdownStyleSheet(
      p: TextStyle(fontSize: fontSize),
      blockquote: TextStyle(fontSize: fontSize + 1),
      blockSpacing: 9,
      tableColumnWidth: columns,
      pPadding: const EdgeInsets.only(left: 2),
      textAlign: WrapAlignment.end,
      unorderedListAlign: WrapAlignment.center,
      blockquoteAlign: WrapAlignment.spaceBetween,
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
            onTapLink: onTapLink,
            imageBuilder: _image,
          )
        : MarkdownBody(
            data: data,
            styleSheet: styleSheet,
            selectable: true,
            softLineBreak: true,
            blockSyntaxes: const [md.HorizontalRuleSyntax()],
            inlineSyntaxes: inlineSyntaxes,
            onTapLink: onTapLink,
            imageBuilder: _image,
          );
  }
}

void _useNarrowScreen(WidgetTester tester) {
  tester.view
    ..physicalSize = const Size(390, 800)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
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

final _identities = RegExp('#[0-9a-f]+| NEEDS-PAINT');

/// All that the subtree of [key] lays out and paints, with every text and its
/// styles, and what a screen reader finds there, in its order.
(List<String>, List<String>) _shown(WidgetTester tester, Key key) {
  final shown = tester.renderObject(find.byKey(key));
  final semantics = StringBuffer();
  void read(SemanticsNode node, int depth, Matrix4 above) {
    final at = depth == 0
        ? above
        : above.multiplied(node.transform ?? Matrix4.identity());
    if (depth > 0) {
      final data = node.getSemanticsData();
      // Include the accumulated transform. A correct local rectangle can
      // still put the screen reader on the wrong row after a table changes.
      semantics
        ..write(
          '$depth ${MatrixUtils.transformRect(at, node.rect)} ${node.rect} ${data.label} ${data.value} ',
        )
        ..write('${data.flagsCollection.toStrings()} ${data.actions} ')
        ..writeln('${data.role} ${data.linkUrl}');
    }
    for (final child in node.debugListChildrenInOrder(
      DebugSemanticsDumpOrder.traversalOrder,
    )) {
      read(child, depth + 1, at);
    }
  }

  read(shown.debugSemantics!, 0, Matrix4.identity());
  final painted = StringBuffer();
  void describe(DiagnosticsNode node, int depth) {
    painted.writeln('$depth ${node.toDescription()}');
    for (final property in node.getProperties()) {
      // The widgets above, and how often a RepaintBoundary was of use.
      if (const [
        'creator',
        'metrics',
        'diagnosis',
        'usefulness ratio',
      ].contains(property.name)) {
        continue;
      }
      painted.writeln('  $property');
    }
    for (final child in node.getChildren()) {
      describe(child, depth + 1);
    }
  }

  shown.visitChildren((child) => describe(child.toDiagnosticsNode(), 0));
  return (
    const LineSplitter().convert('$painted'.replaceAll(_identities, '')),
    const LineSplitter().convert('$semantics'),
  );
}

/// Shows [data] in the reply [key], which keeps what it showed before, and
/// expects it to look, read and link as if it were built for the first time.
Future<void> _expectAsNew(
  WidgetTester tester,
  Key key,
  String data, {
  AcpMarkdownPathSyntax? paths,
  double fontSize = 14,
  double scale = 1,
  TableColumnWidth columns = const FlexColumnWidth(),
}) async {
  const grown = ValueKey('grown');
  const fresh = ValueKey('fresh');
  final tapped = <String?>[];
  Widget reply(Key place, {required bool keepsBlocks}) => Semantics(
    key: place,
    container: true,
    child: _Harness(
      key: keepsBlocks ? key : UniqueKey(),
      data: data,
      paths: keepsBlocks ? paths : AcpMarkdownPathSyntax(),
      fontSize: fontSize,
      columns: columns,
      keepsBlocks: keepsBlocks,
      onTapLink: (text, href, title) => tapped.add('$text $href $title'),
    ),
  );
  await tester.pumpWidget(
    _app(
      MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: Stack(
          children: [
            reply(grown, keepsBlocks: true),
            reply(fresh, keepsBlocks: false),
          ],
        ),
      ),
    ),
  );
  // Lets the engine free what it was sent for the last frame.
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));

  final (paintedGrown, readGrown) = _shown(tester, grown);
  final (paintedFresh, readFresh) = _shown(tester, fresh);
  expect(paintedGrown, paintedFresh, reason: 'after:\n$data');
  expect(readGrown, readFresh, reason: 'after:\n$data');
  List<String?> tapAll(Key place) {
    tapped.clear();
    for (final link in _links(tester, of: find.byKey(place))) {
      link.onTap!();
    }
    return [...tapped];
  }

  expect(tapAll(grown), tapAll(fresh), reason: 'after:\n$data');
}

/// Counts the widgets that are built while [body] runs.
Future<int> _countBuilds(Future<void> Function() body) async {
  var count = 0;
  debugOnRebuildDirtyWidget = (_, _) => count++;
  try {
    await body();
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  return count;
}

List<TapGestureRecognizer> _links(WidgetTester tester, {Finder? of}) {
  final links = <TapGestureRecognizer>[];
  final texts = find.byType(SelectableText);
  for (final text in tester.widgetList<SelectableText>(
    of == null ? texts : find.descendant(of: of, matching: texts),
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

    testWidgets('shows a list or table that grows as if it were built anew', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      _useNarrowScreen(tester);
      for (final seed in [...List.generate(10, (i) => i), 154, 167]) {
        final random = Random(seed);
        final source = _RandomMarkdown(random)
            .document()
            .runes
            .take(700)
            .toList();
        final paths = AcpMarkdownPathSyntax();
        var fontSize = 14.0;
        var scale = 1.0;
        for (var end = 0; end < source.length;) {
          end = min(end + 1 + random.nextInt(40), source.length);
          var data = String.fromCharCodes(source, 0, end);
          // Now and then the reply is replaced, or the look of the app.
          switch (random.nextInt(40)) {
            case 0:
              data = data.substring(data.length ~/ 3);
            case 1:
              data = data.replaceFirst('word', 'changed');
            case 2:
              fontSize = 30 - fontSize;
            case 3:
              scale = 3 - scale;
          }
          await _expectAsNew(
            tester,
            ValueKey(seed),
            data,
            paths: paths,
            fontSize: fontSize,
            scale: scale,
          );
        }
      }
      semantics.dispose();
    });

    group('a table wider than the screen', () {
      const start =
          '| name | what it does |\n|---|---|\n'
          '| `a_name_too_long_to_wrap_on_the_screen` | [one](/x) |\n';
      // Cells that wrap, widen the first column and widen the second.
      const more =
          '| b | words that go on until they need more than one line |\n'
          '| `a_name_that_is_longer_than_the_one_above_it` | c |\n'
          '| d | `and_another_long_name_in_the_last_column` |';

      for (final columns in const [
        IntrinsicColumnWidth(),
        FixedColumnWidth(300),
      ]) {
        testWidgets('grows as if it were built anew with $columns', (
          tester,
        ) async {
          _useNarrowScreen(tester);
          final semantics = tester.ensureSemantics();
          for (var end = 0; end <= more.length; end += 7) {
            await _expectAsNew(
              tester,
              const ValueKey(0),
              '$start${more.substring(0, end)}',
              columns: columns,
            );
          }
          semantics.dispose();
        });

        testWidgets('stays scrolled while it grows with $columns', (
          tester,
        ) async {
          _useNarrowScreen(tester);
          Future<void> show(int end) => tester.pumpWidget(
            _app(
              _Harness(
                data: '$start${more.substring(0, end)}',
                columns: columns,
              ),
            ),
          );
          await show(0);
          final position =
              tester
                  .stateList<ScrollableState>(find.byType(Scrollable))
                  .map((state) => state.position)
                  .singleWhere(
                    (position) =>
                        position.axis == Axis.horizontal &&
                        position.maxScrollExtent > 0,
                  )
                ..jumpTo(40);
          for (var end = 7; end <= more.length; end += 7) {
            await show(end);
            expect(position.pixels, 40);
          }
          expect(position.maxScrollExtent, greaterThan(40));
        });
      }
    });

    for (final (what, before, after) in [
      ('the alignment of a column', '| a | b |\n|---|-', '| a | b |\n|---|-:'),
      ('a row', '|a|\n|-|\n|b|\n|c|', '|a|\n|-|\n|c|'),
      ('the number of an item', '1. a\n2. b', '7. a\n2. b'),
      ('the kind of a list', '- a\n- b', '1. a\n2. b'),
      ('a tight list', '- a\n- b', '- a\n- b\n\n- c'),
      ('a task', '- [ ] a\n- b', '- [x] a\n- b'),
      ('a nested list', '- a\n  - b\n- c', '- a\n  b\n- c'),
      ('a nested quote', '> > a\n>\n> b', '> a\n>\n> b'),
      ('a quote after another', '> > a\n>\n> b', '> > a\n>\n> b\n>\n> c'),
      ('a reference', '- [a]\n- b\n\n[a]: /x', '- [a]\n- b\n\n[a]: /xy'),
      ('a footnote', '- a[^1]\n- b\n\n[^1]: c', '- a[^1]\n- b[^1]\n\n[^1]: c'),
    ]) {
      testWidgets('shows $what that changes as if it were built anew', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        for (final data in [before, after, before]) {
          await _expectAsNew(tester, const ValueKey(0), data);
        }
        semantics.dispose();
      });
    }

    for (final (what, before, more) in [
      ('item', '- see [a](/x) now', '\n- more'),
      ('task', '- [ ] see [a](/x) now', '\n- [ ] more'),
      ('item before code', '- see [a](/x) now', '\n  ```\n  more'),
      ('nested item', '- > - see [a](/x) now', '\n  > - more'),
      ('paragraph in an item', '- see [a](/x) now\n\n  b', '\n\n  more'),
      ('paragraph in a quote', '> see [a](/x) now', '\n>\n> more'),
      ('text above a heading', '> see [a](/x) now', '\n>\n> # more'),
    ]) {
      testWidgets('leaves the only $what in place for a screen reader when '
          'more streams in', (tester) async {
        final semantics = tester.ensureSemantics();
        Future<List<String>> places(Key key, String data) async {
          await tester.pumpWidget(
            _app(
              Semantics(
                key: const ValueKey('reply'),
                container: true,
                child: _Harness(key: key, data: data),
              ),
            ),
          );
          final places = <String>[];
          void read(SemanticsNode node, Matrix4 above) {
            final transform = above.multiplied(
              node.transform ?? Matrix4.identity(),
            );
            final place = MatrixUtils.transformRect(transform, node.rect);
            places.add('$place ${node.label} ${node.value}');
            for (final child in node.debugListChildrenInOrder(
              DebugSemanticsDumpOrder.traversalOrder,
            )) {
              read(child, transform);
            }
          }

          read(
            tester
                .renderObject(find.byKey(const ValueKey('reply')))
                .debugSemantics!,
            Matrix4.identity(),
          );
          return places;
        }

        final grown = [
          for (var end = 0; end <= more.length; end++)
            await places(
              const ValueKey('grown'),
              '$before${more.substring(0, end)}',
            ),
        ];
        expect(grown.last.join(), contains('more'));
        for (var end = 0; end <= more.length; end++) {
          final data = '$before${more.substring(0, end)}';
          expect(grown[end], await places(UniqueKey(), data), reason: data);
        }
        semantics.dispose();
      });
    }

    for (final (kind, head, item) in [
      ('list', '', (int i) => '- item $i with **bold** and `code`\n'),
      ('loose list', '', (int i) => '- item $i\n\n'),
      ('numbered list', '', (int i) => '${i + 1}. item $i\n'),
      ('list in an item', '- all of it\n', (int i) => '  - item $i\n'),
      ('list in a quote', '', (int i) => '> - item $i\n'),
      ('list after text', 'What changed:\n', (int i) => '- item $i\n'),
      ('table', '| a | b |\n|---|---|\n', (int i) => '| cell $i | more |\n'),
    ]) {
      testWidgets('builds only the last part of a long $kind', (tester) async {
        Future<int> buildsAt(int length) async {
          final start =
              head + [for (var i = 0; i < length; i++) item(i)].join();
          Widget app(String data) =>
              _app(_Harness(key: ValueKey(length), data: data));
          await tester.pumpWidget(app(start));
          // Without the end of the item or cell, so that the text goes on.
          final last = item(length).replaceFirst(RegExp(r'[ |\n]+$'), '');
          await tester.pumpWidget(app('$start${last}a'));
          final builds = await _countBuilds(
            () => tester.pumpWidget(app('$start${last}a word')),
          );
          expect(find.textContaining('a word'), findsOneWidget);
          return builds;
        }

        final short = await buildsAt(5);
        expect(short, greaterThan(0));
        expect(await buildsAt(60), short);
      });
    }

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

    testWidgets('keeps the links of a list in use until their item goes', (
      tester,
    ) async {
      final disposed = <Object>[];
      void onEvent(ObjectEvent event) {
        if (event is ObjectDisposed) disposed.add(event.object);
      }

      FlutterMemoryAllocations.instance.addListener(onEvent);
      addTearDown(
        () => FlutterMemoryAllocations.instance.removeListener(onEvent),
      );
      final tapped = <String?>[];
      final seen = <TapGestureRecognizer>{};
      Future<void> show(String data) async {
        await tester.pumpWidget(
          _app(
            _Harness(data: data, onTapLink: (_, href, _) => tapped.add(href)),
          ),
        );
        final links = _links(tester);
        seen.addAll(links);
        expect(
          seen.where(disposed.contains),
          unorderedEquals(seen.difference(links.toSet())),
        );
      }

      String item(int i) => '- see [part $i](https://example.com/$i)';
      await show('${item(1)}\n  ${item(2)}\n${item(3)}');
      final first = _links(tester);
      expect(first, hasLength(3));

      // The third item grows, a fourth follows, and then a paragraph that
      // finishes the list.
      await show('${item(1)}\n  ${item(2)}\n${item(3)} now');
      expect(_links(tester).take(2), first.take(2));
      expect(_links(tester).last, isNot(first.last));
      final third = _links(tester).last;
      await show('${item(1)}\n  ${item(2)}\n${item(3)} now\n${item(4)}');
      await show(
        '${item(1)}\n  ${item(2)}\n${item(3)} now\n${item(4)}\n\nThe end.',
      );
      expect(_links(tester).take(3), [...first.take(2), third]);
      for (final link in _links(tester)) {
        link.onTap!();
      }
      expect(tapped, [for (var i = 1; i < 5; i++) 'https://example.com/$i']);

      // A changed item takes only its own links along.
      await show(
        '${item(1)}\n  ${item(5)}\n${item(3)} now\n${item(4)}\n\nThe end.',
      );
      await tester.pumpWidget(const SizedBox());
      expect(seen.where(disposed.contains), hasLength(seen.length));
      expect(
        disposed.whereType<TapGestureRecognizer>().toSet(),
        hasLength(disposed.whereType<TapGestureRecognizer>().length),
        reason: 'one was disposed twice',
      );
    });

    testWidgets('keeps a selection in an item while the next one grows', (
      tester,
    ) async {
      EditableTextState item(String text) => tester.state(
        find.byWidgetPredicate(
          (widget) => widget is EditableText && widget.controller.text == text,
        ),
      );
      await tester.pumpWidget(_app(const _Harness(data: '- first\n- sec')));
      const selection = TextSelection(baseOffset: 0, extentOffset: 5);
      final first = item('first')
        ..userUpdateTextEditingValue(
          item('first').textEditingValue.copyWith(selection: selection),
          SelectionChangedCause.drag,
        );
      expect(first.textEditingValue.selection, selection);

      await tester.pumpWidget(
        _app(const _Harness(data: '- first\n- second\n- third')),
      );
      expect(item('first'), same(first));
      expect(first.textEditingValue.selection, selection);
      expect(item('third').mounted, isTrue);
    });

    testWidgets('keeps the code block of an item while the list grows', (
      tester,
    ) async {
      const start = '- run:\n  ```sh\n  flutter test\n  ```\n- then';
      Widget reply(String data, {bool isStreaming = true}) =>
          _app(AcpMarkdown(data: data, isStreaming: isStreaming));
      await tester.pumpWidget(reply(start));
      final block = tester.element(find.byType(AcpCodeBlock));
      await tester.pumpWidget(reply('$start more'));
      expect(tester.element(find.byType(AcpCodeBlock)), same(block));
      expect((block.widget as AcpCodeBlock).isStreaming, isTrue);

      // It still learns that the reply ended.
      await tester.pumpWidget(reply('$start more', isStreaming: false));
      expect((block.widget as AcpCodeBlock).isStreaming, isFalse);
      await tester.pumpAndSettle();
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

    testWidgets('resets block tag cleanup after a GitHub alert container div', (
      tester,
    ) async {
      const headingPadding = EdgeInsets.only(top: 24);
      await tester.pumpWidget(
        _app(
          MarkdownBody(
            data: '> [!NOTE]\n> Alert text.\n\n# After alert',
            extensionSet: md.ExtensionSet.gitHubWeb,
            styleSheet: MarkdownStyleSheet(
              h1Align: WrapAlignment.center,
              h1Padding: headingPadding,
            ),
          ),
        ),
      );

      final headingText = find.text('After alert');
      expect(headingText, findsOneWidget);
      final headingWrap = tester.widget<Wrap>(
        find.ancestor(of: headingText, matching: find.byType(Wrap)).first,
      );
      expect(headingWrap.alignment, WrapAlignment.center);
      final headingPad = tester.widget<Padding>(
        find.ancestor(of: headingText, matching: find.byType(Padding)).first,
      );
      expect(headingPad.padding, headingPadding);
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
