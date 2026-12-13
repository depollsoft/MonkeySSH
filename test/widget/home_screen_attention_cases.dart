// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/models/acp_request_focus.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/widgets/connections_waiting_section.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';

const _workspace = 'mmux';

class _Sessions extends ActiveSessionsNotifier {
  _Sessions(this.sessions);

  final List<SshSession> sessions;

  @override
  Map<int, SshConnectionState> build() => {
    for (final session in sessions)
      session.connectionId: SshConnectionState.connected,
  };

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;

  @override
  List<int> getConnectionsForHost(int hostId) => [
    for (final session in sessions)
      if (session.hostId == hostId) session.connectionId,
  ];

  @override
  SshSession? getSession(int connectionId) => sessions
      .where((session) => session.connectionId == connectionId)
      .firstOrNull;

  @override
  ActiveConnection? getActiveConnection(int connectionId) {
    if (!state.containsKey(connectionId)) return null;
    final session = getSession(connectionId);
    if (session == null) return null;
    return ActiveConnection(
      connectionId: connectionId,
      hostId: session.hostId,
      state: SshConnectionState.connected,
      createdAt: DateTime(2026),
      config: session.config,
      remoteMuxBackend: RemoteMuxBackend.monkeyMux,
      remoteMuxSessionName: session.remoteMuxSessionName,
    );
  }

  @override
  List<ActiveConnection> getActiveConnections() => [
    for (final session in sessions) getActiveConnection(session.connectionId)!,
  ];
}

SshSession _session(
  int connectionId,
  int hostId, {
  String workspace = _workspace,
}) =>
    SshSession(
        connectionId: connectionId,
        hostId: hostId,
        client: MockSshClient(),
        config: SshConnectionConfig(
          hostname: 'host$hostId.example.com',
          port: 22,
          username: 'dev',
        ),
      )
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = workspace;

const _shell = TmuxWindow(index: 0, name: 'shell', isActive: true);

TmuxWindow _nativeWindow(String bridgeId, String providerId) => TmuxWindow(
  index: 1,
  name: 'agent',
  isActive: false,
  nativeAcpBridgeId: bridgeId,
  nativeAcpProviderId: providerId,
);

Host _host(int id, String label) => Host(
  id: id,
  label: label,
  hostname: '$label.example.com',
  port: 22,
  username: 'dev',
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoForwardPorts: false,
  autoConnectRequiresConfirmation: false,
  tmuxSessionName: _workspace,
  remoteMuxBackend: RemoteMuxBackend.monkeyMux.storageValue,
  sortOrder: id,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
);

MonkeyMuxAcpBridgeMetadata _bridge({required int pending}) =>
    MonkeyMuxAcpBridgeMetadata(
      id: 'bridge-b',
      providerId: 'builtin:claude-code',
      sessionId: 'remote-session',
      cwd: '/home/dev/api',
      provider: 'Claude Code',
      commandHash: 'hash',
      state: MonkeyMuxAcpProviderState.running,
      clientCount: 0,
      pendingRequestCount: pending,
      inFlightTurnCount: 0,
      lastActivity: DateTime.now(),
      startedAt: DateTime(2026),
      nextSequence: 1,
    );

/// Registers tests from home_screen_attention_test.dart.
void registerWidgetHomeScreenAttentionTests() {
  group('home_screen_attention', () {
    late AppDatabase db;
    late MockMonkeyMuxService monkeyMux;
    late FakeAcpSessionManager manager;
    late List<String> opened;
    late List<Object?> extras;
    late GoRouter router;
    late Map<int, List<TmuxWindow>> windows;
    var hostBPending = 0;
    var listCalls = 0;
    // Host 2 has two MonkeyMux workspaces; its waiting bridge lives in the
    // second, which is not the connection the poller happens to use.
    final sessions = [
      _session(7, 1),
      _session(8, 2),
      _session(9, 2, workspace: 'side'),
    ];

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      monkeyMux = MockMonkeyMuxService();
      manager = FakeAcpSessionManager();
      opened = [];
      extras = [];
      hostBPending = 0;
      listCalls = 0;
      windows = {
        7: const [_shell],
        8: const [_shell],
        9: [_shell, _nativeWindow('bridge-b', 'builtin:claude-code')],
      };
      for (final session in sessions) {
        final workspace = session.remoteMuxSessionName!;
        when(() => monkeyMux.watchWindowStatusChanges(session, workspace))
            .thenAnswer((_) => const Stream.empty());
        when(
          () => monkeyMux.watchWindowChanges(
            session,
            workspace,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) {
          final controller = StreamController<TmuxWindowChangeEvent>(
            onCancel: () async {},
          );
          addTearDown(controller.close);
          return controller.stream;
        });
        when(
          () => monkeyMux.listWindows(
            session,
            workspace,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => windows[session.connectionId]!);
        when(
          () => monkeyMux.killWindow(
            session,
            workspace,
            any(),
            windowId: any(named: 'windowId'),
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async {});
      }
      Widget record(GoRouterState state) {
        opened.add(state.uri.toString());
        extras.add(state.extra);
        return const Scaffold(body: Text('opened'));
      }

      router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          // Like the app's terminal route: not opaque, so Home keeps its
          // tickers underneath it.
          GoRoute(
            path: '/terminal/:hostId',
            pageBuilder: (context, state) => CustomTransitionPage<void>(
              opaque: false,
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
              transitionsBuilder: (context, animation, secondary, child) =>
                  child,
              child: record(state),
            ),
          ),
          GoRoute(
            path: '/agents/chat',
            builder: (context, state) => record(state),
          ),
        ],
      );
    });

    tearDown(() async {
      router.dispose();
      await manager.dispose();
      await db.close();
    });

    Future<void> pumpHome(
      WidgetTester tester, {
      List<SshSession>? connections,
      ConnectionBridgeLister? listBridges,
      // By default every connection row is built.
      Size size = const Size(1200, 6000),
    }) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            agentLaunchPresetMapProvider.overrideWith(
              (ref) => Stream.value(const <String, AgentLaunchPreset>{}),
            ),
            transferIntentServiceProvider.overrideWith(
              (ref) => NoopTransferIntentService(),
            ),
            homeScreenShortcutServiceProvider.overrideWith(
              (ref) => NoopHomeScreenShortcutService(),
            ),
            pinnedHomeScreenShortcutHostIdsProvider.overrideWith(
              (ref) => Stream<Set<int>>.value(const <int>{}),
            ),
            activeSessionsProvider.overrideWith(
              () => _Sessions(connections ?? sessions),
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([_host(1, 'Alpha'), _host(2, 'Beta')]),
            ),
            tmuxServiceProvider.overrideWithValue(MockTmuxService()),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
            acpSessionManagerProvider.overrideWithValue(manager),
            connectionBridgeListerProvider.overrideWithValue((session) async {
              listCalls++;
              if (listBridges != null) return listBridges(session);
              return session.hostId == 2
                  ? [_bridge(pending: hostBPending)]
                  : [];
            }),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets(
      'a request on another host reaches the top within one poll and opens '
      'the workspace that hosts it',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await pumpHome(tester);
        expect(find.text('waiting on you'), findsNothing);
        expect(find.text('Alpha'), findsOneWidget);

        hostBPending = 1;
        await tester.pump(connectionAttentionPollInterval);
        await tester.pump();

        expect(find.text('waiting on you'), findsOneWidget);
        expect(find.text('Needs review'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('waiting on you')).dy,
          lessThan(tester.getTopLeft(find.text('Alpha')).dy),
          reason: 'The section sits above every connection.',
        );
        expect(
          find.bySemanticsLabel(RegExp('1 window needs attention')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('waiting-on-you-chevron')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/2');
        expect(location.queryParameters, {
          'connectionId': '9',
          'tmuxSession': 'side',
          'tmuxWindow': '1',
          'p': 'builtin:claude-code',
          'b': 'bridge-b',
          's': 'remote-session',
        });
        semantics.dispose();
      },
    );

    testWidgets(
      'a tracked permission request opens inside its owning MonkeyMux workspace and window',
      (tester) async {
        await pumpHome(tester);
        final waiting = fakeAcpSession(
          key: fakeAcpKey(
            hostId: 2,
            providerId: 'builtin:claude-code',
            bridgeId: 'bridge-b',
          ),
          title: 'Ship the fix',
          pendingPermissions: [
            AcpPendingPermission(
              requestKey: 'r1',
              sessionId: 'session-1',
              toolCallId: 't1',
              options: const [],
              requestedAt: DateTime.now(),
            ),
          ],
        );
        manager.emit(AcpSessionManagerState(sessions: [waiting]));
        await tester.pump();
        await tester.pump();

        expect(find.text('Ship the fix'), findsWidgets);
        expect(find.text('Needs review'), findsWidgets);

        await tester.tap(find.text('Ship the fix').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/2');
        expect(location.queryParameters, {
          'connectionId': '9',
          'tmuxSession': 'side',
          'tmuxWindow': '1',
          'p': waiting.key.providerId,
          'b': 'bridge-b',
          's': 'session-1',
        });
      },
    );

    AcpSessionState decisions(List<String> keys) => fakeAcpSession(
      key: fakeAcpKey(
        hostId: 2,
        providerId: 'builtin:claude-code',
        bridgeId: 'bridge-b',
      ),
      title: 'Fix build',
      pendingPermissions: [
        for (final key in keys)
          AcpPendingPermission(
            requestKey: key,
            sessionId: 'session-1',
            toolCallId: 'tool-$key',
            title: 'Private command',
            toolKind: switch (key) {
              'r-a' => AcpToolKind.read,
              'r-b' => AcpToolKind.execute,
              'r-c' => const AcpToolKind('private-extension'),
              _ => null,
            },
            options: const [],
            requestedAt: key == 'r-new' ? DateTime(2027) : DateTime(2026),
          ),
      ],
    );

    testWidgets(
      'conversations share the preview and surviving decisions keep their cards',
      (tester) async {
        final waiting = decisions(['r-a', 'r-b', 'r-c', 'r-d']);
        final question = fakeAcpSession(
          title: 'Choose a release',
          pendingPermissions: [
            AcpPendingPermission(
              requestKey: 'choice',
              sessionId: 'session-1',
              toolCallId: 'choose',
              isInteraction: true,
              options: const [],
              requestedAt: DateTime(2026),
              title: 'Private question',
            ),
          ],
        );
        void show(AcpSessionState review) =>
            manager.emit(AcpSessionManagerState(sessions: [review, question]));
        show(waiting);
        await pumpHome(tester);
        expect(find.byType(WaitingOnYouRow), findsNWidgets(2));
        expect(find.text('Fix build'), findsOneWidget);
        expect(find.text('Choose a release'), findsOneWidget);
        expect(find.text('Needs review · 4 requests'), findsOneWidget);
        expect(find.text('Question'), findsOneWidget);
        expect(find.text('Read file'), findsNothing);
        await tester.tap(find.text('Fix build'));
        await tester.pump();
        expect(find.text('Fix build'), findsOneWidget);
        expect(find.text('Read file'), findsOneWidget);
        expect(find.text('Run command'), findsOneWidget);
        expect(find.text('Tool approval'), findsNWidgets(2));
        expect(find.textContaining('Private'), findsNothing);
        expect(find.textContaining('private-extension'), findsNothing);
        Finder request(int number) =>
            find.bySemanticsLabel(RegExp('^Open request $number, '));
        final semantics = tester.ensureSemantics();
        for (var i = 1; i <= 4; i++) {
          expect(request(i), findsOneWidget);
          expect(tester.getSize(request(i)).height, greaterThanOrEqualTo(56));
        }
        await tester.tap(find.text('Fix build'));
        await tester.pump();
        expect(request(1), findsNothing);
        await tester.tap(find.text('Fix build'));
        await tester.pump();
        show(decisions(['r-d', 'r-a', 'r-c']));
        await tester.pump();
        await tester.pump();
        expect(request(2), findsNothing);
        expect(find.text('Needs review · 3 requests'), findsOneWidget);
        show(decisions(['r-new', 'r-c', 'r-d', 'r-a']));
        await tester.pump();
        await tester.pump();
        expect(request(5), findsOneWidget);
        expect(
          tester.getTopLeft(request(5)).dy,
          greaterThan(tester.getTopLeft(request(4)).dy),
        );
        for (final number in [1, 3, 4]) {
          await tester.tap(request(number));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            extras.last,
            AcpRequestFocus.permission(waiting.pendingPermissions[number - 1]),
          );
          expect(opened.last, isNot(contains('r-')));
          expect(Uri.parse(opened.last).queryParameters['connectionId'], '9');
          router.pop();
          await tester.pump();
          await tester.pump();
        }
        await tester.tap(find.text('Choose a release'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          extras.last,
          AcpRequestFocus.permission(question.pendingPermissions.single),
        );
        expect(Uri.parse(opened.last).path, '/terminal/1');
        router.pop();
        await tester.pump();
        manager.emit(AcpSessionManagerState());
        await tester.pump();
        await tester.pump();
        expect(find.text('waiting on you'), findsNothing);
        semantics.dispose();
      },
    );

    testWidgets(
      'identical forks keep distinct decision labels when the first closes',
      (tester) async {
        final a = decisions(['a', 'b']);
        final b = decisions(['c', 'd']).copyWith(
          key: fakeAcpKey(
            hostId: 2,
            providerId: a.key.providerId,
            bridgeId: a.key.bridgeId,
            acpSessionId: 'sibling',
          ),
        );
        manager.emit(AcpSessionManagerState(sessions: [a, b]));
        await pumpHome(tester);
        for (var n = 1; n <= 2; n++) {
          await tester.tap(find.text('Fix build · $n'));
          await tester.pump();
        }
        final semantics = tester.ensureSemantics();
        Finder firstFor(int n) => find.bySemanticsLabel(
          RegExp('Open request 1, Tool approval. Fix build · $n,'),
        );
        expect(firstFor(1), findsOneWidget);
        expect(firstFor(2), findsOneWidget);
        manager.emit(AcpSessionManagerState(sessions: [b]));
        await tester.pump();
        await tester.pump();
        expect(firstFor(1), findsNothing);
        await tester.tap(firstFor(2));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(Uri.parse(opened.single).queryParameters['s'], 'sibling');
        expect(
          extras.single,
          AcpRequestFocus.permission(b.pendingPermissions.first),
        );
        semantics.dispose();
      },
    );

    testWidgets(
      'a late approval takes priority over three less urgent blocks',
      (tester) async {
        final pending = [
          for (var i = 0; i < 3; i++)
            fakeAcpSession(
              key: fakeAcpKey(bridgeId: 'auth-$i'),
              title: 'Sign in $i',
              status: AcpConnectionStatus.authenticationRequired,
            ),
        ];
        manager.emit(AcpSessionManagerState(sessions: pending));
        await pumpHome(tester);
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              ...pending,
              decisions(['r-a']),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('Fix build'), findsOneWidget);
        expect(find.byType(WaitingOnYouRow), findsNWidgets(3));
        expect(find.text('Show all 4 conversations'), findsOneWidget);
      },
    );

    testWidgets('keyboard focus survives gaining and losing a second request', (
      tester,
    ) async {
      void show(List<String> ids) =>
          manager.emit(AcpSessionManagerState(sessions: [decisions(ids)]));
      show(['r-a']);
      await pumpHome(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      final focus = FocusManager.instance.primaryFocus;
      show(['r-a', 'r-b']);
      await tester.pump();
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(focus));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('Run command'), findsOneWidget);
      show(['r-b']);
      await tester.pump();
      await tester.pump();
      final survivor = find.bySemanticsLabel(
        RegExp('Open request 2, Run command'),
      );
      expect(survivor, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(survivor, findsNothing);
      expect(opened, isEmpty);
      expect(FocusManager.instance.primaryFocus, same(focus));
    });

    testWidgets(
      'keyboard expands the summary and opens the first exact request',
      (tester) async {
        final waiting = decisions(['r-a', 'r-b']);
        manager.emit(AcpSessionManagerState(sessions: [waiting]));
        await pumpHome(tester);
        final summary = find.byType(WaitingOnYouRow);
        final semantics = tester.ensureSemantics();
        expect(
          tester.getSemantics(summary),
          isSemantics(isButton: true, isExpanded: false, hasTapAction: true),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(
          tester.getSemantics(summary),
          isSemantics(isButton: true, isExpanded: true, hasTapAction: true),
        );
        expect(opened, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          extras.single,
          AcpRequestFocus.permission(waiting.pendingPermissions.first),
        );
        semantics.dispose();
      },
    );

    testWidgets('a replacement during workspace lookup cancels the tap', (
      tester,
    ) async {
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            decisions(['a', 'b']),
          ],
        ),
      );
      await pumpHome(tester);
      final gate = Completer<List<TmuxWindow>>();
      when(() => monkeyMux.listWindows(sessions.last, 'side'))
          .thenAnswer((_) => gate.future);
      await tester.tap(find.text('Fix build'));
      await tester.pump();
      await tester.tap(find.text('Tool approval').last);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('waiting-on-you-opening')),
        findsOneWidget,
      );
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            decisions(['a', 'c']),
          ],
        ),
      );
      await tester.pump();
      gate.complete(windows[9]!);
      await tester.pump();
      await tester.pump();
      expect(opened, isEmpty);
      expect(
        find.byKey(const ValueKey('waiting-on-you-opening')),
        findsNothing,
      );
      expect(find.byType(WaitingOnYouRow), findsOneWidget);
      expect(find.text('Tool approval'), findsNWidgets(2));
    });

    testWidgets(
      'disconnected requests have no action, count or private details',
      (tester) async {
        final offline = decisions(['a']).copyWith(key: fakeAcpKey(hostId: 3));
        manager.emit(AcpSessionManagerState(sessions: [offline]));
        await pumpHome(tester);
        expect(find.text('Host 3 · disconnected'), findsOneWidget);
        expect(find.text('Fix build'), findsNothing);
        expect(find.byType(WaitingOnYouRow), findsNothing);
        expect(
          find.byKey(const ValueKey('waiting-on-you-count')),
          findsNothing,
        );
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              offline,
              decisions(['b']),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.byType(WaitingOnYouRow), findsOneWidget);
        expect(find.text('Host 3 · disconnected'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('waiting-on-you-count')),
            matching: find.text('1'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'the last disconnected host still shows a non-actionable notice',
      (tester) async {
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              decisions(
                ['a'],
              ).copyWith(status: AcpConnectionStatus.detached, attached: false),
            ],
          ),
        );
        await pumpHome(tester, connections: const []);
        expect(find.text('Beta · disconnected'), findsOneWidget);
        expect(find.text('no active sessions'), findsOneWidget);
        expect(find.byType(WaitingOnYouRow), findsNothing);
        expect(listCalls, 0);
      },
    );

    testWidgets(
      'inbox follows a late mux attachment and returns to the plain shell',
      (tester) async {
        final target = sessions.last;
        final changes = StreamController<TmuxWindowChangeEvent>.broadcast();
        addTearDown(changes.close);
        addTearDown(() {
          target
            ..debugHandlePrivateOsc('7501', const ['state=idle'])
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'side';
        });
        when(() => monkeyMux.watchWindowStatusChanges(target, 'late'))
            .thenAnswer((_) => changes.stream);
        await pumpHome(tester);
        target.remoteMuxSessionName = 'late';
        await tester.pump();
        await tester.pump();
        changes.add(
          const TmuxWindowListEvent([
            TmuxWindow(
              index: 0,
              id: '@3',
              name: 'agent',
              isActive: true,
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.blocked,
              ),
            ),
          ]),
        );
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump();
        expect(find.byType(WaitingOnYouRow), findsOneWidget);
        target
          ..remoteMuxBackend = null
          ..remoteMuxSessionName = null;
        await tester.pump();
        await tester.pump();
        expect(find.byType(WaitingOnYouRow), findsNothing);
        target.debugHandlePrivateOsc('7501', const [
          'state=blocked:kind=question',
        ]);
        await tester.pump();
        await tester.pump();
        await tester.tap(find.byType(WaitingOnYouRow));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(opened.single, '/terminal/2?connectionId=9');
        expect(
          extras.single,
          const TerminalNotificationPayload(hostId: 2, connectionId: 9),
        );
      },
    );

    testWidgets(
      'blocked terminal windows follow events and keep their stable target',
      (tester) async {
        final changes = StreamController<TmuxWindowChangeEvent>.broadcast();
        addTearDown(changes.close);
        when(() => monkeyMux.watchWindowStatusChanges(sessions.last, 'side'))
            .thenAnswer((_) => changes.stream);
        const blocked = TmuxWindow(
          index: 3,
          id: '@42',
          name: 'private window',
          isActive: false,
          agentTool: AgentLaunchTool.codex,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            kind: TerminalProgramBlockedKind.question,
            message: 'private question',
          ),
        );
        await pumpHome(tester);
        final calls = listCalls;
        changes.add(
          const TmuxWindowListEvent([
            _shell,
            blocked,
            TmuxWindow(
              index: 4,
              id: '@49',
              name: 'alert',
              isActive: false,
              flags: '!',
            ),
            TmuxWindow(
              index: 5,
              name: 'native',
              isActive: false,
              nativeAcpBridgeId: 'bridge-b',
              nativeAcpProviderId: 'builtin:claude-code',
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.blocked,
              ),
            ),
          ]),
        );
        await tester.pump();
        await tester.pump();
        expect(find.byType(WaitingOnYouRow), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(WaitingOnYouRow),
            matching: find.textContaining('private'),
          ),
          findsNothing,
        );
        changes.add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(
              index: 3,
              id: '@42',
              name: 'private window',
              isActive: false,
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.working,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.byType(WaitingOnYouRow), findsNothing);
        changes.add(const TmuxWindowSnapshotEvent(blocked));
        await tester.pump();
        await tester.pump();
        expect(listCalls, calls);
        await tester.tap(find.byType(WaitingOnYouRow));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final uri = Uri.parse(opened.single);
        expect(uri.path, '/terminal/2');
        expect(uri.queryParameters, {
          'connectionId': '9',
          'tmuxSession': 'side',
          'tmuxWindow': '3',
          'tmuxWindowId': '@42',
        });
      },
    );

    testWidgets(
      'offscreen connection keeps a reindexed blocked window after a removal '
      'without a badge or a poll',
      (tester) async {
        final target = sessions.last;
        final changes = StreamController<TmuxWindowChangeEvent>.broadcast();
        addTearDown(changes.close);
        when(() => monkeyMux.watchWindowStatusChanges(target, 'side'))
            .thenAnswer((_) => changes.stream);

        // Keep the target beyond the list's cache extent even before the
        // inbox appears. Only the inbox can observe this workspace.
        final ahead = [for (var id = 10; id < 20; id++) _session(id, 1)];
        for (final session in ahead) {
          when(() => monkeyMux.watchWindowStatusChanges(session, _workspace))
              .thenAnswer((_) => const Stream.empty());
          when(() => monkeyMux.watchWindowChanges(session, _workspace))
              .thenAnswer((_) => const Stream.empty());
          when(() => monkeyMux.listWindows(session, _workspace))
              .thenAnswer((_) async => const [_shell]);
        }
        await pumpHome(
          tester,
          connections: [...ahead, target],
          size: const Size(1200, 1800),
        );
        final badge = find.byKey(
          const ValueKey('tmux-badge-9'),
          skipOffstage: false,
        );
        expect(badge, findsNothing);
        final polls = listCalls;
        const removed = TmuxWindow(
          index: 1,
          id: '@41',
          name: 'other',
          isActive: false,
        );
        const blocked = TmuxWindow(
          index: 2,
          id: '@42',
          name: 'agent',
          isActive: false,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            kind: TerminalProgramBlockedKind.permission,
          ),
        );
        const neighbor = TmuxWindow(
          index: 3,
          id: '@43',
          name: 'neighbor',
          isActive: false,
        );
        changes.add(
          const TmuxWindowListEvent([_shell, removed, blocked, neighbor]),
        );
        await tester.pump();
        await tester.pump();
        final row = find.byType(WaitingOnYouRow);
        expect(
          tester.widget<WaitingOnYouRow>(row).item.title,
          contains('window 2'),
        );

        // MonkeyMux broadcasts window_removed followed by window_list. The
        // old index now belongs to a different, unblocked window.
        changes
          ..add(const TmuxWindowReloadEvent())
          ..add(
            TmuxWindowListEvent([
              _shell,
              blocked.copyWith(index: 1),
              neighbor.copyWith(index: 2),
            ]),
          );
        // Let both events reach the widget before the next bridge poll.
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 100));
        expect(badge, findsNothing);
        expect(row, findsOneWidget);
        expect(
          tester.widget<WaitingOnYouRow>(row).item.title,
          contains('window 1'),
        );
        await tester.tap(row);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final uri = Uri.parse(opened.single);
        expect(uri.path, '/terminal/2');
        expect(uri.queryParameters, {
          'connectionId': '9',
          'tmuxSession': 'side',
          'tmuxWindow': '1',
          'tmuxWindowId': '@42',
        });
        expect(listCalls, polls);
        verify(() => monkeyMux.watchWindowStatusChanges(target, 'side'))
            .called(1);
        verifyNever(() => monkeyMux.watchWindowChanges(target, 'side'));
        verifyNever(() => monkeyMux.listWindows(target, 'side'));

        // The terminal covers Home. No badge or inbox listener sees this
        // second removal, and the next control channel sends a fresh list.
        await tester.pump(const Duration(milliseconds: 300));
        expect(changes.hasListener, isFalse);
        final current = TmuxWindowListEvent([
          blocked.copyWith(index: 0),
          neighbor.copyWith(index: 1, isActive: true),
        ]);
        changes
          ..add(const TmuxWindowReloadEvent())
          ..add(current);
        router.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(changes.hasListener, isTrue);
        expect(badge, findsNothing);
        expect(row, findsNothing, reason: 'Do not replay the old index.');
        changes.add(current);
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump();
        expect(
          tester.widget<WaitingOnYouRow>(row).item.title,
          contains('window 0'),
        );
        await tester.tap(row);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(opened, hasLength(2));
        expect(Uri.parse(opened.last).queryParameters, {
          'connectionId': '9',
          'tmuxSession': 'side',
          'tmuxWindow': '0',
          'tmuxWindowId': '@42',
        });
        verify(() => monkeyMux.watchWindowStatusChanges(target, 'side'))
            .called(1);
        verifyNever(() => monkeyMux.watchWindowChanges(target, 'side'));
        verifyNever(() => monkeyMux.listWindows(target, 'side'));
      },
    );

    testWidgets(
      'arrows reach a waiting session and Return opens its terminal window',
      (tester) async {
        await pumpHome(tester);
        final waiting = fakeAcpSession(
          key: fakeAcpKey(
            hostId: 2,
            providerId: 'builtin:claude-code',
            bridgeId: 'bridge-b',
          ),
          title: 'Ship the fix',
          pendingPermissions: [
            AcpPendingPermission(
              requestKey: 'r1',
              sessionId: 'session-1',
              toolCallId: 't1',
              options: const [],
              requestedAt: DateTime.now(),
            ),
          ],
        );
        manager.emit(AcpSessionManagerState(sessions: [waiting]));
        await tester.pump();
        await tester.pump();
        expect(find.text('waiting on you'), findsOneWidget);

        // The list holds focus on open, and the section is its first row.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        final row = find.byType(WaitingOnYouRow);
        final focused = FocusManager.instance.primaryFocus?.context;
        expect(
          focused != null &&
              find
                  .ancestor(
                    of: find.byElementPredicate(
                      (element) => identical(element, focused),
                    ),
                    matching: row,
                  )
                  .evaluate()
                  .isNotEmpty,
          isTrue,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/2');
        expect(location.queryParameters['connectionId'], '9');
        expect(location.queryParameters['tmuxSession'], 'side');
        expect(location.queryParameters['tmuxWindow'], '1');
      },
    );

    for (final inFlight in [false, true]) {
      testWidgets('a persistent bridge listener cannot keep a resolved request actionable '
          'on return (in flight: $inFlight)', (tester) async {
        final detached = decisions(['a'])
            .copyWith(status: AcpConnectionStatus.detached, attached: false);
        manager.emit(AcpSessionManagerState(sessions: [detached]));
        final stale = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
        final fresh = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
        var answered = false;
        await pumpHome(
          tester,
          connections: [sessions.last],
          listBridges: (_) async {
            if (answered) return fresh.future;
            if (listCalls > 1) return stale.future;
            return [_bridge(pending: 1)];
          },
        );
        final row = find.byType(WaitingOnYouRow);
        final previousTap = tester.widget<WaitingOnYouRow>(row).onOpen;
        final container = ProviderScope.containerOf(
          tester.element(row),
          listen: false,
        );
        // A second consumer of the same cache stays mounted behind the
        // non-opaque terminal route, as a Live Activity can.
        final shared = container.listen(
          connectionBridgeMetadataProvider,
          (_, _) {},
        );
        addTearDown(shared.close);
        expect(listCalls, 1);
        await tester.tap(row);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(opened, hasLength(1));
        if (inFlight) await tester.pump(connectionAttentionPollInterval);
        final before = inFlight ? 2 : 1;
        expect(listCalls, before);

        // Another device answers. The manager still holds its detached
        // copy, and the next scheduled poll is several seconds away.
        answered = true;
        router.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        previousTap();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(opened, hasLength(1), reason: 'The old tap must be rejected.');
        expect(row, findsNothing);
        expect(
          shared.read().bridge(2, 'bridge-b')?.pendingRequestCount,
          1,
          reason: 'Keep the shared cache until its replacement arrives.',
        );
        if (inFlight) {
          expect(listCalls, before, reason: 'Do not overlap reads.');
          stale.complete([_bridge(pending: 1)]);
          await tester.pump();
          await tester.pump();
          expect(row, findsNothing, reason: 'Ignore the pre-return result.');
        }
        expect(listCalls, before + 1);
        fresh.complete([_bridge(pending: 0)]);
        await tester.pump();
        await tester.pump();
        expect(shared.read().bridge(2, 'bridge-b')?.pendingRequestCount, 0);
        expect(row, findsNothing);
        expect(find.textContaining('unverified'), findsNothing);
        await tester.pump(const Duration(seconds: 1));
        expect(listCalls, before + 1, reason: 'Rebuilds must not re-poll.');
        await tester.pump(connectionAttentionPollInterval);
        expect(listCalls, before + 2, reason: 'Only one periodic timer.');
      });
    }

    testWidgets('polling stops while a terminal covers Connections', (
      tester,
    ) async {
      await pumpHome(tester);
      await tester.pump(connectionAttentionPollInterval);
      expect(listCalls, greaterThan(0));

      await tester.tap(find.text('Alpha'));
      // Home's cursor keeps blinking under a non-opaque route, so this cannot
      // settle; pump the push explicitly.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(opened.single, '/terminal/1?connectionId=7');
      final callsUnderTerminal = listCalls;
      await tester.pump(connectionAttentionPollInterval * 4);
      expect(listCalls, callsUnderTerminal);

      router.pop();
      await tester.pump();
      await tester.pump();
      expect(
        listCalls,
        greaterThan(callsUnderTerminal),
        reason: 'Back on Connections, it refreshes at once.',
      );
    });

    testWidgets('closing a bound native window asks first and closes the '
        'window instead of stopping the agent', (tester) async {
      windows[7] = [_shell, _nativeWindow('bridge-a', 'builtin:copilot-cli')];
      final bound = fakeAcpSession(key: fakeAcpKey(bridgeId: 'bridge-a'));
      manager.emit(AcpSessionManagerState(sessions: [bound]));
      await pumpHome(tester);

      await tester.tap(find.text('$_workspace · 2 windows').first);
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey('connection-native-acp-close-${bound.key.value}')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Close window?'), findsOneWidget);
      expect(manager.stopped, isEmpty);

      await tester.tap(find.text('Close window'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      verify(
        () => monkeyMux.killWindow(
          sessions.first,
          _workspace,
          1,
          windowId: any(named: 'windowId'),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).called(1);
      expect(manager.releasedMuxBridges, [(hostId: 1, bridgeId: 'bridge-a')]);
      expect(manager.stopped, isEmpty);
    });

    testWidgets(
      'tapping a native ACP window row in a connection card opens its terminal and MonkeyMux window',
      (tester) async {
        windows[7] = [
          _shell,
          const TmuxWindow(
            index: 1,
            id: '@7',
            name: 'agent',
            isActive: false,
            nativeAcpBridgeId: 'bridge-a',
            nativeAcpProviderId: 'builtin:copilot-cli',
          ),
        ];
        final bound = fakeAcpSession(key: fakeAcpKey(bridgeId: 'bridge-a'));
        manager.emit(AcpSessionManagerState(sessions: [bound]));
        await pumpHome(tester);

        await tester.tap(find.text('$_workspace · 2 windows').first);
        await tester.pump();
        await tester.tap(
          find.byKey(
            ValueKey('connection-native-acp-window-${bound.key.value}'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/1');
        expect(location.queryParameters, {
          'connectionId': '7',
          'tmuxSession': _workspace,
          'tmuxWindow': '1',
          'tmuxWindowId': '@7',
          'p': bound.key.providerId,
          'b': 'bridge-a',
          's': bound.key.acpSessionId,
        });
      },
    );

    testWidgets(
      'tapping an unbound native ACP row omits the card connection and workspace hints',
      (tester) async {
        // Host 2 has connection 8 (mmux, no native window) and connection 9
        // (side, owning bridge-b). Under connection 8's card, bridge-b is
        // unbound (serverWindow == null) and must not pin connection 8.
        final otherWorkspaceChat = fakeAcpSession(
          key: fakeAcpKey(
            hostId: 2,
            providerId: 'builtin:claude-code',
            bridgeId: 'bridge-b',
          ),
        );
        manager.emit(AcpSessionManagerState(sessions: [otherWorkspaceChat]));
        await pumpHome(tester);

        await tester.tap(find.text('$_workspace · 2 windows').first);
        await tester.pump();
        await tester.tap(
          find
              .byKey(
                ValueKey(
                  'connection-native-acp-window-${otherWorkspaceChat.key.value}',
                ),
              )
              .first,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/2');
        expect(location.queryParameters, {
          'p': otherWorkspaceChat.key.providerId,
          'b': 'bridge-b',
          's': otherWorkspaceChat.key.acpSessionId,
        });
      },
    );
  });
}
