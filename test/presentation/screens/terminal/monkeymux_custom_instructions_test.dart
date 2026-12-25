import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_viewer_screen.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/screens/terminal/monkeymux_custom_instructions.dart';
import 'package:monkeyssh/presentation/widgets/syntax_highlight_controller.dart';

import '../../../helpers/in_memory_sftp.dart';
import '../../../helpers/sftp_test_app.dart';
import '../../../helpers/tooltip_finder.dart';

const _home = '/home/demo';

Future<({InMemorySftpClient server, String? Function() poppedResult})>
_pumpPushedSftpEditor(
  WidgetTester tester, {
  required String initialPath,
  String? initialWorkingDirectory,
  Map<String, String> files = const {},
  Set<String> directories = const {},
  bool openInEditor = true,
  bool createIfMissing = true,
}) async {
  final server = InMemorySftpClient();
  for (final dir in directories) {
    server.directories.add(dir);
  }
  for (final entry in files.entries) {
    server.writeFile(entry.key, utf8.encode(entry.value));
  }
  final app = connectSftpHost(server).app;
  String? result;
  var popped = false;

  await tester.pumpWidget(
    app(
      Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                result = await Navigator.of(context).push<String>(
                  MaterialPageRoute<String>(
                    builder: (_) => SftpScreen(
                      hostId: 1,
                      connectionId: 7,
                      initialPath: initialPath,
                      initialWorkingDirectory: initialWorkingDirectory,
                      openInEditor: openInEditor,
                      createIfMissing: createIfMissing,
                      showCloseButton: true,
                    ),
                  ),
                );
                popped = true;
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();

  return (server: server, poppedResult: () => popped ? result : null);
}

Future<void> _pumpScopeDialog(
  WidgetTester tester, {
  required String? projectDirectory,
  required ValueChanged<MonkeyMuxCustomInstructionsScope?> onPicked,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: FluttyTheme.dark,
      home: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () async => onPicked(
              await showMonkeyMuxCustomInstructionsScopeDialog(
                context: context,
                projectDirectory: projectDirectory,
              ),
            ),
            child: const Text('Ask'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Ask'));
  await tester.pumpAndSettle();
}

Future<void> _enterAndSave(WidgetTester tester, String text) async {
  await tester.enterText(remoteEditorField, text);
  await tester.pump();
  await tester.tap(find.text('Save'));
  await tester.pumpAndSettle();
}

void main() {
  group('resolveProjectCustomInstructionsPath', () {
    test('joins POSIX and home-relative project paths', () {
      expect(
        resolveProjectCustomInstructionsPath('/Users/demo/project'),
        '/Users/demo/project/.agents/monkeymux.md',
      );
      expect(
        resolveProjectCustomInstructionsPath('/Users/demo/project/'),
        '/Users/demo/project/.agents/monkeymux.md',
      );
      expect(
        resolveProjectCustomInstructionsPath('~'),
        '~/.agents/monkeymux.md',
      );
      expect(
        resolveProjectCustomInstructionsPath('~/Code/app/'),
        '~/Code/app/.agents/monkeymux.md',
      );
    });

    test('returns null for missing or non-absolute paths', () {
      expect(resolveProjectCustomInstructionsPath(null), isNull);
      expect(resolveProjectCustomInstructionsPath(''), isNull);
      expect(resolveProjectCustomInstructionsPath('   '), isNull);
      expect(resolveProjectCustomInstructionsPath('relative/dir'), isNull);
    });
  });

  group('showMonkeyMuxCustomInstructionsScopeDialog', () {
    testWidgets('lets the user choose project or user scope', (tester) async {
      MonkeyMuxCustomInstructionsScope? picked;
      await _pumpScopeDialog(
        tester,
        projectDirectory: '/srv/repo',
        onPicked: (scope) => picked = scope,
      );
      expect(find.text('Custom instructions'), findsOneWidget);
      expect(find.text('/srv/repo/.agents/monkeymux.md'), findsOneWidget);
      expect(find.text('~/.agents/monkeymux.md'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('custom-instructions-scope-project')),
      );
      await tester.pumpAndSettle();
      expect(picked, MonkeyMuxCustomInstructionsScope.project);

      await tester.tap(find.text('Ask'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('custom-instructions-scope-user')),
      );
      await tester.pumpAndSettle();
      expect(picked, MonkeyMuxCustomInstructionsScope.user);
    });

    testWidgets(
      'disables project choice when no project directory is available',
      (tester) async {
        MonkeyMuxCustomInstructionsScope? picked;
        await _pumpScopeDialog(
          tester,
          projectDirectory: null,
          onPicked: (scope) => picked = scope,
        );
        expect(find.text('Current folder unavailable'), findsOneWidget);

        final projectTile = tester.widget<ListTile>(
          find.byKey(const ValueKey('custom-instructions-scope-project')),
        );
        expect(projectTile.enabled, isFalse);

        await tester.tap(
          find.byKey(const ValueKey('custom-instructions-scope-user')),
        );
        await tester.pumpAndSettle();
        expect(picked, MonkeyMuxCustomInstructionsScope.user);
      },
    );
  });

  group('SftpScreen openInEditor flow for custom instructions', () {
    testWidgets(
      'opens existing markdown instructions straight in the text editor and '
      'pops back after saving',
      (tester) async {
        const remotePath = '$_home/repo/.agents/monkeymux.md';
        final harness = await _pumpPushedSftpEditor(
          tester,
          initialPath: remotePath,
          directories: {'$_home/repo', '$_home/repo/.agents'},
          files: {remotePath: '# Existing rule\n'},
        );

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(find.byType(RemoteMarkdownViewerScreen), findsNothing);

        final editorField = tester.widget<TextField>(remoteEditorField);
        expect(editorField.controller, isA<SyntaxHighlightController>());
        expect(editorField.controller?.text, '# Existing rule\n');

        await tester.enterText(
          find.byWidget(editorField),
          '# Updated rule\nKeep replies concise.\n',
        );
        await tester.pump();

        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(
          harness.server.text(remotePath),
          '# Updated rule\nKeep replies concise.\n',
        );
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(find.byType(SftpScreen), findsNothing);
        expect(harness.poppedResult(), 'Saved "monkeymux.md"');

        await closeSftpApp(tester);
      },
    );

    testWidgets(
      'canceling a missing custom instructions file leaves .agents uncreated',
      (tester) async {
        const userPath = '~/.agents/monkeymux.md';
        const resolvedUserDir = '$_home/.agents';
        const resolvedUserFile = '$resolvedUserDir/monkeymux.md';

        final harness = await _pumpPushedSftpEditor(
          tester,
          initialPath: userPath,
        );
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(harness.server.directories.contains(resolvedUserDir), isFalse);
        expect(harness.server.files.containsKey(resolvedUserFile), isFalse);

        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        expect(harness.server.directories.contains(resolvedUserDir), isFalse);
        expect(harness.server.files.containsKey(resolvedUserFile), isFalse);
        expect(find.byType(SftpScreen), findsNothing);
        expect(harness.poppedResult(), isNull);
        await closeSftpApp(tester);
      },
    );

    testWidgets(
      'creates missing .agents directory and writes monkeymux.md on save',
      (tester) async {
        const userPath = '~/.agents/monkeymux.md';
        const resolvedUserDir = '$_home/.agents';
        const resolvedUserFile = '$resolvedUserDir/monkeymux.md';

        final harness = await _pumpPushedSftpEditor(
          tester,
          initialPath: userPath,
        );
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        await _enterAndSave(tester, 'Always run tests before commit.\n');

        expect(harness.server.directories.contains(resolvedUserDir), isTrue);
        expect(
          harness.server.text(resolvedUserFile),
          'Always run tests before commit.\n',
        );
        expect(find.byType(SftpScreen), findsNothing);
        expect(harness.poppedResult(), 'Created "monkeymux.md"');

        await closeSftpApp(tester);
      },
    );

    testWidgets('reports a clear error when .agents exists as a regular file', (
      tester,
    ) async {
      final harness = await _pumpPushedSftpEditor(
        tester,
        initialPath: '$_home/repo/.agents/monkeymux.md',
        directories: {'$_home/repo'},
        files: {'$_home/repo/.agents': 'not a dir'},
      );

      expect(find.byType(RemoteTextEditorScreen), findsNothing);
      expect(find.byType(SftpScreen), findsNothing);
      expect(harness.poppedResult(), contains('is not a directory'));

      await closeSftpApp(tester);
    });

    testWidgets(
      'saves an existing root-level file and pops back with the saved message',
      (tester) async {
        const remotePath = '/monkeymux.md';
        final harness = await _pumpPushedSftpEditor(
          tester,
          initialPath: remotePath,
          files: {remotePath: '# Root rule\n'},
        );

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        await _enterAndSave(tester, '# Updated root rule\n');

        expect(harness.server.text(remotePath), '# Updated root rule\n');
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(find.byType(SftpScreen), findsNothing);
        expect(harness.poppedResult(), 'Saved "monkeymux.md"');

        await closeSftpApp(tester);
      },
    );

    testWidgets(
      'creates a missing root-level file and pops back with the created message',
      (tester) async {
        const remotePath = '/monkeymux.md';
        final harness = await _pumpPushedSftpEditor(
          tester,
          initialPath: remotePath,
        );

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        await _enterAndSave(tester, '# New root rule\n');

        expect(harness.server.text(remotePath), '# New root rule\n');
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(find.byType(SftpScreen), findsNothing);
        expect(harness.poppedResult(), 'Created "monkeymux.md"');

        await closeSftpApp(tester);
      },
    );
  });
}
