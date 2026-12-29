// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/models/project_groups.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';

Host projectHost(
  int id,
  String label, {
  String? workspace,
  String? directory,
  List<HostProject> projects = const [],
}) => testHost(
  id: id,
  label: label,
  hostname: '${label.toLowerCase()}.example.com',
  username: 'dev',
  tmuxSessionName: workspace,
  tmuxWorkingDirectory: directory,
  remoteMuxBackend: workspace == null
      ? null
      : RemoteMuxBackend.monkeyMux.storageValue,
).copyWith(projectDirectories: Value(encodeHostProjects(projects)));

HostProject project(String name, [String? directory]) =>
    HostProject(name: name, directory: directory ?? '~/$name');

/// One live connection, the workspace it shows and that workspace's windows.
typedef LiveProject = ({int hostId, String name, List<TmuxWindow> windows});

class ProjectSessions extends ActiveSessionsNotifier {
  ProjectSessions(this.live, this.hosts);

  final List<LiveProject> live;
  final List<Host> hosts;
  final disconnected = <int>[];

  late final Map<int, SshSession> sessions = {
    for (final (index, entry) in live.indexed)
      index + 1:
          SshSession(
              connectionId: index + 1,
              hostId: entry.hostId,
              client: MockSshClient(),
              config: SshConnectionConfig(
                hostname: 'host${entry.hostId}.example.com',
                port: 22,
                username: 'dev',
              ),
              project: project(entry.name),
              projectBackend: RemoteMuxBackend.monkeyMux,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = entry.name,
  };

  @override
  Map<int, SshConnectionState> build() => {
    for (final id in sessions.keys) id: SshConnectionState.connected,
  };

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;

  @override
  List<int> getConnectionsForHost(int hostId) => [
    for (final session in sessions.values)
      if (session.hostId == hostId) session.connectionId,
  ];

  @override
  ActiveConnection? getActiveConnection(int connectionId) {
    final session = sessions[connectionId];
    if (session == null || !state.containsKey(connectionId)) return null;
    return ActiveConnection(
      connectionId: connectionId,
      hostId: session.hostId,
      state: state[connectionId]!,
      createdAt: DateTime(2026),
      config: session.config,
      remoteMuxBackend: session.remoteMuxBackend,
      remoteMuxSessionName: session.remoteMuxSessionName,
    );
  }

  @override
  SshSession? getSession(int connectionId) => sessions[connectionId];

  @override
  List<ActiveConnection> getActiveConnections() => [
    for (final id in state.keys) ?getActiveConnection(id),
  ];

  @override
  void updateConnectionSessionTitle(int connectionId, String? sessionTitle) {}

  @override
  Future<void> disconnect(int connectionId) async {
    disconnected.add(connectionId);
    state = {...state}..remove(connectionId);
  }
}

/// Home with [hosts] and [live] projects. [routes] records opened terminals.
Widget projectsHome({
  required AppDatabase db,
  required List<Host> hosts,
  required ProjectSessions sessions,
  List<String>? routes,
  ThemeData? theme,
  HomeScreenTab tab = HomeScreenTab.hosts,
}) {
  final mux = MockMonkeyMuxService();
  final tmux = MockTmuxService();
  // Cancellation futures must stay in the test's fake-async zone.
  Stream<TmuxWindowChangeEvent> idle() {
    final controller = StreamController<TmuxWindowChangeEvent>(
      onCancel: () async {},
    );
    addTearDown(controller.close);
    return controller.stream;
  }

  when(() => mux.watchWindowStatusChanges(any(), any()))
      .thenAnswer((_) => idle());
  when(() => mux.watchWindowChanges(any(), any())).thenAnswer((_) => idle());
  when(() => mux.listWindows(any(), any())).thenAnswer((call) async {
    final session = call.positionalArguments.first as SshSession;
    return sessions.live[session.connectionId - 1].windows;
  });
  when(() => mux.clearCache(any())).thenAnswer((_) async {});
  when(() => tmux.clearCache(any())).thenAnswer((_) async {});
  final manager = FakeAcpSessionManager();
  addTearDown(manager.dispose);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => HomeScreen(initialTab: tab),
      ),
      GoRoute(
        path: '/terminal/:hostId',
        builder: (_, state) {
          final route = state.uri.toString();
          if (routes?.lastOrNull != route) routes?.add(route);
          return const Scaffold(body: Text('terminal page'));
        },
      ),
    ],
  );
  addTearDown(router.dispose);
  return ProviderScope(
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
        (ref) => Stream.value(const <int>{}),
      ),
      monetizationServiceProvider.overrideWithValue(
        createMockMonetizationService(),
      ),
      monetizationStateProvider.overrideWith(
        (ref) => Stream.value(freeMonetizationState),
      ),
      allHostsProvider.overrideWith((ref) => Stream.value(hosts)),
      activeSessionsProvider.overrideWith(() => sessions),
      monkeyMuxServiceProvider.overrideWithValue(mux),
      tmuxServiceProvider.overrideWithValue(tmux),
      acpSessionManagerProvider.overrideWithValue(manager),
    ],
    child: MaterialApp.router(
      debugShowCheckedModeBanner: false,
      theme: theme,
      routerConfig: router,
    ),
  );
}

Map<String, List<String>> _shape(List<ProjectGroup> groups) => {
  for (final group in groups)
    group.name: [for (final entry in group.hosts) entry.host?.label ?? '?'],
};

TmuxWindow _window(int index, String name) =>
    TmuxWindow(id: '@$index', index: index, name: name, isActive: index == 0);

void registerHomeProjectsCases() {
  group('groupByProject', () {
    test('groups by name without case and puts open projects first', () {
      final overview = groupByProject(
        hosts: [
          projectHost(
            1,
            'Studio',
            workspace: 'zeta',
            projects: [project('api')],
          ),
          projectHost(2, 'Linux', projects: [project('API'), project('docs')]),
          projectHost(3, 'Router'),
        ],
        connections: [(id: 7, hostId: 1, project: 'zeta')],
      );
      expect(_shape(overview.open), {
        'zeta': ['Studio'],
      });
      expect(_shape(overview.saved), {
        'api': ['Studio', 'Linux'],
        'docs': ['Linux'],
      });
      expect(overview.hosts.single.label, 'Router');
      expect(overview.open.single.hosts.single.connectionIds, [7]);
    });

    test('lists a lone workspace and an attached one never saved', () {
      final overview = groupByProject(
        hosts: [projectHost(1, 'Studio', workspace: 'main')],
        connections: [
          (id: 1, hostId: 1, project: null),
          (id: 2, hostId: 1, project: 'scratch'),
        ],
      );
      expect(_shape(overview.open), {
        'main': ['Studio'],
        'scratch': ['Studio'],
      });
      expect(overview.hosts, isEmpty);
      expect(overview.connections, isEmpty);
    });

    test('keeps connections of deleted hosts and those without a project', () {
      final overview = groupByProject(
        hosts: [
          projectHost(1, 'Linux', projects: [project('api')]),
          projectHost(2, 'Router'),
        ],
        connections: [
          (id: 1, hostId: 9, project: 'gone'),
          (id: 2, hostId: 1, project: null),
          (id: 3, hostId: 2, project: null),
        ],
      );
      expect(_shape(overview.open), {
        'gone': ['?'],
      });
      // The host row already shows its own connection.
      expect(overview.connections.map((c) => c.id), [2]);
      expect(overview.hosts.map((host) => host.id), [2]);
    });

    test('search keeps a matching project whole and narrows by host', () {
      final overview = groupByProject(
        hosts: [
          projectHost(1, 'Studio', projects: [project('api', '~/src/server')]),
          projectHost(2, 'Linux', projects: [project('api')]),
          projectHost(3, 'Router'),
        ],
        connections: const [],
      );
      Map<String, List<String>> saved(String query) =>
          _shape(filterProjects(overview, query).saved);
      expect(saved('api'), {
        'api': ['Studio', 'Linux'],
      });
      expect(saved('linux'), {
        'api': ['Linux'],
      });
      expect(saved('src/server'), {
        'api': ['Studio'],
      });
      expect(filterProjects(overview, 'router').hosts.single.label, 'Router');
      expect(filterProjects(overview, 'api').hosts, isEmpty);
    });
  });

  group('projects view', () {
    final hosts = [
      projectHost(1, 'Studio', workspace: 'app', projects: [project('docs')]),
      projectHost(2, 'Linux', projects: [project('app', '/srv/app')]),
      projectHost(3, 'Router'),
    ];

    Future<({ProjectSessions sessions, List<String> routes, AppDatabase db})>
    pump(
      WidgetTester tester, {
      int windows = 2,
      bool byProject = true,
      Size size = const Size(390, 844),
    }) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      if (byProject) {
        await SettingsService(db)
            .setBool(SettingKeys.homeGroupsByProject, value: true);
      }
      final sessions = ProjectSessions([
        (
          hostId: 1,
          name: 'app',
          windows: [for (var i = 0; i < windows; i++) _window(i, 'window $i')],
        ),
      ], hosts);
      final routes = <String>[];
      await tester.pumpWidget(
        projectsHome(db: db, hosts: hosts, sessions: sessions, routes: routes),
      );
      await tester.pumpAndSettle();
      return (sessions: sessions, routes: routes, db: db);
    }

    testWidgets('the header switches views and remembers the choice', (
      tester,
    ) async {
      final home = await pump(tester, byProject: false);
      expect(find.text('open'), findsNothing);
      for (final title in ['hosts', 'projects']) {
        final text = tester.renderObject<RenderParagraph>(
          find.textContaining(title, findRichText: true).first,
        );
        expect(text.didExceedMaxLines, isFalse);
      }
      await tester.tap(find.text('projects'));
      await tester.pumpAndSettle();
      expect(find.text('open'), findsOneWidget);
      final selected = tester.renderObject<RenderParagraph>(
        find.textContaining('projects', findRichText: true).first,
      );
      expect(selected.didExceedMaxLines, isFalse);
      expect(
        await SettingsService(home.db).getBool(SettingKeys.homeGroupsByProject),
        isTrue,
      );
      await tester.tap(find.text('hosts'));
      await tester.pumpAndSettle();
      expect(find.text('open'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('nests each host and its windows under the project', (
      tester,
    ) async {
      await pump(tester);
      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      final order = [
        'open',
        'app',
        'Studio',
        'window 0',
        'window 1',
        'Linux',
        'saved',
        'docs',
        'no project',
        'Router',
      ];
      expect(order.map(top).toList(), order.map(top).toList()..sort());
      expect(find.text('2 hosts'), findsOneWidget);
      expect(find.text('Resume'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('opens live, saved and idle hosts and returns to the view', (
      tester,
    ) async {
      final home = await pump(tester);
      Future<void> open(String text) async {
        await tester.tap(find.text(text));
        await tester.pumpAndSettle();
        expect(find.text('terminal page'), findsOneWidget);
        GoRouter.of(tester.element(find.text('terminal page'))).pop();
        await tester.pumpAndSettle();
        // Opening a project leaves the user in this view.
        expect(find.text('open'), findsOneWidget);
      }

      await open('Studio');
      expect(home.routes.last, '/terminal/1?connectionId=1');
      await open('Linux');
      expect(home.routes.last, '/terminal/2?project=app');
      await open('docs');
      expect(home.routes.last, '/terminal/1?project=docs');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('disconnecting from the menu moves the project to saved', (
      tester,
    ) async {
      final home = await pump(tester);
      await tester.longPress(find.text('Studio'));
      await tester.pumpAndSettle();
      expect(find.text('Edit host'), findsOneWidget);
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(home.sessions.disconnected, [1]);
      expect(find.text('open'), findsNothing);
      expect(find.text('window 0'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('folds a long window list', (tester) async {
      await pump(tester, windows: 8);
      expect(find.text('window 4'), findsOneWidget);
      expect(find.text('window 5'), findsNothing);
      await tester.tap(find.text('3 more windows'));
      await tester.pumpAndSettle();
      expect(find.text('window 7'), findsOneWidget);
      expect(find.text('Show fewer windows'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    for (final (size, scale) in [
      (const Size(320, 568), 1.0),
      (const Size(390, 844), 2.0),
      (const Size(600, 800), 1.0),
      (const Size(830, 700), 1.0),
      (const Size(1180, 820), 1.3),
    ]) {
      testWidgets('fits $size at text scale $scale', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await pump(tester, windows: 8, size: size);
        expect(tester.takeException(), isNull);
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });
}
