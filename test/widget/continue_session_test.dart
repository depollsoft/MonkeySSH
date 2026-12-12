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
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/providers/continue_session.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/widgets/continue_session_tile.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';

class _Installer extends Mock implements MonkeyMuxInstallerService {
  @override
  final uploadProgress = ValueNotifier(<int, MonkeyMuxInstallProgress>{});
}

class _Auth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;

  AuthState get current => state;
  set current(AuthState value) => state = value;
}

class _Sessions extends TestActiveSessionsNotifier {
  _Sessions(List<SshSession> sessions) : super(sessions: sessions);

  int attempts = 0;
  int hostCancellations = 0;
  int forwardingReleases = 0;
  final disconnected = <int>[];
  _Terminal? nextConnection;
  SshConnectionCancellationToken? token;

  @override
  SshSession? getSession(int id) => nextConnection?.connectionId == id
      ? nextConnection
      : super.getSession(id);

  @override
  bool cancelConnectionAttempt(int hostId) {
    hostCancellations++;
    return true;
  }

  @override
  Future<void> releaseAutomaticForwardingHold(int hostId) async {
    forwardingReleases++;
  }

  @override
  Future<void> disconnect(int connectionId) async {
    disconnected.add(connectionId);
    close(connectionId);
  }

  Completer<void>? probe;

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    await probe?.future;
  }

  @override
  Future<SshConnectionResult> connectForContinuation(
    int hostId, {
    required SshConnectionCancellationToken cancellationToken,
    required bool useHostThemeOverrides,
  }) async {
    attempts++;
    token = cancellationToken;
    if (nextConnection case final session?) {
      state = {...state, session.connectionId: SshConnectionState.connected};
      return SshConnectionResult(
        success: true,
        connectionId: session.connectionId,
      );
    }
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
  _Terminal(Host host, int id, {bool cold = false})
    : super(
        hostId: host.id,
        connectionId: id,
        config: SshConnectionConfig.fromHost(host),
        client: MockSshClient(),
      ) {
    if (!cold) getOrCreateTerminal();
    when(() => shell.done).thenAnswer((_) => done.future);
  }

  final shell = MockSSHSession();
  final commands = <String?>[];

  @override
  ({Object id, SSHSession channel})? get resumableShell =>
      done.isCompleted ? null : (id: shell, channel: shell);

  late final done = Completer<void>();
  Completer<void>? shellGate;
  bool lost = false;

  @override
  bool get transportLost => lost;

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
    await shellGate?.future;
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

  ProviderContainer makeContainer({
    bool cold = false,
    MockMonkeyMuxService? mux,
    _Installer? installer,
  }) {
    sessions = _Sessions(cold ? [] : [first, second]);
    auth = _Auth();
    return ProviderContainer.test(
      overrides: [
        databaseProvider.overrideWithValue(db),
        tmuxServiceProvider.overrideWithValue(tmux),
        if (mux != null) monkeyMuxServiceProvider.overrideWithValue(mux),
        if (installer != null)
          monkeyMuxInstallerServiceProvider.overrideWithValue(installer),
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

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(SshExecPriority.normal);
  });
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    tmux = MockTmuxService();
    when(() => tmux.clearCache(any())).thenAnswer((_) async {});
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
      manager.emit(
        AcpSessionManagerState(sessions: [fakeAcpSession(key: recent.key)]),
      );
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
      expect(await settings.getString(SettingKeys.lastSession), isNull);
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
      expect(first.commands, [null]);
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
      expect(first.commands, isEmpty);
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
    await tester.tap(find.textContaining('Return to Home'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Session unavailable'), findsNothing);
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
    'channel exit drops a plain bookmark even while SSH stays connected',
    (tester) async {
      container.read(lastSessionProvider.notifier).remember(host, first);
      await pumpTile(tester);
      expect(find.text(_title), findsOneWidget);
      first.done.complete();
      await tester.pumpAndSettle();
      expect(sessions.getState(4), SshConnectionState.connected);
      expect(find.text(_title), findsNothing);
    },
  );

  testWidgets('a settings refresh preserves the exact live selection', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    await pumpTile(tester);
    container.invalidate(settingsGenerationProvider);
    await tester.pumpAndSettle();
    expect(
      container.read(lastSessionProvider)?.connection?.id,
      first.connectionId,
    );
    expect(find.text(_title), findsOneWidget);
  });

  for (final lost in [false, true]) {
    testWidgets(
      'only a lost transport keeps the durable workspace (lost=$lost)',
      (tester) async {
        rememberWindow();
        await pumpTile(tester);
        first.lost = lost;
        sessions.close(4);
        await tester.pumpAndSettle();
        // A sibling on the host is never a substitute or a reason to duplicate.
        expect(find.text(_title), findsNothing);
        sessions.close(7);
        await tester.pumpAndSettle();
        expect(find.text(_title), lost ? findsOneWidget : findsNothing);
        expect(
          await settings.getString(SettingKeys.lastSession),
          lost ? isNotNull : isNull,
        );
        expect(container.read(lastSessionProvider)?.connection, isNull);
      },
    );
  }

  testWidgets('Cancel during the probe never cancels another host attempt', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    sessions.probe = Completer<void>();
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Cancel'));
    sessions.probe!.complete();
    await tester.pumpAndSettle();
    expect(sessions.hostCancellations, 0);
    expect(sessions.disconnected, isEmpty);
    expect(find.byType(TerminalScreen), findsNothing);
  });

  testWidgets('a covered continuation leaves when it becomes current again', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    sessions.probe = Completer<void>();
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final navigator = Navigator.of(tester.element(find.byType(TerminalScreen)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => const Text('Cover')),
      ),
    );
    await tester.pumpAndSettle();
    sessions.probe!.complete();
    await tester.pump();
    expect(find.text('Cover'), findsOneWidget);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.byType(TerminalScreen), findsNothing);
    expect(first.commands, isEmpty);
  });

  for (final cancel in [false, true]) {
    testWidgets(
      'cold chat only releases the verified connection (cancel=$cancel)',
      (tester) async {
        final selected = _chat();
        await container.read(acpRecentSessionsServiceProvider).record(selected);
        container
            .read(lastSessionProvider.notifier)
            .remember(host, first, chat: selected.key);
        await tester.pump();
        manager
          ..recents = [selected]
          ..remoteBridges = [
            MonkeyMuxAcpBridgeMetadata(
              id: selected.bridgeId,
              provider: 'Codex',
              providerId: selected.providerId,
              sessionId: selected.acpSessionId,
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: DateTime(2026),
              startedAt: DateTime(2026),
              nextSequence: 1,
            ),
          ]
          ..reconnectSessionResult = AcpSessionLaunchStarted(selected.key)
          ..reconnectSessionState = fakeAcpSession(key: selected.key);
        container = makeContainer(cold: true);
        final remote = _Terminal(host, 19, cold: true)
          ..shellGate = Completer<void>();
        sessions.nextConnection = remote;
        await pumpHome(tester);
        await tester.tap(find.text(_title));
        for (var i = 0; i < 10 && remote.commands.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(remote.commands, [null]);
        expect(sessions.forwardingReleases, 0);
        expect(find.byType(MonkeyTerminalView), findsNothing);
        if (cancel) await tester.tap(find.text('Cancel'));
        remote.shellGate!.complete();
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(sessions.attempts, 1);
        expect(sessions.forwardingReleases, cancel ? 0 : 1);
        expect(sessions.disconnected, cancel ? [19] : isEmpty);
        expect(sessions.token?.isCancelled, cancel);
        if (cancel) {
          expect(manager.reconnects, isEmpty);
          expect(find.byType(TerminalScreen), findsNothing);
        } else {
          expect(manager.reconnectSelectOnSuccess, [false]);
          final chat = tester.widget<AgentChatScreen>(
            find.byType(AgentChatScreen),
          );
          expect(chat.bridgeId, selected.bridgeId);
          expect(chat.acpSessionId, selected.acpSessionId);
          container.read(routerProvider).pop();
          await tester.pumpAndSettle();
        }
      },
    );
  }

  testWidgets('a rejected tmux switch never exposes the other window', (
    tester,
  ) async {
    first
      ..remoteMuxBackend = RemoteMuxBackend.tmux
      ..remoteMuxSessionName = _workspace
      ..activeMuxWindowSessionName = _workspace
      ..activeMuxWindowId = '@2';
    final selection = Completer<void>();
    when(() => tmux.foregroundSessionNameOrThrow(first))
        .thenAnswer((_) async => _workspace);
    when(() => tmux.detectedVersion(first, _workspace))
        .thenAnswer((_) async => null);
    when(() => tmux.listWindows(first, _workspace)).thenAnswer(
      (_) async => const [
        TmuxWindow(index: 0, id: '@1', name: '', isActive: true),
        TmuxWindow(index: 6, id: '@2', name: '', isActive: false),
      ],
    );
    when(
      () => tmux.selectWindow(
        first,
        _workspace,
        6,
        windowId: '@2',
        clientImageSignatures: any(named: 'clientImageSignatures'),
      ),
    ).thenAnswer((_) => selection.future);
    container.read(lastSessionProvider.notifier).remember(host, first);
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 150));
    }
    verify(
      () => tmux.selectWindow(
        first,
        _workspace,
        6,
        windowId: '@2',
        clientImageSignatures: any(named: 'clientImageSignatures'),
      ),
    ).called(1);
    expect(find.byType(MonkeyTerminalView), findsNothing);
    selection.completeError(Exception('closed before selection'));
    await tester.pumpAndSettle();
    expect(find.byType(TerminalScreen), findsNothing);
    expect(sessions.disconnected, isEmpty);
    expect(sessions.attempts, 0);
  });

  for (final initial in [AuthState.locked, AuthState.unknown]) {
    testWidgets('restores a cold bookmark only after leaving ${initial.name}', (
      tester,
    ) async {
      rememberWindow();
      await tester.pump();
      container = makeContainer(cold: true)..read(authStateProvider);
      auth.current = initial;
      await pumpTile(tester);
      expect(find.text(_title), findsNothing);
      auth.current = AuthState.unlocked;
      await tester.pumpAndSettle();
      expect(find.text(_title), findsOneWidget);
      expect(sessions.attempts, 0);
    });
  }

  for (final replaced in [false, true]) {
    testWidgets(
      'cold attach verifies the daemon before selection and forwarding (replaced=$replaced)',
      (tester) async {
        rememberWindow();
        await tester.pump();
        final mux = MockMonkeyMuxService();
        final installer = _Installer();
        container = makeContainer(cold: true, mux: mux, installer: installer);
        final remote = _Terminal(host, 19, cold: true);
        sessions.nextConnection = remote;
        const installation = MonkeyMuxInstallation(
          executablePath: '/helper/monkeymux',
          platform: 'linux-amd64',
          version: '0.1.151',
        );
        const windows = [
          TmuxWindow(index: 1, id: '@2', name: '', isActive: true),
        ];
        when(
          () => installer.ensureInstalled(
            remote,
            priority: SshExecPriority.normal,
            confirmInstall: any(named: 'confirmInstall'),
            reuseInstallation: any(named: 'reuseInstallation'),
          ),
        ).thenAnswer((_) async => installation);
        when(() => mux.runningServerStatus(remote, installation, _workspace))
            .thenAnswer((_) async => null);
        when(() => mux.windowServerId(remote, _workspace)).thenAnswer(
          (_) => !replaced || remote.commands.isEmpty
              ? 'daemon'
              : 'different-daemon',
        );
        when(() => mux.refreshWindows(remote, _workspace))
            .thenAnswer((_) async => windows);
        when(() => mux.listWindows(remote, _workspace))
            .thenAnswer((_) async => windows);
        when(() => mux.hasForegroundClientOrThrow(remote, _workspace))
            .thenAnswer((_) async => true);
        when(() => mux.detectedVersion(remote, _workspace))
            .thenAnswer((_) async => null);
        when(() => mux.hasLiveControlChannel(remote, _workspace))
            .thenReturn(false);
        when(
          () => mux.selectWindow(
            remote,
            _workspace,
            1,
            windowId: '@2',
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        ).thenAnswer((_) async {});
        when(() => tmux.prefetchInstalledAgentTools(remote))
            .thenAnswer((_) async {});
        when(() => mux.watchWindowChanges(remote, _workspace))
            .thenAnswer((_) => const Stream.empty());
        when(() => mux.supportsWindowRestart(remote, _workspace))
            .thenReturn(false);
        when(() => mux.supportsWindowPromoteDemote(remote, _workspace))
            .thenReturn(false);
        when(() => mux.isExecChannelCoolingDown(remote)).thenReturn(false);
        when(() => mux.supportsBracketedPasteControlInput(remote, _workspace))
            .thenReturn(false);
        when(
          () => mux.focusClient(
            remote,
            _workspace,
            columns: any(named: 'columns'),
            rows: any(named: 'rows'),
            cellWidth: any(named: 'cellWidth'),
            cellHeight: any(named: 'cellHeight'),
          ),
        ).thenAnswer((_) async => true);
        when(
          () => mux.resizeTerminal(
            remote,
            _workspace,
            columns: any(named: 'columns'),
            rows: any(named: 'rows'),
            cellWidth: any(named: 'cellWidth'),
            cellHeight: any(named: 'cellHeight'),
            redraw: any(named: 'redraw'),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) async {});
        when(() => mux.clearCache(19)).thenAnswer((_) async {});
        await pumpHome(tester);
        await tester.tap(find.text(_title));
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(remote.commands.single, contains('--existing'));
        expect(remote.commands.single, isNot(contains('unsafe-command')));
        verify(() => mux.refreshWindows(remote, _workspace))
            .called(replaced ? 2 : 3);
        if (replaced) {
          expect(sessions.disconnected, [19]);
          expect(sessions.forwardingReleases, 0);
          expect(find.byType(TerminalScreen), findsNothing);
          expect(find.text(_title), findsNothing);
        } else {
          verify(
            () => mux.selectWindow(
              remote,
              _workspace,
              1,
              windowId: '@2',
              clientImageSignatures: any(named: 'clientImageSignatures'),
            ),
          ).called(1);
          expect(sessions.disconnected, isEmpty);
          expect(sessions.forwardingReleases, 1);
          expect(find.byType(MonkeyTerminalView), findsOneWidget);
          container.read(routerProvider).pop();
          await tester.pumpAndSettle();
        }
      },
    );
  }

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
