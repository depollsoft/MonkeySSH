import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';

import '../../helpers/in_memory_sftp.dart';
import '../../helpers/sftp_test_app.dart';
import '../../helpers/tooltip_finder.dart';

const _notes = '/home/demo/notes.txt';

/// Opens [filePath] in the editor by tapping it, or through a path link
/// with [openFromLink], and types the phone's edit.
Future<InMemorySftpClient> _openNotesInEditor(
  WidgetTester tester, {
  String filePath = _notes,
  String initialText = 'line one\n',
  bool openFromLink = false,
  bool hideHiddenFiles = false,
  String? browserFilter,
}) async {
  final server = InMemorySftpClient()
    ..writeFile(filePath, utf8.encode(initialText));
  final host = connectSftpHost(server);
  if (hideHiddenFiles) {
    await SettingsSftpBrowserViewStore(SettingsService(host.database))
        .save(1, const SftpBrowserViewSettings(showHidden: false));
  }

  await tester.pumpWidget(
    host.app(
      SftpScreen(
        hostId: 1,
        connectionId: 7,
        initialPath: openFromLink ? filePath : null,
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (browserFilter != null) {
    await tester.tap(findTooltip('Show filter bar'));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('sftpFilterField')),
      browserFilter,
    );
    await tester.pumpAndSettle();
  }
  if (!openFromLink) {
    await tester.tap(find.text(filePath.split('/').last));
    await tester.pumpAndSettle();
  }
  expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
  await tester.enterText(remoteEditorField, 'line one\nfrom the phone\n');
  await tester.pump();
  return server;
}

Future<void> _tapSave(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(TextButton, 'Save'));
  await tester.pumpAndSettle();
}

/// Registers tests from sftp_editor_conflict_test.dart.
void registerPresentationScreensSftpEditorConflictTests() {
  group('sftp_editor_conflict', () {
    group('SFTP editor save conflicts', () {
      testWidgets('a 10 MB file keeps the untouched tail on save', (
        tester,
      ) async {
        final page = 'abcdefg\n' * (128 * 1024 ~/ 8);
        final server = await _openNotesInEditor(tester, initialText: page * 80);
        expect(find.text('Page 1 of 80'), findsOneWidget);
        await _tapSave(tester);

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(server.text(_notes), 'line one\nfrom the phone\n${page * 79}');
        await closeSftpApp(tester);
      });

      testWidgets('a stale listing cannot open a truncated file for editing', (
        tester,
      ) async {
        final server = await _openNotesInEditor(tester);
        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();

        server.writeFile(_notes, utf8.encode('a' * (10 * 1024 * 1024 + 1)));
        await tester.tap(find.text('notes.txt'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(
          find.text('File is too large to edit here (max 10 MB)'),
          findsOneWidget,
        );
        expect(server.writes, isEmpty);
        await closeSftpApp(tester);
      });

      testWidgets('an unchanged file saves with no extra prompt', (
        tester,
      ) async {
        final server = await _openNotesInEditor(tester);
        server.now += 60;

        await _tapSave(tester);

        expect(find.text('File changed on the host'), findsNothing);
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(server.text(_notes), 'line one\nfrom the phone\n');
        expect(find.text('Saved "notes.txt"'), findsOneWidget);
        await closeSftpApp(tester);
      });

      testWidgets(
        'an agent edit before the save prompts instead of overwriting',
        (tester) async {
          final server = await _openNotesInEditor(tester);
          server.writeFile(
            _notes,
            utf8.encode('line one\nfrom the agent\n'),
            modifyTime: server.now + 5,
          );

          await _tapSave(tester);

          expect(find.text('File changed on the host'), findsOneWidget);
          expect(server.text(_notes), 'line one\nfrom the agent\n');

          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
          expect(server.text(_notes), 'line one\nfrom the agent\n');

          await _tapSave(tester);
          await tester.tap(find.text('Overwrite host file'));
          await tester.pumpAndSettle();
          expect(server.text(_notes), 'line one\nfrom the phone\n');
          expect(find.byType(RemoteTextEditorScreen), findsNothing);
          await closeSftpApp(tester);
        },
      );

      testWidgets('a rewrite with identical bytes saves with no prompt', (
        tester,
      ) async {
        final server = await _openNotesInEditor(tester);
        // `git stash && git stash pop` or `sed -i` rewrites the same bytes.
        server.writeFile(
          _notes,
          utf8.encode('line one\n'),
          modifyTime: server.now + 30,
        );

        await _tapSave(tester);

        expect(find.text('File changed on the host'), findsNothing);
        expect(server.text(_notes), 'line one\nfrom the phone\n');
        await closeSftpApp(tester);
      });

      testWidgets('save as a copy writes beside the original only', (
        tester,
      ) async {
        final server = await _openNotesInEditor(tester);
        server.writeFile(_notes, utf8.encode('line one\nfrom the agent\n'));

        await _tapSave(tester);
        await tester.tap(find.text('Save as a copy'));
        await tester.pumpAndSettle();

        expect(server.text(_notes), 'line one\nfrom the agent\n');
        expect(
          server.text('/home/demo/notes (copy).txt'),
          'line one\nfrom the phone\n',
        );
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(
          find.text('Saved your edits as "notes (copy).txt"'),
          findsOneWidget,
        );
        expect(find.text('notes (copy).txt'), findsOneWidget);
        await closeSftpApp(tester);
      });

      testWidgets('a saved copy stays in view when the filter leaves it out', (
        tester,
      ) async {
        final server = await _openNotesInEditor(
          tester,
          browserFilter: 'notes.',
        );
        server.writeFile(_notes, utf8.encode('line one\nfrom the agent\n'));

        await _tapSave(tester);
        await tester.tap(find.text('Save as a copy'));
        await tester.pumpAndSettle();

        expect(
          server.text('/home/demo/notes (copy).txt'),
          'line one\nfrom the phone\n',
        );
        expect(find.text('notes (copy).txt'), findsOneWidget);
        expect(find.text('notes.txt'), findsOneWidget);
        await closeSftpApp(tester);
      });

      testWidgets('a copy saved from a path link stays in view when hidden', (
        tester,
      ) async {
        const dotNotes = '/home/demo/.notes.txt';
        final server = await _openNotesInEditor(
          tester,
          filePath: dotNotes,
          openFromLink: true,
          hideHiddenFiles: true,
        );
        server.writeFile(dotNotes, utf8.encode('line one\nfrom the agent\n'));

        await _tapSave(tester);
        await tester.tap(find.text('Save as a copy'));
        await tester.pumpAndSettle();

        expect(
          server.text('/home/demo/.notes (copy).txt'),
          'line one\nfrom the phone\n',
        );
        expect(find.text('.notes (copy).txt'), findsOneWidget);
        await closeSftpApp(tester);
      });

      testWidgets('reload loads the host version and becomes the baseline', (
        tester,
      ) async {
        final server = await _openNotesInEditor(tester);
        server.writeFile(
          _notes,
          utf8.encode('line one\nfrom the agent\n'),
          modifyTime: server.now + 5,
        );

        await _tapSave(tester);
        await tester.tap(find.text('Reload from host'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Discard and reload'));
        await tester.pumpAndSettle();

        final field = tester.widget<TextField>(remoteEditorField);
        expect(field.controller!.text, 'line one\nfrom the agent\n');

        // A save after reloading is checked against the reloaded version.
        await tester.enterText(
          find.byWidget(field),
          'line one\nfrom the agent\nand the phone\n',
        );
        await tester.pump();
        await _tapSave(tester);
        expect(find.text('File changed on the host'), findsNothing);
        expect(
          server.text(_notes),
          'line one\nfrom the agent\nand the phone\n',
        );
        await closeSftpApp(tester);
      });
    });
  });
}
