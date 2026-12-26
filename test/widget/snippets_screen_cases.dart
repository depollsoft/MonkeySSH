// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/screens/snippet_edit_screen.dart';
import 'package:monkeyssh/presentation/widgets/brand_error_state.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';

void _callReorderItemCallback(
  ReorderCallback? callback,
  int oldIndex,
  int newIndex,
) {
  expect(callback, isNotNull);
  callback?.call(oldIndex, newIndex);
}

Snippet _buildSnippet({
  required int id,
  required String name,
  required int sortOrder,
  int? folderId,
}) => Snippet(
  id: id,
  name: name,
  command: 'echo $name',
  folderId: folderId,
  autoExecute: false,
  createdAt: DateTime(2026),
  usageCount: 0,
  sortOrder: sortOrder,
);

SnippetFolder _buildFolder({
  required int id,
  required String name,
  int sortOrder = 0,
}) => SnippetFolder(
  id: id,
  name: name,
  sortOrder: sortOrder,
  createdAt: DateTime(2026),
);

const _snippetsScreen = Scaffold(
  body: SafeArea(bottom: false, child: SnippetsPanel()),
);

/// Registers tests from snippets_screen_test.dart.
void registerWidgetSnippetsScreenTests() {
  group('snippets_screen', () {
    setUpAll(() {
      registerFallbackValue(<int>[]);
      registerFallbackValue(SnippetFoldersCompanion.insert(name: 'fallback'));
    });

    group('SnippetsPanel', () {
      testWidgets('shows imported snippets after the stream updates', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        final snippetsController = StreamController<List<Snippet>>();
        addTearDown(snippetsController.close);

        when(snippetRepository.watchAll)
            .thenAnswer((_) => snippetsController.stream);
        when(snippetRepository.watchAllFolders)
            .thenAnswer((_) => Stream.value(const <SnippetFolder>[]));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: _snippetsScreen),
          ),
        );

        snippetsController.add(const <Snippet>[]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('no snippets yet'), findsOneWidget);

        snippetsController.add([
          _buildSnippet(id: 1, name: 'Imported snippet', sortOrder: 0),
        ]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Imported snippet'), findsOneWidget);
      });

      testWidgets(
        'snippet actions are exposed through the context menu trigger',
        (tester) async {
          final snippetRepository = MockSnippetRepository();
          when(snippetRepository.watchAll).thenAnswer(
            (_) => Stream.value([
              _buildSnippet(id: 1, name: 'Restart API', sortOrder: 0),
            ]),
          );
          when(snippetRepository.watchAllFolders)
              .thenAnswer((_) => Stream.value(const <SnippetFolder>[]));

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                snippetRepositoryProvider.overrideWithValue(snippetRepository),
              ],
              child: const MaterialApp(home: _snippetsScreen),
            ),
          );
          await tester.pumpAndSettle();

          expect(findTooltip('Snippet actions'), findsOneWidget);
          expect(find.byIcon(Icons.copy), findsNothing);
          expect(find.byIcon(Icons.edit_outlined), findsNothing);
          expect(find.byIcon(Icons.delete_outline), findsNothing);

          await tester.tap(findTooltip('Snippet actions'));
          await tester.pumpAndSettle();

          expect(find.text('Copy command'), findsOneWidget);
          expect(find.text('Edit'), findsOneWidget);
          expect(find.text('Delete'), findsOneWidget);
        },
      );

      testWidgets('routes empty-state creation to the full snippet editor', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.watchAll)
            .thenAnswer((_) => Stream.value(const <Snippet>[]));
        when(snippetRepository.watchAllFolders)
            .thenAnswer((_) => Stream.value(const <SnippetFolder>[]));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: MaterialApp.router(
              routerConfig: GoRouter(
                routes: [
                  GoRoute(
                    path: '/',
                    builder: (context, state) => _snippetsScreen,
                  ),
                  GoRoute(
                    path: '/snippets/add',
                    builder: (context, state) =>
                        const Scaffold(body: Text('Full snippet editor')),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('no snippets yet'), findsOneWidget);
        expect(find.textContaining('keep retyping'), findsOneWidget);

        await tester.tap(find.text('Add Snippet').last);
        await tester.pumpAndSettle();

        expect(find.text('Full snippet editor'), findsOneWidget);
      });

      testWidgets('creates folders from the snippets screen header', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        final snippetsController = StreamController<List<Snippet>>();
        final foldersController = StreamController<List<SnippetFolder>>();
        addTearDown(snippetsController.close);
        addTearDown(foldersController.close);
        when(snippetRepository.watchAll)
            .thenAnswer((_) => snippetsController.stream);
        when(snippetRepository.watchAllFolders)
            .thenAnswer((_) => foldersController.stream);
        when(() => snippetRepository.insertFolder(any())).thenAnswer((_) async {
          foldersController.add([_buildFolder(id: 7, name: 'Deploy')]);
          return 7;
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: _snippetsScreen),
          ),
        );
        snippetsController.add(const <Snippet>[]);
        foldersController.add(const <SnippetFolder>[]);
        await tester.pumpAndSettle();

        await tester.tap(find.text('New Folder'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Folder name'),
          'Deploy',
        );
        await tester.tap(find.text('Create'));
        await tester.pumpAndSettle();

        expect(find.text('Deploy (0)'), findsOneWidget);
        verify(() => snippetRepository.insertFolder(any())).called(1);
      });

      testWidgets('long-pressing a folder chip opens delete action', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        final snippetsController = StreamController<List<Snippet>>();
        final foldersController = StreamController<List<SnippetFolder>>();
        addTearDown(snippetsController.close);
        addTearDown(foldersController.close);
        when(snippetRepository.watchAll)
            .thenAnswer((_) => snippetsController.stream);
        when(snippetRepository.watchAllFolders)
            .thenAnswer((_) => foldersController.stream);
        when(() => snippetRepository.deleteFolder(10)).thenAnswer((_) async {
          foldersController.add(const <SnippetFolder>[]);
          snippetsController.add([
            _buildSnippet(id: 1, name: 'Restart API', sortOrder: 0),
          ]);
          return 1;
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: _snippetsScreen),
          ),
        );
        snippetsController.add([
          _buildSnippet(id: 1, name: 'Restart API', sortOrder: 0, folderId: 10),
        ]);
        foldersController.add([_buildFolder(id: 10, name: 'Deploy')]);
        await tester.pumpAndSettle();

        await tester.longPress(find.text('Deploy (1)'));
        await tester.pumpAndSettle();

        expect(find.text('Delete folder'), findsOneWidget);
        expect(find.text('Delete "Deploy"?'), findsNothing);
        verifyNever(() => snippetRepository.deleteFolder(10));

        await tester.tap(find.text('Delete folder'));
        await tester.pumpAndSettle();

        expect(find.text('Delete "Deploy"?'), findsOneWidget);
        expect(find.text('1 snippet will move to No folder.'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await tester.pumpAndSettle();

        verify(() => snippetRepository.deleteFolder(10)).called(1);
        expect(find.text('Deploy (1)'), findsNothing);
        // All remaining snippets are unfiled. Both filters would be identical.
        expect(find.text('No folder (1)'), findsNothing);
        expect(find.text('All (1)'), findsNothing);
        expect(find.text('Deleted folder "Deploy"'), findsOneWidget);
      });

      for (final fails in [false, true]) {
        testWidgets(
          'full editor handles ${fails ? 'failed' : 'missing'} snippet',
          (tester) async {
            final repository = MockSnippetRepository();
            when(repository.getAllFolders).thenAnswer((_) async => []);
            when(() => repository.getById(99)).thenAnswer((_) async {
              if (fails) throw StateError('load failed');
              return null;
            });
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  snippetRepositoryProvider.overrideWithValue(repository),
                ],
                child: const MaterialApp(
                  home: SnippetEditScreen(snippetId: 99),
                ),
              ),
            );
            await tester.pumpAndSettle();

            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(find.byType(TextFormField), findsNothing);
            expect(find.byType(BrandErrorState), findsOneWidget);
            expect(
              find.text(
                fails
                    ? 'Could not load snippet. Try again.'
                    : 'Snippet not found.',
              ),
              findsOneWidget,
            );
            expect(find.text('Retry'), fails ? findsOneWidget : findsNothing);
            expect(tester.takeException(), isNull);
          },
        );
      }

      testWidgets('full editor Retry recovers after a snippet load failure', (
        tester,
      ) async {
        final repository = MockSnippetRepository();
        var attempts = 0;
        when(repository.keyTokensReady).thenAnswer((_) async => true);
        when(repository.getAllFolders).thenAnswer((_) async => []);
        when(() => repository.getById(99)).thenAnswer((_) async {
          if (attempts++ == 0) {
            throw StateError('load failed');
          }
          return _buildSnippet(id: 99, name: 'Recovered', sortOrder: 0);
        });
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(repository),
            ],
            child: const MaterialApp(home: SnippetEditScreen(snippetId: 99)),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(BrandErrorState), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(find.byType(BrandErrorState), findsNothing);
        expect(find.text('Recovered'), findsOneWidget);
      });

      for (final editing in [false, true]) {
        testWidgets(
          '${editing ? 'Edit' : 'Add'} Snippet has one command label and grows with the text',
          (tester) async {
            final repository = MockSnippetRepository();
            when(repository.keyTokensReady).thenAnswer((_) async => true);
            when(repository.getAllFolders).thenAnswer((_) async => []);
            when(() => repository.getById(7)).thenAnswer(
              (_) async => _buildSnippet(id: 7, name: 'Build', sortOrder: 0),
            );
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  snippetRepositoryProvider.overrideWithValue(repository),
                ],
                child: MaterialApp(
                  home: SnippetEditScreen(snippetId: editing ? 7 : null),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final label = find.textContaining(
              RegExp(r'^command$', caseSensitive: false),
            );
            expect(label, findsOneWidget);
            final field = find.widgetWithText(TextFormField, 'Command');
            final initialHeight = tester.getSize(field).height;
            final script = List.generate(
              8,
              (index) => 'echo $index',
            ).join('\n');
            await tester.enterText(field, script);
            await tester.pumpAndSettle();
            expect(label, findsOneWidget);
            expect(tester.getSize(field).height, greaterThan(initialHeight));
            final editor = tester.widget<EditableText>(
              find.descendant(of: field, matching: find.byType(EditableText)),
            );
            expect(editor.controller.text, script);
            expect(editor.maxLines, 6);
            expect(tester.takeException(), isNull);
          },
        );
      }

      testWidgets('full editor updates variable preview as command changes', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          'docker restart {{container}} && git checkout {{branch}}',
        );
        await tester.pump();

        expect(find.text('Variables'), findsOneWidget);
        expect(find.text('container'), findsOneWidget);
        expect(find.text('branch'), findsOneWidget);
      });

      testWidgets('full editor rejects a bad key token before saving', (
        tester,
      ) async {
        registerFallbackValue(
          SnippetsCompanion.insert(name: 'fallback', command: 'fallback'),
        );
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Name'),
          'Rewind',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          '{key:esc}{key:escc}',
        );
        await tester.ensureVisible(find.byIcon(Icons.save));
        await tester.tap(find.byIcon(Icons.save));
        await tester.pumpAndSettle();

        expect(find.text('Unknown key: {key:escc}'), findsOneWidget);
        verifyNever(() => snippetRepository.insert(any()));
      });

      testWidgets('full editor warns about a key token after a dollar sign', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('snippet-key-token-warning')),
          findsNothing,
        );

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          r'/foo${key:enter}',
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('snippet-key-token-warning')),
          findsOneWidget,
        );
        expect(
          find.textContaining(r'write {key:$}{key:enter}'),
          findsOneWidget,
        );
      });

      testWidgets('full editor notes dropped modifiers and escaped tokens', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          r'{key:ctrl+esc}db.c.createIndex(\{key:1})',
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('snippet-key-token-warning')),
          findsNWidgets(2),
        );
        expect(
          find.text(
            '{key:ctrl+esc} is sent as {key:esc}, except to programs that turn '
            'on the kitty keyboard protocol.',
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            r'\{key:1} types the text {key:1}. Without the backslash it presses '
            'the key.',
          ),
          findsOneWidget,
        );
      });

      group('before stored snippets are upgraded for key tokens', () {
        late AppDatabase db;
        late SnippetRepository repository;

        setUp(() {
          db = AppDatabase.forTesting(NativeDatabase.memory());
          repository = SnippetRepository(db);
        });

        tearDown(() => db.close());

        Future<void> pumpEditor(WidgetTester tester, {int? snippetId}) async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                snippetRepositoryProvider.overrideWithValue(repository),
              ],
              child: MaterialApp.router(
                routerConfig: GoRouter(
                  initialLocation: '/edit',
                  routes: [
                    GoRoute(
                      path: '/',
                      builder: (context, state) => const Text('Snippets'),
                      routes: [
                        GoRoute(
                          path: 'edit',
                          builder: (context, state) =>
                              SnippetEditScreen(snippetId: snippetId),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        testWidgets(
          'saving upgrades first, so the next launch keeps the keys',
          (tester) async {
            // Startup failed to upgrade this old snippet.
            final oldId = await repository.insert(
              SnippetsCompanion.insert(name: 'Index', command: 'f({key:1})'),
            );
            await pumpEditor(tester);

            await tester.enterText(
              find.widgetWithText(TextFormField, 'Name'),
              'Rewind',
            );
            await tester.enterText(
              find.widgetWithText(TextFormField, 'Command'),
              '{key:esc}{key:esc}',
            );
            await tester.ensureVisible(find.byIcon(Icons.save));
            await tester.pumpAndSettle();
            await tester.tap(find.byIcon(Icons.save));
            await tester.pumpAndSettle();
            expect(find.text('Snippets'), findsOneWidget);

            // The next launch retries the upgrade.
            expect(await repository.escapeLegacyKeyTokens(), 0);
            final snippets = {
              for (final snippet in await repository.getAll())
                snippet.name: snippet.command,
            };
            expect(snippets, {
              'Index': r'f(\{key:1})',
              'Rewind': '{key:esc}{key:esc}',
            });
            expect((await repository.getById(oldId))!.command, r'f(\{key:1})');
          },
        );

        testWidgets('an old snippet opens as the upgrade rewrote it', (
          tester,
        ) async {
          final id = await repository.insert(
            SnippetsCompanion.insert(name: 'Index', command: 'f({key:1})'),
          );
          await pumpEditor(tester, snippetId: id);

          expect(find.text(r'f(\{key:1})'), findsOneWidget);
          await tester.ensureVisible(find.byIcon(Icons.save));
          await tester.pumpAndSettle();
          await tester.tap(find.byIcon(Icons.save));
          await tester.pumpAndSettle();
          expect(find.text('Snippets'), findsOneWidget);
          expect((await repository.getById(id))!.command, r'f(\{key:1})');
        });
      });

      testWidgets('full editor refuses to save while the upgrade fails', (
        tester,
      ) async {
        registerFallbackValue(
          SnippetsCompanion.insert(name: 'fallback', command: 'fallback'),
        );
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);
        when(snippetRepository.keyTokensReady).thenAnswer((_) async => false);
        when(snippetRepository.escapeLegacyKeyTokens)
            .thenThrow(StateError('disk full'));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Name'),
          'Rewind',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          '{key:esc}{key:esc}',
        );
        await tester.ensureVisible(find.byIcon(Icons.save));
        await tester.tap(find.byIcon(Icons.save));
        await tester.pumpAndSettle();

        expect(find.textContaining('Restart MonkeySSH'), findsOneWidget);
        verifyNever(() => snippetRepository.insert(any()));
        // The form stays, so the draft is not lost.
        expect(find.text('{key:esc}{key:esc}'), findsOneWidget);
      });

      testWidgets('full editor checks key tokens as the command is typed', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          '{key:escc}',
        );
        await tester.pump();
        expect(find.text('Unknown key: {key:escc}'), findsOneWidget);

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Command'),
          '{key:esc}',
        );
        await tester.pump();
        expect(find.textContaining('Unknown key'), findsNothing);

        // The syntax help lists every named key.
        await tester.tap(find.byIcon(Icons.help_outline));
        await tester.pumpAndSettle();
        expect(find.text('insert'), findsOneWidget);
      });

      testWidgets('full editor uses snippet prefill values', (tester) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.getAllFolders)
            .thenAnswer((_) async => const <SnippetFolder>[]);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(
              home: SnippetEditScreen(
                prefill: SnippetEditPrefill(
                  name: 'git status',
                  command: 'git status --short',
                  description: 'Selected from terminal',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final nameField = tester.widget<TextFormField>(
          find.widgetWithText(TextFormField, 'Name'),
        );
        final commandField = tester.widget<TextFormField>(
          find.widgetWithText(TextFormField, 'Command'),
        );
        final descriptionField = tester.widget<TextFormField>(
          find.widgetWithText(TextFormField, 'Description (optional)'),
        );

        expect(nameField.controller!.text, 'git status');
        expect(commandField.controller!.text, 'git status --short');
        expect(descriptionField.controller!.text, 'Selected from terminal');
      });

      testWidgets('full editor creates and selects a folder from the picker', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        var getFoldersCallCount = 0;
        when(snippetRepository.getAllFolders).thenAnswer((_) async {
          getFoldersCallCount += 1;
          if (getFoldersCallCount == 1) {
            return const <SnippetFolder>[];
          }
          return [_buildFolder(id: 9, name: 'Deploy')];
        });
        when(() => snippetRepository.insertFolder(any()))
            .thenAnswer((_) async => 9);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: SnippetEditScreen()),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byType(DropdownButtonFormField<int?>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Create folder...').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Folder name'),
          'x' * 256,
        );
        await tester.tap(find.text('Create'));
        await tester.pumpAndSettle();
        expect(
          find.text('Name must be 255 characters or fewer'),
          findsOneWidget,
        );
        verifyNever(() => snippetRepository.insertFolder(any()));

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Folder name'),
          'Deploy',
        );
        await tester.tap(find.text('Create'));
        await tester.pumpAndSettle();

        expect(find.text('Deploy'), findsOneWidget);
        verify(() => snippetRepository.insertFolder(any())).called(1);
      });

      testWidgets('reordering snippets persists the new order', (tester) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.watchAll).thenAnswer(
          (_) => Stream.value([
            _buildSnippet(id: 1, name: 'First', sortOrder: 0),
            _buildSnippet(id: 2, name: 'Second', sortOrder: 1),
          ]),
        );
        when(snippetRepository.watchAllFolders)
            .thenAnswer((_) => Stream.value(const <SnippetFolder>[]));
        when(() => snippetRepository.reorderByIds(any()))
            .thenAnswer((_) async {});

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: _snippetsScreen),
          ),
        );
        await tester.pumpAndSettle();

        expect(findTooltip('Reorder'), findsNothing);
        await tester.tap(find.text('Arrange'));
        await tester.pumpAndSettle();
        expect(findTooltip('Reorder'), findsNWidgets(2));

        final list = tester.widget<ReorderableListView>(
          find.byType(ReorderableListView),
        );
        _callReorderItemCallback(list.onReorderItem, 0, 1);
        await tester.pumpAndSettle();

        verify(() => snippetRepository.reorderByIds([2, 1])).called(1);
      });

      testWidgets('folder filter shows and reorders snippets in that folder', (
        tester,
      ) async {
        final snippetRepository = MockSnippetRepository();
        when(snippetRepository.watchAll).thenAnswer(
          (_) => Stream.value([
            _buildSnippet(id: 1, name: 'Unfiled', sortOrder: 0),
            _buildSnippet(
              id: 2,
              name: 'Deploy first',
              sortOrder: 1,
              folderId: 10,
            ),
            _buildSnippet(
              id: 3,
              name: 'Deploy second',
              sortOrder: 2,
              folderId: 10,
            ),
            _buildSnippet(id: 4, name: 'Cleanup', sortOrder: 3),
          ]),
        );
        when(snippetRepository.watchAllFolders).thenAnswer(
          (_) => Stream.value([_buildFolder(id: 10, name: 'Deploy')]),
        );
        when(() => snippetRepository.reorderByIds(any()))
            .thenAnswer((_) async {});

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              snippetRepositoryProvider.overrideWithValue(snippetRepository),
            ],
            child: const MaterialApp(home: _snippetsScreen),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Deploy (2)'), findsOneWidget);
        expect(find.text('Deploy'), findsNWidgets(2));

        await tester.tap(find.text('Deploy (2)'));
        await tester.pumpAndSettle();

        expect(find.text('Deploy first'), findsOneWidget);
        expect(find.text('Deploy second'), findsOneWidget);
        expect(find.text('Unfiled'), findsNothing);

        final list = tester.widget<ReorderableListView>(
          find.byType(ReorderableListView),
        );
        _callReorderItemCallback(list.onReorderItem, 0, 1);
        await tester.pumpAndSettle();

        verify(() => snippetRepository.reorderByIds([1, 3, 2, 4])).called(1);
      });
    });
  });
}
