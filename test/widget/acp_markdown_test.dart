// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/presentation/widgets/acp_chat_typography.dart';
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_body.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_paths.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../helpers/tap_selectable_text.dart';

/// Android 11 and later: [canLaunch] sees no app, yet [launchUrl] works.
class _HiddenAppsUrlLauncher extends UrlLauncherPlatform {
  final launched = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => false;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launched.add(url);
    if (url.startsWith('tel:')) {
      throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
    }
    return true;
  }
}

Iterable<TextSpan> leafSpans(
  TextSpan span, [
  TextStyle parent = const TextStyle(),
]) sync* {
  final style = parent.merge(span.style);
  if (span.text != null) {
    yield TextSpan(text: span.text, style: style, recognizer: span.recognizer);
  }
  for (final child in span.children ?? const <InlineSpan>[]) {
    if (child is TextSpan) yield* leafSpans(child, style);
  }
}

Widget wrap(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);

const _pngData =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
    'AAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

const _pngUri = 'data:image/png;base64,$_pngData';

void main() {
  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  test('opens a link whose app Android hides from the check', () async {
    final previous = UrlLauncherPlatform.instance;
    final launcher = _HiddenAppsUrlLauncher();
    UrlLauncherPlatform.instance = launcher;
    addTearDown(() => UrlLauncherPlatform.instance = previous);

    await launchAcpLink('mailto:help@example.com');
    await launchAcpLink('https://example.com/docs');
    await launchAcpLink('javascript:alert(1)');
    // A device that cannot make calls reports that no app opens the link.
    await launchAcpLink('tel:123');
    expect(launcher.launched, [
      'mailto:help@example.com',
      'https://example.com/docs',
      'tel:123',
    ]);
  });

  testWidgets('renders tables, lists and quotes without error', (tester) async {
    await tester.pumpWidget(
      wrap(
        const AcpMarkdown(
          data: '''
# Heading

- item one
- item two

> a quote

| A | B |
|---|---|
| 1 | 2 |
''',
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('item one'), findsOneWidget);
    expect(find.byType(Table), findsOneWidget);
  });

  testWidgets('uses readable proportional paragraph rhythm', (tester) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: 'First paragraph.\n\nSecond paragraph.')),
    );
    await tester.pump();

    final markdown = tester.widget<MarkdownBody>(
      find.bySubtype<MarkdownBody>(),
    );
    expect(markdown.styleSheet?.p?.fontSize, 15);
    expect(markdown.styleSheet?.p?.height, 1.45);
    expect(markdown.styleSheet?.blockSpacing, FluttyTheme.spacingSm);
    expect(
      markdown.styleSheet?.p?.fontFamily,
      isNot(FluttyTheme.monoStyle.fontFamily),
    );
    expect(
      markdown.styleSheet?.code?.fontFamily,
      FluttyTheme.monoStyle.fontFamily,
    );
  });

  testWidgets('keeps headings and explicit machine content monospaced', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: '# Heading\n\nhello world')),
    );
    await tester.pump();
    var body = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());
    expect(body.selectable, isTrue);
    expect(body.styleSheet?.h1?.fontFamily, FluttyTheme.monoStyle.fontFamily);
    expect(
      body.styleSheet?.tableHead?.fontFamily,
      FluttyTheme.monoStyle.fontFamily,
    );

    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: 'literal output', machineContent: true)),
    );
    await tester.pump();
    body = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());
    expect(body.styleSheet?.p?.fontFamily, FluttyTheme.monoStyle.fontFamily);
  });

  testWidgets('renders a syntax-highlighted code block from markdown', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: '```dart\nvoid main() {}\n```')),
    );
    await tester.pump();
    expect(find.byType(AcpCodeBlock), findsOneWidget);
    expect(find.text('dart'), findsOneWidget);
  });

  testWidgets('paints no fill around a code block outside its rounded box', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: '```dart\nvoid main() {}\n```')),
    );
    await tester.pump();

    // The markdown package wraps each `pre` in a decorated container. Only the
    // code block's own rounded box may paint; a filled wrapper bleeds past it.
    final body = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());
    final wrapper = body.styleSheet?.codeblockDecoration;
    expect(wrapper, isA<BoxDecoration>());
    expect((wrapper! as BoxDecoration).color, isNull);
    expect(body.styleSheet?.codeblockPadding, EdgeInsets.zero);
    final ancestors = find.ancestor(
      of: find.byType(AcpCodeBlock),
      matching: find.byType(Container),
    );
    for (final container in tester.widgetList<Container>(ancestors)) {
      final decoration = container.decoration;
      if (decoration is BoxDecoration) {
        expect(decoration.color, isNull);
      }
    }
  });

  testWidgets('copies code and shows copied state', (tester) async {
    final copied = <String>[];
    final clipboardCalls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardCalls.add(call);
        }
        return null;
      },
    );

    await tester.pumpWidget(
      wrap(
        AcpCodeBlock(code: 'print("hi")', language: 'dart', onCopy: copied.add),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Icons.copy_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.copy_rounded));
    await tester.pump();

    expect(copied, ['print("hi")']);
    expect(clipboardCalls, hasLength(1));
    expect((clipboardCalls.first.arguments as Map)['text'], 'print("hi")');
    expect(find.byIcon(Icons.check), findsOneWidget);

    // The copied state reverts after the timeout.
    await tester.pump(const Duration(seconds: 2));
    expect(find.byIcon(Icons.copy_rounded), findsOneWidget);

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  for (final source in ['lib/main.dart', '`lib/main.dart`']) {
    testWidgets('tapping $source opens the remote path', (tester) async {
      String? openedPath;
      await tester.pumpWidget(
        wrap(
          AcpMarkdown(
            data: source,
            onTapLink: (_, href, _) =>
                openedPath = resolveAcpMarkdownPath(href!),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('lib/main.dart', findRichText: true).first);
      await tester.pump();
      expect(openedPath, 'lib/main.dart');
      expect(tester.takeException(), isNull);
    });
  }

  for (final machineContent in [false, true]) {
    testWidgets(
      'path underlines survive terminal styling, machine: $machineContent',
      (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpChatTypography(
              monoStyle: const TextStyle(
                inherit: false,
                fontFamily: 'test-mono',
                decoration: TextDecoration.none,
              ),
              child: AcpMarkdown(
                data: 'lib/plain.dart and `lib/inline.dart`',
                machineContent: machineContent,
                onTapLink: (_, _, _) {},
              ),
            ),
          ),
        );
        final links = tester
            .widgetList<SelectableText>(find.byType(SelectableText))
            .expand((text) => leafSpans(text.textSpan!))
            .where((span) => span.recognizer != null)
            .toList();
        expect(links, hasLength(2));
        for (final link in links) {
          expect(
            link.style?.decoration?.contains(TextDecoration.underline),
            isTrue,
          );
          expect(
            contrastRatio(
              link.style!.color!,
              FluttyTheme.dark.colorScheme.surfaceContainerHighest,
            ),
            greaterThanOrEqualTo(4.5),
          );
        }
        expect(links.last.style?.fontFamily, 'test-mono');
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final language in ['', 'text', 'plaintext', 'sh', 'dart']) {
    testWidgets('fenced $language blocks have underlined tappable paths', (
      tester,
    ) async {
      String? opened;
      const code = 'open lib/main.dart:42';
      await tester.pumpWidget(
        wrap(
          AcpMarkdown(
            data: '```$language\n$code\n```',
            onTapLink: (_, href, _) => opened = resolveAcpMarkdownPath(href!),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final selectable = tester.widget<SelectableText>(
        find.byType(SelectableText),
      );
      expect(selectable.textSpan!.toPlainText(), code);
      final links = leafSpans(selectable.textSpan!)
          .where((span) => span.recognizer != null);
      expect(links.map((span) => span.text).join(), 'lib/main.dart');
      for (final link in links) {
        expect(
          link.style?.decoration?.contains(TextDecoration.underline),
          isTrue,
        );
      }
      await tapSelectableSubstring(tester, 'lib/main.dart');
      await tester.pump();
      expect(opened, 'lib/main.dart');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('copying a linked text block preserves its literal contents', (
    tester,
  ) async {
    const code = 'cat lib/main.dart:42\n/tmp/output.log';
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      wrap(
        AcpMarkdown(
          data: '```text\n$code\n```',
          onTapLink: (_, _, _) {},
          onCopyCode: (text) => copied = text,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.copy_rounded));
    await tester.pump();
    expect(copied, code);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('wires custom link handler to MarkdownBody', (tester) async {
    var tappedHref = '';
    await tester.pumpWidget(
      wrap(
        AcpMarkdown(
          data: '[docs](https://example.com)',
          onTapLink: (text, href, title) => tappedHref = href ?? '',
        ),
      ),
    );
    await tester.pump();
    final body = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());
    expect(body.onTapLink, isNotNull);
    body.onTapLink!('docs', 'https://example.com', '');
    expect(tappedHref, 'https://example.com');
  });

  testWidgets('renders inline image embedded in markdown', (tester) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: '![diagram]($_pngUri)')),
    );
    await tester.pumpAndSettle();
    final image = find.byType(AcpInlineImage);
    expect(image, findsOneWidget);
    final outlinedFrames = tester
        .widgetList<DecoratedBox>(
          find.descendant(of: image, matching: find.byType(DecoratedBox)),
        )
        .where(
          (box) =>
              box.decoration is BoxDecoration &&
              (box.decoration as BoxDecoration).border != null,
        );
    expect(outlinedFrames, isEmpty);
  });

  testWidgets('keeps parsed Markdown stable across parent rebuilds', (
    tester,
  ) async {
    late StateSetter rebuildParent;
    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) {
            rebuildParent = setState;
            return const AcpMarkdown(data: '![diagram]($_pngUri)');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final before = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());

    rebuildParent(() {});
    await tester.pump();
    final after = tester.widget<MarkdownBody>(find.bySubtype<MarkdownBody>());

    expect(identical(after, before), isTrue);
    expect(identical(after.data, before.data), isTrue);
  });

  testWidgets('rejects assistant Markdown image data above the display limit', (
    tester,
  ) async {
    final data = base64Encode(
      Uint8List(kAcpAttachmentImageDisplayMaxBytes + 1),
    );
    await tester.pumpWidget(
      wrap(AcpMarkdown(data: '![image](data:image/png;base64,$data)')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Image too large to display'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('renders a provider-wrapped inline data image', (tester) async {
    const wrappedDataUri =
        'data:image/\n'
        'png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC\n'
        'AAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: '![diagram]($wrappedDataUri)')),
    );
    await tester.pump();

    expect(find.textContaining('base64'), findsNothing);
    expect(find.byType(AcpInlineImage), findsOneWidget);
  });

  double? fontSizeOf(WidgetTester tester, String text) {
    final widget = tester.widget<SelectableText>(
      find.byWidgetPredicate(
        (widget) =>
            widget is SelectableText &&
            (widget.textSpan?.toPlainText().contains(text) ?? false),
      ),
    );
    return leafSpans(widget.textSpan!)
        .firstWhere((span) => span.text!.contains(text))
        .style
        ?.fontSize;
  }

  testWidgets('reads --- under a paragraph as a divider, not a heading', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(const AcpMarkdown(data: 'Keep it short.\n---\nNext part.')),
    );
    await tester.pump();

    final styleSheet = tester
        .widget<MarkdownBody>(find.bySubtype<MarkdownBody>())
        .styleSheet!;
    expect(fontSizeOf(tester, 'Keep it short.'), styleSheet.p!.fontSize);
    expect(fontSizeOf(tester, 'Next part.'), styleSheet.p!.fontSize);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Container &&
            widget.decoration == styleSheet.horizontalRuleDecoration,
      ),
      findsOneWidget,
    );
  });

  testWidgets('keeps === setext headings', (tester) async {
    await tester.pumpWidget(wrap(const AcpMarkdown(data: 'Title\n===')));
    await tester.pump();

    final styleSheet = tester
        .widget<MarkdownBody>(find.bySubtype<MarkdownBody>())
        .styleSheet!;
    expect(fontSizeOf(tester, 'Title'), styleSheet.h1!.fontSize);
  });

  test('buildAcpHighlightSpans is resilient to bad input', () {
    final spans = buildAcpHighlightSpans(
      'plain text',
      theme: defaultAcpSyntaxTheme(Brightness.dark),
    );
    expect(spans, isNotEmpty);
  });

  group('findFinalizedMarkdownPrefixLength', () {
    test('freezes finalized paragraphs and respects fenced code blocks', () {
      const paragraphs = 'First paragraph.\n\nSecond paragraph.\n\nThird open';
      final split = findFinalizedMarkdownPrefixLength(paragraphs);
      expect(
        paragraphs.substring(0, split),
        'First paragraph.\n\nSecond paragraph.\n\n',
      );
      expect(paragraphs.substring(split), 'Third open');

      // Blank lines inside an open fenced code block must never split.
      const openFence = '```dart\nvoid a() {}\n\nvoid b() {}\n';
      expect(findFinalizedMarkdownPrefixLength(openFence), 0);

      // Once closed and followed by an independent block, the fence freezes.
      const closedFence =
          '```dart\nvoid a() {}\n\nvoid b() {}\n```\n\nAfter fence';
      final closedSplit = findFinalizedMarkdownPrefixLength(closedFence);
      expect(
        closedFence.substring(0, closedSplit),
        '```dart\nvoid a() {}\n\nvoid b() {}\n```\n\n',
      );
      expect(closedFence.substring(closedSplit), 'After fence');

      // Tilde fences and loose lists stay intact until closed.
      const looseList = '- one\n\n- two';
      expect(findFinalizedMarkdownPrefixLength(looseList), 0);
      const closedList = '- one\n\n- two\n\nParagraph after list';
      final listSplit = findFinalizedMarkdownPrefixLength(closedList);
      expect(closedList.substring(0, listSplit), '- one\n\n- two\n\n');

      // Reference link definitions force a full parse.
      const withRef = '[docs]\n\nSecond\n\n[docs]: https://example.com';
      expect(findFinalizedMarkdownPrefixLength(withRef), 0);
    });

    test(
      'keeps partial numeric ordered-list markers unfrozen until complete',
      () {
        // Partial trailing numeric lines could still become an ordered-list
        // continuation (`2. second`), so the prior item must stay unfrozen.
        expect(findFinalizedMarkdownPrefixLength('1. first\n\n2'), 0);
        expect(findFinalizedMarkdownPrefixLength('1. first\n\n2.'), 0);
        expect(findFinalizedMarkdownPrefixLength('1. first\n\n2)'), 0);
        expect(findFinalizedMarkdownPrefixLength('1. first\n\n2. second'), 0);
        expect(findFinalizedMarkdownPrefixLength('1. first\n\n123456789'), 0);

        // Once a newline closes the plain numeric line, it can no longer become
        // an ordered-list marker.
        const completedNumericLine = '1. first\n\n2\n';
        expect(
          completedNumericLine.substring(
            0,
            findFinalizedMarkdownPrefixLength(completedNumericLine),
          ),
          '1. first\n\n',
        );

        // Once followed by an independent paragraph, the entire ordered list
        // freezes together.
        const closedOrderedList = '1. first\n\n2. second\n\nAfter list';
        final split = findFinalizedMarkdownPrefixLength(closedOrderedList);
        expect(
          closedOrderedList.substring(0, split),
          '1. first\n\n2. second\n\n',
        );
        expect(closedOrderedList.substring(split), 'After list');
      },
    );

    test('never splits inside HTML comments or raw HTML blocks', () {
      const comment = '<!--\nfirst\n\nsecond\n\nthird\n-->';
      expect(findFinalizedMarkdownPrefixLength(comment), 0);
      expect(
        findFinalizedMarkdownPrefixLength('<!--\nfirst\n\nsecond\n\nthird'),
        0,
      );

      const commentThenParagraph = '$comment\n\nAfter comment';
      final commentSplit = findFinalizedMarkdownPrefixLength(
        commentThenParagraph,
      );
      expect(commentThenParagraph.substring(0, commentSplit), '$comment\n\n');
      expect(commentThenParagraph.substring(commentSplit), 'After comment');

      const preBlock = '<pre>\na\n\nb\n\nc\n</pre>';
      expect(findFinalizedMarkdownPrefixLength(preBlock), 0);
      const preThenParagraph = '$preBlock\n\nAfter pre';
      final preSplit = findFinalizedMarkdownPrefixLength(preThenParagraph);
      expect(preThenParagraph.substring(0, preSplit), '$preBlock\n\n');

      const scriptBlock = '<script>\na\n\nb\n</script>';
      expect(findFinalizedMarkdownPrefixLength(scriptBlock), 0);
      expect(findFinalizedMarkdownPrefixLength('<style>\na\n\nb\n</style>'), 0);
      expect(
        findFinalizedMarkdownPrefixLength('<textarea>\na\n\nb\n</textarea>'),
        0,
      );
      expect(findFinalizedMarkdownPrefixLength('<?xml\na\n\nb\n?>'), 0);
      expect(findFinalizedMarkdownPrefixLength('<!DOCTYPE\na\n\nb\n>'), 0);
      expect(findFinalizedMarkdownPrefixLength('<![CDATA[\na\n\nb\n]]>'), 0);
    });
  });

  testWidgets(
    'AcpMarkdownBody streaming ordered list across blank line matches single-pass parse',
    (tester) async {
      final styleSheet = MarkdownStyleSheet();
      final streamedSlices = <String>[];

      Future<void> pumpStream(String data) async {
        await tester.pumpWidget(
          wrap(
            AcpMarkdownBody(
              data: data,
              styleSheet: styleSheet,
              blockInputs: 'stable',
              debugOnParse: streamedSlices.add,
            ),
          ),
        );
        await tester.pump();
      }

      await pumpStream('1. first\n\n2');
      expect(streamedSlices, ['1. first\n\n2']);
      await pumpStream('1. first\n\n2. second');
      expect(streamedSlices.last, '1. first\n\n2. second');

      final streamedColumn = tester.widget<Column>(
        find
            .descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(Column),
            )
            .first,
      );
      final streamedChildCount = streamedColumn.children.length;
      final streamedTexts = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .toList();

      // Compare against a fresh single-pass parse of the same markdown.
      await tester.pumpWidget(
        wrap(
          AcpMarkdownBody(
            key: const ValueKey('single-pass'),
            data: '1. first\n\n2. second',
            styleSheet: styleSheet,
            blockInputs: 'stable',
          ),
        ),
      );
      await tester.pump();

      final singlePassColumn = tester.widget<Column>(
        find
            .descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(Column),
            )
            .first,
      );
      final singlePassTexts = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .toList();

      expect(streamedChildCount, singlePassColumn.children.length);
      expect(streamedTexts, singlePassTexts);
    },
  );

  testWidgets(
    'AcpMarkdownBody streaming multi-paragraph HTML comment matches single-pass parse',
    (tester) async {
      final styleSheet = MarkdownStyleSheet();
      const fullComment = '<!--\nfirst\n\nsecond\n\nthird\n-->';
      final streamedSlices = <String>[];

      Future<void> pumpStream(String data) async {
        await tester.pumpWidget(
          wrap(
            AcpMarkdownBody(
              data: data,
              styleSheet: styleSheet,
              blockInputs: 'stable',
              debugOnParse: streamedSlices.add,
            ),
          ),
        );
        await tester.pump();
      }

      await pumpStream('<!--\nfirst\n\nsecond\n\nthird');
      await pumpStream(fullComment);
      expect(streamedSlices.last, fullComment);

      final streamedTexts = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .toList();

      await tester.pumpWidget(
        wrap(
          AcpMarkdownBody(
            key: const ValueKey('single-pass-comment'),
            data: fullComment,
            styleSheet: styleSheet,
            blockInputs: 'stable',
          ),
        ),
      );
      await tester.pump();

      final singlePassTexts = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(AcpMarkdownBody),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .toList();

      expect(streamedTexts, singlePassTexts);
    },
  );

  testWidgets(
    'AcpMarkdownBody caches finalized prefixes and only parses the trailing open block while streaming',
    (tester) async {
      final parsedSlices = <String>[];
      final styleSheet = MarkdownStyleSheet();
      final prefixParagraphs = List<String>.generate(
        20,
        (i) =>
            'Paragraph $i: ${List<String>.filled(24, 'streaming').join(' ')}.',
      ).join('\n\n');
      expect(prefixParagraphs.length, greaterThan(4000));

      Future<void> pumpData(String data) async {
        await tester.pumpWidget(
          wrap(
            AcpMarkdownBody(
              data: data,
              styleSheet: styleSheet,
              blockInputs: 'stable',
              debugOnParse: parsedSlices.add,
            ),
          ),
        );
        await tester.pump();
      }

      // Initial render freezes prefixParagraphs and parses trailing open block.
      await pumpData('$prefixParagraphs\n\nTrailing');
      parsedSlices.clear();

      // Appending tokens to the trailing paragraph only parses the small tail,
      // never the >4 KiB finalized prefix.
      for (final suffix in [' word', ' word two', ' word two three']) {
        await pumpData('$prefixParagraphs\n\nTrailing$suffix');
      }

      expect(parsedSlices, hasLength(3));
      for (final slice in parsedSlices) {
        expect(slice.length, lessThan(64));
        expect(slice, startsWith('Trailing'));
      }
      expect(find.text('Trailing word two three'), findsOneWidget);
      expect(find.textContaining('Paragraph 0:'), findsOneWidget);
    },
  );

  testWidgets(
    'invalidates cached prefix when nested, escaped, or multiline reference definitions arrive',
    (tester) async {
      final styleSheet = MarkdownStyleSheet();
      final tapped = <String>[];

      Future<void> pumpData(String data) async {
        await tester.pumpWidget(
          wrap(
            AcpMarkdownBody(
              data: data,
              styleSheet: styleSheet,
              blockInputs: 'stable',
              onTapLink: (_, href, _) {
                if (href != null) tapped.add(href);
              },
            ),
          ),
        );
        await tester.pump();
      }

      for (final (prefix, definition, expectedHref) in const [
        ('[docs]\n\nBody\n\n', '> [docs]: /docs', '/docs'),
        (
          r'[a\]b]'
              '\n\nBody\n\n',
          r'[a\]b]: /escaped',
          '/escaped',
        ),
        ('[foo\nbar]\n\nBody\n\n', '[foo\nbar]: /multi', '/multi'),
      ]) {
        expect(findFinalizedMarkdownPrefixLength('$prefix$definition'), 0);
        await pumpData(prefix);
        await pumpData('$prefix$definition');
        // Re-parsing the full chunk resolves the link recognizer on the first
        // paragraph instead of keeping stale plain text from the frozen prefix.
        final richTexts = tester.widgetList<RichText>(
          find.descendant(
            of: find.byType(AcpMarkdownBody),
            matching: find.byType(RichText),
          ),
        );
        var hasTapLink = false;
        for (final rt in richTexts) {
          rt.text.visitChildren((span) {
            if (span is TextSpan && span.recognizer is TapGestureRecognizer) {
              (span.recognizer! as TapGestureRecognizer).onTap?.call();
              hasTapLink = true;
            }
            return true;
          });
        }
        expect(hasTapLink, isTrue, reason: 'Expected link for $expectedHref');
        expect(tapped, contains(expectedHref));
        tapped.clear();
      }
    },
  );
}
