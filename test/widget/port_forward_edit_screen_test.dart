// ignore_for_file: public_member_api_docs

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/port_forward_edit_screen.dart';
import 'package:monkeyssh/presentation/widgets/brand_error_state.dart';
import 'package:monkeyssh/presentation/widgets/host_port_forward_editor_sheet.dart';

import '../helpers/mocks.dart';
import '../helpers/terminal_session_fixture.dart';

class _MockPortForwardRepository extends Mock
    implements PortForwardRepository {}

class _RecordingSshSession extends SshSession {
  _RecordingSshSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    this.startSucceeds = true,
  }) : super(
         config: const SshConnectionConfig(
           hostname: 'example.com',
           port: 22,
           username: 'user',
         ),
       );

  final List<int> starts = [];
  final bool startSucceeds;

  @override
  Future<bool> startLocalForward({
    required int portForwardId,
    required String localHost,
    required int localPort,
    required String remoteHost,
    required int remotePort,
  }) async {
    starts.add(portForwardId);
    return startSucceeds;
  }
}

Host _host() => Host(
  id: 10,
  label: 'Dev box',
  hostname: 'example.com',
  username: 'user',
  port: 22,
  isFavorite: false,
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
  connectOnLaunch: false,
  requirePostQuantum: false,
);

void main() {
  for (final (fails, hostFails) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      '${hostFails ? 'host ' : ''}edit load ${fails ? 'failure' : 'missing record'} leaves loading',
      (tester) async {
        final hosts = MockHostRepository();
        final forwards = _MockPortForwardRepository();
        when(hosts.getAll).thenAnswer((_) async {
          if (hostFails) throw Exception('read failed');
          return [_host()];
        });
        when(() => forwards.getById(999)).thenAnswer((_) async {
          if (fails) throw Exception('read failed');
          return null;
        });
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              hostRepositoryProvider.overrideWithValue(hosts),
              portForwardRepositoryProvider.overrideWithValue(forwards),
            ],
            child: const MaterialApp(
              home: PortForwardEditScreen(portForwardId: 999),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(BrandErrorState), findsOneWidget);
        expect(
          find.text(
            fails
                ? 'Could not load port forward. Try again.'
                : 'Port forward not found.',
          ),
          findsOneWidget,
        );
        expect(find.text('Retry'), fails ? findsOneWidget : findsNothing);
        expect(find.text('Save Changes'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('edit load failure Retry button reloads the port forward', (
    tester,
  ) async {
    final hosts = MockHostRepository();
    final forwards = _MockPortForwardRepository();
    var attempts = 0;
    when(hosts.getAll).thenAnswer((_) async => [_host()]);
    when(() => forwards.getById(999)).thenAnswer((_) async {
      if (attempts++ == 0) {
        throw Exception('read failed');
      }
      return PortForward(
        id: 999,
        name: 'Recovered forward',
        hostId: 10,
        forwardType: 'local',
        localHost: '127.0.0.1',
        localPort: 8080,
        remoteHost: 'localhost',
        remotePort: 3000,
        autoStart: false,
        createdAt: DateTime(2026),
      );
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hosts),
          portForwardRepositoryProvider.overrideWithValue(forwards),
        ],
        child: const MaterialApp(
          home: PortForwardEditScreen(portForwardId: 999),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BrandErrorState), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(find.byType(BrandErrorState), findsNothing);
    expect(find.byType(PortForwardEditorForm), findsOneWidget);
  });

  setUpAll(() {
    registerFallbackValue(
      PortForwardsCompanion.insert(
        name: 'Fallback',
        hostId: 1,
        forwardType: 'local',
        localPort: 1,
        remoteHost: 'localhost',
        remotePort: 1,
        autoStart: const Value(false),
      ),
    );
  });

  for (final startSucceeds in [true, false]) {
    testWidgets(
      'persists a new rule when live activation succeeds: $startSucceeds',
      (tester) async {
        final hostRepository = MockHostRepository();
        final portForwardRepository = _MockPortForwardRepository();
        final session = _RecordingSshSession(
          connectionId: 7,
          startSucceeds: startSucceeds,
          hostId: 10,
          client: MockSshClient(),
        );
        when(hostRepository.getAll).thenAnswer((_) async => [_host()]);
        when(() => portForwardRepository.getById(11)).thenAnswer(
          (_) async => PortForward(
            id: 11,
            name: 'Web preview',
            hostId: 10,
            forwardType: 'local',
            localHost: '127.0.0.1',
            localPort: 8080,
            remoteHost: 'localhost',
            remotePort: 3000,
            autoStart: true,
            createdAt: DateTime(2026),
          ),
        );
        when(() => portForwardRepository.insert(any()))
            .thenAnswer((_) async => 11);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => Scaffold(
                body: FilledButton(
                  onPressed: () => context.push('/editor'),
                  child: const Text('Open Editor'),
                ),
              ),
            ),
            GoRoute(
              path: '/editor',
              builder: (context, state) => const PortForwardEditScreen(),
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              hostRepositoryProvider.overrideWithValue(hostRepository),
              portForwardRepositoryProvider.overrideWithValue(
                portForwardRepository,
              ),
              activeSessionsProvider.overrideWith(
                () => TestActiveSessionsNotifier(session),
              ),
            ],
            child: MaterialApp.router(routerConfig: router),
          ),
        );

        await tester.tap(find.text('Open Editor'));
        await tester.pumpAndSettle();

        expect(find.byType(DropdownButtonFormField<int>), findsOneWidget);
        await tester.tap(find.byType(DropdownButtonFormField<int>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Dev box').last);
        await tester.pumpAndSettle();

        final fields = find.byType(TextFormField);
        expect(tester.widget<TextFormField>(fields.at(3)).controller!.text, '');
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse,
        );
        await tester.enterText(fields.at(0), 'Web preview');
        await tester.enterText(fields.at(2), '8080');
        await tester.enterText(fields.at(3), 'localhost');
        await tester.enterText(fields.at(4), '3000');
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Discard changes?'), findsOneWidget);
        await tester.tap(find.text('Keep editing'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Auto-start'));
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged!(
          true,
        );
        await tester.pump();
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
        final saveButton = find.bySubtype<FilledButton>();
        expect(saveButton, findsOneWidget);
        await tester.ensureVisible(saveButton);
        await tester.tap(saveButton);
        await tester.pumpAndSettle();

        verify(() => portForwardRepository.insert(any())).called(1);
        expect(session.starts, [11]);
        expect(
          find.text(
            startSucceeds ? 'Port forward added and started' : 'Port forward saved, but it couldn’t start. Check the configured ports.',
          ),
          findsOneWidget,
        );
        expect(find.text('Open Editor'), findsOneWidget);
        expect(find.text('Discard changes?'), findsNothing);
      },
    );
  }

  testWidgets('saves a SOCKS rule on loopback with an automatic port', (
    tester,
  ) async {
    final hostRepository = MockHostRepository();
    final portForwardRepository = _MockPortForwardRepository();
    String? savedMessage;
    when(() => portForwardRepository.insert(any())).thenAnswer((_) async => 12);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            portForwardRepository,
          ),
          activeSessionsProvider.overrideWith(
            () => TestActiveSessionsNotifier(
              _RecordingSshSession(
                connectionId: 7,
                hostId: 10,
                client: MockSshClient(),
              ),
            ),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: PortForwardEditorForm(
              hosts: [_host()],
              defaultAutoStart: true,
              onSaved: (result) => savedMessage = result.message,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dev box').last);
    await tester.pumpAndSettle();

    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    await tester.tap(find.text('SOCKS'));
    await tester.pumpAndSettle();
    expect(find.text('Port on 127.0.0.1'), findsOneWidget);
    // An unauthenticated proxy only runs on demand unless the user opts in.
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    expect(find.textContaining('any app on this device'), findsOneWidget);

    // Looking at SOCKS and switching back keeps the earlier auto-start.
    await tester.tap(find.text('Local'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    await tester.tap(find.text('SOCKS'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    // Only the name and listener port remain: no bind host, no destination.
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(2));
    await tester.enterText(fields.at(0), 'Office network');
    await tester.enterText(fields.at(1), '70000');
    final saveButton = find.bySubtype<FilledButton>();
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();
    expect(find.text('Port must be between 1 and 65535'), findsOneWidget);
    verifyNever(() => portForwardRepository.insert(any()));

    await tester.enterText(fields.at(1), '');
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();

    final saved =
        verify(() => portForwardRepository.insert(captureAny())).captured.single
            as PortForwardsCompanion;
    expect(saved.forwardType.value, 'dynamic');
    expect(saved.localHost.value, '127.0.0.1');
    expect(saved.localPort.value, 0);
    expect(saved.remoteHost.value, isEmpty);
    expect(saved.remotePort.value, 0);
    expect(saved.autoStart.value, isFalse);
    // A loopback-only listener never asks to expose the forward.
    expect(find.text('Expose port forward?'), findsNothing);
    expect(savedMessage, 'Port forward added');
  });

  testWidgets(
    'an existing auto-start rule turned into SOCKS keeps auto-start',
    (tester) async {
      final existing = PortForward(
        id: 4,
        name: 'Grafana',
        hostId: 10,
        forwardType: 'local',
        localHost: '127.0.0.1',
        localPort: 3000,
        remoteHost: 'localhost',
        remotePort: 3000,
        autoStart: true,
        createdAt: DateTime(2026),
      );
      registerFallbackValue(existing);
      final portForwardRepository = _MockPortForwardRepository();
      when(() => portForwardRepository.getById(4)).thenAnswer(
        (_) async => existing.copyWith(
          forwardType: 'dynamic',
          remoteHost: '',
          remotePort: 0,
        ),
      );
      when(() => portForwardRepository.update(any()))
          .thenAnswer((_) async => true);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            hostRepositoryProvider.overrideWithValue(MockHostRepository()),
            portForwardRepositoryProvider.overrideWithValue(
              portForwardRepository,
            ),
            // Connected to another host only, so nothing applies live.
            activeSessionsProvider.overrideWith(
              () => TestActiveSessionsNotifier(
                _RecordingSshSession(
                  connectionId: 7,
                  hostId: 99,
                  client: MockSshClient(),
                ),
              ),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: PortForwardEditorForm(
                hosts: [_host()],
                existing: existing,
                onSaved: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('SOCKS'));
      await tester.pumpAndSettle();
      // The saved choice is the user's; the switch says what it now means.
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      expect(find.textContaining('any app on this device'), findsOneWidget);

      final saveButton = find.bySubtype<FilledButton>();
      await tester.ensureVisible(saveButton);
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      final saved =
          verify(() => portForwardRepository.update(captureAny()))
                  .captured
                  .single
              as PortForward;
      expect(saved.forwardType, 'dynamic');
      expect(saved.autoStart, isTrue);
    },
  );

  testWidgets('saves both hosts without stray spaces', (tester) async {
    final portForwardRepository = _MockPortForwardRepository();
    when(() => portForwardRepository.getById(12)).thenAnswer((_) async => null);
    when(() => portForwardRepository.insert(any())).thenAnswer((_) async => 12);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          portForwardRepositoryProvider.overrideWithValue(
            portForwardRepository,
          ),
          activeSessionsProvider.overrideWith(
            () => TestActiveSessionsNotifier(
              _RecordingSshSession(
                connectionId: 7,
                hostId: 99,
                client: MockSshClient(),
              ),
            ),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showHostPortForwardEditorSheet(
                  context: context,
                  hostId: 10,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), 'Database');
    await tester.enterText(fields.at(1), 'localhost ');
    await tester.enterText(fields.at(2), '5432');
    await tester.enterText(fields.at(3), '  ');
    await tester.enterText(fields.at(4), '5432');
    final saveButton = find.widgetWithText(FilledButton, 'Add');
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();
    expect(find.text('Required'), findsOneWidget);
    verifyNever(() => portForwardRepository.insert(any()));

    await tester.enterText(fields.at(3), ' db.internal ');
    await tester.ensureVisible(saveButton);
    await tester.tap(saveButton);
    await tester.pumpAndSettle();
    final saved =
        verify(() => portForwardRepository.insert(captureAny())).captured.single
            as PortForwardsCompanion;
    expect(saved.localHost.value, 'localhost');
    expect(saved.remoteHost.value, 'db.internal');
  });

  testWidgets('host sheet keeps its defaults and cancels without saving', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showHostPortForwardEditorSheet(
                  context: context,
                  hostId: 10,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(DropdownButtonFormField<int>), findsNothing);
    final fields = find.byType(TextFormField);
    expect(
      tester.widget<TextFormField>(fields.at(1)).controller!.text,
      '127.0.0.1',
    );
    expect(
      tester.widget<TextFormField>(fields.at(3)).controller!.text,
      'localhost',
    );
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    await tester.enterText(fields.first, 'Unsaved rule');
    await tester.ensureVisible(find.text('Cancel'));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(PortForwardEditorForm), findsNothing);
    expect(find.text('Discard changes?'), findsNothing);
  });
}
