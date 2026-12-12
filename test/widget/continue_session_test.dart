import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/providers/continue_session.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/widgets/continue_session_tile.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';

class _Auth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;

  AuthState get current => state;
  set current(AuthState value) => state = value;
}

class _Sessions extends TestActiveSessionsNotifier {
  _Sessions(List<SshSession> sessions) : super(sessions: sessions);

  int attempts = 0;
  Completer<void>? probe;

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    await probe?.future;
  }

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    attempts++;
    return const SshConnectionResult(success: false, error: 'offline');
  }

  @override
  List<int> getConnectionsForHost(int hostId) =>
      state.keys.where((id) => getSession(id)?.hostId == hostId).toList();

  @override
  ActiveConnection? getActiveConnection(int connectionId) => null;

  void close(int id) => state = {...state}..remove(id);
}

const _workspace = 'private-workspace';
const _bridge = '00000000000000000000000000000001';
const _title = 'Continue where you left off';

AcpRecentSessionRef _chat({
  int hostId = 1,
  String provider = AcpBuiltinProviderIds.codex,
  String bridge = _bridge,
}) => AcpRecentSessionRef(
  hostId: hostId,
  providerId: provider,
  bridgeId: bridge,
  acpSessionId: 'sensitive-session',
  title: 'private-title',
  cwd: '/private/path',
  createdAt: DateTime(2026),
  lastActivityAt: DateTime(2026),
);

class _Terminal extends SshSession {
  _Terminal(Host host, int id)
    : super(
        hostId: host.id,
        connectionId: id,
        config: SshConnectionConfig.fromHost(host),
        client: MockSshClient(),
      ) {
    getOrCreateTerminal();
  }

  final shell = MockSSHSession();
  final commands = <String?>[];

  @override
  bool get hasOpenShell => true;

  @override
  void resizeShell(int width, int height, int pixelWidth, int pixelHeight) {}

  @override
  Future<SSHSession> getShell({
    SSHPtyConfig? pty,
    bool requestPty = true,
    bool forceNew = false,
    String? command,
    bool returnToLoginShell = false,
  }) async {
    commands.add(command);
    return shell;
  }
}

void main() {
  final host = testHost(
    tmuxSessionName: _workspace,
    autoConnectCommand: 'unsafe-command',
  );
  late AppDatabase db;
  late SettingsService settings;
  late MockHostRepository hosts;
  late MockTmuxService tmux;
  late _Terminal first;
  late _Terminal second;
  late FakeAcpSessionManager manager;
  late _Auth auth;
  late _Sessions sessions;
  late ProviderContainer container;
  late StreamController<MonkeyMuxSessionWindowState> changes;

  ProviderContainer makeContainer({bool cold = false}) {
    sessions = _Sessions(cold ? [] : [first, second]);
    auth = _Auth();
    return ProviderContainer.test(
      overrides: [
        databaseProvider.overrideWithValue(db),
        tmuxServiceProvider.overrideWithValue(tmux),
        hostRepositoryProvider.overrideWithValue(hosts),
        settingsServiceProvider.overrideWithValue(settings),
        acpSessionManagerProvider.overrideWithValue(manager),
        allHostsProvider.overrideWith((_) => Stream.value([host])),
        authStateProvider.overrideWith(() => auth),
        activeSessionsProvider.overrideWith(() => sessions),
        monkeyMuxSessionWindowStatesProvider.overrideWithValue(changes.stream),
        monetizationServiceProvider.overrideWithValue(
          createMockMonetizationService(),
        ),
        monetizationStateProvider.overrideWith(
          (_) => Stream.value(freeMonetizationState),
        ),
        homeScreenShortcutServiceProvider.overrideWith(
          (_) => NoopHomeScreenShortcutService(),
        ),
        pinnedHomeScreenShortcutHostIdsProvider.overrideWith(
          (_) => Stream.value(<int>{}),
        ),
        transferIntentServiceProvider.overrideWith(
          (_) => NoopTransferIntentService(),
        ),
        agentLaunchPresetMapProvider.overrideWith(
          (_) => Stream.value(const {}),
        ),
      ],
    );
  }

  setUpAll(() => registerFallbackValue(Uint8List(0)));
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    tmux = MockTmuxService();
    changes = StreamController.broadcast();
    addTearDown(changes.close);
    settings = SettingsService(db);
    hosts = MockHostRepository();
    when(() => hosts.getById(host.id)).thenAnswer((_) async => host);
    manager = FakeAcpSessionManager();
    addTearDown(manager.dispose);
    first = _Terminal(host, 4);
    second = _Terminal(host, 7);
    container = makeContainer();
  });

  Future<void> pumpTile(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(body: ContinueSessionTile(onOpen: (_) {})),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pumpHome(WidgetTester tester) async {
    final router = container.read(routerProvider);
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
  }

  void rememberWindow() {
    first
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = _workspace
      ..activeMuxWindowSessionName = _workspace
      ..activeMuxWindowId = '@2';
    container
        .read(lastSessionProvider.notifier)
        .remember(host, first, serverId: 'daemon');
  }

  testWidgets('Home needs a real selection and hides it behind the lock', (
    tester,
  ) async {
    await pumpTile(tester);
    expect(find.text(_title), findsNothing);
    final last = container.read(lastSessionProvider.notifier)
      ..remember(testHost(id: 2), first);
    expect(container.read(lastSessionProvider), isNull);
    last
      ..remember(host, second)
      ..remember(host, first);
    await tester.pumpAndSettle();
    expect(find.text('Terminal · Alpha'), findsOneWidget);
    expect(container.read(lastSessionProvider)?.connection?.id, 4);
    for (final value in [
      AuthState.locked,
      AuthState.unknown,
      AuthState.notConfigured,
    ]) {
      auth.current = value;
      await tester.pumpAndSettle();
      expect(
        find.text(_title),
        value == AuthState.notConfigured ? findsOneWidget : findsNothing,
      );
    }
    sessions.close(4);
    await tester.pumpAndSettle();
    expect(find.text(_title), findsNothing);
    expect(await settings.getString(SettingKeys.lastSession), isNull);
  });

  testWidgets(
    'cold chat uses the exact saved key, never the first matching session id',
    (tester) async {
      final selected = _chat();
      final recent = container.read(acpRecentSessionsServiceProvider);
      for (final item in [
        selected,
        _chat(hostId: 2),
        _chat(provider: AcpBuiltinProviderIds.copilotCli),
        _chat(bridge: '1' * 32),
      ]) {
        await recent.record(item);
      }
      first.activeNativeAcpSessionKey = selected.key;
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: selected.key);
      await tester.pump();
      final stored = (await settings.getString(SettingKeys.lastSession))!;
      for (final value in [
        host.hostname,
        host.username,
        selected.acpSessionId,
        selected.title!,
        selected.cwd!,
        _bridge,
        'unsafe-command',
      ]) {
        expect(stored, isNot(contains(value)));
      }
      container = makeContainer(cold: true);
      await pumpTile(tester);
      final target = container.read(lastSessionProvider)!;
      expect(target.connection, isNull);
      expect(target.chat, selected.key);
      expect(find.textContaining('chat · Alpha'), findsOneWidget);
      expect(find.textContaining(selected.title!), findsNothing);
      await container
          .read(acpRecentSessionsServiceProvider)
          .remove(selected.key);
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
    },
  );

  testWidgets(
    'closed chat cannot fall through to another session or its terminal',
    (tester) async {
      final recent = _chat();
      await container.read(acpRecentSessionsServiceProvider).record(recent);
      first.activeNativeAcpSessionKey = recent.key;
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: recent.key);
      await pumpTile(tester);
      expect(find.text(_title), findsOneWidget);
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            fakeAcpSession(key: recent.key, status: AcpConnectionStatus.closed),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
    },
  );

  testWidgets(
    'reordered window survives restart, reused index or daemon does not',
    (tester) async {
      rememberWindow();
      await tester.pump();
      expect(
        await settings.getString(SettingKeys.lastSession),
        isNot(contains(_workspace)),
      );
      container = makeContainer(cold: true);
      await pumpTile(tester);
      final target = container.read(lastSessionProvider)!;
      expect(target.connection, isNull);
      expect(target.matchesHost(testHost(hostname: 'changed')), isFalse);
      expect(target.matchesHost(null), isFalse);
      const moved = TmuxWindow(index: 8, id: '@2', name: '', isActive: false);
      const other = TmuxWindow(index: 2, id: '@3', name: '', isActive: true);
      expect(target.matchesWindow(moved, 'daemon'), isTrue);
      expect(target.matchesWindow(moved, 'replacement'), isFalse);
      expect(target.matchesWindow(other, 'daemon'), isFalse);
      changes.add(
        MonkeyMuxSessionWindowState(
          hostId: host.id,
          sessionName: _workspace,
          liveWindowIds: const {'@3'},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
      expect(await settings.getString(SettingKeys.lastSession), isNull);
    },
  );

  testWidgets(
    'Home returns to the chosen shell without running saved automation',
    (tester) async {
      when(
        () => hosts.getById(host.id),
      ).thenAnswer((_) async => testHost(autoConnectCommand: 'unsafe-command'));
      when(() => tmux.foregroundSessionNameOrThrow(first))
          .thenAnswer((_) async => null);
      await pumpHome(tester);
      final router = container.read(routerProvider);
      unawaited(router.push<void>('/terminal/1?connectionId=4'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(container.read(lastSessionProvider)?.connection?.id, 4);
      router.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text(_title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(first.commands, [null, null]);
      expect(second.commands, isEmpty);
      verifyNever(() => first.shell.write(any()));
      expect(sessions.attempts, 0);
      router.pop();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'Continue opens the selected native chat inside its original terminal',
    (tester) async {
      final selected = _chat();
      final sibling = _chat(bridge: '2' * 32);
      manager
        ..recents = [sibling, selected]
        ..emit(
          AcpSessionManagerState(
            sessions: [
              fakeAcpSession(key: sibling.key),
              fakeAcpSession(key: selected.key),
            ],
          ),
        );
      first.activeNativeAcpSessionKey = selected.key;
      await container.read(acpRecentSessionsServiceProvider).record(selected);
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: selected.key);
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      final chat = tester.widget<AgentChatScreen>(find.byType(AgentChatScreen));
      expect(chat.embedded, isTrue);
      expect(chat.hostId, selected.hostId);
      expect(chat.providerId, selected.providerId);
      expect(chat.bridgeId, selected.bridgeId);
      expect(chat.acpSessionId, selected.acpSessionId);
      expect(first.commands, [null]);
      expect(second.commands, isEmpty);
      expect(sessions.attempts, 0);
      container.read(routerProvider).pop();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a URL alone cannot trigger Continue or normal automation', (
    tester,
  ) async {
    await pumpHome(tester);
    unawaited(
      container
          .read(routerProvider)
          .push<void>('/terminal/1?continue=1&presetRun=1'),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TerminalScreen), findsNothing);
    expect(sessions.attempts, 0);
    expect(first.commands, isEmpty);
  });

  testWidgets(
    'double tap carries the exact connection, no fallback after a liveness race',
    (tester) async {
      container.read(lastSessionProvider.notifier).remember(host, first);
      sessions.probe = Completer<void>();
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      await tester.tap(find.text(_title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final terminal = tester.widget<TerminalScreen>(
        find.byType(TerminalScreen),
      );
      expect(terminal.connectionId, first.connectionId);
      expect(terminal.continueTarget, container.read(lastSessionProvider));
      sessions.close(first.connectionId);
      sessions.probe!.complete();
      await tester.pumpAndSettle();
      expect(sessions.attempts, 0);
      expect(find.byType(TerminalScreen), findsNothing);
      expect(find.text(_title), findsNothing);
    },
  );

  testWidgets('locking during a liveness check prevents any shell handoff', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    sessions.probe = Completer<void>();
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    auth.current = AuthState.locked;
    sessions.probe!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(first.commands, isEmpty);
    expect(second.commands, isEmpty);
    expect(sessions.attempts, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('deleting the saved host after rendering prevents a connection', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    await pumpHome(tester);
    when(() => hosts.getById(host.id)).thenAnswer((_) async => null);
    await tester.tap(find.text(_title));
    await tester.pumpAndSettle();
    expect(first.commands, isEmpty);
    expect(second.commands, isEmpty);
    expect(sessions.attempts, 0);
    expect(find.text(_title), findsNothing);
  });

  testWidgets(
    'offline cold start attempts once and leaves Continue available',
    (tester) async {
      rememberWindow();
      await tester.pump();
      container = makeContainer(cold: true);
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      await tester.pumpAndSettle();
      expect(sessions.attempts, 1);
      expect(find.byType(TerminalScreen), findsNothing);
      expect(find.text(_title), findsOneWidget);
    },
  );
}
