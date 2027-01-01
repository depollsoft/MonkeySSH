// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_targets.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_viewer_screen.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

import '../helpers/tooltip_finder.dart';

const _remotePath = '/home/demo/project/README.md';

/// Sixty paragraphs, enough to push what follows well below the fold.
final _filler = [for (var i = 0; i < 60; i++) 'Filler paragraph number $i.']
    .join('\n\n');

/// Three sections, each long enough that its heading can scroll to the top.
final _longDocument =
    '# Title\n\nFirst paragraph.\n\n## Install\n\n$_filler\n\n'
    '## Usage\n\nRun it.\n\n$_filler\n';

typedef _OpenedPath = ({MarkdownRemotePathTarget target, String documentPath});

/// Opens the viewer from a home page, so Close and Back have a page to
/// return to.
Future<List<_OpenedPath>> _pumpViewer(
  WidgetTester tester, {
  required String text,
  Future<String> Function()? reload,
  Future<bool> Function()? edit,
  Future<void> Function(MarkdownRemotePathTarget target)? openRemotePath,
  String Function(String directory)? describeDirectory,
  String? initialFragment,
  bool closeButton = true,
}) async {
  final opened = <_OpenedPath>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => RemoteMarkdownViewerScreen(
                  remotePath: _remotePath,
                  initialText: text,
                  actions: RemoteMarkdownDocumentActions(
                    loadImage: (_) async => null,
                    openRemotePath: (target, {required documentPath}) {
                      opened.add((target: target, documentPath: documentPath));
                      return openRemotePath?.call(target) ?? Future.value();
                    },
                    describeDirectory: describeDirectory,
                  ),
                  reload: reload ?? () async => text,
                  edit: edit,
                  initialFragment: initialFragment,
                  closeButton: closeButton,
                ),
              ),
            ),
            child: const Text('Open viewer'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open viewer'));
  await tester.pumpAndSettle();
  return opened;
}

Rect _screen(WidgetTester tester) =>
    Offset.zero & tester.view.physicalSize / tester.view.devicePixelRatio;

bool _onScreen(WidgetTester tester, Finder finder) {
  final rect = tester.getRect(finder);
  final screen = _screen(tester);
  return rect.top >= screen.top && rect.bottom <= screen.bottom;
}

/// The marker beside the heading of the section the reader is in.
final _youAreHere = find.byType(CursorBlock);

Finder _inSheet(Finder finder) =>
    find.descendant(of: find.byType(BottomSheet), matching: finder);

void main() {
  group('unsupportedMarkdownLinkMessage', () {
    for (final (href, message) in [
      ('javascript:alert(1)', 'MonkeySSH does not open javascript: links'),
      ('file:///etc/passwd', 'MonkeySSH does not open file: links'),
      ('', 'This link has no target to open'),
      ('?query', 'This link has no target to open'),
    ]) {
      test('describes "$href"', () {
        expect(unsupportedMarkdownLinkMessage(href), message);
      });
    }
  });

  group('RemoteMarkdownViewerScreen', () {
    testWidgets('titles the page with the file name and its folder', (
      tester,
    ) async {
      await _pumpViewer(
        tester,
        text: '# Title\n\nBody.\n',
        describeDirectory: (directory) =>
            directory.replaceFirst('/home/demo', '~'),
      );

      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('README.md'),
        ),
        findsOneWidget,
      );
      expect(find.text('~/project'), findsOneWidget);
      expect(find.text('Body.'), findsOneWidget);
    });

    testWidgets('the folder shows as a path without a formatter', (
      tester,
    ) async {
      await _pumpViewer(tester, text: 'Body.\n');

      expect(find.text('/home/demo/project'), findsOneWidget);
    });

    group('contents', () {
      testWidgets('lists the headings and scrolls to the one tapped', (
        tester,
      ) async {
        await _pumpViewer(tester, text: _longDocument);
        expect(_onScreen(tester, find.text('Usage')), isFalse);

        await tester.tap(findTooltip('Contents'));
        await tester.pumpAndSettle();

        expect(_inSheet(find.text('contents')), findsOneWidget);
        for (final heading in ['Title', 'Install', 'Usage']) {
          expect(_inSheet(find.text(heading)), findsOneWidget);
        }
        expect(_inSheet(_youAreHere), findsOneWidget);

        await tester.tap(_inSheet(find.text('Usage')));
        await tester.pumpAndSettle();

        expect(find.byType(BottomSheet), findsNothing);
        expect(find.text('Usage'), findsOneWidget);
        expect(_onScreen(tester, find.text('Usage')), isTrue);
        expect(_onScreen(tester, find.text('First paragraph.')), isFalse);
      });

      testWidgets('marks the section the reader is in', (tester) async {
        await _pumpViewer(tester, text: _longDocument);
        await tester.tap(findTooltip('Contents'));
        await tester.pumpAndSettle();
        await tester.tap(_inSheet(find.text('Usage')));
        await tester.pumpAndSettle();

        await tester.tap(findTooltip('Contents'));
        await tester.pumpAndSettle();

        expect(
          tester.getTopLeft(_inSheet(_youAreHere)).dy,
          closeTo(tester.getTopLeft(_inSheet(find.text('Usage'))).dy, 24),
        );
      });

      testWidgets('dismissing the sheet leaves the scroll position alone', (
        tester,
      ) async {
        await _pumpViewer(tester, text: _longDocument);
        final before = tester.getTopLeft(find.text('First paragraph.'));

        await tester.tap(findTooltip('Contents'));
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(20, 20));
        await tester.pumpAndSettle();

        expect(find.byType(BottomSheet), findsNothing);
        expect(tester.getTopLeft(find.text('First paragraph.')), before);
      });

      for (final (label, text) in [
        ('one heading', '# Only heading\n\nText.\n'),
        ('no headings', 'Just text.\n'),
      ]) {
        testWidgets('is hidden with $label', (tester) async {
          await _pumpViewer(tester, text: text);

          expect(findTooltip('Contents'), findsNothing);
        });
      }
    });

    group('edit', () {
      TextButton editButton(WidgetTester tester) =>
          tester.widget<TextButton>(find.widgetWithText(TextButton, 'Edit'));

      testWidgets('does not reload when the editor did not save', (
        tester,
      ) async {
        var editCalls = 0;
        var reloadCalls = 0;
        final saved = Completer<bool>();
        await _pumpViewer(
          tester,
          text: 'Original text.\n',
          edit: () {
            editCalls++;
            return saved.future;
          },
          reload: () async {
            reloadCalls++;
            return 'Original text.\n';
          },
        );

        await tester.tap(find.widgetWithText(TextButton, 'Edit'));
        await tester.pump();
        expect(editCalls, 1);
        expect(editButton(tester).onPressed, isNull, reason: 'one at a time');

        saved.complete(false);
        await tester.pumpAndSettle();

        expect(reloadCalls, 0);
        expect(find.text('Original text.'), findsOneWidget);
        expect(editButton(tester).onPressed, isNotNull);
      });

      testWidgets('reloads after the editor saved', (tester) async {
        var reloadCalls = 0;
        await _pumpViewer(
          tester,
          text: 'Original text.\n',
          edit: () async => true,
          reload: () async {
            reloadCalls++;
            return 'Original text.\n';
          },
        );

        await tester.tap(find.widgetWithText(TextButton, 'Edit'));
        await tester.pumpAndSettle();

        expect(reloadCalls, 1);
        expect(editButton(tester).onPressed, isNotNull);
      });

      testWidgets('shows the saved text after the editor saved', (
        tester,
      ) async {
        await _pumpViewer(
          tester,
          text: '# Title\n\nOriginal text.\n',
          edit: () async => true,
          reload: () async => '# Title\n\nSaved text.\n',
        );

        await tester.tap(find.widgetWithText(TextButton, 'Edit'));
        await tester.pumpAndSettle();

        expect(find.text('Saved text.'), findsOneWidget);
        expect(find.text('Original text.'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('there is no Edit button without an editor', (tester) async {
        await _pumpViewer(tester, text: 'Text.\n');

        expect(find.widgetWithText(TextButton, 'Edit'), findsNothing);
      });
    });

    group('navigation', () {
      testWidgets('Close returns to the page that opened the viewer', (
        tester,
      ) async {
        await _pumpViewer(tester, text: 'Text.\n');

        await tester.tap(findTooltip('Close'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
        expect(find.text('Open viewer'), findsOneWidget);
      });

      testWidgets('a document reached through a link has a Back button', (
        tester,
      ) async {
        await _pumpViewer(tester, text: 'Text.\n', closeButton: false);

        expect(findTooltip('Close'), findsNothing);
        expect(find.byType(BackButton), findsOneWidget);

        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);
      });
    });

    group('links', () {
      testWidgets('shows progress until the linked path opens', (tester) async {
        final opening = Completer<void>();
        final opened = await _pumpViewer(
          tester,
          text: 'Read [the guide](docs/guide.md#setup).\n',
          openRemotePath: (_) => opening.future,
        );
        expect(find.byType(LinearProgressIndicator), findsNothing);

        await tester.tapOnText(find.textRange.ofSubstring('the guide'));
        await tester.pump();

        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(opened, hasLength(1));
        expect(
          opened.single.target,
          const MarkdownRemotePathTarget(
            '/home/demo/project/docs/guide.md',
            fragment: 'setup',
          ),
        );
        expect(opened.single.documentPath, _remotePath);

        opening.complete();
        await tester.pump();

        expect(find.byType(LinearProgressIndicator), findsNothing);
      });

      testWidgets('an unsupported link explains itself', (tester) async {
        final opened = await _pumpViewer(
          tester,
          text: '[Run it](javascript:alert(1))\n',
        );

        await tester.tapOnText(find.textRange.ofSubstring('Run it'));
        await tester.pump();

        expect(
          find.text('MonkeySSH does not open javascript: links'),
          findsOneWidget,
        );
        expect(opened, isEmpty);
      });

      testWidgets('an anchor with no heading explains itself', (tester) async {
        await _pumpViewer(tester, text: '[Nowhere](#nope)\n\n## Here\n');

        await tester.tapOnText(find.textRange.ofSubstring('Nowhere'));
        await tester.pumpAndSettle();

        expect(
          find.text('No heading named "#nope" in this document'),
          findsOneWidget,
        );
      });
    });

    group('initial fragment', () {
      testWidgets('scrolls to the heading a link named', (tester) async {
        await _pumpViewer(
          tester,
          text: _longDocument,
          initialFragment: 'usage',
        );

        expect(_onScreen(tester, find.text('Usage')), isTrue);
        expect(_onScreen(tester, find.text('First paragraph.')), isFalse);
      });

      testWidgets('scrolls to one far down a document of many blocks', (
        tester,
      ) async {
        await _pumpViewer(
          tester,
          text:
              '$_longDocument\n${'$_longDocument\n' * 10}\n## End\n\n$_filler',
          initialFragment: 'end',
        );

        expect(_onScreen(tester, find.text('End')), isTrue);
      });

      testWidgets('says so when the heading does not exist', (tester) async {
        await _pumpViewer(tester, text: _longDocument, initialFragment: 'nope');

        expect(
          find.text('No heading named "#nope" in README.md'),
          findsOneWidget,
        );
        expect(_onScreen(tester, find.text('First paragraph.')), isTrue);
      });
    });

    group('pull to refresh', () {
      Future<void> pullToRefresh(WidgetTester tester) async {
        await tester.fling(
          find.text('First paragraph.'),
          const Offset(0, 400),
          1000,
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
      }

      testWidgets('reads the document again', (tester) async {
        var reloads = 0;
        await _pumpViewer(
          tester,
          text: '# Title\n\nFirst paragraph.\n',
          reload: () async {
            reloads++;
            return '# Title\n\nFirst paragraph.\n';
          },
        );

        await pullToRefresh(tester);

        expect(reloads, 1);
        expect(find.byType(RefreshProgressIndicator), findsNothing);
      });

      testWidgets('shows what changed on the host', (tester) async {
        await _pumpViewer(
          tester,
          text: '# Title\n\nFirst paragraph.\n',
          reload: () async =>
              '# Title\n\nFirst paragraph.\n\nAdded on the host.\n',
        );

        await pullToRefresh(tester);

        expect(find.text('Added on the host.'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('a refused read shows its message', (tester) async {
        await _pumpViewer(
          tester,
          text: '# Title\n\nFirst paragraph.\n',
          reload: () async => throw const RemoteMarkdownReadException(
            'File is too large to render here (max 1 MB)',
          ),
        );

        await pullToRefresh(tester);

        expect(
          find.text('File is too large to render here (max 1 MB)'),
          findsOneWidget,
        );
        expect(find.text('First paragraph.'), findsOneWidget);
      });

      testWidgets('a failed read keeps the document and says so', (
        tester,
      ) async {
        await _pumpViewer(
          tester,
          text: '# Title\n\nFirst paragraph.\n',
          reload: () async => throw StateError('channel closed'),
        );

        await pullToRefresh(tester);

        expect(
          find.text(
            'Could not reload README.md. Check the connection and try again.',
          ),
          findsOneWidget,
        );
        expect(find.text('First paragraph.'), findsOneWidget);
      });
    });
  });
}
