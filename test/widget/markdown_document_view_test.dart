// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_targets.dart';
import 'package:monkeyssh/presentation/widgets/markdown_document_view.dart';

const _documentPath = '/home/demo/project/README.md';

/// A 2x2 red PNG. Unlike `_onePixelPngBytes` in sftp_screen_test.dart, whose
/// zlib checksum is wrong, it decodes.
final _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=',
);

/// What a document view asked its screen to do.
class _Calls {
  final links = <MarkdownLinkTarget>[];
  final openedImages = <MarkdownDocumentOpenedImage>[];
  final loads = <MarkdownImageSource>[];
  final missingAnchors = <String>[];
}

/// Sixty paragraphs, enough to push what follows well below the fold.
final _filler = [for (var i = 0; i < 60; i++) 'Filler paragraph number $i.']
    .join('\n\n');

/// So many sections, of a heading and two paragraphs each, that the view
/// spreads building them over several frames.
String _sections(int count, {String text = 'Text'}) => [
  for (var i = 0; i < count; i++)
    '## Section $i\n\n$text of section $i.\n\nMore of section $i.',
].join('\n\n');

Future<_Calls> _pumpDocument(
  WidgetTester tester,
  String data, {
  MarkdownDocumentImageLoader? loadImage,
  bool withLoader = true,
  ScrollController? scrollController,
  MarkdownDocumentController? controller,
  EdgeInsets mediaPadding = EdgeInsets.zero,
  TargetPlatform? platform,
  Brightness brightness = Brightness.light,
  int imageGeneration = 0,
  bool settle = true,
}) async {
  final calls = _Calls();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(platform: platform, brightness: brightness),
      themeAnimationDuration: Duration.zero,
      home: MediaQuery(
        data: MediaQueryData(
          size: tester.view.physicalSize / tester.view.devicePixelRatio,
          padding: mediaPadding,
        ),
        child: Scaffold(
          body: MarkdownDocumentView(
            data: data,
            documentPath: _documentPath,
            imageGeneration: imageGeneration,
            scrollController: scrollController,
            controller: controller,
            onOpenLink: calls.links.add,
            onOpenImage: calls.openedImages.add,
            onMissingAnchor: calls.missingAnchors.add,
            loadImage: withLoader
                ? (source) {
                    calls.loads.add(source);
                    return loadImage?.call(source) ?? Future.value();
                  }
                : null,
          ),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  }
  return calls;
}

/// Decodes the one [Image] on screen, which needs real async work.
Future<void> _decodeImage(WidgetTester tester) async {
  final finder = find.byType(Image);
  await tester.runAsync(
    () => precacheImage(
      tester.widget<Image>(finder).image,
      tester.element(finder),
    ),
  );
  await tester.pump();
}

ScrollController _scrollController(WidgetTester tester) {
  final controller = ScrollController();
  addTearDown(controller.dispose);
  return controller;
}

void main() {
  group('MarkdownDocumentView', () {
    for (final (marker, title, icon) in [
      ('NOTE', 'Note', Icons.info_outline),
      ('TIP', 'Tip', Icons.lightbulb_outline),
      ('IMPORTANT', 'Important', Icons.campaign_outlined),
      ('WARNING', 'Warning', Icons.warning_amber_rounded),
      ('CAUTION', 'Caution', Icons.report_outlined),
    ]) {
      testWidgets('marks a [!$marker] alert with its own icon', (tester) async {
        await _pumpDocument(tester, '> [!$marker]\n> Mind the gap.');

        expect(find.byIcon(icon), findsOneWidget);
        expect(find.text(title), findsOneWidget);
        expect(
          find.textContaining('Mind the gap.', findRichText: true),
          findsOneWidget,
        );
      });
    }

    testWidgets('renders headings and paragraphs', (tester) async {
      await _pumpDocument(
        tester,
        '# Title\n\nFirst paragraph.\n\n## Section\n\nMore **bold** text.\n',
      );

      expect(find.text('Title'), findsOneWidget);
      expect(find.text('Section'), findsOneWidget);
      expect(find.text('First paragraph.'), findsOneWidget);
      expect(find.text('More bold text.'), findsOneWidget);
      expect(find.text('empty file'), findsNothing);
      expect(
        tester.getSemantics(find.text('Section')),
        matchesSemantics(isHeader: true, label: 'Section'),
      );
    });

    testWidgets('keeps centered list items and quoted paragraphs apart', (
      tester,
    ) async {
      await _pumpDocument(tester, '''
<div align="center">
<ul><li>Fast</li><li><b>Small</b></li></ul>
<ol><li>Clone</li><li>Run</li></ol>
<blockquote><p>First</p><p>Second</p></blockquote>
</div>
''');

      for (final text in [
        '• Fast\n• Small',
        '1. Clone\n2. Run',
        'First',
        'Second',
      ]) {
        expect(find.text(text, findRichText: true), findsOneWidget);
      }
    });

    testWidgets('an empty document says so', (tester) async {
      await _pumpDocument(tester, '  \n\n ');

      expect(find.text('empty file'), findsOneWidget);
      expect(
        find.text('Nothing to render. Edit the file to start writing.'),
        findsOneWidget,
      );
    });

    testWidgets('a scroll to a heading that does not exist ends at once', (
      tester,
    ) async {
      final controller = MarkdownDocumentController();
      addTearDown(controller.dispose);
      for (final data in ['  \n\n ', '# One\n\nText.\n']) {
        await _pumpDocument(tester, data, controller: controller);

        var done = false;
        unawaited(controller.scrollToHeading(1).then((_) => done = true));
        await tester.pump();
        expect(done, isTrue);
      }
    });

    testWidgets('the controller exposes the headings once laid out', (
      tester,
    ) async {
      final controller = MarkdownDocumentController();
      addTearDown(controller.dispose);
      var notified = 0;
      controller.addListener(() => notified++);
      await _pumpDocument(
        tester,
        '# One\n\n## Two\n\n## Two\n',
        controller: controller,
      );

      expect(notified, greaterThan(0));
      expect(controller.headings.map((heading) => heading.slug), [
        'one',
        'two',
        'two-1',
      ]);
    });

    group('in-document links', () {
      testWidgets('an #anchor link scrolls to its heading', (tester) async {
        final scrollController = _scrollController(tester);
        final calls = await _pumpDocument(
          tester,
          '[Jump to the end](#the-end)\n\n$_filler\n\n## The end\n\nDone.\n',
          scrollController: scrollController,
        );
        final viewport = tester.getRect(find.byType(Scaffold));
        expect(scrollController.offset, 0);
        expect(
          tester.getTopLeft(find.text('The end')).dy,
          greaterThan(viewport.bottom),
        );

        await tester.tapOnText(find.textRange.ofSubstring('Jump to the end'));
        await tester.pumpAndSettle();

        expect(scrollController.offset, greaterThan(0));
        final heading = tester.getRect(find.text('The end'));
        expect(heading.top, greaterThanOrEqualTo(viewport.top));
        expect(heading.bottom, lessThanOrEqualTo(viewport.bottom));
        expect(calls.links, isEmpty);
        expect(calls.missingAnchors, isEmpty);
      });

      testWidgets('an anchor with no heading reports it missing', (
        tester,
      ) async {
        final scrollController = _scrollController(tester);
        final calls = await _pumpDocument(
          tester,
          '[Nowhere](#no-such-heading)\n\n## Real heading\n',
          scrollController: scrollController,
        );

        await tester.tapOnText(find.textRange.ofSubstring('Nowhere'));
        await tester.pumpAndSettle();

        expect(calls.missingAnchors, ['no-such-heading']);
        expect(calls.links, isEmpty);
        expect(scrollController.offset, 0);
      });

      testWidgets('a link to this file with a fragment scrolls to it', (
        tester,
      ) async {
        final scrollController = _scrollController(tester);
        final calls = await _pumpDocument(
          tester,
          '[Usage section](README.md#usage)\n\n$_filler\n\n## Usage\n\nRun it.\n',
          scrollController: scrollController,
        );

        await tester.tapOnText(find.textRange.ofSubstring('Usage section'));
        await tester.pumpAndSettle();

        expect(calls.links, isEmpty);
        expect(scrollController.offset, greaterThan(0));
        final viewport = tester.getRect(find.byType(Scaffold));
        final heading = tester.getRect(find.text('Usage'));
        expect(heading.top, greaterThanOrEqualTo(viewport.top));
        expect(heading.bottom, lessThanOrEqualTo(viewport.bottom));
      });

      testWidgets('a link to this file with no fragment scrolls to the top', (
        tester,
      ) async {
        final scrollController = _scrollController(tester);
        final calls = await _pumpDocument(
          tester,
          '# Top\n\n$_filler\n\n[Back to the top](./README.md)\n',
          scrollController: scrollController,
        );
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(scrollController.offset, greaterThan(0));

        await tester.tapOnText(find.textRange.ofSubstring('Back to the top'));
        await tester.pumpAndSettle();

        expect(calls.links, isEmpty);
        expect(scrollController.offset, 0);
      });

      testWidgets('a lone # link scrolls to the top', (tester) async {
        final scrollController = _scrollController(tester);
        final calls = await _pumpDocument(
          tester,
          '# Top\n\n$_filler\n\n[Top of page](#)\n',
          scrollController: scrollController,
        );
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pumpAndSettle();

        await tester.tapOnText(find.textRange.ofSubstring('Top of page'));
        await tester.pumpAndSettle();

        expect(calls.links, isEmpty);
        expect(calls.missingAnchors, isEmpty);
        expect(scrollController.offset, 0);
      });

      testWidgets('a link to this file naming a missing heading reports it', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '[Gone](README.md#gone)\n\n## Here\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('Gone'));
        await tester.pumpAndSettle();

        expect(calls.links, isEmpty);
        expect(calls.missingAnchors, ['gone']);
      });
    });

    group('links that leave the document', () {
      testWidgets('a relative link opens the resolved remote path', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          'See [the guide](docs/guide.md#setup) for more.\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('the guide'));
        await tester.pump();

        expect(calls.links, const [
          MarkdownRemotePathTarget(
            '/home/demo/project/docs/guide.md',
            fragment: 'setup',
          ),
        ]);
      });

      testWidgets('a sibling file with the same name is another document', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '[Docs readme](docs/README.md)\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('Docs readme'));
        await tester.pump();

        expect(calls.links, const [
          MarkdownRemotePathTarget('/home/demo/project/docs/README.md'),
        ]);
      });

      testWidgets('an external link opens outside the app', (tester) async {
        final calls = await _pumpDocument(
          tester,
          'Visit [the site](https://example.com/docs?x=1).\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('the site'));
        await tester.pump();

        expect(calls.links, [
          MarkdownExternalTarget(Uri.parse('https://example.com/docs?x=1')),
        ]);
      });

      testWidgets('an unsupported link is handed over as unsupported', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '[Run it](javascript:alert(1))\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('Run it'));
        await tester.pump();

        expect(calls.links, const [
          MarkdownUnsupportedTarget('javascript:alert(1)'),
        ]);
      });

      testWidgets('a link inside a heading opens', (tester) async {
        final calls = await _pumpDocument(
          tester,
          '## Read [the guide](docs/guide.md)\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('the guide'));
        await tester.pump();

        expect(calls.links, const [
          MarkdownRemotePathTarget('/home/demo/project/docs/guide.md'),
        ]);
      });

      testWidgets('a link inside a centered HTML block opens', (tester) async {
        final calls = await _pumpDocument(
          tester,
          '<p align="center">\n  <a href="../CHANGELOG.md">Changelog</a>\n</p>\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('Changelog'));
        await tester.pump();

        expect(calls.links, const [
          MarkdownRemotePathTarget('/home/demo/CHANGELOG.md'),
        ]);
      });
    });

    group('images', () {
      testWidgets('loads an image from its resolved remote path', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '![logo](docs/logo.png)\n\n![rooted](/assets/banner.png)\n',
        );

        expect(calls.loads, const [
          MarkdownRemoteImageSource('/home/demo/project/docs/logo.png'),
          MarkdownRemoteImageSource(
            '/assets/banner.png',
            rootRelativeFrom: _documentPath,
          ),
        ]);
      });

      testWidgets('loads web, embedded and centered HTML images', (
        tester,
      ) async {
        final data = 'data:image/png;base64,${base64Encode(_pngBytes)}';
        final calls = await _pumpDocument(
          tester,
          '<p align="center">\n'
          '  <img src="docs/logo.png" width="88" alt="logo">\n'
          '</p>\n\n'
          '![badge](https://img.shields.io/badge/ci-green.svg)\n\n'
          '![dot]($data)\n',
        );

        expect(calls.loads, [
          const MarkdownRemoteImageSource('/home/demo/project/docs/logo.png'),
          MarkdownWebImageSource(
            Uri.parse('https://img.shields.io/badge/ci-green.svg'),
          ),
          MarkdownDataImageSource(Uri.parse(data)),
        ]);
      });

      testWidgets('tapping a loaded image opens it', (tester) async {
        final calls = await _pumpDocument(
          tester,
          'Before.\n\n![A screenshot](docs/shot.png)\n',
          loadImage: (_) async => _pngBytes,
        );
        await _decodeImage(tester);

        await tester.tap(find.byType(Image));
        await tester.pump();

        expect(calls.links, isEmpty);
        final opened = calls.openedImages.single;
        expect(
          opened.source,
          const MarkdownRemoteImageSource('/home/demo/project/docs/shot.png'),
        );
        expect(opened.bytes, _pngBytes);
        expect(opened.isSvg, isFalse);
        expect(opened.label, 'A screenshot');
      });

      testWidgets(
        'a linked and a plain copy of one image each keep their tap',
        (tester) async {
          final calls = await _pumpDocument(
            tester,
            '[![logo](docs/logo.png)](docs/guide.md)\n\n'
            '![logo](docs/logo.png)\n',
            loadImage: (_) async => _pngBytes,
          );
          final images = find.byType(Image);
          for (final element in images.evaluate().toList()) {
            await tester.runAsync(
              () => precacheImage((element.widget as Image).image, element),
            );
          }
          await tester.pump();

          await tester.tap(images.first);
          await tester.pump();
          expect(calls.openedImages, isEmpty);
          expect(calls.links, const [
            MarkdownRemotePathTarget('/home/demo/project/docs/guide.md'),
          ]);

          await tester.tap(images.last);
          await tester.pump();
          expect(calls.openedImages, hasLength(1));
          expect(calls.links, hasLength(1));
        },
      );

      testWidgets('decodes an image no larger than its header and the column', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '![dot](docs/dot.png)\n',
          loadImage: (_) async => _pngBytes,
        );
        await _decodeImage(tester);

        final provider = tester.widget<Image>(find.byType(Image)).image;
        expect(provider, isA<ResizeImage>());
        final resize = provider as ResizeImage;
        expect((resize.width, resize.height), (2, 2));

        await tester.tap(find.byType(Image));
        await tester.pump();
        expect(calls.openedImages.single.pixelSize, (width: 2, height: 2));
      });

      testWidgets('a new image generation loads every image again', (
        tester,
      ) async {
        var loads = 0;
        Future<void> pump(int generation) async {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: MarkdownDocumentView(
                  data: '![shot](docs/shot.png)\n',
                  documentPath: _documentPath,
                  onOpenLink: (_) {},
                  imageGeneration: generation,
                  loadImage: (_) async {
                    loads++;
                    return _pngBytes;
                  },
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        await pump(0);
        expect(loads, 1);
        await pump(0);
        expect(loads, 1, reason: 'an ordinary rebuild keeps the image');
        await pump(1);
        expect(loads, 2);
      });

      testWidgets('tapping a linked image follows the link instead', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '[![build](docs/badge.png)](https://ci.example.com/run)\n',
          loadImage: (_) async => _pngBytes,
        );
        await _decodeImage(tester);

        await tester.tap(find.byType(Image));
        await tester.pump();

        expect(calls.openedImages, isEmpty);
        expect(calls.links, [
          MarkdownExternalTarget(Uri.parse('https://ci.example.com/run')),
        ]);
      });

      testWidgets('tapping an HTML-linked image follows the link', (
        tester,
      ) async {
        final calls = await _pumpDocument(
          tester,
          '<p align="center">\n'
          '  <a href="docs/guide.md"><img src="docs/logo.png" alt="logo"></a>\n'
          '</p>\n',
          loadImage: (_) async => _pngBytes,
        );
        await _decodeImage(tester);

        await tester.tap(find.byType(Image));
        await tester.pump();

        expect(calls.openedImages, isEmpty);
        expect(calls.links, const [
          MarkdownRemotePathTarget('/home/demo/project/docs/guide.md'),
        ]);
      });

      testWidgets('an image that does not load shows its alt text', (
        tester,
      ) async {
        await _pumpDocument(tester, '![Architecture diagram](docs/arch.png)\n');

        expect(find.text('Architecture diagram'), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
        expect(find.byType(Image), findsNothing);
      });

      testWidgets('an image whose load throws shows its alt text', (
        tester,
      ) async {
        await _pumpDocument(
          tester,
          '![Diagram](docs/arch.png)\n',
          loadImage: (_) => Future<Uint8List?>.error(StateError('closed')),
        );

        expect(find.text('Diagram'), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      });

      testWidgets('an image with no alt text shows its file name', (
        tester,
      ) async {
        await _pumpDocument(tester, '![](docs/arch.png)\n');

        expect(find.text('arch.png'), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      });

      testWidgets('without a loader images show their alt text', (
        tester,
      ) async {
        await _pumpDocument(
          tester,
          '![Offline diagram](docs/arch.png)\n',
          withLoader: false,
        );

        expect(find.text('Offline diagram'), findsOneWidget);
        expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
      });
    });

    group('tables', () {
      const recommendationTable = '''
| PR | Head | CI | Files | Recommendation |
| --- | --- | --- | --- | --- |
| #1342 | `44414faeb` | Pass | — | Check both upload folders together. Keep the case-only rename recovery and the linked-folder fix in place. |
| #1347 | `d85b6fbca` | Pass | — | Open Files with one fewer round trip. |
''';

      testWidgets(
        'wraps long prose cells to fit the reading column without horizontal scrolling',
        (tester) async {
          await _pumpDocument(tester, recommendationTable);

          final tableRect = tester.getRect(find.byType(Table));
          expect(
            tableRect.width,
            lessThanOrEqualTo(markdownDocumentMaxColumnWidth),
          );

          final horizontalScrollable = find.byWidgetPredicate(
            (widget) =>
                widget is SingleChildScrollView &&
                widget.scrollDirection == Axis.horizontal,
          );
          final scrollView = tester.widget<SingleChildScrollView>(
            horizontalScrollable,
          );
          expect(scrollView.controller!.position.maxScrollExtent, 0);

          final shortRowRect = tester.getRect(
            find.text('Open Files with one fewer round trip.'),
          );
          final wrappedRowRect = tester.getRect(
            find.textContaining('Check both upload folders together.'),
          );
          expect(wrappedRowRect.height, greaterThan(shortRowRect.height));

          final prHeaderWidth = tester.getSize(find.text('PR')).width;
          expect(wrappedRowRect.width, greaterThan(prHeaderWidth * 2));
        },
      );

      testWidgets(
        'scrolls genuinely wide tables horizontally and keeps the scrollbar at the bottom edge',
        (tester) async {
          const wideTable = '''
| Col 1 | Col 2 | Col 3 | Col 4 | Col 5 | Col 6 | Col 7 | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| alpha-1 | beta-2 | gamma-3 | delta-4 | epsilon-5 | zeta-6 | eta-7 | A long note that still wraps inside a readable column instead of stretching across thousands of pixels on a single unwrapped line. |
''';
          await _pumpDocument(
            tester,
            wideTable,
            mediaPadding: const EdgeInsets.fromLTRB(0, 0, 84, 34),
            platform: TargetPlatform.iOS,
          );

          final horizontalScrollable = find.byWidgetPredicate(
            (widget) =>
                widget is SingleChildScrollView &&
                widget.scrollDirection == Axis.horizontal,
          );
          final scrollView = tester.widget<SingleChildScrollView>(
            horizontalScrollable,
          );
          final controller = scrollView.controller!;
          expect(controller.position.maxScrollExtent, greaterThan(0));

          // The prose column wraps instead of stretching to its single-line width,
          // while staying wide enough to read comfortably.
          final notesRect = tester.getRect(
            find.textContaining('A long note that still wraps'),
          );
          expect(notesRect.width, greaterThanOrEqualTo(120));
          expect(notesRect.width, lessThan(260));
          expect(notesRect.height, greaterThan(40));

          // Scroll so the Cupertino scrollbar fades in and updates its painter,
          // then check that it does not inherit the outer 34 pt bottom
          // safe-area inset.
          controller.jumpTo(40);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));

          final scrollbarFinder = find.byType(Scrollbar);
          expect(scrollbarFinder, findsOneWidget);
          expect(
            MediaQuery.paddingOf(tester.element(scrollbarFinder)),
            EdgeInsets.zero,
          );

          // The horizontal thumb must sit along the table's bottom edge rather
          // than lifted up by the outer 34 pt bottom safe-area inset.
          final tableHeight = tester.getSize(scrollbarFinder).height;
          final customPaintFinder = find.descendant(
            of: scrollbarFinder,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is CustomPaint &&
                  widget.foregroundPainter is ScrollbarPainter,
            ),
          );
          final customPaint = tester.widget<CustomPaint>(customPaintFinder);
          final painter = customPaint.foregroundPainter! as ScrollbarPainter;
          expect(painter.padding, EdgeInsets.zero);
          expect(
            customPaintFinder,
            paints..something((methodName, arguments) {
              if (methodName != #drawRRect) {
                return false;
              }
              final rect = arguments.first as RRect;
              return rect.bottom > tableHeight - 10 &&
                  rect.bottom <= tableHeight;
            }),
          );
        },
      );
    });
  });

  group('a long document', () {
    // Its last blocks are missing after the first frame.
    final document = _sections(200);
    final last = find.text('More of section 199.');

    int blocks(WidgetTester tester) => find
        .descendant(
          of: find.byType(MarkdownDocumentView),
          matching: find.byType(RichText),
        )
        .evaluate()
        .length;

    void expectAtTop(WidgetTester tester, Finder heading) => expect(
      tester.getTopLeft(heading).dy,
      closeTo(tester.getTopLeft(find.byType(MarkdownDocumentView)).dy, 40),
    );

    testWidgets('shows its start at once and the rest over later frames', (
      tester,
    ) async {
      await _pumpDocument(tester, document, settle: false);
      expect(find.text('Text of section 0.'), findsOneWidget);
      expect(last, findsNothing);
      var before = blocks(tester);
      expect(before, lessThanOrEqualTo(32));

      // Nobody touches it, and nothing else is moving.
      while (tester.binding.hasScheduledFrame) {
        await tester.pump();
        final now = blocks(tester);
        expect(now - before, lessThanOrEqualTo(64));
        before = now;
      }

      expect(before, 600);
      expect(last, findsOneWidget);
    });

    testWidgets('one with much text shows it a frame after its headings', (
      tester,
    ) async {
      final controller = MarkdownDocumentController();
      addTearDown(controller.dispose);
      await _pumpDocument(
        tester,
        _sections(200, text: 'Many words ' * 20),
        controller: controller,
        settle: false,
      );
      expect(controller.headings, hasLength(200));
      expect(controller.currentHeadingIndex(), isNull);
      expect(blocks(tester), 0);

      await tester.pump();
      expect(find.text('Section 0'), findsOneWidget);
      expect(blocks(tester), inInclusiveRange(1, 32));

      await tester.pumpAndSettle();
      expect(last, findsOneWidget);
    });

    for (final (missing, text) in [
      ('its last blocks', 'Text'),
      ('all of its text', 'Many words ' * 20),
    ]) {
      testWidgets('scrolls to a heading while $missing are missing', (
        tester,
      ) async {
        final controller = MarkdownDocumentController();
        addTearDown(controller.dispose);
        await _pumpDocument(
          tester,
          _sections(200, text: text),
          controller: controller,
          settle: false,
        );
        expect(find.text('Section 150'), findsNothing);

        var done = false;
        final scrolled = controller
            .scrollToHeading(150)
            .then((_) => done = true);
        await tester.pumpAndSettle();
        await scrolled;

        expect(done, isTrue);
        expectAtTop(tester, find.text('Section 150'));
      });
    }

    testWidgets('follows an #anchor link to a heading that is missing', (
      tester,
    ) async {
      final calls = await _pumpDocument(
        tester,
        '[Far down](#section-150)\n\n$document',
        settle: false,
      );
      expect(find.text('Section 150'), findsNothing);

      await tester.tapOnText(find.textRange.ofSubstring('Far down'));
      await tester.pumpAndSettle();

      expectAtTop(tester, find.text('Section 150'));
      expect(calls.missingAnchors, isEmpty);
    });

    testWidgets('knows its section while blocks are missing', (tester) async {
      final controller = MarkdownDocumentController();
      addTearDown(controller.dispose);
      final scrollController = _scrollController(tester);
      await _pumpDocument(
        tester,
        document,
        controller: controller,
        scrollController: scrollController,
        settle: false,
      );

      scrollController.jumpTo(400);
      await tester.pump();
      expect(last, findsNothing);
      final whileMissing = controller.currentHeadingIndex();
      expect(whileMissing, greaterThan(0));

      await tester.pumpAndSettle();
      expect(scrollController.offset, 400);
      expect(controller.currentHeadingIndex(), whileMissing);
    });

    for (final (change, data, imageGeneration, brightness) in [
      ('new text', '$document\n\nAdded.', 0, Brightness.light),
      ('new images', document, 1, Brightness.light),
      ('a refresh', '$document\n\nAdded.', 1, Brightness.light),
      ('another theme', document, 0, Brightness.dark),
    ]) {
      testWidgets('$change does not move the reader', (tester) async {
        final scrollController = _scrollController(tester);
        await _pumpDocument(
          tester,
          document,
          scrollController: scrollController,
        );
        final end = scrollController.position.maxScrollExtent;
        scrollController.jumpTo(end);
        await tester.pumpAndSettle();

        await _pumpDocument(
          tester,
          data,
          imageGeneration: imageGeneration,
          brightness: brightness,
          scrollController: scrollController,
          settle: false,
        );
        expect(scrollController.offset, end);
        expect(last, findsOneWidget);
      });

      testWidgets('$change while blocks are missing does not move the reader', (
        tester,
      ) async {
        final scrollController = _scrollController(tester);
        await _pumpDocument(
          tester,
          document,
          scrollController: scrollController,
          settle: false,
        );
        await tester.pump();
        expect(last, findsNothing);
        final end = scrollController.position.maxScrollExtent;
        scrollController.jumpTo(end);

        await _pumpDocument(
          tester,
          data,
          imageGeneration: imageGeneration,
          brightness: brightness,
          scrollController: scrollController,
          settle: false,
        );
        expect(scrollController.offset, end);

        await tester.pumpAndSettle();
        expect(scrollController.offset, end);
        expect(last, findsOneWidget);
      });
    }

    testWidgets('shorter new text while blocks are missing keeps the place', (
      tester,
    ) async {
      final scrollController = _scrollController(tester);
      await _pumpDocument(
        tester,
        _sections(70, text: 'Many words ' * 30),
        scrollController: scrollController,
        settle: false,
      );
      await tester.pump();
      expect(find.text('Section 69'), findsNothing);
      final end = scrollController.position.maxScrollExtent;
      scrollController.jumpTo(end);

      // Of these short paragraphs, as many as before do not reach this far.
      await _pumpDocument(
        tester,
        document,
        scrollController: scrollController,
        settle: false,
      );
      expect(scrollController.offset, end);
    });

    testWidgets('gives late images their own size, link and source', (
      tester,
    ) async {
      final calls = await _pumpDocument(
        tester,
        '<img src="docs/first.png" width="60" height="30">\n\n'
        '$document\n\n'
        '<img src="docs/sized.png" width="80" height="40">\n\n'
        '[![build](docs/badge.png)](docs/ci.md)\n',
        loadImage: (_) => Completer<Uint8List?>().future,
        settle: false,
      );
      expect(calls.loads, const [
        MarkdownRemoteImageSource('/home/demo/project/docs/first.png'),
      ]);

      await tester.pumpAndSettle();
      expect(calls.loads, const [
        MarkdownRemoteImageSource('/home/demo/project/docs/first.png'),
        MarkdownRemoteImageSource('/home/demo/project/docs/sized.png'),
        MarkdownRemoteImageSource('/home/demo/project/docs/badge.png'),
      ]);
      for (final size in const [Size(60, 30), Size(80, 40)]) {
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Container &&
                widget.constraints == BoxConstraints.tight(size),
          ),
          findsOneWidget,
        );
      }
      await tester.ensureVisible(find.text('build'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('build'));
      expect(calls.links, const [
        MarkdownRemotePathTarget('/home/demo/project/docs/ci.md'),
      ]);
    });

    testWidgets('can close while a scroll waits for missing blocks', (
      tester,
    ) async {
      final controller = MarkdownDocumentController();
      addTearDown(controller.dispose);
      await _pumpDocument(
        tester,
        document,
        controller: controller,
        settle: false,
      );
      var done = false;
      unawaited(controller.scrollToHeading(150).then((_) => done = true));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();

      expect(done, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('keeps an early selection, and "select all" takes it all', (
      tester,
    ) async {
      TextSelection? selected(Finder text) => tester
          .renderObject<RenderParagraph>(
            find.descendant(of: text, matching: find.byType(RichText)),
          )
          .selections
          .firstOrNull;

      final start = find.text('Text of section 0.');
      await _pumpDocument(tester, document, settle: false);
      await tester.longPress(start);
      expect(last, findsNothing);
      final early = selected(start);
      expect(early, isNotNull);

      await tester.pumpAndSettle();
      expect(selected(start), early);
      expect(selected(last), isNull);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pumpAndSettle();
      expect(selected(start)!.end, 'Text of section 0.'.length);
      expect(selected(last)!.end, 'More of section 199.'.length);
    });

    testWidgets('reaches a screen reader as a whole', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpDocument(tester, document, settle: false);
      expect(find.semantics.byLabel('Section 0'), findsOne);

      await tester.pumpAndSettle();
      expect(find.semantics.byLabel('Section 199'), findsOne);
      semantics.dispose();
    });
  });

  group('looksLikeSvgBytes', () {
    for (final (label, text, expected) in [
      ('an svg root', '<svg xmlns="http://www.w3.org/2000/svg"/>', true),
      ('an XML prolog', '<?xml version="1.0"?>\n<svg></svg>', true),
      ('a leading comment', '<!-- logo -->\n<svg></svg>', true),
      ('leading space and caps', '  \n<SVG></SVG>', true),
      ('other XML', '<?xml version="1.0"?>\n<rss></rss>', false),
      ('HTML', '<html><body>hi</body></html>', false),
      ('empty bytes', '', false),
    ]) {
      test('${expected ? 'accepts' : 'rejects'} $label', () {
        expect(
          looksLikeSvgBytes(Uint8List.fromList(utf8.encode(text))),
          expected,
        );
      });
    }

    test('rejects PNG bytes', () {
      expect(looksLikeSvgBytes(_pngBytes), isFalse);
    });
  });
}
