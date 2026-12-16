import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';
import 'package:monkeyssh/presentation/widgets/syntax_highlight_controller.dart';

import '../../helpers/in_memory_sftp.dart';
import '../../helpers/test_fixtures.dart';
import '../../helpers/tooltip_finder.dart';

const _home = '/home/demo';

String _text(InMemorySftpClient server, String path) =>
    utf8.decode(server.files[path]!);

Future<InMemorySftpClient> _pumpSftp(
  WidgetTester tester, {
  Map<String, String> files = const {},
  Set<String> directories = const {},
  bool showHidden = true,
  ThemeData? theme,
}) async {
  final server = InMemorySftpClient();
  for (final dir in directories) {
    server.directories.add(dir);
  }
  for (final entry in files.entries) {
    server.writeFile(entry.key, utf8.encode(entry.value));
  }
  final ssh = ClosableMockSshClient();
  when(ssh.sftp).thenAnswer((_) async => server);
  final session = SshSession(
    connectionId: 7,
    hostId: 1,
    client: ssh,
    config: const SshConnectionConfig(
      hostname: 'demo.example.com',
      port: 22,
      username: 'demo',
    ),
  );
  addTearDown(session.close);
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  if (!showHidden) {
    await SettingsSftpBrowserViewStore(SettingsService(db))
        .save(1, const SftpBrowserViewSettings(showHidden: false));
  }

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        activeSessionsProvider.overrideWith(
          () => TestActiveSessionsNotifier(sessions: [session]),
        ),
        monetizationServiceProvider.overrideWithValue(
          createMockMonetizationService(),
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeMonetizationState),
        ),
      ],
      child: MaterialApp(
        theme: theme ?? FluttyTheme.dark,
        home: const SftpScreen(hostId: 1, connectionId: 7),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return server;
}

Future<void> _openNewFileSheet(WidgetTester tester) async {
  await tester.tap(findTooltip('Add to folder'));
  await tester.pumpAndSettle();
  expect(find.text('add to folder'), findsOneWidget);
  await tester.tap(find.text('New file'));
  await tester.pumpAndSettle();
  expect(find.text('new file'), findsOneWidget);
}

final _newFileField = find.byKey(const ValueKey('sftpNewFileNameField'));

Future<void> _tearDown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  group('SFTP new text file flow', () {
    testWidgets(
      'asks for a file name, drops into the syntax-highlighted editor, and saves to the host',
      (tester) async {
        final server = await _pumpSftp(
          tester,
          files: {'$_home/existing.txt': 'hello\n'},
        );

        await _openNewFileSheet(tester);
        await tester.enterText(_newFileField, 'deploy.sh');
        await tester.pump();

        expect(find.text('Shell · syntax highlighting'), findsOneWidget);
        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(findTooltip('New $_home/deploy.sh'), findsOneWidget);

        // Not written until the user explicitly saves.
        expect(server.files.containsKey('$_home/deploy.sh'), isFalse);

        final editorField = tester.widget<TextField>(
          find.descendant(
            of: find.byType(RemoteTextEditorScreen),
            matching: find.byType(TextField),
          ),
        );
        expect(editorField.controller, isA<SyntaxHighlightController>());

        await tester.enterText(
          find.byWidget(editorField),
          '#!/usr/bin/env bash\necho "deployed"\n',
        );
        await tester.pump();

        await tester.tap(find.widgetWithText(TextButton, 'Save'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(
          _text(server, '$_home/deploy.sh'),
          '#!/usr/bin/env bash\necho "deployed"\n',
        );
        expect(find.text('Created "deploy.sh"'), findsOneWidget);
        expect(find.text('deploy.sh'), findsOneWidget);
        await _tearDown(tester);
      },
    );

    testWidgets('enables Markdown preview immediately for a new .md file', (
      tester,
    ) async {
      final server = await _pumpSftp(
        tester,
        files: {'$_home/existing.txt': 'hello\n'},
      );

      await _openNewFileSheet(tester);
      await tester.enterText(_newFileField, 'notes');
      await tester.pump();
      await tester.tap(find.text('.md'));
      await tester.pump();

      expect(find.text('Markdown · syntax + preview'), findsOneWidget);
      await tester.tap(find.text('Create & edit'));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
      expect(findTooltip('Preview'), findsOneWidget);

      await tester.enterText(
        find.descendant(
          of: find.byType(RemoteTextEditorScreen),
          matching: find.byType(TextField),
        ),
        '# Release notes\n',
      );
      await tester.pump();

      await tester.tap(findTooltip('Preview'));
      await tester.pumpAndSettle();
      expect(find.text('Release notes'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, 'Save'));
      await tester.pumpAndSettle();
      expect(_text(server, '$_home/notes.md'), '# Release notes\n');
      await _tearDown(tester);
    });

    testWidgets('can save an empty new file like .gitkeep', (tester) async {
      final server = await _pumpSftp(
        tester,
        files: {'$_home/existing.txt': 'hello\n'},
      );

      await _openNewFileSheet(tester);
      await tester.enterText(_newFileField, '.gitkeep');
      await tester.pump();
      await tester.tap(find.text('Create & edit'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'Save'));
      await tester.pumpAndSettle();

      expect(server.files['$_home/.gitkeep'], isEmpty);
      expect(find.text('Created ".gitkeep"'), findsOneWidget);
      await _tearDown(tester);
    });

    testWidgets(
      'closing a brand-new untouched editor leaves no stray file on the host',
      (tester) async {
        final server = await _pumpSftp(
          tester,
          files: {'$_home/existing.txt': 'hello\n'},
        );

        await _openNewFileSheet(tester);
        await tester.enterText(_newFileField, 'unused.txt');
        await tester.pump();
        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();

        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(server.files.containsKey('$_home/unused.txt'), isFalse);
        await _tearDown(tester);
      },
    );

    testWidgets(
      'rejects invalid names and existing folders, and offers Open existing for existing files',
      (tester) async {
        await _pumpSftp(
          tester,
          files: {'$_home/readme.txt': 'already here\n'},
          directories: {'$_home/src'},
        );

        await _openNewFileSheet(tester);

        // Invalid path separator
        await tester.enterText(_newFileField, 'bad/name.txt');
        await tester.pump();
        expect(
          find.text('File name cannot contain path separators'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.ancestor(
                  of: find.text('Create & edit'),
                  matching: find.byType(FilledButton),
                ),
              )
              .onPressed,
          isNull,
        );

        // Existing folder
        await tester.enterText(_newFileField, 'src');
        await tester.pump();
        expect(
          find.text('A folder named "src" already exists here.'),
          findsOneWidget,
        );
        expect(find.text('Open existing'), findsNothing);

        // Existing file offers Open existing
        await tester.enterText(_newFileField, 'readme.txt');
        await tester.pump();
        expect(
          find.text('A file named "readme.txt" already exists here.'),
          findsOneWidget,
        );
        expect(find.text('Open existing'), findsOneWidget);

        await tester.tap(find.text('Open existing'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(findTooltip('Edit $_home/readme.txt'), findsOneWidget);
        final field = tester.widget<TextField>(
          find.descendant(
            of: find.byType(RemoteTextEditorScreen),
            matching: find.byType(TextField),
          ),
        );
        expect(field.controller!.text, 'already here\n');
        await _tearDown(tester);
      },
    );

    testWidgets(
      'catches a remote collision during verification without closing the sheet',
      (tester) async {
        final server = await _pumpSftp(
          tester,
          files: {'$_home/existing.txt': 'hello\n'},
        );

        await _openNewFileSheet(tester);
        await tester.enterText(_newFileField, 'race.txt');
        await tester.pump();

        // Another process creates race.txt before Create & edit is tapped.
        server.writeFile('$_home/race.txt', utf8.encode('created remotely\n'));

        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(
          find.text('An item named "race.txt" already exists on the host.'),
          findsOneWidget,
        );
        // Typed name is preserved so the user can adjust it.
        expect(find.text('race.txt'), findsOneWidget);
        await _tearDown(tester);
      },
    );

    testWidgets(
      'prompts with conflict resolution if a file appears while drafting in the editor',
      (tester) async {
        final server = await _pumpSftp(
          tester,
          files: {'$_home/existing.txt': 'hello\n'},
        );

        await _openNewFileSheet(tester);
        await tester.enterText(_newFileField, 'config.yaml');
        await tester.pump();
        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.descendant(
            of: find.byType(RemoteTextEditorScreen),
            matching: find.byType(TextField),
          ),
          'port: 8080\n',
        );
        await tester.pump();

        // Another agent creates config.yaml before the user taps Save.
        server.writeFile('$_home/config.yaml', utf8.encode('port: 3000\n'));

        await tester.tap(find.widgetWithText(TextButton, 'Save'));
        await tester.pumpAndSettle();

        expect(find.text('File changed on the host'), findsOneWidget);
        await tester.tap(find.text('Save as a copy'));
        await tester.pumpAndSettle();

        expect(_text(server, '$_home/config.yaml'), 'port: 3000\n');
        expect(_text(server, '$_home/config (copy).yaml'), 'port: 8080\n');
        expect(
          find.text('Saved your edits as "config (copy).yaml"'),
          findsOneWidget,
        );
        await _tearDown(tester);
      },
    );

    testWidgets(
      'keeps a newly created dotfile highlighted and visible when hidden files are off',
      (tester) async {
        final server = await _pumpSftp(
          tester,
          files: {'$_home/app.dart': 'void main() {}\n'},
          showHidden: false,
        );

        await _openNewFileSheet(tester);
        await tester.tap(find.text('.env'));
        await tester.pump();

        expect(
          find.text('Hidden files are off — stays highlighted after saving.'),
          findsOneWidget,
        );
        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.descendant(
            of: find.byType(RemoteTextEditorScreen),
            matching: find.byType(TextField),
          ),
          'API_ENV=staging\n',
        );
        await tester.pump();
        await tester.tap(find.widgetWithText(TextButton, 'Save'));
        await tester.pumpAndSettle();

        expect(_text(server, '$_home/.env'), 'API_ENV=staging\n');
        expect(find.text('.env'), findsOneWidget);
        await _tearDown(tester);
      },
    );

    testWidgets('empty directory offers New file as primary action', (
      tester,
    ) async {
      final server = await _pumpSftp(tester);

      expect(find.text('empty directory'), findsOneWidget);
      expect(find.text('New file'), findsOneWidget);
      expect(find.text('New folder'), findsOneWidget);
      expect(find.text('Upload'), findsOneWidget);

      await tester.tap(find.text('New file'));
      await tester.pumpAndSettle();
      await tester.enterText(_newFileField, 'README.md');
      await tester.pump();
      await tester.tap(find.text('Create & edit'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byType(RemoteTextEditorScreen),
          matching: find.byType(TextField),
        ),
        '# Hello\n',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(TextButton, 'Save'));
      await tester.pumpAndSettle();

      expect(_text(server, '$_home/README.md'), '# Hello\n');
      expect(find.text('README.md'), findsOneWidget);
      await _tearDown(tester);
    });

    testWidgets(
      'dismissing the new file sheet while verification is in flight does not pop the browser route',
      (tester) async {
        final statGate = Completer<void>();
        final server = _GatedInMemorySftpClient(
          statGates: {'$_home/slow.txt': statGate},
        )..writeFile('$_home/existing.txt', utf8.encode('hello\n'));
        final ssh = ClosableMockSshClient();
        when(ssh.sftp).thenAnswer((_) async => server);
        final session = SshSession(
          connectionId: 7,
          hostId: 1,
          client: ssh,
          config: const SshConnectionConfig(
            hostname: 'demo.example.com',
            port: 22,
            username: 'demo',
          ),
        );
        addTearDown(session.close);
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(sessions: [session]),
              ),
              monetizationServiceProvider.overrideWithValue(
                createMockMonetizationService(),
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeMonetizationState),
              ),
            ],
            child: const MaterialApp(home: Scaffold(body: Text('home route'))),
          ),
        );
        unawaited(
          tester
              .state<NavigatorState>(find.byType(Navigator))
              .push(
                MaterialPageRoute<void>(
                  builder: (_) => const SftpScreen(hostId: 1, connectionId: 7),
                ),
              ),
        );
        await tester.pumpAndSettle();

        await _openNewFileSheet(tester);
        await tester.enterText(_newFileField, 'slow.txt');
        await tester.pump();
        await tester.tap(find.text('Create & edit'));
        await tester.pump();
        expect(find.text('Checking…'), findsOneWidget);

        // Dismiss the sheet (e.g. scrim tap or system Back) before stat finishes.
        unawaited(
          tester.state<NavigatorState>(find.byType(Navigator)).maybePop(),
        );
        // Keep the sheet mounted mid-dismissal animation while stat resolves.
        await tester.pump(const Duration(milliseconds: 50));
        statGate.complete();
        await tester.pumpAndSettle();

        expect(find.byType(SftpScreen), findsOneWidget);
        expect(find.byType(RemoteTextEditorScreen), findsNothing);
        expect(find.text('home route'), findsNothing);
        await _tearDown(tester);
      },
    );

    testWidgets(
      'Open existing uses the folder captured when the sheet opened even if another directory finishes loading',
      (tester) async {
        final listdirGate = Completer<void>();
        final server =
            _GatedInMemorySftpClient(listdirGates: {'$_home/sub': listdirGate})
              ..directories.add('$_home/sub')
              ..writeFile('$_home/readme.txt', utf8.encode('from home\n'))
              ..writeFile('$_home/sub/readme.txt', utf8.encode('from sub\n'));
        final ssh = ClosableMockSshClient();
        when(ssh.sftp).thenAnswer((_) async => server);
        final session = SshSession(
          connectionId: 7,
          hostId: 1,
          client: ssh,
          config: const SshConnectionConfig(
            hostname: 'demo.example.com',
            port: 22,
            username: 'demo',
          ),
        );
        addTearDown(session.close);
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(sessions: [session]),
              ),
              monetizationServiceProvider.overrideWithValue(
                createMockMonetizationService(),
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeMonetizationState),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _openNewFileSheet(tester);
        // Trigger a navigation to /home/demo/sub via widget update while the
        // sheet is open, then let it finish loading so _currentPath moves.
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(sessions: [session]),
              ),
              monetizationServiceProvider.overrideWithValue(
                createMockMonetizationService(),
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeMonetizationState),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: const SftpScreen(
                hostId: 1,
                connectionId: 7,
                initialPath: '$_home/sub',
              ),
            ),
          ),
        );
        await tester.pump();
        listdirGate.complete();
        await tester.pumpAndSettle();

        await tester.enterText(_newFileField, 'readme.txt');
        await tester.pump();
        await tester.tap(find.text('Open existing'));
        await tester.pumpAndSettle();

        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        expect(findTooltip('Edit $_home/readme.txt'), findsOneWidget);
        final field = tester.widget<TextField>(
          find.descendant(
            of: find.byType(RemoteTextEditorScreen),
            matching: find.byType(TextField),
          ),
        );
        expect(field.controller!.text, 'from home\n');
        await _tearDown(tester);
      },
    );

    testWidgets(
      'add sheet aborts action if navigation changes the folder while it is open',
      (tester) async {
        final listdirGate = Completer<void>();
        final server = _GatedInMemorySftpClient(
          listdirGates: {'$_home/sub': listdirGate},
        )..directories.add('$_home/sub');
        final ssh = ClosableMockSshClient();
        when(ssh.sftp).thenAnswer((_) async => server);
        final session = SshSession(
          connectionId: 7,
          hostId: 1,
          client: ssh,
          config: const SshConnectionConfig(
            hostname: 'demo.example.com',
            port: 22,
            username: 'demo',
          ),
        );
        addTearDown(session.close);
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(sessions: [session]),
              ),
              monetizationServiceProvider.overrideWithValue(
                createMockMonetizationService(),
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeMonetizationState),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: const SftpScreen(hostId: 1, connectionId: 7),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(findTooltip('Add to folder'));
        await tester.pumpAndSettle();
        expect(find.text('add to folder'), findsOneWidget);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(sessions: [session]),
              ),
              monetizationServiceProvider.overrideWithValue(
                createMockMonetizationService(),
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeMonetizationState),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: const SftpScreen(
                hostId: 1,
                connectionId: 7,
                initialPath: '$_home/sub',
              ),
            ),
          ),
        );
        await tester.pump();
        listdirGate.complete();
        await tester.pumpAndSettle();

        await tester.tap(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('New folder'),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Create Folder'), findsNothing);
        await _tearDown(tester);
      },
    );
  });
}

class _GatedInMemorySftpClient extends InMemorySftpClient {
  _GatedInMemorySftpClient({
    this.statGates = const {},
    this.listdirGates = const {},
  });

  final Map<String, Completer<void>> statGates;
  final Map<String, Completer<void>> listdirGates;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    await statGates[path]?.future;
    return super.stat(path, followLink: followLink);
  }

  @override
  Future<List<SftpName>> listdir(String path) async {
    await listdirGates[path]?.future;
    return super.listdir(path);
  }
}
