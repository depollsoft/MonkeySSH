import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/connection_attention.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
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
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/continue_session.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/widgets/continue_session_tile.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_label.dart';
import 'package:monkeyssh/presentation/widgets/panel_header.dart';

import '../helpers/acp_test_fakes.dart';
import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

class _Installer extends Mock implements MonkeyMuxInstallerService {
  @override
  final uploadProgress = ValueNotifier(<int, MonkeyMuxInstallProgress>{});
}

class _DelayedTheme extends TerminalThemeService {
  _DelayedTheme(super.settings);

  final result = Completer<TerminalThemeData?>();
  bool restoring = false;

  @override
  Future<TerminalThemeData?> getThemeById(String id) {
    if (id != 'delayed') return super.getThemeById(id);
    restoring = true;
    return result.future;
  }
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
  int ordinaryConnects = 0;
  String? reconnectProject;

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    ordinaryConnects++;
    reconnectProject = cancellationToken?.projectName;
    if (getConnectionsForHost(hostId).isEmpty) {
      return const SshConnectionResult.userCancelled();
    }
    final id = getConnectionsForHost(hostId).single;
    return SshConnectionResult(
      success: true,
      connectionId: id,
      reusedConnection: true,
    );
  }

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
  Completer<void>? otherProbes;
  final probeTargets = <int?>[];

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    probeTargets.add(connectionId);
    await probe?.future;
    if (connectionId == null) await otherProbes?.future;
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
  ActiveConnection? getActiveConnection(int connectionId) {
    final session = getSession(connectionId);
    final status = state[connectionId];
    if (session == null || status == null) return null;
    return ActiveConnection(
      connectionId: connectionId,
      hostId: session.hostId,
      state: status,
      createdAt: session.createdAt,
      config: session.config,
    );
  }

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
  _Terminal(
    Host host,
    int id, {
    bool cold = false,
    super.isAutoRestored = false,
    super.project,
    super.projectBackend,
  }) : _shellOpened = !cold,
       super(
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
  final loginFallbacks = <bool>[];
  bool _shellOpened;

  @override
  ({Object id, SSHSession channel})? get resumableShell =>
      !_shellOpened || done.isCompleted ? null : (id: shell, channel: shell);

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
    loginFallbacks.add(returnToLoginShell);
    await shellGate?.future;
    _shellOpened = true;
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
    Host? savedHost,
    List<SshSession>? initialSessions,
    MockMonkeyMuxService? mux,
    _Installer? installer,
    _DelayedTheme? theme,
    List<WaitingOnYouItem>? requests,
    AcpSessionManager? chatManager,
  }) {
    sessions = _Sessions(initialSessions ?? (cold ? [] : [first, second]));
    auth = _Auth();
    return ProviderContainer.test(
      overrides: [
        databaseProvider.overrideWithValue(db),
        tmuxServiceProvider.overrideWithValue(tmux),
        if (theme != null)
          terminalThemeServiceProvider.overrideWithValue(theme),
        if (mux != null) monkeyMuxServiceProvider.overrideWithValue(mux),
        if (installer != null)
          monkeyMuxInstallerServiceProvider.overrideWithValue(installer),
        hostRepositoryProvider.overrideWithValue(hosts),
        settingsServiceProvider.overrideWithValue(settings),
        acpSessionManagerProvider.overrideWithValue(chatManager ?? manager),
        waitingOnYouProvider.overrideWithValue(
          WaitingOnYouSnapshot(requests ?? const []),
        ),
        allHostsProvider.overrideWith(
          (_) => Stream.value([
            savedHost ?? host,
            if (requests != null) testHost(id: 2, label: 'Build runner'),
          ]),
        ),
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
    registerFallbackValue(
      const MonkeyMuxInstallation(
        executablePath: '/helper',
        platform: 'linux-amd64',
        version: '0.1.316',
      ),
    );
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
    for (final session in [first, second]) {
      when(() => tmux.watchWindowChanges(session, _workspace))
          .thenAnswer((_) => const Stream.empty());
      when(() => tmux.listWindows(session, _workspace))
          .thenAnswer((_) async => const []);
    }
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

  testWidgets(
    'Hosts keeps requests first and Continue out of search and Arrange',
    (tester) async {
      container = makeContainer(
        requests: [
          for (final (index, reason) in [
            AttentionReason.permission,
            AttentionReason.input,
          ].indexed)
            WaitingOnYouItem(
              key: _chat(bridge: '${index + 1}' * 32).key,
              reason: reason,
              title: 'Request $index',
              hostLabel: host.label,
              providerLabel: 'Codex',
              since: DateTime(2026),
              tracked: true,
            ),
        ],
      );
      container.read(lastSessionProvider.notifier).remember(host, first);
      await pumpHome(tester);
      final all = find.text('View all 2 requests');
      final resume = find.text(_title);
      expect(find.text('Request 0'), findsOneWidget);
      expect(find.text('Request 1'), findsNothing);
      expect(
        tester.getBottomLeft(all).dy,
        lessThan(tester.getTopLeft(resume).dy),
      );
      expect(resume.hitTestable(), findsOneWidget);
      expect(find.text('Add Host').hitTestable(), findsOneWidget);

      await tester.tap(findTooltip('Search hosts'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Alpha');
      await tester.pumpAndSettle();
      expect(resume, findsNothing);
      expect(all, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(resume, findsOneWidget);

      await tester.tap(findTooltip('More hosts actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Arrange'));
      await tester.pumpAndSettle();
      expect(resume, findsNothing);
      expect(all, findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(resume, findsOneWidget);
      await tester.tap(all);
      await tester.pumpAndSettle();
      expect(find.text('Request 1'), findsOneWidget);
      expect(resume, findsNothing);
      expect(sessions.attempts, 0);
      expect(first.commands, isEmpty);
    },
  );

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
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Terminal'), findsOneWidget);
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
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Codex chat'), findsOneWidget);
      expect(find.textContaining(selected.title!), findsNothing);
      await container
          .read(acpRecentSessionsServiceProvider)
          .remove(selected.key);
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
    },
  );

  testWidgets(
    'a retryable chat failure preserves the bookmark for a later exact retry',
    (tester) async {
      final parent = _chat();
      container.read(activeSessionsProvider);
      sessions.close(second.connectionId);
      await container.read(acpRecentSessionsServiceProvider).record(parent);
      first.activeNativeAcpSessionKey = parent.key;
      final ready = fakeAcpSession(key: parent.key);
      manager.emit(AcpSessionManagerState(sessions: [ready]));
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: parent.key);
      await pumpTile(tester);
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            ready.copyWith(
              status: AcpConnectionStatus.failed,
              attached: false,
              error: const AcpSessionError(
                kind: AcpSessionErrorKind.timeout,
                message: 'Timed out',
                retryable: true,
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_title), findsOneWidget);
      expect(await settings.getString(SettingKeys.lastSession), isNotNull);
      expect(container.read(lastSessionProvider)?.chat, parent.key);
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            ready.copyWith(
              status: AcpConnectionStatus.detached,
              attached: false,
              detachReason: AcpDetachReason.user,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
      expect(await settings.getString(SettingKeys.lastSession), isNull);
    },
  );

  for (final stopParent in [true, false]) {
    testWidgets(
      'windowless Continue follows an exact stop on a shared bridge (parent=$stopParent)',
      (tester) async {
        final recent = _chat();
        final parent = recent.key;
        final fork = fakeAcpKey(
          providerId: parent.providerId,
          bridgeId: parent.bridgeId,
          acpSessionId: 'fork',
        );
        final both = AcpSessionManagerState(
          sessions: [
            fakeAcpSession(key: parent),
            fakeAcpSession(key: fork),
          ],
        );
        manager.emit(both);
        await container.read(acpRecentSessionsServiceProvider).record(recent);
        first.activeNativeAcpSessionKey = parent;
        container
            .read(lastSessionProvider.notifier)
            .remember(host, first, chat: parent);
        await pumpHome(tester);

        // A controller can disappear and return during a replacement.
        manager.emit(AcpSessionManagerState());
        await tester.pumpAndSettle();
        expect(container.read(lastSessionProvider)?.chat, parent);
        manager.emit(both);
        await tester.pumpAndSettle();
        expect(find.text(_title), findsOneWidget);

        await manager.stopSession(stopParent ? parent : fork);
        manager.emit(
          AcpSessionManagerState(
            sessions: [fakeAcpSession(key: stopParent ? fork : parent)],
          ),
        );
        await tester.pumpAndSettle();
        expect(
          container.read(lastSessionProvider)?.chat,
          stopParent ? null : parent,
        );
        expect(find.text(_title), stopParent ? findsNothing : findsOneWidget);
        expect(
          await settings.getString(SettingKeys.lastSession),
          stopParent ? isNull : isNotNull,
        );
        expect(manager.reconnects, isEmpty);
        expect(first.commands, isEmpty);
      },
    );
  }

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

  testWidgets('cold Continue picks only the restored secondary project', (
    tester,
  ) async {
    const project = HostProject(name: '--existing', directory: '/src/api');
    final saved = testHost(
      tmuxSessionName: 'main',
      remoteMuxBackend: 'monkey_mux',
    ).copyWith(projectDirectories: Value(encodeHostProjects([project])));
    when(() => hosts.getById(saved.id)).thenAnswer((_) async => saved);
    final live =
        _Terminal(
            saved,
            8,
            project: project,
            projectBackend: saved.projectBackend,
          )
          ..remoteMuxBackend = saved.projectBackend
          ..remoteMuxSessionName = project.name
          ..activeMuxWindowSessionName = project.name
          ..activeMuxWindowId = '@2';
    container
        .read(lastSessionProvider.notifier)
        .remember(saved, live, serverId: 'daemon');
    await tester.pump();
    final data = await settings.getString(SettingKeys.lastSession);
    expect(data, isNotNull);
    expect(data, isNot(contains(project.directory)));
    expect(data, isNot(contains(project.name)));
    final restored = [
      for (final (index, entry) in saved.projects.indexed)
        _Terminal(
          saved,
          20 + index,
          cold: true,
          isAutoRestored: true,
          project: entry,
          projectBackend: saved.projectBackend,
        ),
    ];
    container = makeContainer(savedHost: saved, initialSessions: restored);
    await pumpTile(tester);
    final target = container.read(lastSessionProvider)!;
    expect(target.window?.workspace, project.name);
    expect(target.canAdoptRestoredConnection(saved, restored.first), isFalse);
    expect(target.canAdoptRestoredConnection(saved, restored.last), isTrue);
    expect(find.text(_title), findsOneWidget);
    expect(find.text('Choose a connection'), findsNothing);
  });

  testWidgets('a cold bookmark cannot follow a renamed workspace', (
    tester,
  ) async {
    rememberWindow();
    await tester.pump();
    expect(await settings.getString(SettingKeys.lastSession), isNotNull);
    when(() => hosts.getById(host.id))
        .thenAnswer((_) async => testHost(tmuxSessionName: 'replacement'));
    container = makeContainer(cold: true);
    await pumpHome(tester);
    expect(container.read(lastSessionProvider), isNull);
    expect(find.text(_title), findsNothing);
    expect(sessions.attempts, 0);
  });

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
          connectionId: first.connectionId,
          serverId: 'daemon',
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
      sessions.probeTargets.clear();
      sessions.otherProbes = Completer<void>();
      await tester.tap(find.text(_title));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(seconds: 1));
      expect(sessions.probeTargets, [first.connectionId]);
      expect(find.byType(MonkeyTerminalView), findsOneWidget);
      sessions.otherProbes!.complete();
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
      expect(sessions.probeTargets, [first.connectionId]);
      expect(chat.embedded, isTrue);
      expect(chat.hostId, selected.hostId);
      expect(chat.providerId, selected.providerId);
      expect(chat.bridgeId, selected.bridgeId);
      expect(chat.acpSessionId, selected.acpSessionId);
      expect(first.commands, isEmpty);
      expect(second.commands, isEmpty);
      expect(sessions.attempts, 0);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(TerminalScreen), findsNothing);
      expect(find.text(_title), findsOneWidget);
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
    expect(find.text('Session Unavailable'), findsOneWidget);
    await tester.tap(find.text('Return to Home'));
    await tester.pumpAndSettle();
    expect(find.text('Session Unavailable'), findsNothing);
    expect(findTooltip('Search hosts'), findsOneWidget);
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

  testWidgets('Continue waits for other probes after losing its shell', (
    tester,
  ) async {
    rememberWindow();
    sessions
      ..probe = Completer<void>()
      ..otherProbes = Completer<void>();
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 480));
    expect(sessions.probeTargets, [first.connectionId]);

    first.lost = true;
    sessions.close(first.connectionId);
    sessions.probe!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 480));
    expect(container.read(lastSessionProvider)?.connection, isNull);
    expect(sessions.probeTargets, [first.connectionId, null]);
    expect(find.byType(TerminalScreen), findsOneWidget);
    expect(find.byType(MonkeyTerminalView), findsNothing);
    expect(sessions.attempts, 0);

    sessions.close(second.connectionId);
    sessions.otherProbes!.complete();
    await tester.pumpAndSettle();
    expect(sessions.attempts, 1);
    expect(second.commands, isEmpty);
    expect(find.byType(TerminalScreen), findsNothing);
  });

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

  testWidgets('shell EOF on live SSH offers a picker for durable work only', (
    tester,
  ) async {
    rememberWindow();
    sessions.close(second.connectionId);
    await pumpHome(tester);
    expect(find.text(_title), findsOneWidget);
    final bookmark = container.read(lastSessionProvider);
    first.done.complete();
    await tester.pumpAndSettle();

    expect(sessions.getState(first.connectionId), SshConnectionState.connected);
    expect(container.read(lastSessionProvider), bookmark);
    expect(find.text(_title), findsNothing);
    await tester.tap(find.text('Choose a connection'));
    await tester.pumpAndSettle();
    expect(find.byType(TerminalScreen), findsNothing);
    expect(first.commands, isEmpty);
    expect(sessions.attempts, 0);
    expect(container.read(lastSessionProvider), bookmark);
  });

  testWidgets('Continue keeps the plain project on reconnect after a drop', (
    tester,
  ) async {
    const project = HostProject(name: 'api', directory: '/src/api');
    final saved = testHost().copyWith(
      projectDirectories: Value(encodeHostProjects([project])),
    );
    when(() => hosts.getById(saved.id)).thenAnswer((_) async => saved);
    final live = _Terminal(saved, 8, project: project);
    when(() => tmux.foregroundSessionNameOrThrow(live))
        .thenAnswer((_) async => null);
    container = makeContainer(savedHost: saved, initialSessions: [live]);
    container.read(lastSessionProvider.notifier).remember(saved, live);
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pumpAndSettle();
    expect(find.byType(TerminalScreen), findsOneWidget);
    live.lost = true;
    sessions.close(live.connectionId);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reconnect'));
    await tester.pumpAndSettle();
    expect(sessions.ordinaryConnects, 1);
    expect(sessions.reconnectProject, 'api');
  });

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

  testWidgets('two matching workspace channels require an explicit choice', (
    tester,
  ) async {
    rememberWindow();
    await tester.pump();
    container = makeContainer();
    second
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = _workspace;
    await pumpHome(tester);
    expect(find.text(_title), findsNothing);
    expect(find.text('Choose a connection'), findsOneWidget);
    expect(sessions.attempts, 0);
    expect(first.commands, isEmpty);
    expect(second.commands, isEmpty);
  });

  testWidgets('Cancel during the probe never cancels another host attempt', (
    tester,
  ) async {
    container.read(lastSessionProvider.notifier).remember(host, first);
    sessions.probe = Completer<void>();
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('resuming…'), findsOneWidget);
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

  void prepareRemoteChat(AcpRecentSessionRef selected, {String? latest}) {
    manager
      ..recents = [selected]
      ..remoteBridges = [
        MonkeyMuxAcpBridgeMetadata(
          id: selected.bridgeId,
          provider: 'Codex',
          providerId: selected.providerId,
          sessionId: latest ?? selected.acpSessionId,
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
  }

  testWidgets(
    'a permanent cold chat failure clears the target without launching a sibling',
    (tester) async {
      final selected = _chat();
      await container.read(acpRecentSessionsServiceProvider).record(selected);
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: selected.key);
      await tester.pump();
      prepareRemoteChat(selected, latest: 'fork');
      manager.reconnectSessionResult = AcpSessionLaunchFailed(
        selected.key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.unsupportedCapability,
          message: 'Cannot load this session',
        ),
      );
      container = makeContainer(cold: true);
      sessions.nextConnection = _Terminal(host, 19, cold: true);
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(manager.reconnects.single.acpSessionId, selected.acpSessionId);
      expect(sessions.disconnected, [19]);
      expect(sessions.forwardingReleases, 0);
      expect(find.text(_title), findsNothing);
      expect(find.text('That chat is no longer available.'), findsOneWidget);
    },
  );

  testWidgets(
    'cancelling during theme restoration parks real queued chat input',
    (tester) async {
      final selected = _chat();
      final recent = container.read(acpRecentSessionsServiceProvider);
      await recent.record(selected);
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: selected.key);
      await tester.pump();
      prepareRemoteChat(selected);
      final connector =
          FakeAcpBridgeConnector(
              metadataBuilder: (_) => manager.remoteBridges.single,
            )
            ..availableBridges.add(selected.bridgeId)
            ..isTransportConnectedByBridge[selected.bridgeId] = true;
      final realManager = AcpSessionManager(
        connector: connector,
        recentSessions: recent,
        isProUnlocked: () => true,
      );
      // Bridge stream cancellation also uses the real event loop.
      Future<void> settleBridge(bool Function() done) async {
        for (var i = 0; i < 16 && !done(); i++) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      var disposed = false;
      try {
        final theme = _DelayedTheme(settings);
        container = makeContainer(
          cold: true,
          theme: theme,
          chatManager: realManager,
        );
        final remote = _Terminal(host, 19, cold: true)
          ..terminalThemeLightId = 'delayed'
          ..terminalThemeDarkId = 'delayed';
        sessions.nextConnection = remote;
        await pumpHome(tester);
        await tester.tap(find.text(_title));
        for (var i = 0; i < 15 && !theme.restoring; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(theme.restoring, isTrue);
        expect(realManager.liveSessionLease(selected.key), isNotNull);
        final transport = connector.transportList.single;
        realManager.prompt(selected.key, const [
          AcpTextContent('queued'),
        ]).ignore();
        await tester.pump();
        expect(transport.params['session/prompt'], isNull);
        expect(
          realManager.state
              .byKeyValue(selected.key.value)!
              .timeline
              .queuedPrompts,
          hasLength(1),
        );
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await settleBridge(() => transport.closed);
        expect(sessions.token!.isCancelled, isTrue);
        expect(
          realManager.state.byKeyValue(selected.key.value)?.status,
          AcpConnectionStatus.detached,
        );
        expect(transport.closed, isTrue);
        theme.result.complete(null);
        await tester.pumpAndSettle();
        expect(transport.params['session/prompt'], isNull);
        expect(connector.started, isEmpty);
        expect(container.read(lastSessionProvider)?.chat, selected.key);
        expect(sessions.forwardingReleases, 0);
        expect(remote.clipboardAccessSuspended, isTrue);
        expect(sessions.disconnected, [19]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump();
        unawaited(realManager.dispose().then((_) => disposed = true));
        await settleBridge(() => disposed);
      }
      expect(
        disposed,
        isTrue,
        reason: 'The session manager must finish disposal',
      );
    },
  );

  for (final loss in [
    'during theme',
    'cancel during theme',
    'same key reattached',
    'still loading',
    'before first frame',
    'on first frame',
    'after mount',
  ]) {
    testWidgets('Continue chat handoff ($loss)', (tester) async {
      final reachesChat = loss == 'after mount' || loss == 'on first frame';
      final selected = _chat();
      await container.read(acpRecentSessionsServiceProvider).record(selected);
      container
          .read(lastSessionProvider.notifier)
          .remember(host, first, chat: selected.key);
      await tester.pump();
      prepareRemoteChat(selected, latest: 'fork');
      final theme = _DelayedTheme(settings);
      container = makeContainer(cold: true, theme: theme);
      final remote = _Terminal(host, 19, cold: true)
        ..terminalThemeLightId = 'delayed'
        ..terminalThemeDarkId = 'delayed';
      sessions.nextConnection = remote;
      await pumpHome(tester);
      final bookmark = container.read(lastSessionProvider)!;
      final saved = await settings.getString(SettingKeys.lastSession);
      expect(saved, isNotNull);
      await tester.tap(find.text(_title));
      for (var i = 0; i < 12 && !theme.restoring; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(theme.restoring, isTrue);
      expect(manager.reconnects.single.acpSessionId, selected.acpSessionId);
      expect(manager.reconnectUserInitiated, [true]);
      expect(sessions.forwardingReleases, 0);
      expect(remote.clipboardAccessSuspended, isTrue);
      expect(find.byType(AgentChatScreen), findsNothing);

      void failChat() {
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              fakeAcpSession(
                key: selected.key,
                status: AcpConnectionStatus.failed,
                error: const AcpSessionError(
                  kind: AcpSessionErrorKind.transport,
                  message: 'Connection interrupted',
                  retryable: true,
                ),
              ),
              fakeAcpSession(
                key: fakeAcpKey(
                  providerId: selected.providerId,
                  bridgeId: selected.bridgeId,
                  acpSessionId: 'fork',
                ),
              ),
            ],
          ),
        );
      }

      expect(manager.resumeDecisions, isEmpty);
      if (loss == 'cancel during theme') {
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(manager.resumeDecisions, [false]);
        expect(sessions.forwardingReleases, 0);
        expect(remote.clipboardAccessSuspended, isTrue);
      }
      if (loss == 'during theme') failChat();
      if (loss == 'still loading') {
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              fakeAcpSession(
                key: selected.key,
                status: AcpConnectionStatus.initializing,
              ),
            ],
          ),
        );
      }
      if (loss == 'same key reattached') {
        failChat();
        manager.emit(
          AcpSessionManagerState(sessions: [fakeAcpSession(key: selected.key)]),
        );
      }
      theme.result.complete(null);
      await tester.idle();
      if (loss == 'before first frame') failChat();
      if (loss == 'on first frame') {
        // Run before any reconnect callback registered by the chat's initState.
        tester.binding.addPostFrameCallback((_) {
          final view = tester.widget<AgentChatScreen>(
            find.byType(AgentChatScreen),
          );
          expect(view.connectOnMount, isFalse);
          failChat();
        });
      }
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (!reachesChat) {
          expect(find.byType(AgentChatScreen), findsNothing);
          expect(find.byType(MonkeyTerminalView), findsNothing);
        }
      }
      expect(manager.reconnects, hasLength(1));
      expect(sessions.ordinaryConnects, 0);
      expect(manager.resumeDecisions, [reachesChat]);
      expect(manager.starts, isEmpty);
      expect(manager.sentPrompts, isEmpty);
      expect(sessions.attempts, 1);
      expect(remote.commands, [null]);
      expect(remote.loginFallbacks, [false]);
      if (!reachesChat) {
        expect(sessions.disconnected, [19]);
        expect(sessions.forwardingReleases, 0);
        expect(remote.clipboardAccessSuspended, isTrue);
        expect(manager.selected, isEmpty);
        expect(container.read(lastSessionProvider), bookmark);
        expect(await settings.getString(SettingKeys.lastSession), saved);
        expect(find.text(_title), findsOneWidget);
        return;
      }

      final view = tester.widget<AgentChatScreen>(find.byType(AgentChatScreen));
      expect(view.bridgeId, selected.bridgeId);
      expect(view.acpSessionId, selected.acpSessionId);
      expect(sessions.disconnected, isEmpty);
      expect(sessions.forwardingReleases, 1);
      expect(remote.clipboardAccessSuspended, isFalse);
      expect(manager.selected, [selected.key.value]);
      if (loss == 'after mount') failChat();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(manager.reconnects, hasLength(1));
      await tester.tap(find.text('Reconnect').hitTestable().first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(sessions.ordinaryConnects, 1);
      expect(manager.reconnects, hasLength(2));
      expect(manager.reconnects.last.acpSessionId, selected.acpSessionId);
      container.read(routerProvider).pop();
      await tester.pumpAndSettle();
    });
  }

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
        prepareRemoteChat(selected);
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

  for (final cancel in [false, true]) {
    testWidgets('reused clipboard waits for exact handoff (cancel=$cancel)', (
      tester,
    ) async {
      await settings.setBool(SettingKeys.sharedClipboard, value: true);
      await settings.setBool(SettingKeys.sharedClipboardLocalRead, value: true);
      first
        ..clipboardSharingEnabled = true
        ..localClipboardReadEnabled = true;
      final selection = Completer<String?>();
      when(() => tmux.foregroundSessionNameOrThrow(first))
          .thenAnswer((_) => selection.future);
      container.read(lastSessionProvider.notifier).remember(host, first);
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 150));
      }
      verify(() => tmux.foregroundSessionNameOrThrow(first)).called(1);
      expect(first.clipboardSharingEnabled, isFalse);
      expect(first.localClipboardReadEnabled, isFalse);
      // An app-wide settings refresh cannot lift the hold. Honor a new opt-out
      // when handing off, even if the old screen had allowed both operations.
      first
        ..clipboardSharingEnabled = true
        ..localClipboardReadEnabled = true;
      await container
          .read(sharedClipboardLocalReadNotifierProvider.notifier)
          .setEnabled(enabled: false);
      expect(first.kittyClipboard.canRead(), isFalse);
      expect(first.kittyClipboard.canWrite(), isFalse);
      if (cancel) await tester.tap(find.text('Cancel'));
      selection.complete(null);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(first.clipboardSharingEnabled, !cancel);
      expect(first.localClipboardReadEnabled, isFalse);
      expect(first.commands, isEmpty);
      expect(sessions.attempts, 0);
      if (!cancel) container.read(routerProvider).pop();
      await tester.pumpAndSettle();
    });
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
    when(() => tmux.freshWindows(first, _workspace))
        .thenAnswer((_) => tmux.listWindows(first, _workspace));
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

  void stubColdAttach(
    MockMonkeyMuxService mux,
    _Installer installer,
    _Terminal remote,
  ) {
    const installation = MonkeyMuxInstallation(
      executablePath: '/helper/monkeymux',
      platform: 'linux-amd64',
      version: '0.1.151',
    );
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
    when(() => mux.clearCache(remote.connectionId)).thenAnswer((_) async {});
  }

  void stubMux(
    MockMonkeyMuxService mux,
    _Terminal remote,
    List<TmuxWindow> windows, {
    bool replaced = false,
  }) {
    when(() => mux.windowServerId(remote, _workspace)).thenAnswer(
      (_) =>
          !replaced || remote.commands.isEmpty ? 'daemon' : 'different-daemon',
    );
    when(() => mux.refreshWindows(remote, _workspace))
        .thenAnswer((_) async => windows);
    when(() => mux.listWindows(remote, _workspace))
        .thenAnswer((_) async => windows);
    when(() => mux.hasForegroundClientOrThrow(remote, _workspace))
        .thenAnswer((_) async => true);
    when(() => mux.detectedVersion(remote, _workspace))
        .thenAnswer((_) async => null);
    when(() => mux.hasLiveControlChannel(remote, _workspace)).thenReturn(false);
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
    when(() => mux.supportsWindowRestart(remote, _workspace)).thenReturn(false);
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
  }

  for (final scenario in [
    'present',
    'cold start',
    'removed during reconnect',
    'removed',
    'window reused',
    'provider changed',
    'fork on another device',
  ]) {
    testWidgets(
      'Continue keeps shared terminal A active while restoring local chat B ($scenario)',
      (tester) async {
        final selected = _chat();
        final mux = MockMonkeyMuxService();
        container = makeContainer(mux: mux);
        manager
          ..recents = [selected]
          ..emit(
            AcpSessionManagerState(
              sessions: [fakeAcpSession(key: selected.key)],
            ),
          );
        await container.read(acpRecentSessionsServiceProvider).record(selected);
        const terminalA = TmuxWindow(
          index: 0,
          id: '@1',
          name: 'A',
          isActive: true,
        );
        TmuxWindow chatB({
          String? bridge,
          String? provider,
          String? sessionId,
        }) => TmuxWindow(
          index: 1,
          id: '@2',
          name: 'B',
          isActive: false,
          nativeAcpBridgeId: bridge ?? selected.bridgeId,
          nativeAcpProviderId: provider ?? selected.providerId,
          nativeAcpSessionId: sessionId ?? selected.acpSessionId,
        );
        first
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = _workspace
          ..activeMuxWindowSessionName = _workspace
          ..activeMuxWindowId = terminalA.id
          ..activeNativeAcpSessionKey = selected.key;
        final fork = scenario == 'fork on another device';
        final displayed = [terminalA, chatB(sessionId: fork ? 'fork' : null)];
        var confirmed = displayed;
        stubMux(mux, first, displayed);
        when(() => mux.confirmedWindowSnapshot(first, _workspace))
            .thenAnswer((_) => (windows: confirmed, version: 1));
        await pumpHome(tester);
        final router = container.read(routerProvider);
        unawaited(router.push<void>('/terminal/1?connectionId=4'));
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(
          tester
              .widget<AgentChatScreen>(find.byType(AgentChatScreen))
              .connectOnMount,
          isTrue,
          reason: 'An ordinary open still owns its initial reconnect.',
        );
        expect(first.activeMuxWindowId, '@1');
        final saved = container.read(lastSessionProvider);
        expect(saved?.chat, selected.key);
        expect(saved?.window?.id, '@2');
        expect(saved?.window?.server, isNotNull);
        expect(
          (await settings.getJson(SettingKeys.lastSession))?['window'],
          '@2',
        );
        router.pop();
        await tester.pumpAndSettle();

        // The displayed projection can still include B after the server has
        // removed it or reassigned its stable id.
        confirmed = switch (scenario) {
          'removed' => [terminalA],
          'window reused' => [terminalA, chatB(bridge: '2' * 32)],
          'provider changed' => [
            terminalA,
            chatB(provider: AcpBuiltinProviderIds.copilotCli),
          ],
          _ => displayed,
        };
        final cold =
            scenario == 'cold start' || scenario == 'removed during reconnect';
        final remote = cold ? _Terminal(host, 19, cold: true) : first;
        if (cold) {
          await tester.pumpWidget(const SizedBox.shrink());
          manager.emit(AcpSessionManagerState());
          prepareRemoteChat(selected);
          final installer = _Installer();
          stubColdAttach(mux, installer, remote);
          stubMux(mux, remote, displayed);
          when(() => mux.confirmedWindowSnapshot(remote, _workspace))
              .thenAnswer((_) {
                final gone =
                    scenario == 'removed during reconnect' &&
                    manager.reconnects.isNotEmpty;
                return (
                  windows: gone ? [terminalA] : displayed,
                  version: gone ? 2 : 1,
                );
              });
          container = makeContainer(cold: true, mux: mux, installer: installer);
          sessions.nextConnection = remote;
          await pumpHome(tester);
          expect(container.read(lastSessionProvider)?.window?.id, '@2');
        }
        if (fork) {
          sessions.close(second.connectionId);
          auth.current = AuthState.locked;
          manager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(key: selected.key).copyWith(
                  attached: false,
                  status: AcpConnectionStatus.detached,
                  detachReason: AcpDetachReason.authLock,
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text(_title), findsNothing);
          prepareRemoteChat(selected, latest: 'fork');
          auth.current = AuthState.unlocked;
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(_title));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        verifyNever(
          () => mux.selectWindow(
            remote,
            _workspace,
            any(),
            windowId: any(named: 'windowId'),
            suppressReplay: any(named: 'suppressReplay'),
            clientImageSignatures: any(named: 'clientImageSignatures'),
          ),
        );
        expect(first.activeMuxWindowId, '@1');
        expect(sessions.attempts, cold ? 1 : 0);
        if (cold || fork) {
          expect(manager.reconnectConnectionIds, [remote.connectionId]);
          expect(manager.reconnects.single.bridgeId, selected.bridgeId);
          expect(manager.reconnects.single.acpSessionId, selected.acpSessionId);
          expect(manager.reconnectUserInitiated, [true]);
          expect(manager.reconnectSelectOnSuccess, [false]);
        }
        if (scenario == 'present' || scenario == 'cold start' || fork) {
          expect(
            manager.windowBindings,
            contains((selected.key, remote.connectionId)),
          );
          final chat = tester.widget<AgentChatScreen>(
            find.byType(AgentChatScreen),
          );
          expect(chat.bridgeId, selected.bridgeId);
          expect(chat.acpSessionId, selected.acpSessionId);
          expect(container.read(lastSessionProvider)?.window?.id, '@2');
          expect(remote.activeMuxWindowId, '@1');
          Navigator.of(tester.element(find.byType(AgentChatScreen))).pop();
          await tester.pumpAndSettle();
        } else {
          expect(find.byType(TerminalScreen), findsNothing);
          expect(sessions.disconnected, cold ? [19] : isEmpty);
          expect(sessions.forwardingReleases, 0);
          expect(container.read(lastSessionProvider), isNull);
          expect(find.text(_title), findsNothing);
        }
      },
    );
  }

  testWidgets(
    'a close on another connection or daemon cannot retire the bookmark',
    (tester) async {
      rememberWindow();
      await pumpTile(tester);
      final target = container.read(lastSessionProvider)!;
      void close(int? source, String? daemon) {
        changes.add(
          MonkeyMuxSessionWindowState(
            hostId: host.id,
            connectionId: source,
            serverId: daemon,
            sessionName: _workspace,
            closedWindowIds: const {'@2'},
          ),
        );
      }

      close(second.connectionId, 'daemon');
      close(first.connectionId, 'previous-daemon');
      close(first.connectionId, null);
      close(null, 'daemon');
      await tester.pumpAndSettle();
      expect(container.read(lastSessionProvider), target);
      expect(find.text(_title), findsOneWidget);
      close(first.connectionId, 'daemon');
      await tester.pumpAndSettle();
      expect(container.read(lastSessionProvider), isNull);
      expect(await settings.getString(SettingKeys.lastSession), isNull);
    },
  );

  testWidgets('a terminal switched during theme restore is not revealed', (
    tester,
  ) async {
    rememberWindow();
    await tester.pump();
    final mux = MockMonkeyMuxService();
    final installer = _Installer();
    final theme = _DelayedTheme(settings);
    container = makeContainer(
      cold: true,
      mux: mux,
      installer: installer,
      theme: theme,
    );
    final remote = _Terminal(host, 19, cold: true)
      ..terminalThemeLightId = 'delayed'
      ..terminalThemeDarkId = 'delayed';
    sessions.nextConnection = remote;
    stubColdAttach(mux, installer, remote);
    const target = TmuxWindow(index: 1, id: '@2', name: '', isActive: true);
    const other = TmuxWindow(index: 2, id: '@3', name: '', isActive: false);
    stubMux(mux, remote, [target, other]);
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    for (var i = 0; i < 12 && !theme.restoring; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(theme.restoring, isTrue);
    when(() => mux.refreshWindows(remote, _workspace)).thenAnswer(
      (_) async => [
        target.copyWith(isActive: false),
        other.copyWith(isActive: true),
      ],
    );
    theme.result.complete(null);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(MonkeyTerminalView), findsNothing);
    }
    expect(sessions.disconnected, [19]);
    expect(sessions.forwardingReleases, 0);
    expect(remote.clipboardAccessSuspended, isTrue);
    expect(container.read(lastSessionProvider)?.window?.id, '@2');
    expect(find.text(_title), findsOneWidget);
  });

  testWidgets('closing the window during theme restore aborts the handoff', (
    tester,
  ) async {
    rememberWindow();
    await tester.pump();
    final mux = MockMonkeyMuxService();
    final installer = _Installer();
    final theme = _DelayedTheme(settings);
    container = makeContainer(
      cold: true,
      mux: mux,
      installer: installer,
      theme: theme,
    );
    final remote = _Terminal(host, 19, cold: true)
      ..terminalThemeLightId = 'delayed'
      ..terminalThemeDarkId = 'delayed';
    sessions.nextConnection = remote;
    stubColdAttach(mux, installer, remote);
    stubMux(mux, remote, const [
      TmuxWindow(index: 1, id: '@2', name: '', isActive: true),
    ]);
    await pumpHome(tester);
    await tester.tap(find.text(_title));
    for (var i = 0; i < 12 && !theme.restoring; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(theme.restoring, isTrue);
    verify(() => mux.refreshWindows(remote, _workspace)).called(2);
    changes.add(
      MonkeyMuxSessionWindowState(
        hostId: host.id,
        sessionName: _workspace,
        connectionId: remote.connectionId,
        serverId: 'daemon',
        liveWindowIds: const {'@3'},
      ),
    );
    await tester.pump();
    expect(container.read(lastSessionProvider), isNull);
    theme.result.complete(null);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(MonkeyTerminalView), findsNothing);
    }
    expect(sessions.disconnected, [19]);
    expect(sessions.forwardingReleases, 0);
    expect(remote.clipboardAccessSuspended, isTrue);
    expect(find.byType(TerminalScreen), findsNothing);
  });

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
        stubColdAttach(mux, installer, remote);
        const windows = [
          TmuxWindow(index: 1, id: '@2', name: '', isActive: true),
        ];
        stubMux(mux, remote, windows, replaced: replaced);
        await pumpHome(tester);
        await tester.tap(find.text(_title));
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(sessions.probeTargets, [null]);
        expect(remote.commands.single, contains('--existing'));
        expect(remote.loginFallbacks, [false]);
        verifyNever(() => mux.recoveryOffer(remote, any(), _workspace));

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
    'a narrow Continue row names this device’s chat and accepts Return',
    (tester) async {
      final mux = MockMonkeyMuxService();
      container = makeContainer(mux: mux);
      final other = _chat(bridge: '2' * 32);
      final selected = _chat();
      final recents = container.read(acpRecentSessionsServiceProvider);
      await recents.record(selected);
      await recents.record(other);
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            fakeAcpSession(key: selected.key),
            fakeAcpSession(key: other.key),
          ],
        ),
      );
      first
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = _workspace
        ..activeMuxWindowSessionName = _workspace
        ..activeMuxWindowId = '@10'
        ..activeMuxWindowIndex = 0
        ..activeNativeAcpSessionKey = selected.key;
      when(() => mux.windowServerId(first, _workspace)).thenReturn('daemon');
      when(() => mux.confirmedWindowSnapshot(first, _workspace)).thenReturn((
        version: 1,
        windows: [
          const TmuxWindow(
            index: 0,
            id: '@10',
            name: 'private terminal',
            isActive: true,
          ),
          for (final (index, chat) in [(3, selected), (7, other)])
            TmuxWindow(
              index: index,
              id: '@$index',
              name: 'private title',
              isActive: false,
              nativeAcpBridgeId: chat.bridgeId,
              nativeAcpProviderId: chat.providerId,
              nativeAcpSessionId: chat.acpSessionId,
            ),
        ],
      ));
      final last = container.read(lastSessionProvider.notifier)
        ..remember(host, first, chat: selected.key, serverId: 'daemon');
      final opened = <ContinueTarget>[];
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(
                  textScaler: TextScaler.linear(1.6),
                  padding: EdgeInsets.only(right: 32),
                ),
                child: SizedBox(
                  width: 320,
                  child: SafeArea(
                    child: ContinueSessionTile(onOpen: opened.add),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Codex chat'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      final badge = tester.widget<MuxWindowNumber>(
        find.byType(MuxWindowNumber),
      );
      expect(badge.index, 3);
      expect(
        contrastRatio(badge.foreground, badge.background),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        tester.getSize(find.byType(ContinueSessionTile)).height,
        greaterThanOrEqualTo(muxWindowRowMinHeight),
      );
      expect(
        tester.widget<Text>(find.text('Alpha')).style?.fontFamily,
        'Inter',
      );
      expect(find.text('0'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      expect(
        find.bySemanticsLabel(
          RegExp('Alpha, Codex chat, Window 3, Last viewed on this device'),
        ),
        findsOneWidget,
      );
      expect(tester.getRect(find.text('Alpha')).right, lessThanOrEqualTo(288));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final semantics = tester
          .getSemantics(
            find.bySemanticsLabel(RegExp('Alpha, Codex chat, Window 3')),
          )
          .getSemanticsData();
      expect(semantics.flagsCollection.isFocused, Tristate.isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(opened.single.chat, selected.key);
      last.remember(host, first, chat: other.key, serverId: 'daemon');
      await tester.pumpAndSettle();
      expect(find.text('7'), findsOneWidget);
      expect(find.text('3'), findsNothing);
      when(() => mux.confirmedWindowSnapshot(first, _workspace)).thenReturn((
        version: 2,
        windows: [
          TmuxWindow(
            index: 5,
            id: '@7',
            name: 'private title',
            isActive: false,
            nativeAcpBridgeId: other.bridgeId,
            nativeAcpProviderId: other.providerId,
          ),
        ],
      ));
      changes.add(
        MonkeyMuxSessionWindowState(
          hostId: host.id,
          sessionName: _workspace,
          connectionId: first.connectionId,
          serverId: 'daemon',
          liveWindowIds: const {'@7'},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('7'), findsNothing);
      expect(find.text('5'), findsOneWidget);
      auth.current = AuthState.locked;
      await tester.pumpAndSettle();
      expect(find.text('Alpha'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('Window 5')), findsNothing);
    },
  );

  testWidgets(
    'an ambiguous transport offers Connections without opening a sibling',
    (tester) async {
      rememberWindow();
      await pumpHome(tester);
      first.lost = true;
      sessions.close(first.connectionId);
      await tester.pumpAndSettle();
      expect(find.text(_title), findsNothing);
      await tester.tap(find.text('Choose a connection'));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (widget) => widget is PanelHeader && widget.title == 'connections',
        ),
        findsOneWidget,
      );
      expect(find.byType(TerminalScreen), findsNothing);
      expect(second.commands, isEmpty);
      expect(sessions.attempts, 0);
    },
  );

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

  testWidgets(
    'cold start adopts a single unattached auto-restored connection in one tap',
    (tester) async {
      rememberWindow();
      await tester.pump();
      final mux = MockMonkeyMuxService();
      final installer = _Installer();
      final restored = _Terminal(host, 21, cold: true, isAutoRestored: true);
      stubColdAttach(mux, installer, restored);
      stubMux(mux, restored, const [
        TmuxWindow(index: 1, id: '@2', name: '', isActive: true),
      ]);
      container = makeContainer(
        cold: true,
        mux: mux,
        installer: installer,
        initialSessions: [restored],
      );
      await pumpHome(tester);
      expect(find.text(_title), findsOneWidget);
      expect(find.text('Choose a connection'), findsNothing);

      await tester.tap(find.text(_title));
      await tester.pumpAndSettle();

      expect(sessions.attempts, 0);
      expect(sessions.ordinaryConnects, 0);
      expect(find.byType(TerminalScreen), findsOneWidget);
      expect(restored.commands, isNotEmpty);
      expect(restored.clipboardAccessSuspended, isFalse);
    },
  );

  testWidgets(
    'Continue assigns a secondary project to a legacy host-only restore',
    (tester) async {
      const project = HostProject(name: _workspace, directory: '/src/api');
      final saved = testHost(
        tmuxSessionName: 'main',
        remoteMuxBackend: 'monkey_mux',
      ).copyWith(projectDirectories: Value(encodeHostProjects([project])));
      when(() => hosts.getById(saved.id)).thenAnswer((_) async => saved);
      final original =
          _Terminal(
              saved,
              8,
              project: project,
              projectBackend: saved.projectBackend,
            )
            ..remoteMuxBackend = saved.projectBackend
            ..remoteMuxSessionName = project.name
            ..activeMuxWindowSessionName = project.name
            ..activeMuxWindowId = '@2';
      container
          .read(lastSessionProvider.notifier)
          .remember(saved, original, serverId: 'daemon');
      await tester.pump();
      final mux = MockMonkeyMuxService();
      final installer = _Installer();
      final restored = _Terminal(saved, 21, cold: true, isAutoRestored: true);
      stubColdAttach(mux, installer, restored);
      stubMux(mux, restored, const [
        TmuxWindow(index: 1, id: '@2', name: '', isActive: true),
      ]);
      container = makeContainer(
        savedHost: saved,
        mux: mux,
        installer: installer,
        initialSessions: [restored],
      );
      await pumpHome(tester);
      final identities = <String?>[];
      sessions.addLifecycleListener((event) {
        if (event is ActiveSessionConnectedEvent) {
          identities.add(event.projectIdentity);
        }
      });
      await tester.tap(find.text(_title));
      await tester.pumpAndSettle();
      expect(find.byType(TerminalScreen), findsOneWidget);
      expect(sessions.attempts, 0);
      expect(sessions.ordinaryConnects, 0);
      expect(restored.remoteMuxSessionName, project.name);
      expect(restored.project, project);
      expect(restored.projectBackend, saved.projectBackend);
      expect(identities, [
        projectRestoreIdentity(project, saved.projectBackend),
      ]);
      expect(restored.clipboardAccessSuspended, isFalse);
    },
  );

  testWidgets(
    'cold start does not adopt an unattached non-auto-restored connection',
    (tester) async {
      rememberWindow();
      await tester.pump();
      final unrelated = _Terminal(host, 22, cold: true);
      container = makeContainer(cold: true, initialSessions: [unrelated]);
      await pumpHome(tester);

      expect(find.text(_title), findsNothing);
      expect(find.text('Choose a connection'), findsOneWidget);
    },
  );

  testWidgets(
    'cancelling Continue after terminal allocation disconnects the adopted session',
    (tester) async {
      rememberWindow();
      await tester.pump();
      final mux = MockMonkeyMuxService();
      final installer = _Installer();
      final theme = _DelayedTheme(settings);
      final restored = _Terminal(host, 23, cold: true, isAutoRestored: true)
        ..terminalThemeLightId = 'delayed'
        ..terminalThemeDarkId = 'delayed';
      stubColdAttach(mux, installer, restored);
      const target = TmuxWindow(index: 1, id: '@2', name: '', isActive: true);
      const other = TmuxWindow(index: 2, id: '@3', name: '', isActive: false);
      stubMux(mux, restored, [target, other]);
      container = makeContainer(
        cold: true,
        mux: mux,
        installer: installer,
        theme: theme,
        initialSessions: [restored],
      );
      await pumpHome(tester);
      await tester.tap(find.text(_title));
      for (var i = 0; i < 12 && !theme.restoring; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(theme.restoring, isTrue);
      // Window switches away while theme restore is in flight, causing handoff
      // to abort after _openShell allocated terminal state on the adopted session.
      when(() => mux.refreshWindows(restored, _workspace)).thenAnswer(
        (_) async => [
          target.copyWith(isActive: false),
          other.copyWith(isActive: true),
        ],
      );
      theme.result.complete(null);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(MonkeyTerminalView), findsNothing);
      }
      expect(sessions.disconnected, [23]);
      expect(find.text(_title), findsOneWidget);
    },
  );
}
