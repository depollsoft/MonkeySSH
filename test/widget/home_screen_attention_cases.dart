// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:drift/native.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/notification_navigation.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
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
import 'package:monkeyssh/presentation/widgets/linked_artifact_icon.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_label.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import 'mux_window_row_cases.dart' show WatchedWindow, countRowBuilds;

const _workspace = 'mmux';

class _Sessions extends ActiveSessionsNotifier {
  _Sessions(this.sessions);

  final List<SshSession> sessions;

  @override
  Map<int, SshConnectionState> build() => {
    for (final session in sessions)
      session.connectionId: SshConnectionState.connected,
  };

  void drop(int connectionId) =>
      state = {...state, connectionId: SshConnectionState.reconnecting};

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
      state: state[connectionId]!,
      createdAt: DateTime(2026, 1, 1, 0, connectionId),
      config: session.config,
      remoteMuxBackend: session.remoteMuxBackend,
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

TmuxWindow _nativeWindow(String bridgeId, String providerId, {String? id}) =>
    TmuxWindow(
      index: 1,
      id: id,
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
  connectOnLaunch: false,
  requirePostQuantum: false,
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
class _SeeThroughPage extends Page<void> {
  const _SeeThroughPage(this.child);

  final Widget child;

  @override
  Route<void> createRoute(BuildContext context) => _SeeThroughRoute(this);
}

class _SeeThroughRoute extends PageRoute<void>
    with MaterialRouteTransitionMixin<void> {
  _SeeThroughRoute(_SeeThroughPage page) : super(settings: page);

  @override
  bool get opaque => false;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  Widget buildContent(BuildContext context) =>
      (settings as _SeeThroughPage).child;
}

void registerWidgetHomeScreenAttentionTests() {
  group('home_screen_attention', () {
    late AppDatabase db;
    late MockMonkeyMuxService monkeyMux;
    late MockTmuxService tmux;
    late FakeAcpSessionManager manager;
    late List<String> opened;
    late List<Object?> extras;
    late GoRouter router;
    late Map<int, List<TmuxWindow>> windows;
    late Map<int, StreamController<TmuxWindowChangeEvent>> windowEvents;
    var hostBPending = 0;
    var listCalls = 0;
    // The host poller uses the first SSH connection. Its newest attachment
    // carries the live window list, including the bridge with pending work.
    late List<SshSession> sessions;

    setUpAll(() => registerFallbackValue(MockSshSession()));

    setUp(() {
      sessions = [
        _session(7, 1),
        _session(8, 2),
        _session(9, 2, workspace: 'side'),
      ];
      db = AppDatabase.forTesting(NativeDatabase.memory());
      monkeyMux = MockMonkeyMuxService();
      when(() => monkeyMux.watchWindowStatusChanges(any(), any()))
          .thenAnswer((invocation) {
            final session = invocation.positionalArguments[0] as SshSession;
            final list = windows[session.connectionId];
            if (list == null) return const Stream.empty();
            return Stream<TmuxWindowChangeEvent>.multi((controller) {
              controller.add(TmuxWindowListEvent(list));
            });
          });
      tmux = MockTmuxService();
      manager = FakeAcpSessionManager();
      opened = [];
      extras = [];
      hostBPending = 0;
      listCalls = 0;
      windowEvents = {};
      windows = {
        7: const [_shell],
        8: const [_shell],
        9: [_shell, _nativeWindow('bridge-b', 'builtin:claude-code')],
      };
      Widget record(GoRouterState state) {
        opened.add(state.uri.toString());
        extras.add(state.extra);
        return const Scaffold(body: Text('opened'));
      }

      router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => HomeScreen(
              initialTab: HomeScreenTab.connections,
              navigationId: state.uri.queryParameters[homeNavigationQueryKey],
              waitingNavigation: state.extra as WaitingNavigation?,
            ),
          ),
          // Like the app's terminal route: not opaque, so Home keeps its
          // tickers underneath it.
          GoRoute(
            path: '/terminal/:hostId',
            pageBuilder: (context, state) => _SeeThroughPage(record(state)),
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
      ThemeData? theme,
      SystemVerticalBar? verticalBar,
      // By default every connection row is built.
      Size size = const Size(1200, 6000),
    }) async {
      for (final session in sessions) {
        final workspace =
            session.remoteMuxSessionName ?? session.project?.name ?? _workspace;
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
          windowEvents[session.connectionId] = controller;
          return controller.stream;
        });
        when(
          () => monkeyMux.listWindows(
            session,
            workspace,
            extraFlags: any(named: 'extraFlags'),
          ),
        ).thenAnswer((_) async => windows[session.connectionId]!);
        // A list that was scrolled away does not join an older request.
        when(
          () => monkeyMux.refreshWindows(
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
            tmuxServiceProvider.overrideWithValue(tmux),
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
          child: MaterialApp.router(
            routerConfig: router,
            theme: theme,
            builder: verticalBar == null
                ? null
                : (context, child) =>
                      SystemVerticalBarScope(bar: verticalBar, child: child!),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets(
      'one suggestion follows the shared workspace owner and keeps both headers',
      (tester) async {
        sessions.removeAt(0);
        sessions.last.remoteMuxSessionName = _workspace;
        windows[9] = const [_shell];
        await pumpHome(tester);
        await tester.pumpAndSettle();
        final hint = find.text('Set up agent chat');
        Finder under(int id) => find.descendant(
          of: find.byKey(ValueKey('tmux-badge-$id')),
          matching: hint,
        );
        expect(find.text('Beta'), findsNWidgets(2));
        expect(hint, findsOneWidget);
        expect(under(9), findsOneWidget);
        expect(under(8), findsNothing);
        when(() => tmux.clearCache(9)).thenAnswer((_) async {});
        when(() => monkeyMux.clearCache(9)).thenAnswer((_) async {});
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('connection-header-9')),
            matching: findTooltip('Disconnect'),
          ),
        );
        await tester.pumpAndSettle();
        expect(hint, findsOneWidget);
        expect(under(8), findsOneWidget);
      },
    );

    testWidgets('badges rest only while a page covers Home', (tester) async {
      await pumpHome(tester);
      final badge = find.byKey(
        const ValueKey('tmux-badge-9'),
        skipOffstage: false,
      );
      bool moves() => TickerMode.valuesOf(
        tester.element(find.text('side · 2 windows', skipOffstage: false)),
      ).enabled;
      expect(moves(), isTrue);

      final home = tester.element(badge);
      unawaited(
        showDialog<void>(context: home, builder: (_) => const AlertDialog()),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(moves(), isTrue);
      Navigator.of(home, rootNavigator: true).pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      await tester.tap(find.text('Beta').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(opened, isNotEmpty);
      expect(moves(), isFalse);
      Navigator.of(home).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(moves(), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('a badge asks for window titles only while it lists them', (
      tester,
    ) async {
      await pumpHome(tester);
      final summary = find.text('side · 2 windows');
      final viewers = ProviderScope.containerOf(tester.element(summary))
          .read(windowTitleViewersProvider);
      final listed = viewers.contains(9);
      await tester.tap(summary);
      await tester.pump();
      expect(viewers.contains(9), !listed);
      await tester.tap(summary);
      await tester.pump();
      expect(viewers.contains(9), listed);
    });

    testWidgets('a dropped connection leaves the shared workspaces alone', (
      tester,
    ) async {
      await pumpHome(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeScreen)),
        listen: false,
      );
      var changes = 0;
      container.listen(secondaryMuxAttachmentsProvider, (_, _) => changes++);
      (container.read(activeSessionsProvider.notifier) as _Sessions).drop(9);
      await tester.pump();
      expect(
        container.read(activeSessionsProvider)[9],
        SshConnectionState.reconnecting,
      );
      expect(changes, 0);
    });

    testWidgets('a new window title builds only its own row', (tester) async {
      var titles = 0;
      windows[7] = [
        _shell,
        for (var i = 1; i < 30; i++)
          WatchedWindow(
            TmuxWindow(
              index: i,
              id: '@${i + 1}',
              name: 'window $i',
              isActive: false,
              currentCommand: 'zsh',
              lastActivityEpochSeconds: 1700000000 + i,
            ),
            () => titles++,
          ),
      ];
      // One connection lists its windows without being asked.
      await pumpHome(tester, connections: [sessions.first]);
      expect(find.byType(MuxWindowRow), findsNWidgets(30));
      expect(titles, isPositive);
      titles = 0;

      final built = await countRowBuilds<ListTile>(() async {
        windowEvents[7]!.add(
          TmuxWindowSnapshotEvent(
            windows[7]![4].copyWith(paneTitle: 'compile'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
      });
      expect(built, 1);
      expect(find.text('compile'), findsOneWidget);
      expect(titles, 0, reason: 'other titles are not worked out again');
    });

    testWidgets('linked artifacts build only a row they are new to', (
      tester,
    ) async {
      // Every snapshot comes with new windows and new lists of artifacts.
      List<TmuxWindow> snapshot({required int linked, String last = 'last'}) =>
          [
            _shell,
            for (var i = 1; i < 6; i++)
              TmuxWindow(
                index: i,
                id: '@${i + 1}',
                name: i == 5 ? last : 'window $i',
                isActive: false,
                currentCommand: 'zsh',
                linkedArtifacts: [
                  if (i <= linked)
                    WindowLinkedArtifact(
                      kind: LinkedArtifactKind.pullRequest,
                      url: 'https://example.com/app/pull/$i',
                      number: i,
                    ),
                ],
              ),
          ];
      Future<int> rebuilds(List<TmuxWindow> next) =>
          countRowBuilds<MuxWindowLabel>(() async {
            windowEvents[7]!.add(TmuxWindowListEvent(next));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 100));
          });

      windows[7] = snapshot(linked: 2);
      // One connection lists its windows without being asked.
      await pumpHome(tester, connections: [sessions.first]);
      final icons = find.descendant(
        of: find.byType(MuxWindowRow),
        matching: find.byType(LinkedArtifactIcon),
      );
      expect(icons, findsNWidgets(2));
      expect(await rebuilds(snapshot(linked: 2)), 0);
      expect(await rebuilds(snapshot(linked: 2, last: 'renamed')), 1);
      expect(await rebuilds(snapshot(linked: 3, last: 'renamed')), 1);
      expect(icons, findsNWidgets(3));
    });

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
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('tmux-badge-8')),
          matching: find.text('Set up agent chat'),
        ),
        findsNothing,
      );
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
        await tester.pumpAndSettle();
        expect(find.text('Set up agent chat'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('tmux-badge-7')),
            matching: find.text('Set up agent chat'),
          ),
          findsOneWidget,
        );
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
        // The optional hint waits for the host and device choices to load.
        await tester.pumpAndSettle();
        expect(find.text('Set up agent chat'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('waiting on you')).dy,
          lessThan(tester.getTopLeft(find.text('Set up agent chat')).dy),
        );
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

    for (final detached in [false, true]) {
      testWidgets(
        'a waiting question opens its restored project before shell attachment '
        '(detached: $detached)',
        (tester) async {
          // A sibling on the same SSH login already has its terminal open.
          final sibling = sessions[1];
          sessions[2] = SshSession(
            connectionId: 9,
            hostId: sibling.hostId,
            client: sibling.client,
            config: sibling.config,
            project: const HostProject(name: 'side', directory: '/side'),
            projectBackend: RemoteMuxBackend.monkeyMux,
            isAutoRestored: true,
          );
          windows[9] = [
            _shell,
            _nativeWindow('bridge-b', 'builtin:claude-code', id: '@42'),
          ];
          if (detached) hostBPending = 1;
          final question = AcpPendingPermission(
            requestKey: 'choice',
            sessionId: 'session-1',
            toolCallId: 'choose',
            isInteraction: true,
            options: const [],
            requestedAt: DateTime(2026),
          );
          final chat = fakeAcpSession(
            key: fakeAcpKey(
              hostId: 2,
              providerId: 'builtin:claude-code',
              bridgeId: 'bridge-b',
            ),
            status: detached
                ? AcpConnectionStatus.detached
                : AcpConnectionStatus.ready,
            pendingPermissions: [question],
          );
          manager.emit(AcpSessionManagerState(sessions: [chat]));
          await pumpHome(tester);

          await tester.tap(find.byType(WaitingOnYouRow));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          await tester.pumpWidget(const SizedBox.shrink());

          expect(Uri.parse(opened.single).queryParameters, {
            'connectionId': '9',
            'tmuxSession': 'side',
            'tmuxWindow': '1',
            'tmuxWindowId': '@42',
            'p': chat.key.providerId,
            'b': chat.key.bridgeId,
            's': chat.key.acpSessionId,
          });
          expect(
            extras.single,
            detached ? isNull : AcpRequestFocus.permission(question),
          );
        },
      );
    }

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

    testWidgets('a local Live Activity reveals the only live question once', (
      tester,
    ) async {
      final question = AcpPendingPermission(
        requestKey: 'choice',
        sessionId: 'session-1',
        toolCallId: 'choose',
        isInteraction: true,
        options: const [],
        requestedAt: DateTime(2026),
      );
      final chat = decisions([]).copyWith(pendingPermissions: [question]);
      manager.emit(AcpSessionManagerState(sessions: [chat]));
      await pumpHome(tester);
      await tester.tap(find.text('Hosts'));
      await tester.pumpAndSettle();

      router.go(
        buildTmuxAlertHomeLocation(),
        extra: WaitingNavigation.openSingle,
      );
      await tester.pumpAndSettle();
      expect(Uri.parse(opened.single).queryParameters['connectionId'], '9');
      expect(extras.single, AcpRequestFocus.permission(question));
      router.pop();
      await tester.pumpAndSettle();
      expect(find.text('waiting on you').hitTestable(), findsOneWidget);
      expect(opened, hasLength(1));
    });

    testWidgets(
      'a newer Live Activity tap cancels an unfinished question lookup',
      (tester) async {
        final chat = decisions(['a']);
        manager.emit(AcpSessionManagerState(sessions: [chat]));
        await pumpHome(tester);
        final gate = Completer<List<TmuxWindow>>();
        when(() => monkeyMux.listWindows(sessions.last, 'side'))
            .thenAnswer((_) => gate.future);
        router.go(
          buildTmuxAlertHomeLocation(),
          extra: WaitingNavigation.openSingle,
        );
        await tester.pump();
        await tester.pump();
        final opening = find.byKey(const ValueKey('waiting-on-you-opening'));
        expect(opening, findsOneWidget);
        router.go(
          buildTmuxAlertHomeLocation(),
          extra: WaitingNavigation.showList,
        );
        await tester.pump();
        await tester.pump();
        gate.complete(windows[9]!);
        await tester.pumpAndSettle();
        expect(opened, isEmpty);
        expect(opening, findsNothing);
      },
    );

    testWidgets(
      'a waiting Live Activity returns a scrolled list to the requests',
      (tester) async {
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              decisions(['a', 'b']),
            ],
          ),
        );
        await pumpHome(tester, size: const Size(1170, 1650));
        final heading = find.text('waiting on you').hitTestable();
        expect(heading, findsOneWidget);
        final scroll = Scrollable.of(tester.element(heading)).position;
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(heading, findsNothing);
        router.go(
          buildTmuxAlertHomeLocation(),
          extra: WaitingNavigation.openSingle,
        );
        await tester.pumpAndSettle();
        expect(heading, findsOneWidget);
        expect(opened, isEmpty);

        manager.emit(
          AcpSessionManagerState(
            sessions: [
              decisions(['a']),
            ],
          ),
        );
        await tester.pumpAndSettle();
        router.go(
          buildTmuxAlertHomeLocation(),
          extra: WaitingNavigation.showList,
        );
        await tester.pumpAndSettle();
        expect(
          opened,
          isEmpty,
          reason: 'An unmatched push must never open another request.',
        );
      },
    );

    testWidgets(
      'enlarged Connections label and pending badge stay inside the bar',
      (tester) async {
        // Font registrations last for the whole test isolate. Use Inter
        // only for this bar so other widget tests keep their font metrics.
        const family = 'InboxNavigationInter';
        await tester.runAsync(() async {
          final loader = FontLoader(family)
            ..addFont(rootBundle.load('assets/fonts/Inter.ttf'));
          await loader.load();
        });
        final theme = FluttyTheme.light;
        final barTheme = theme.navigationBarTheme;
        final labelStyle = barTheme.labelTextStyle!;
        tester.platformDispatcher.textScaleFactorTestValue = 1.35;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              decisions(['r-a', 'r-b']),
            ],
          ),
        );
        await pumpHome(
          tester,
          size: const Size(360 * 3, 850 * 3),
          theme: theme.copyWith(
            navigationBarTheme: barTheme.copyWith(
              labelTextStyle: WidgetStateProperty.resolveWith(
                (states) =>
                    labelStyle.resolve(states)?.copyWith(fontFamily: family),
              ),
            ),
          ),
        );
        final bar = find.byType(NavigationBar);
        final bounds = tester.getRect(bar);
        final label = find.descendant(
          of: bar,
          matching: find.text('Connections'),
        );
        final badge = find.descendant(of: bar, matching: find.text('2'));
        final paragraph = tester.renderObject<RenderParagraph>(label);
        expect(bounds.height, 65);
        expect(bounds.contains(tester.getRect(label).bottomCenter), isTrue);
        expect(bounds.contains(tester.getRect(badge).topCenter), isTrue);
        expect(paragraph.maxLines, 1);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(tester.getSemantics(label).label, contains('Connections'));
        expect(
          tester.getSize(findTooltip('Connections')).shortestSide,
          greaterThanOrEqualTo(48),
        );
        expect(
          MediaQuery.textScalerOf(tester.element(find.byType(WaitingOnYouRow)))
              .scale(16),
          closeTo(21.6, 0.01),
        );
      },
    );

    testWidgets('Hosts previews the top card and links to the one full queue', (
      tester,
    ) async {
      final pending = decisions(['r-a', 'r-b', 'r-c', 'r-d']);
      final question = fakeAcpSession(
        title: 'Release',
        pendingPermissions: [
          AcpPendingPermission(
            requestKey: 'question',
            sessionId: 'session-1',
            toolCallId: 'ask',
            isInteraction: true,
            options: const [],
            requestedAt: DateTime(2026),
          ),
        ],
      );
      manager.emit(AcpSessionManagerState(sessions: [pending, question]));
      await pumpHome(tester);
      await tester.tap(find.text('Hosts'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final preview = find.byKey(const ValueKey('hosts-top-request'));
      expect(preview, findsOneWidget);
      expect(find.byType(WaitingOnYouRow), findsOneWidget);
      expect(find.text('waiting on you'), findsNothing);
      expect(find.text('View all 5 requests'), findsOneWidget);
      final badge = find.descendant(
        of: find.byType(Badge),
        matching: find.text('5'),
      );
      expect(badge, findsOneWidget);
      await tester.tap(preview);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        extras.single,
        AcpRequestFocus.permission(pending.pendingPermissions.first),
      );
      expect(Uri.parse(opened.single).queryParameters['connectionId'], '9');
      router.pop();
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('View all 5 requests'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(preview, findsNothing);
      expect(find.byType(ConnectionsWaitingSection), findsOneWidget);
      expect(find.byType(WaitingOnYouRow), findsNWidgets(2));
      expect(find.text('4 requests'), findsOneWidget);
      expect(find.text('Release'), findsOneWidget);
      expect(badge, findsOneWidget);
      manager.emit(AcpSessionManagerState());
      await tester.pump();
      await tester.pump();
      expect(find.byType(WaitingOnYouRow), findsNothing);
      expect(find.byType(Badge), findsNothing);
    });

    testWidgets('a book spread shows one queue alongside Hosts', (
      tester,
    ) async {
      tester.view.displayFeatures = const [
        DisplayFeature(
          bounds: Rect.fromLTWH(475, 0, 0, 669),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ];
      addTearDown(tester.view.resetDisplayFeatures);
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            decisions(['r-a', 'r-b']),
          ],
        ),
      );
      await pumpHome(tester, size: const Size(951 * 3, 669 * 3));
      expect(find.byType(HostsPanel), findsOneWidget);
      expect(find.byKey(const ValueKey('hosts-top-request')), findsNothing);
      expect(find.byType(ConnectionsWaitingSection), findsOneWidget);
      final queue = find.byType(WaitingOnYouRow);
      expect(tester.getRect(queue).left, greaterThanOrEqualTo(475));
      await tester.tap(queue);
      await tester.pump();
      expect(find.text('Read file'), findsOneWidget);
      expect(find.text('Run command'), findsOneWidget);
    });

    for (final separateAccount in [false, true]) {
      testWidgets(
        'blocked work follows the visible workspace owner (separate account: $separateAccount)',
        (tester) async {
          final older = sessions[1];
          final newer = sessions[2] = _session(
            9,
            2,
            username: separateAccount ? 'other' : 'dev',
          );
          final events = StreamController<TmuxWindowChangeEvent>.broadcast();
          addTearDown(events.close);
          for (final session in [older, newer]) {
            when(() => monkeyMux.watchWindowStatusChanges(session, _workspace))
                .thenAnswer((_) => events.stream);
          }
          await pumpHome(tester);
          final container = ProviderScope.containerOf(
            tester.element(find.byType(HomeScreen)),
            listen: false,
          );
          expect(container.read(secondaryMuxAttachmentsProvider), {
            if (!separateAccount) 8,
          });
          verify(() => monkeyMux.watchWindowStatusChanges(newer, _workspace))
              .called(1);
          events.add(
            const TmuxWindowListEvent([
              TmuxWindow(
                index: 2,
                id: '@2',
                name: 'shell',
                isActive: true,
                programStatus: TerminalProgramStatus(
                  state: TerminalProgramState.blocked,
                ),
              ),
            ]),
          );
          await tester.pump();
          await tester.pump();
          // Both independent status streams must reach the queue.
          await tester.pump(const Duration(milliseconds: 16));
          final items = tester
              .widgetList<WaitingOnYouRow>(find.byType(WaitingOnYouRow))
              .map((row) => (row.item as WaitingTerminal).target.connectionId);
          expect(items, unorderedEquals([if (separateAccount) 8, 9]));
          if (!separateAccount) {
            verifyNever(
              () => monkeyMux.watchWindowStatusChanges(older, _workspace),
            );
          }
          await tester.tap(find.byType(WaitingOnYouRow).last);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(Uri.parse(opened.single).queryParameters['connectionId'], '9');
        },
      );
    }

    testWidgets(
      'conversations share the queue and surviving decisions keep their cards',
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
        expect(find.text('4 requests'), findsOneWidget);
        expect(find.text('input'), findsOneWidget);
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
        expect(find.text('3 requests'), findsOneWidget);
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
        expect(find.byType(WaitingOnYouRow), findsNWidgets(4));
        expect(
          tester
              .widget<WaitingOnYouRow>(find.byType(WaitingOnYouRow).first)
              .item
              .title,
          'Fix build',
        );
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

    testWidgets(
      'an unverified request stays in the queue until its project is found',
      (tester) async {
        final waiting = decisions(['r-a']);
        manager.emit(AcpSessionManagerState(sessions: [waiting]));
        await pumpHome(tester);
        final owner = sessions.last;
        when(() => monkeyMux.listWindows(owner, 'side'))
            .thenThrow(TimeoutException('lookup'));

        await tester.tap(find.byType(WaitingOnYouRow));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(opened, isEmpty);
        expect(find.textContaining('find the project'), findsOneWidget);

        when(() => monkeyMux.listWindows(owner, 'side'))
            .thenAnswer((_) async => windows[9]!);
        await tester.tap(find.byType(WaitingOnYouRow));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(Uri.parse(opened.single).queryParameters['connectionId'], '9');
        expect(
          extras.single,
          AcpRequestFocus.permission(waiting.pendingPermissions.single),
        );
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
      'a Live Activity reveals notices after the last connection closes',
      (tester) async {
        final offline = decisions(['a'])
            .copyWith(status: AcpConnectionStatus.detached, attached: false);
        manager.emit(AcpSessionManagerState(sessions: [offline]));
        await pumpHome(
          tester,
          connections: const [],
          size: const Size(1170, 990),
        );
        final notice = find.text('Beta · disconnected');
        final scroll = Scrollable.of(tester.element(notice)).position;
        expect(scroll.maxScrollExtent, greaterThan(0));
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pump();
        router.go(
          buildTmuxAlertHomeLocation(),
          extra: WaitingNavigation.showList,
        );
        await tester.pumpAndSettle();
        expect(scroll.pixels, 0);
        expect(notice.hitTestable(), findsOneWidget);
        expect(opened, isEmpty);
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
              findsNothing,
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
      expect(session.hasExplicitTerminalSelection, isTrue);
      verify(() => monkeyMux.selectWindow(session, _workspace, 0)).called(1);
    });

    testWidgets(
      'choosing a terminal on Home records explicit selection even when no chat was focused',
      (tester) async {
        final session = sessions.first;
        const inactiveShell = TmuxWindow(
          index: 0,
          id: '@0',
          name: 'zsh',
          isActive: false,
        );
        const activeChat = TmuxWindow(
          index: 1,
          id: '@1',
          name: 'Claude Code',
          isActive: true,
          nativeAcpBridgeId: 'bridge-a',
          nativeAcpProviderId: 'builtin:claude-code',
        );
        expect(session.activeNativeAcpSessionKey, isNull);
        expect(session.hasExplicitTerminalSelection, isFalse);
        windows[7] = const [inactiveShell, activeChat];
        when(
          () => monkeyMux.selectWindow(session, _workspace, 0, windowId: '@0'),
        ).thenAnswer((_) async {});

        await pumpHome(tester);
        await tester.tap(find.text('$_workspace · 2 windows').first);
        await tester.pump();
        await tester.tap(
          find.byKey(
            ValueKey('connection-window-row-${inactiveShell.stableKey}'),
          ),
        );
        await tester.pump();

        expect(session.hasExplicitTerminalSelection, isTrue);
        verify(
          () => monkeyMux.selectWindow(session, _workspace, 0, windowId: '@0'),
        ).called(1);
      },
    );

    testWidgets(
      'tapping top terminal and bottom native windows on Duo Connections opens each target',
      (tester) async {
        final session = sessions.first;
        const shell = TmuxWindow(
          index: 0,
          id: '@0',
          name: 'zsh',
          isActive: false,
        );
        const chatWindow = TmuxWindow(
          index: 1,
          id: '@1',
          name: 'Claude Code',
          isActive: true,
          nativeAcpBridgeId: 'bridge-a',
          nativeAcpProviderId: 'builtin:claude-code',
        );
        final bound = fakeAcpSession(
          key: fakeAcpKey(
            hostId: session.hostId,
            providerId: 'builtin:claude-code',
            bridgeId: 'bridge-a',
          ),
        );
        manager.emit(AcpSessionManagerState(sessions: [bound]));
        session
          ..activeNativeAcpSessionKey = bound.key
          ..hasExplicitTerminalSelection = false
          ..setTerminalParsingPaused(paused: true);
        addTearDown(() => session.activeNativeAcpSessionKey = null);
        windows[7] = const [shell, chatWindow];
        when(
          () => monkeyMux.selectWindow(session, _workspace, 0, windowId: '@0'),
        ).thenAnswer((_) async {});

        const duoBar = SystemVerticalBar(
          edge: SystemVerticalBarEdge.right,
          itemColumn: Rect.fromLTRB(396, 174, 440, 644),
        );
        await pumpHome(
          tester,
          connections: [session],
          verticalBar: duoBar,
          size: const Size(1398, 2034),
        );
        await tester.pump();

        await tester.tap(
          find.byKey(ValueKey('connection-window-row-${shell.stableKey}')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(session.activeNativeAcpSessionKey, isNull);
        expect(session.hasExplicitTerminalSelection, isTrue);
        expect(session.terminalParsingPaused, isFalse);
        verify(
          () => monkeyMux.selectWindow(session, _workspace, 0, windowId: '@0'),
        ).called(1);
        final terminalUri = Uri.parse(opened.last);
        expect(terminalUri.path, '/terminal/1');
        expect(terminalUri.queryParameters, {'connectionId': '7'});

        router.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        await tester.tap(
          find.byKey(
            ValueKey('connection-native-acp-window-${bound.key.value}'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final chatUri = Uri.parse(opened.last);
        expect(chatUri.path, '/terminal/1');
        expect(chatUri.queryParameters, {
          'connectionId': '7',
          'tmuxSession': _workspace,
          'tmuxWindow': '1',
          'tmuxWindowId': '@1',
          'p': bound.key.providerId,
          'b': 'bridge-a',
          's': bound.key.acpSessionId,
        });
      },
    );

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

    testWidgets(
      'shared remote host only lists waiting bridges for the workspace that owns them',
      (tester) async {
        // Host 1 (Alpha) and Host 2 (Beta) point at the same remote machine, so
        // monkeymux acp list returns both workspaces' bridges on every session.
        final sharedBridges = [_bridge(pending: 1)];
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              decisions(
                ['r-a'],
              ).copyWith(status: AcpConnectionStatus.detached, attached: false),
            ],
          ),
        );

        await pumpHome(
          tester,
          connections: sessions,
          listBridges: (_) async => sharedBridges,
        );
        // Only Beta hosts bridge-b; Alpha must not duplicate it.
        expect(find.byType(WaitingOnYouRow), findsOneWidget);
        await tester.tap(find.byType(WaitingOnYouRow));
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
          's': 'session-1',
        });

        // Return to Connections and disconnect Beta while Alpha stays open.
        router.pop();
        await tester.pump();
        await tester.pump();
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ConnectionsWaitingSection)),
          listen: false,
        );
        await container.read(activeSessionsProvider.notifier).disconnect(8);
        await container.read(activeSessionsProvider.notifier).disconnect(9);
        await tester.pump(connectionAttentionPollInterval);
        await tester.pump();

        // Alpha still polls the shared machine, but must not claim Beta's bridge.
        expect(find.byType(WaitingOnYouRow), findsNothing);
        expect(find.text('Beta · disconnected'), findsOneWidget);
      },
    );
  });
}
