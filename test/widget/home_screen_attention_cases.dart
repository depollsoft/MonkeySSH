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
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_label.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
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
      createdAt: DateTime(2026, 1, 1, 0, connectionId),
      config: session.config,
      remoteMuxBackend: RemoteMuxBackend.monkeyMux,
      remoteMuxSessionName: session.remoteMuxSessionName,
    );
  }

  @override
  Future<void> disconnect(int connectionId) async {
    state = {...state}..remove(connectionId);
  }

  @override
  List<ActiveConnection> getActiveConnections() => [
    for (final session in sessions) ?getActiveConnection(session.connectionId),
  ];
}

SshSession _session(
  int connectionId,
  int hostId, {
  String workspace = _workspace,
  String username = 'dev',
}) =>
    SshSession(
        connectionId: connectionId,
        hostId: hostId,
        client: MockSshClient(),
        config: SshConnectionConfig(
          hostname: 'host$hostId.example.com',
          port: 22,
          username: username,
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
    late MockTmuxService tmux;
    late FakeAcpSessionManager manager;
    late List<String> opened;
    late GoRouter router;
    late Map<int, List<TmuxWindow>> windows;
    var hostBPending = 0;
    var listCalls = 0;
    // The host poller uses the first SSH connection. Its newest attachment
    // carries the live window list, including the bridge with pending work.
    late List<SshSession> sessions;

    setUp(() {
      sessions = [
        _session(7, 1),
        _session(8, 2),
        _session(9, 2, workspace: 'side'),
      ];
      db = AppDatabase.forTesting(NativeDatabase.memory());
      monkeyMux = MockMonkeyMuxService();
      tmux = MockTmuxService();
      manager = FakeAcpSessionManager();
      opened = [];
      hostBPending = 0;
      listCalls = 0;
      windows = {
        7: const [_shell],
        8: const [_shell],
        9: [_shell, _nativeWindow('bridge-b', 'builtin:claude-code')],
      };
      Widget record(GoRouterState state) {
        opened.add(state.uri.toString());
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

    Future<void> pumpHome(WidgetTester tester) async {
      for (final session in sessions) {
        final workspace = session.remoteMuxSessionName ?? _workspace;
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
      // Tall enough that every connection row is built.
      tester.view
        ..physicalSize = const Size(1200, 6000)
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
            activeSessionsProvider.overrideWith(() => _Sessions(sessions)),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([_host(1, 'Alpha'), _host(2, 'Beta')]),
            ),
            tmuxServiceProvider.overrideWithValue(tmux),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
            acpSessionManagerProvider.overrideWithValue(manager),
            connectionBridgeListerProvider.overrideWithValue((session) async {
              listCalls++;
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

    testWidgets('separate workspaces on one host each keep their windows', (
      tester,
    ) async {
      await pumpHome(tester);
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Beta'), findsNWidgets(2));
      expect(find.byKey(const ValueKey('tmux-badge-7')), findsOneWidget);
      expect(find.byKey(const ValueKey('tmux-badge-8')), findsOneWidget);
      expect(find.text('$_workspace · 1 window'), findsNWidgets(2));
      expect(find.byKey(const ValueKey('tmux-badge-9')), findsOneWidget);
      expect(find.text('side · 2 windows'), findsOneWidget);
      await tester.tap(find.text('Beta').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(opened.single, '/terminal/2?connectionId=8');
    });

    testWidgets(
      'editing a saved host keeps the old account’s workspace visible',
      (tester) async {
        sessions[2] = _session(9, 2, username: 'another-account');
        await pumpHome(tester);
        expect(find.byKey(const ValueKey('tmux-badge-8')), findsOneWidget);
        expect(find.byKey(const ValueKey('tmux-badge-9')), findsOneWidget);
        expect(find.text('$_workspace · 1 window'), findsNWidgets(2));
        expect(find.text('$_workspace · 2 windows'), findsOneWidget);
      },
    );

    testWidgets('unconfirmed MonkeyMux attachments keep their own lists', (
      tester,
    ) async {
      for (final session in sessions) {
        session.remoteMuxSessionName = null;
      }
      await pumpHome(tester);
      for (final id in [7, 8, 9]) {
        expect(find.byKey(ValueKey('tmux-badge-$id')), findsOneWidget);
      }
    });

    testWidgets(
      'one tap disconnects only that connection and moves its window list to the remaining one',
      (tester) async {
        sessions[2].remoteMuxSessionName = _workspace;
        await pumpHome(tester);
        const older = ValueKey('tmux-badge-8');
        const newer = ValueKey('tmux-badge-9');
        expect(find.byKey(older), findsNothing);
        expect(find.byKey(newer), findsOneWidget);
        final semantics = tester.ensureSemantics();
        when(() => tmux.clearCache(9)).thenAnswer((_) async {});
        when(() => monkeyMux.clearCache(9)).thenAnswer((_) async {});
        final header = find.byKey(const ValueKey('connection-header-9'));
        final close = find.descendant(
          of: header,
          matching: findTooltip('Disconnect'),
        );
        expect(
          find.descendant(of: header, matching: find.byIcon(Icons.more_horiz)),
          findsNothing,
        );
        expect(
          find.descendant(of: header, matching: find.byIcon(Icons.close)),
          findsOneWidget,
        );
        expect(tester.getSize(close).shortestSide, greaterThanOrEqualTo(48));
        expect(
          find.bySemanticsLabel('Disconnect Beta, connection 9'),
          findsOneWidget,
        );
        semantics.dispose();
        await tester.tap(close);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        verify(() => tmux.clearCache(9)).called(1);
        verify(() => monkeyMux.clearCache(9)).called(1);
        expect(opened, isEmpty);
        expect(
          find.byKey(const ValueKey('connection-header-7')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('connection-header-8')),
          findsOneWidget,
        );
        expect(header, findsNothing);
        expect(find.byKey(newer), findsNothing);
        expect(find.byKey(older), findsOneWidget);
        expect(find.text('Beta'), findsOneWidget);
        expect(find.text('$_workspace · 1 window'), findsNWidgets(2));
        expect(tester.takeException(), isNull);
      },
    );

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
        expect(find.text('request'), findsOneWidget);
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

    for (final tab in ['Hosts', 'Connections']) {
      testWidgets(
        '$tab opens a request in its owning MonkeyMux workspace and window',
        (tester) async {
          await pumpHome(tester);
          if (tab == 'Hosts') {
            await tester.tap(find.text('Hosts'));
            await tester.pump();
          }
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
          expect(find.text('permission'), findsWidgets);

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
    }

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
        final row = find.byKey(ValueKey('waiting-on-you-${waiting.key.value}'));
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

    testWidgets(
      'Connections and the switcher align pinned, running, and wrapped window rows',
      (tester) async {
        final chat = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'bridge-a'),
          title: 'Build',
          promptStatus: AcpPromptStatus.streaming,
        );
        manager.emit(AcpSessionManagerState(sessions: [chat]));
        final rows = [
          const TmuxWindow(
            index: 0,
            id: '@0',
            name: 'shell',
            isActive: true,
            isPinned: true,
          ),
          _nativeWindow('bridge-a', 'builtin:copilot-cli'),
          const TmuxWindow(
            index: 2,
            id: '@2',
            isActive: false,
            name: 'A longer window name that needs a second line on a phone',
          ),
        ];
        windows[7] = rows;
        await pumpHome(tester);
        await tester.tap(find.text('$_workspace · 3 windows'));
        await tester.pump();
        Finder home(int index) => find.byKey(
          ValueKey(
            index == 1
                ? 'connection-native-acp-window-${chat.key.value}'
                : 'connection-window-row-${rows[index].stableKey}',
          ),
        );
        // Same available width, excluding the host's grouping line.
        final width = tester.getSize(home(0)).width;
        List<Rect> metrics(Finder row) {
          final bounds = tester.getRect(row);
          return [
            bounds.shift(-bounds.topLeft),
            for (final component in [
              MuxWindowNumber,
              MuxWindowLabel,
              IconButton,
            ])
              tester
                  .getRect(
                    find.descendant(of: row, matching: find.byType(component)),
                  )
                  .shift(-bounds.topLeft),
          ];
        }

        final actual = [for (var i = 0; i < rows.length; i++) metrics(home(i))];
        expect(
          find.descendant(
            of: home(1),
            matching: find.byType(MuxWindowProgressIndicator),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: home(1), matching: find.text('running')),
          findsOneWidget,
        );
        final nextTop = tester.getTopLeft(home(2));
        final title = tester.getRect(find.text('Build'));
        manager.emit(
          AcpSessionManagerState(
            sessions: [chat.copyWith(promptStatus: AcpPromptStatus.idle)],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.descendant(
            of: home(1),
            matching: find.byType(MuxWindowProgressIndicator),
          ),
          findsNothing,
        );
        expect(tester.getTopLeft(home(2)), nextTop);
        expect(tester.getRect(find.text('Build')), title);
        expect(metrics(home(1)), actual[1]);
        expect(actual[1].first.height, 52);
        expect(
          tester.getSize(find.text(rows.last.listTitle)).height,
          greaterThan(tester.getSize(find.text('Build')).height),
        );
        expect(
          find.byKey(const ValueKey('mux-pinned-partition-divider')),
          findsOneWidget,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: Column(
                    children: [
                      for (final row in rows)
                        MuxWindowRow(
                          inBar: true,
                          presentation: MuxWindowPresentation.window(
                            row,
                            session: row.index == 1 ? chat : null,
                            isActive: row.isActive,
                          ),
                          onTap: () {},
                          onClose: () {},
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < rows.length; i++) {
          final switcher = metrics(find.byType(MuxWindowRow).at(i));
          expect(
            actual[i],
            switcher,
            reason: 'Window $i must align in both lists',
          );
        }
      },
    );

    testWidgets(
      'only the duplicate window titles show their distinct folders',
      (tester) async {
        final sessions = [
          for (final dir in ['mobile', 'server', 'docs'])
            fakeAcpSession(
              key: fakeAcpKey(
                bridgeId: 'bridge-$dir',
                acpSessionId: 'session-$dir',
              ),
              title: dir == 'docs' ? 'Release notes' : 'Review changes',
              cwd: 'C:\\work\\$dir',
            ),
        ];
        manager.emit(AcpSessionManagerState(sessions: sessions));
        windows[7] = [
          for (final (i, session) in sessions.indexed)
            TmuxWindow(
              index: i,
              name: 'agent',
              isActive: i == 1,
              nativeAcpBridgeId: session.key.bridgeId,
              nativeAcpProviderId: session.key.providerId,
            ),
        ];
        await pumpHome(tester);
        await tester.tap(find.text('$_workspace · 3 windows'));
        await tester.pump();
        expect(find.text('Review changes'), findsNWidgets(2));
        expect(find.text('mobile'), findsOneWidget);
        expect(find.text('server'), findsOneWidget);
        expect(find.text('Release notes'), findsOneWidget);
        expect(find.text('docs'), findsNothing);
        expect(find.textContaining(r'C:\work'), findsNothing);
        expect(findTooltip(r'Copilot CLI · C:\work\docs'), findsOneWidget);
      },
    );

    testWidgets(
      'the parent stays visible through a long window list and yields to the next connection',
      (tester) async {
        windows[7] = [
          for (var i = 0; i < 18; i++)
            TmuxWindow(
              index: i,
              id: '@win-$i',
              name: 'Task $i',
              isActive: i == 1,
              flags: i == 9 ? '#' : null,
              idleSeconds: 300 - i,
            ),
        ];
        await pumpHome(tester);
        tester.view.physicalSize = const Size(1170, 2202);
        await tester.pump();
        await tester.tap(find.text('$_workspace · 18 windows'));
        await tester.pump();
        final host = find.text('Alpha');
        final headerY = tester.getTopLeft(host).dy;
        final start = tester.getTopLeft(find.text('Task 0')).dy;
        expect(
          tester.getTopLeft(find.text('Task 1')).dy - start,
          closeTo(52, 1),
          reason: 'Short windows should use the standard row height.',
        );
        expect(tester.getTopLeft(find.text('Task 9')).dy, greaterThan(start));
        final list = find.byKey(const PageStorageKey('home-connections'));
        final scroll =
            tester
                .state<ScrollableState>(
                  find
                      .descendant(of: list, matching: find.byType(Scrollable))
                      .first,
                )
                .position
              ..jumpTo(480);
        await tester.pump();
        expect(host.hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(host).dy, closeTo(headerY, 1));
        expect(find.text('Task 0').hitTestable(), findsNothing);
        expect(find.text('Task 9').hitTestable(), findsOneWidget);
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pump();
        expect(find.text('Beta').hitTestable(), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'keyboard traversal keeps focused windows below the pinned owner',
      (tester) async {
        windows[7] = [
          for (var i = 0; i < 15; i++)
            TmuxWindow(index: i, name: 'Task $i', isActive: i == 0),
        ];
        await pumpHome(tester);
        tester.view.physicalSize = const Size(1170, 2100);
        await tester.pump();
        await tester.tap(find.text('$_workspace · 15 windows'));
        await tester.pump();
        Focus.of(tester.element(find.text('Task 0'))).requestFocus();
        await tester.pump();
        Future<void> move(LogicalKeyboardKey key, int target) async {
          await tester.sendKeyEvent(key);
          await tester.pumpAndSettle();
          final row = find.text('Task $target');
          expect(
            Focus.of(tester.element(row)).hasFocus,
            isTrue,
            reason: 'Task $target',
          );
          expect(row.hitTestable(), findsOneWidget);
          expect(
            tester.getTopLeft(row).dy,
            greaterThanOrEqualTo(
              tester
                  .getBottomLeft(
                    find.byKey(const ValueKey('connection-header-7')),
                  )
                  .dy,
            ),
          );
        }

        for (var i = 1; i <= 10; i++) {
          await move(LogicalKeyboardKey.arrowDown, i);
        }
        for (var i = 9; i >= 0; i--) {
          await move(LogicalKeyboardKey.arrowUp, i);
        }
      },
    );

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
      'Connections marks only the local fork when identical titles share a bridge',
      (tester) async {
        final local = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'bridge-a', acpSessionId: 'local'),
          title: 'Review changes',
          cwd: '/work/mobile/api',
        );
        final sibling = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'bridge-a', acpSessionId: 'sibling'),
          title: 'Review changes',
          cwd: '/work/server/api',
        );
        sessions.first.activeNativeAcpSessionKey = local.key;
        manager.emit(AcpSessionManagerState(sessions: [local, sibling]));
        windows[7] = [_shell, _nativeWindow('bridge-a', local.key.providerId)];
        await pumpHome(tester);
        await tester.tap(find.text('$_workspace · 3 windows'));
        await tester.pump();
        Finder rowFor(AcpSessionState chat) => find.byKey(
          ValueKey('connection-native-acp-window-${chat.key.value}'),
        );
        final terminal = find.byKey(
          ValueKey('connection-window-row-${_shell.stableKey}'),
        );
        void expectSelected(Finder selected) {
          for (final row in [rowFor(local), rowFor(sibling), terminal]) {
            final here = row.evaluate().single == selected.evaluate().single;
            expect(tester.widget<ListTile>(row).selected, here);
            expect(
              find.descendant(
                of: row,
                matching: find.byIcon(Icons.check_rounded),
              ),
              here ? findsOneWidget : findsNothing,
            );
          }
        }

        expect(find.text('Review changes'), findsNWidgets(2));
        expect(find.text('mobile/api'), findsOneWidget);
        expect(find.text('server/api'), findsOneWidget);
        expect(
          findTooltip('Close window “Review changes · mobile/api”'),
          findsOneWidget,
        );
        expect(
          findTooltip('Close window “Review changes · server/api”'),
          findsOneWidget,
        );
        expectSelected(rowFor(local));
        final container = ProviderScope.containerOf(
          tester.element(rowFor(local)),
        );
        container
            .read(activeSessionsProvider.notifier)
            .updateSessionNativeAcpFocus(7, key: sibling.key);
        await tester.pumpAndSettle();
        expectSelected(rowFor(sibling));
        container
            .read(activeSessionsProvider.notifier)
            .updateSessionNativeAcpFocus(7, key: null);
        await tester.pumpAndSettle();
        expectSelected(terminal);
      },
    );

    testWidgets('choosing a terminal on Home clears the saved chat', (
      tester,
    ) async {
      final session = sessions.first;
      session
        ..activeNativeAcpSessionKey = fakeAcpKey(hostId: session.hostId)
        ..setTerminalParsingPaused(paused: true);
      addTearDown(() => session.activeNativeAcpSessionKey = null);
      windows[7] = [_shell, _nativeWindow('bridge-a', 'builtin:copilot-cli')];
      when(() => monkeyMux.selectWindow(session, _workspace, 0))
          .thenAnswer((_) async {
            expect(session.terminalParsingPaused, isFalse);
          });
      await pumpHome(tester);
      await tester.tap(find.text('$_workspace · 2 windows').first);
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey('connection-window-row-${_shell.stableKey}')),
      );
      await tester.pump();
      expect(session.activeNativeAcpSessionKey, isNull);
      verify(() => monkeyMux.selectWindow(session, _workspace, 0)).called(1);
    });

    testWidgets('a native window without a local session opens by bridge', (
      tester,
    ) async {
      final chat = _nativeWindow('bridge-a', 'builtin:copilot-cli');
      windows[7] = [_shell, chat];
      await pumpHome(tester);
      await tester.tap(find.text('$_workspace · 2 windows').first);
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey('connection-window-row-${chat.stableKey}')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final location = Uri.parse(opened.single);
      expect(location.queryParameters['b'], chat.nativeAcpBridgeId);
      expect(location.queryParameters['connectionId'], '7');
      verifyNever(
        () => monkeyMux.selectWindow(
          sessions.first,
          _workspace,
          chat.index,
          windowId: chat.id,
        ),
      );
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
        // A tracked chat with no server window must not pin the representative
        // connection when it opens.
        windows[9] = const [_shell];
        final unboundChat = fakeAcpSession(
          key: fakeAcpKey(
            hostId: 2,
            providerId: 'builtin:claude-code',
            bridgeId: 'bridge-b',
          ),
        );
        manager.emit(AcpSessionManagerState(sessions: [unboundChat]));
        await pumpHome(tester);

        await tester.tap(find.text('side · 2 windows'));
        await tester.pump();
        await tester.tap(
          find
              .byKey(
                ValueKey(
                  'connection-native-acp-window-${unboundChat.key.value}',
                ),
              )
              .first,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final location = Uri.parse(opened.single);
        expect(location.path, '/terminal/2');
        expect(location.queryParameters, {
          'p': unboundChat.key.providerId,
          'b': 'bridge-b',
          's': unboundChat.key.acpSessionId,
        });
      },
    );
  });
}
