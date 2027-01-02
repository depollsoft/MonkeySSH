// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_worktree_registry.dart';
import 'package:monkeyssh/domain/services/agent_worktree_service.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/models/project_groups.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/widgets/agent_worktree_removal.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/fake_agent_worktree.dart';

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
class LiveProject {
  const LiveProject(
    this.hostId,
    this.name,
    this.windows, {
    this.assigned = RemoteMuxBackend.monkeyMux,
    this.attached = RemoteMuxBackend.monkeyMux,
    this.isAssigned = true,
    this.username = 'dev',
    this.openedAs,
  });

  final int hostId;
  final String name;
  final List<TmuxWindow> windows;

  /// Backend the project was opened with, or null for a plain shell.
  final RemoteMuxBackend? assigned;

  /// Multiplexer the terminal is attached to now.
  final RemoteMuxBackend? attached;

  /// Whether the connection was opened for a project.
  final bool isAssigned;

  /// Project it was opened for, when the terminal has since switched.
  final String? openedAs;
  final String username;
}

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
                username: entry.username,
              ),
              project: entry.isAssigned
                  ? project(entry.openedAs ?? entry.name)
                  : null,
              projectBackend: entry.isAssigned ? entry.assigned : null,
            )
            ..remoteMuxBackend = entry.attached
            ..remoteMuxSessionName = entry.attached == null ? null : entry.name,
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
      createdAt: DateTime(2026, 1, connectionId),
      config: session.config,
      remoteMuxBackend: session.remoteMuxBackend,
      remoteMuxSessionName: session.remoteMuxSessionName,
    );
  }

  @override
  SshSession? getSession(int connectionId) => sessions[connectionId];

  // Newest first, as in production.
  @override
  List<ActiveConnection> getActiveConnections() => [
    for (final id in state.keys.toList().reversed) ?getActiveConnection(id),
  ];

  /// Leaves the workspace for a plain shell on the same connection.
  void detach(int connectionId) {
    sessions[connectionId]!
      ..remoteMuxBackend = null
      ..remoteMuxSessionName = null;
    state = {...state};
  }

  /// Moves the terminal to another workspace.
  void switchTo(int connectionId, String workspace) {
    sessions[connectionId]!.remoteMuxSessionName = workspace;
    state = {...state};
  }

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
  Stream<List<Host>>? hostUpdates,
  List<String>? routes,
  ThemeData? theme,
  HomeScreenTab tab = HomeScreenTab.hosts,
  List<AcpSessionState> chats = const [],
  Map<String, AgentLaunchPreset> presets = const {},
  void Function(String workspace)? onListWindows,
  void Function(String windowId)? onPinWindow,
  void Function(String windowId)? onHideArtifact,
  void Function(String workspace)? onCloseWindow,
  Future<void>? closeAnswer,
  String? Function()? serverId,
  AgentWorktreeRecord? worktree,
  ConnectionBridgeLister? listBridges,
  Duration? listDelay,
}) {
  final mux = MockMonkeyMuxService();
  final tmux = MockTmuxService();
  // Cancellation futures must stay in the test's fake-async zone.
  final watches = <StreamController<TmuxWindowChangeEvent>>[];
  Stream<TmuxWindowChangeEvent> idle() {
    final controller = StreamController<TmuxWindowChangeEvent>(
      onCancel: () async {},
    );
    addTearDown(controller.close);
    watches.add(controller);
    return controller.stream;
  }

  when(() => mux.watchWindowStatusChanges(any(), any())).thenAnswer((call) {
    final session = call.positionalArguments.first as SshSession;
    final controller =
        StreamController<TmuxWindowChangeEvent>(onCancel: () async {})..add(
          TmuxWindowListEvent(sessions.live[session.connectionId - 1].windows),
        );
    addTearDown(controller.close);
    return controller.stream;
  });
  when(() => mux.watchWindowChanges(any(), any())).thenAnswer((_) => idle());
  final canPin = ValueNotifier(true);
  addTearDown(canPin.dispose);
  when(() => mux.windowLayoutSupportListenable(any(), any()))
      .thenReturn(canPin);
  Future<List<TmuxWindow>> listWindows(Invocation call) async {
    onListWindows?.call(call.positionalArguments[1] as String);
    if (listDelay != null) await Future<void>.delayed(listDelay);
    final session = call.positionalArguments.first as SshSession;
    return sessions.live[session.connectionId - 1].windows;
  }

  when(() => mux.listWindows(any(), any())).thenAnswer(listWindows);
  when(
    () =>
        mux.selectWindow(any(), any(), any(), windowId: any(named: 'windowId')),
  ).thenAnswer((_) async {});
  when(() => mux.windowServerId(any(), any()))
      .thenAnswer((_) => serverId?.call());
  // A list that was scrolled away does not join an older request.
  when(() => mux.refreshWindows(any(), any())).thenAnswer(listWindows);
  when(
    () => mux.removeWindowArtifact(
      any(),
      any(),
      windowId: any(named: 'windowId'),
      artifact: any(named: 'artifact'),
      agentSessionId: any(named: 'agentSessionId'),
    ),
  ).thenAnswer((call) async {
    onHideArtifact?.call(call.namedArguments[#windowId] as String);
    return true;
  });
  when(() => tmux.watchWindowChanges(any(), any())).thenAnswer((_) => idle());
  when(() => tmux.listWindows(any(), any())).thenAnswer((call) async {
    final session = call.positionalArguments.first as SshSession;
    return sessions.live[session.connectionId - 1].windows;
  });
  when(
    () => mux.pinWindow(
      any(),
      any(),
      windowId: any(named: 'windowId'),
      pinned: any(named: 'pinned'),
    ),
  ).thenAnswer(
    (call) async => onPinWindow?.call(call.namedArguments[#windowId] as String),
  );
  when(
    () => mux.killWindow(any(), any(), any(), windowId: any(named: 'windowId')),
  ).thenAnswer((call) async {
    onCloseWindow?.call(call.positionalArguments[1] as String);
    if (closeAnswer == null) return;
    // MonkeyMux announces that a workspace ended before it answers the close.
    for (final watch in watches) {
      watch.add(const TmuxWindowListEvent([]));
    }
    await closeAnswer;
  });
  // A list that was scrolled away asks again without tmux's cache.
  when(() => tmux.freshWindows(any(), any())).thenAnswer((call) async {
    final session = call.positionalArguments.first as SshSession;
    return sessions.live[session.connectionId - 1].windows;
  });
  when(() => mux.clearCache(any())).thenAnswer((_) async {});
  when(() => tmux.clearCache(any())).thenAnswer((_) async {});
  final manager = FakeAcpSessionManager(sessions: chats);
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
      agentLaunchPresetMapProvider.overrideWith((ref) => Stream.value(presets)),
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
      allHostsProvider.overrideWith(
        (ref) => hostUpdates ?? Stream.value(hosts),
      ),
      activeSessionsProvider.overrideWith(() => sessions),
      monkeyMuxServiceProvider.overrideWithValue(mux),
      tmuxServiceProvider.overrideWithValue(tmux),
      acpSessionManagerProvider.overrideWithValue(manager),
      if (worktree != null) ...[
        agentWorktreeRegistryProvider.overrideWithValue(
          MemoryAgentWorktreeRegistry()..records.add(worktree),
        ),
        agentWorktreeServiceProvider.overrideWithValue(
          FakeAgentWorktreeService(),
        ),
      ],
      if (listBridges != null)
        connectionBridgeListerProvider.overrideWithValue(listBridges),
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

const _pullRequest = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://github.com/example/app/pull/7',
  title: 'Add a thing',
  number: 7,
);

TmuxWindow _blocked(int index) => TmuxWindow(
  id: '@$index',
  index: index,
  name: 'agent $index',
  isActive: false,
  programStatus: const TerminalProgramStatus(
    state: TerminalProgramState.blocked,
    kind: TerminalProgramBlockedKind.permission,
  ),
);

void registerHomeProjectsCases() {
  group('groupByProject', () {
    test('groups by name without case and puts open projects first', () {
      final overview = groupByProject(
        hosts: [
          projectHost(
            1,
            'Studio',
            workspace: 'studio',
            projects: [project('zeta'), project('api')],
          ),
          projectHost(2, 'Linux', projects: [project('API'), project('docs')]),
          projectHost(3, 'Router'),
        ],
        connections: [
          (
            id: 7,
            hostId: 1,
            project: 'zeta',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: null,
          ),
        ],
      );
      expect(_shape(overview.open), {
        'zeta': ['Studio'],
      });
      expect(_shape(overview.saved), {
        'api': ['Studio', 'Linux'],
        'docs': ['Linux'],
      });
      expect(overview.hosts.map((host) => host.label), [
        'Studio',
        'Linux',
        'Router',
      ]);
      expect(overview.open.single.hosts.single.connectionIds, [7]);
    });

    test('leaves out the workspaces hosts open by themselves', () {
      final overview = groupByProject(
        hosts: [
          projectHost(1, 'Studio', workspace: 'studio'),
          projectHost(
            2,
            'Linux',
            workspace: 'linux',
            projects: [project('api')],
          ),
          // Starts an agent in a workspace that only its preset names.
          projectHost(3, 'Agent'),
        ],
        connections: [
          (
            id: 1,
            hostId: 1,
            project: 'studio',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: null,
          ),
          (
            id: 2,
            hostId: 2,
            project: 'linux',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: null,
          ),
          (
            id: 3,
            hostId: 3,
            project: 'agent',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: 'agent',
          ),
        ],
      );
      expect(overview.open, isEmpty);
      expect(_shape(overview.saved), {
        'api': ['Linux'],
      });
      expect(overview.hosts.map((host) => host.label), ['Studio', 'Agent']);
      // Host rows already show the other two.
      expect(overview.connections.map((c) => c.id), [2]);
    });

    test('keeps the default shortcut when a live workspace uses another '
        'backend', () {
      final overview = groupByProject(
        hosts: [
          projectHost(
            1,
            'Studio',
            workspace: 'studio',
            projects: [project('api')],
          ),
        ],
        connections: [
          (
            id: 1,
            hostId: 1,
            project: 'studio',
            backend: RemoteMuxBackend.tmux,
            agentWorkspace: null,
          ),
        ],
      );
      expect(overview.connections.map((c) => c.id), [1]);
      expect(overview.hosts.map((host) => host.label), ['Studio']);
    });

    test('lists a saved project that an old agent preset also names', () {
      final overview = groupByProject(
        hosts: [
          projectHost(1, 'Linux', projects: [project('api')]),
        ],
        connections: [
          (
            id: 1,
            hostId: 1,
            project: 'api',
            backend: null,
            agentWorkspace: 'api',
          ),
        ],
      );
      expect(overview.open.single.hosts.single.connectionIds, [1]);
    });

    test('lists an open workspace never saved beside its host', () {
      final overview = groupByProject(
        hosts: [projectHost(1, 'Studio', workspace: 'studio')],
        connections: [
          (
            id: 1,
            hostId: 1,
            project: null,
            backend: null,
            agentWorkspace: null,
          ),
          (
            id: 2,
            hostId: 1,
            project: 'scratch',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: null,
          ),
        ],
      );
      expect(_shape(overview.open), {
        'scratch': ['Studio'],
      });
      expect(overview.hosts.single.label, 'Studio');
      expect(overview.connections, isEmpty);
    });

    test('keeps connections of deleted hosts and those without a project', () {
      final overview = groupByProject(
        hosts: [
          projectHost(1, 'Linux', projects: [project('api')]),
          projectHost(2, 'Router'),
        ],
        connections: [
          (
            id: 1,
            hostId: 9,
            project: 'gone',
            backend: RemoteMuxBackend.monkeyMux,
            agentWorkspace: null,
          ),
          (
            id: 2,
            hostId: 1,
            project: null,
            backend: null,
            agentWorkspace: null,
          ),
          (
            id: 3,
            hostId: 2,
            project: null,
            backend: null,
            agentWorkspace: null,
          ),
        ],
      );
      expect(_shape(overview.open), {
        'gone': ['?'],
      });
      // Router's host row shows its own connection, while Linux keeps both
      // its unassigned shell and its default host shortcut.
      expect(overview.connections.map((c) => c.id), [2]);
      expect(overview.hosts.map((host) => host.id), [1, 2]);
    });

    test('pinned projects come first and hold their place', () {
      final hosts = [
        projectHost(
          1,
          'Studio',
          projects: [project('zeta'), project('API'), project('docs')],
        ),
        projectHost(2, 'Linux', projects: [project('api'), project('web')]),
      ];
      ProjectOverview overview(List<String> live) => groupByProject(
        hosts: hosts,
        connections: [
          for (final (index, name) in live.indexed)
            (
              id: index,
              hostId: 1,
              project: name,
              backend: null,
              agentWorkspace: null,
            ),
        ],
        pinned: {'zeta', 'api', 'gone'},
      );
      for (final live in [
        <String>[],
        ['zeta'],
        ['API', 'docs'],
      ]) {
        final groups = overview(live);
        expect(_shape(groups.pinned), {
          'API': ['Studio', 'Linux'],
          'zeta': ['Studio'],
        });
        expect(_shape(groups.open).keys, [if (live.contains('docs')) 'docs']);
        expect(_shape(groups.saved).keys, [
          if (!live.contains('docs')) 'docs',
          'web',
        ]);
      }
      final found = filterProjects(overview(const []), 'linux', hosts: hosts);
      expect(_shape(found.pinned), {
        'API': ['Linux'],
      });
    });

    test('search keeps a matching project whole and narrows by host', () {
      final hosts = [
        projectHost(1, 'Studio', projects: [project('api', '~/src/server')]),
        projectHost(2, 'Linux', projects: [project('api')]),
        projectHost(3, 'Router'),
      ];
      final overview = groupByProject(
        hosts: hosts,
        connections: [
          (
            id: 4,
            hostId: 2,
            project: null,
            backend: null,
            agentWorkspace: null,
          ),
        ],
      );
      Map<String, List<String>> saved(String query) =>
          _shape(filterProjects(overview, query, hosts: hosts).saved);
      expect(saved('api'), {
        'api': ['Studio', 'Linux'],
      });
      expect(saved('linux'), {
        'api': ['Linux'],
      });
      expect(saved('src/server'), {
        'api': ['Studio'],
      });
      ProjectOverview search(String query) =>
          filterProjects(overview, query, hosts: hosts);
      expect(search('router').hosts.single.label, 'Router');
      expect(search('api').hosts, isEmpty);
      expect(search('api').connections, isEmpty);
      // An unassigned shell stays with its matching host.
      expect(search('linux').connections.map((c) => c.id), [4]);
    });
  });

  group('projects view', () {
    setUpAll(() => registerFallbackValue(_pullRequest));

    Finder inProject(String project, String text) => find.descendant(
      of: find.byKey(ValueKey('project-$project')),
      matching: find.text(text),
    );

    final defaultHosts = [
      projectHost(
        1,
        'Studio',
        workspace: 'studio',
        projects: [project('app'), project('docs')],
      ),
      projectHost(2, 'Linux', projects: [project('app', '/srv/app')]),
      projectHost(3, 'Router'),
    ];

    Future<({ProjectSessions sessions, List<String> routes, AppDatabase db})>
    pump(
      WidgetTester tester, {
      int windows = 2,
      List<Host>? hosts,
      Stream<List<Host>>? hostUpdates,
      List<LiveProject>? live,
      List<AcpSessionState> chats = const [],
      Map<String, AgentLaunchPreset> presets = const {},
      void Function(String workspace)? onListWindows,
      void Function(String windowId)? onPinWindow,
      void Function(String windowId)? onHideArtifact,
      void Function(String workspace)? onCloseWindow,
      Future<void>? closeAnswer,
      String? Function()? serverId,
      AgentWorktreeRecord? worktree,
      ConnectionBridgeLister? listBridges,
      Duration? listDelay,
      bool byProject = true,
      List<String> pinned = const [],
      List<String> collapsed = const [],
      Size size = const Size(390, 844),
    }) async {
      hosts ??= defaultHosts;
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
      for (final (key, names) in [
        (SettingKeys.homePinnedProjects, pinned),
        (SettingKeys.homeCollapsedProjects, collapsed),
      ]) {
        if (names.isEmpty) continue;
        await SettingsService(db).setString(key, jsonEncode(names));
      }
      final sessions = ProjectSessions(
        live ??
            [
              LiveProject(1, 'app', [
                for (var i = 0; i < windows; i++) _window(i, 'window $i'),
              ]),
            ],
        hosts,
      );
      final routes = <String>[];
      await tester.pumpWidget(
        projectsHome(
          db: db,
          hosts: hosts,
          hostUpdates: hostUpdates,
          sessions: sessions,
          routes: routes,
          chats: chats,
          presets: presets,
          onListWindows: onListWindows,
          onPinWindow: onPinWindow,
          onHideArtifact: onHideArtifact,
          onCloseWindow: onCloseWindow,
          closeAnswer: closeAnswer,
          serverId: serverId,
          worktree: worktree,
          listBridges: listBridges,
          listDelay: listDelay,
        ),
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
      await pump(tester, size: const Size(390, 1100));
      double top(String text) => tester.getTopLeft(find.text(text).first).dy;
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
      expect(find.text('studio'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('counts a host once when its project names differ by case', (
      tester,
    ) async {
      await pump(
        tester,
        hosts: [
          projectHost(1, 'Studio', projects: [project('api'), project('API')]),
        ],
        live: const [],
      );
      expect(find.text('~/api'), findsOneWidget);
      expect(find.text('~/API'), findsOneWidget);
      expect(find.text('2 hosts'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('opens live, saved and idle hosts and returns to the view', (
      tester,
    ) async {
      final home = await pump(tester);
      Future<void> open(Finder row) async {
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(find.text('terminal page'), findsOneWidget);
        GoRouter.of(tester.element(find.text('terminal page'))).pop();
        await tester.pumpAndSettle();
        // Opening a project leaves the user in this view.
        expect(find.text('open'), findsOneWidget);
      }

      await open(inProject('app', 'Studio'));
      expect(home.routes.last, '/terminal/1?connectionId=1');
      await open(inProject('app', 'Linux'));
      expect(home.routes.last, '/terminal/2?project=app');
      await open(find.text('docs'));
      expect(home.routes.last, '/terminal/1?project=docs');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('disconnecting from the menu moves the project to saved', (
      tester,
    ) async {
      final home = await pump(tester);
      await tester.longPress(inProject('app', 'Studio'));
      await tester.pumpAndSettle();
      expect(find.text('Edit host'), findsOneWidget);
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(home.sessions.disconnected, [1]);
      expect(find.text('open'), findsNothing);
      expect(find.text('window 0'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Resume and the windows follow the newest attachment', (
      tester,
    ) async {
      final home = await pump(
        tester,
        hosts: [
          projectHost(2, 'Linux', projects: [project('app')]),
        ],
        live: const [
          LiveProject(2, 'app', [], assigned: null, attached: null),
          LiveProject(2, 'app', [], assigned: null, attached: null),
        ],
      );
      await tester.tap(inProject('app', 'Linux'));
      await tester.pumpAndSettle();
      expect(home.routes.last, '/terminal/2?connectionId=2');
      await tester.pumpWidget(const SizedBox());
    });

    for (final order in [
      [RemoteMuxBackend.monkeyMux, null],
      [null, RemoteMuxBackend.monkeyMux],
    ]) {
      testWidgets('a plain shell in a multiplexer keeps its sibling ($order)', (
        tester,
      ) async {
        final home = await pump(
          tester,
          live: [
            for (final attached in order)
              LiveProject(
                2,
                'app',
                [_window(0, 'inner')],
                assigned: null,
                attached: attached,
              ),
          ],
        );
        expect(find.text('Shell #1'), findsOneWidget);
        expect(find.text('Shell #2'), findsOneWidget);
        expect(find.text('inner'), findsNothing);
        await tester.tap(find.text('Shell #1'));
        await tester.pumpAndSettle();
        expect(home.routes.last, '/terminal/2?connectionId=1');
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('an edited host shows the windows of both logins', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(1, 'app', [_window(0, 'before')], username: 'old'),
          LiveProject(1, 'app', [_window(0, 'after')]),
        ],
      );
      expect(find.text('before'), findsOneWidget);
      expect(find.text('after'), findsOneWidget);
      expect(find.text('old@'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a host moved to tmux keeps its MonkeyMux windows', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(1, 'app', [_window(0, 'before')]),
          LiveProject(
            1,
            'app',
            [_window(0, 'after')],
            assigned: RemoteMuxBackend.tmux,
            attached: RemoteMuxBackend.tmux,
          ),
        ],
      );
      expect(find.text('before'), findsOneWidget);
      expect(find.text('after'), findsOneWidget);
      expect(find.text('host1.example.com:22 · tmux'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a tmux project that opens MonkeyMux follows it', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(
            1,
            'scratch',
            [_window(0, 'inner')],
            assigned: RemoteMuxBackend.tmux,
            openedAs: 'app',
          ),
        ],
      );
      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(top('scratch'), lessThan(top('inner')));
      expect(top('inner'), lessThan(top('saved')));
      expect(top('saved'), lessThan(top('app')));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a plain shell shows the workspace it moves to', (
      tester,
    ) async {
      final listed = <String>[];
      final home = await pump(
        tester,
        live: [
          LiveProject(
            1,
            'first',
            [_window(0, 'inner')],
            assigned: null,
            openedAs: 'docs',
          ),
        ],
        onListWindows: listed.add,
      );
      expect(listed.toSet(), {'first'});
      listed.clear();
      home.sessions.switchTo(1, 'second');
      await tester.pumpAndSettle();
      expect(listed.toSet(), {'second'});
      expect(find.text('inner'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('changes spare the workspace a plain shell moves to', (
      tester,
    ) async {
      final closed = <String>[];
      final pinned = <String>[];
      final home = await pump(
        tester,
        live: [
          LiveProject(
            1,
            'first',
            [_window(0, 'inner'), _window(1, 'other')],
            assigned: null,
            openedAs: 'docs',
          ),
        ],
        onCloseWindow: closed.add,
        onPinWindow: pinned.add,
      );
      // Both workspaces have a window with this ID.
      await tester.tap(findTooltip('Close window “other”'));
      await tester.pumpAndSettle();
      home.sessions.switchTo(1, 'second');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      expect(closed, isEmpty);
      expect(find.text('other'), findsOneWidget);
      expect(find.textContaining('has changed'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('other'));
      await tester.pumpAndSettle();
      home.sessions.switchTo(1, 'third');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pin to top'));
      await tester.pumpAndSettle();
      expect(pinned, isEmpty);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Close window “other”'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      expect(closed, ['third']);
      await tester.pumpWidget(const SizedBox());
    });

    for (final moves in [false, true]) {
      testWidgets('a last window can close after its project collapses '
          '(${moves ? 'moved on' : 'ended'})', (tester) async {
        final closed = <String>[];
        final answer = Completer<void>();
        final home = await pump(
          tester,
          windows: 1,
          onCloseWindow: closed.add,
          closeAnswer: answer.future,
        );
        await tester.tap(findTooltip('Close window “window 0”'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
        await tester.pumpAndSettle();
        expect(closed, ['app']);
        await tester.tap(find.widgetWithText(InkWell, 'app'));
        await tester.pumpAndSettle();
        if (moves) home.sessions.switchTo(1, 'second');
        answer.complete();
        await tester.pumpAndSettle();
        expect(home.sessions.disconnected, moves ? isEmpty : [1]);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('closing a last window spares a terminal that has left it', (
      tester,
    ) async {
      final closed = <String>[];
      final home = await pump(
        tester,
        windows: 1,
        byProject: false,
        onCloseWindow: closed.add,
      );
      await tester.tap(find.text('Connections').first);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Close window “window 0”'));
      await tester.pumpAndSettle();
      home.sessions.detach(1);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      expect(closed, ['app']);
      expect(home.sessions.disconnected, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('changes spare the windows of a recreated workspace', (
      tester,
    ) async {
      final closed = <String>[];
      final pinned = <String>[];
      var server = 'first';
      await pump(
        tester,
        onCloseWindow: closed.add,
        onPinWindow: pinned.add,
        serverId: () => server,
      );
      // The new server numbers its windows from the start again, so the list
      // can look the same.
      await tester.longPress(find.text('window 1'));
      await tester.pumpAndSettle();
      server = 'second';
      await tester.tap(find.text('Pin to top'));
      await tester.pumpAndSettle();
      expect(pinned, isEmpty);
      expect(find.textContaining('has changed'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Close window “window 1”'));
      await tester.pumpAndSettle();
      server = 'third';
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      expect(closed, isEmpty);
      expect(find.text('window 1'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // The refusal lists the windows again, so the next try works.
      await tester.tap(findTooltip('Close window “window 1”'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      expect(closed, ['app']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the menu spares a terminal that has left the project', (
      tester,
    ) async {
      final home = await pump(
        tester,
        live: [
          LiveProject(1, 'app', [_window(0, 'shell')], isAssigned: false),
        ],
      );
      await tester.longPress(inProject('app', 'Studio'));
      await tester.pumpAndSettle();
      home.sessions.detach(1);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(home.sessions.disconnected, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('no project opens the default alongside a live project', (
      tester,
    ) async {
      final home = await pump(tester, hosts: [defaultHosts.first]);
      final row = find.byKey(const ValueKey('project-host-1'));
      expect(row, findsOneWidget);
      expect(
        tester.getTopLeft(row).dy,
        greaterThan(tester.getTopLeft(find.text('no project')).dy),
      );
      expect(find.text('app'), findsOneWidget);
      expect(find.text('docs'), findsOneWidget);
      await tester.tap(find.descendant(of: row, matching: find.text('Studio')));
      await tester.pumpAndSettle();
      expect(home.routes, ['/terminal/1?project=studio']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a plain host opens its first project from no project', (
      tester,
    ) async {
      final home = await pump(
        tester,
        hosts: [
          projectHost(1, 'Linux', projects: [project('web'), project('api')]),
        ],
        live: const [],
      );
      expect(find.text('web'), findsOneWidget);
      expect(find.text('api'), findsOneWidget);
      await tester.tap(find.text('Linux'));
      await tester.pumpAndSettle();
      expect(home.routes, ['/terminal/1?project=web']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an open default workspace is no project', (tester) async {
      final home = await pump(
        tester,
        live: [
          LiveProject(1, 'studio', [_window(0, 'shell')]),
        ],
      );
      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(find.text('open'), findsNothing);
      expect(find.text('studio'), findsNothing);
      expect(find.text('shell'), findsNothing);
      expect(top('no project'), lessThan(top('Connection #1')));
      expect(find.byKey(const ValueKey('project-host-1')), findsNothing);
      // It lines up with the host rows it sits among.
      double left(String text) => tester.getTopLeft(find.text(text)).dx;
      expect(left('Connection #1'), left('Router'));
      await tester.tap(find.text('Connection #1'));
      await tester.pumpAndSettle();
      expect(home.routes.last, '/terminal/1?connectionId=1');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'an incompatible backend attachment keeps the default host shortcut',
      (tester) async {
        final home = await pump(
          tester,
          hosts: [defaultHosts.first],
          live: [
            LiveProject(
              1,
              'studio',
              [_window(0, 'shell')],
              assigned: RemoteMuxBackend.tmux,
              attached: RemoteMuxBackend.tmux,
            ),
          ],
        );
        final row = find.byKey(const ValueKey('project-host-1'));
        expect(find.text('Connection #1'), findsOneWidget);
        expect(row, findsOneWidget);
        await tester.tap(
          find.descendant(of: row, matching: find.text('Studio')),
        );
        await tester.pumpAndSettle();
        expect(home.routes, ['/terminal/1?project=studio']);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('the workspace an agent starts in is no project', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(3, 'router', [_window(0, 'agent')], isAssigned: false),
        ],
        presets: const {
          '3': AgentLaunchPreset(
            tool: AgentLaunchTool.claudeCode,
            tmuxSessionName: 'router',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ),
        },
      );
      expect(find.text('open'), findsNothing);
      expect(find.text('router'), findsNothing);
      expect(find.text('Router'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a detached terminal leaves its saved project', (tester) async {
      final home = await pump(tester);
      await tester.longPress(inProject('app', 'Studio'));
      await tester.pumpAndSettle();
      home.sessions.detach(1);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(home.sessions.disconnected, isEmpty);
      expect(find.text('open'), findsNothing);
      expect(find.text('window 0'), findsNothing);
      expect(find.text('Connection #1'), findsOneWidget);
      expect(find.byKey(const ValueKey('project-host-1')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an agent preset never replaces the windows of a project', (
      tester,
    ) async {
      final listed = <String>[];
      await pump(
        tester,
        live: [
          LiveProject(1, 'app', [_window(0, 'shell')], attached: null),
        ],
        presets: const {
          '1': AgentLaunchPreset(
            tool: AgentLaunchTool.claudeCode,
            tmuxSessionName: 'scratch',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ),
        },
        onListWindows: listed.add,
      );
      expect(listed.toSet(), {'app'});
      await tester.pumpWidget(const SizedBox());
    });

    for (final shellProject in ['app', 'docs']) {
      testWidgets('a newer $shellProject shell in the workspace keeps its '
          'windows listed', (tester) async {
        await pump(
          tester,
          live: [
            LiveProject(1, 'app', [_window(0, 'agent')]),
            LiveProject(
              1,
              'app',
              [_window(0, 'nested')],
              assigned: null,
              openedAs: shellProject,
            ),
          ],
        );
        expect(find.text('agent'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });

      testWidgets('a newer $shellProject shell in the workspace keeps its '
          'waiting count', (tester) async {
        await pump(
          tester,
          collapsed: ['app', 'docs'],
          live: [
            LiveProject(1, 'app', [_blocked(0)]),
            LiveProject(
              1,
              'app',
              [_blocked(0)],
              assigned: null,
              openedAs: shellProject,
            ),
          ],
        );
        expect(
          find.descendant(
            of: find.widgetWithText(InkWell, 'app'),
            matching: find.byKey(const ValueKey('connection-attention-count')),
          ),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('Resume skips a terminal that switched under the menu', (
      tester,
    ) async {
      final home = await pump(
        tester,
        live: [
          for (var i = 0; i < 2; i++)
            LiveProject(1, 'app', [_window(0, 'shell')], isAssigned: false),
        ],
      );
      await tester.longPress(inProject('app', 'Studio'));
      await tester.pumpAndSettle();
      home.sessions.switchTo(2, 'scratch');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Resume').last);
      await tester.pumpAndSettle();
      expect(home.routes, ['/terminal/1?connectionId=1']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('projects are only offered while a host has one', (
      tester,
    ) async {
      final saved = StreamController<List<Host>>();
      addTearDown(saved.close);
      final studio = projectHost(1, 'Studio', workspace: 'studio');
      saved.add([studio]);
      await pump(
        tester,
        hostUpdates: saved.stream,
        live: [
          LiveProject(1, 'studio', [_window(0, 'shell')]),
        ],
      );
      expect(find.text('projects'), findsNothing);
      expect(findTooltip('Search hosts'), findsOneWidget);
      expect(find.text('Studio'), findsOneWidget);

      saved.add([studio, defaultHosts[1]]);
      await tester.pumpAndSettle();
      // The view chosen earlier comes back with the first project.
      expect(findTooltip('Search projects'), findsOneWidget);
      expect(find.text('app'), findsOneWidget);

      saved.add([studio]);
      await tester.pumpAndSettle();
      expect(find.text('projects'), findsNothing);
      expect(find.text('app'), findsNothing);
      expect(findTooltip('Search hosts'), findsOneWidget);

      saved.add(const []);
      await tester.pumpAndSettle();
      expect(find.text('projects'), findsNothing);
      expect(find.text('no hosts yet'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('search finds an open project of a deleted host', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(9, 'gone', [_window(0, 'shell')]),
        ],
      );
      expect(find.text('gone'), findsOneWidget);
      expect(find.text('shell'), findsOneWidget);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'nothing');
      await tester.pumpAndSettle();
      expect(find.text('gone'), findsNothing);
      await tester.enterText(find.byType(TextField), 'GO');
      await tester.pumpAndSettle();
      expect(find.text('gone'), findsOneWidget);
      expect(find.text('docs'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('large header titles keep their size and tap targets', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pump(tester, size: const Size(320, 700));
      for (final title in ['hosts', 'projects']) {
        final text = find.textContaining(title, findRichText: true).first;
        // A scaled ancestor would draw it smaller than it was laid out.
        expect(
          tester.getRect(text).height,
          moreOrLessEquals(tester.renderObject<RenderBox>(text).size.height),
        );
        expect(
          tester
              .getRect(
                find.ancestor(of: text, matching: find.byType(InkWell)).first,
              )
              .height,
          greaterThanOrEqualTo(48),
        );
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('leaves out chats of sibling workspaces', (tester) async {
      await pump(
        tester,
        live: [
          LiveProject(1, 'app', [_window(0, 'shell')], isAssigned: false),
        ],
        chats: [
          fakeAcpSession(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'builtin:claude-code',
              bridgeId: 'bridge-other',
              acpSessionId: 'session-other',
            ),
            title: 'Sibling chat',
          ),
        ],
      );
      expect(find.text('shell'), findsOneWidget);
      expect(find.text('Sibling chat'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('scrolling never moves rows by itself', (tester) async {
      // Two hosts for each project, whose windows take a while to list.
      const names = ['alpha', 'beta', 'delta', 'gamma', 'kappa', 'omega'];
      await pump(
        tester,
        hosts: [
          for (final id in [1, 2])
            projectHost(
              id,
              'Host$id',
              projects: [for (final name in names) project(name)],
            ),
        ],
        live: [
          for (final id in [1, 2])
            for (final name in names)
              LiveProject(id, name, [
                for (var i = 0; i < 5; i++) _window(i, '$name $id-$i'),
              ]),
        ],
        listDelay: const Duration(milliseconds: 200),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final position = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      Map<String, double> rows() => {
        for (final element
            in find.textContaining(RegExp(r'^[a-z]+ \d-\d$')).evaluate())
          (element.widget as Text).data!: tester
              .getTopLeft(find.byWidget(element.widget))
              .dy,
      };

      /// Scrolls until the list ends. Rows may only follow the finger.
      Future<void> scroll(double step) async {
        while (true) {
          final next = position.pixels + step;
          if (next < 0 || next > position.maxScrollExtent) return;
          final before = rows();
          position.jumpTo(next);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump();
          expect(position.pixels, closeTo(next, 0.01));
          final after = rows();
          for (final name in before.keys.where(after.containsKey)) {
            expect(
              after[name],
              closeTo(before[name]! - step, 0.01),
              reason: name,
            );
          }
        }
      }

      await scroll(150);
      expect(position.pixels, greaterThan(1500));
      await scroll(-150);
      expect(position.pixels, lessThan(150));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('tapping a project collapses it until it is tapped again', (
      tester,
    ) async {
      final home = await pump(tester);
      Future<String?> saved() =>
          SettingsService(home.db).getString(SettingKeys.homeCollapsedProjects);
      final header = find.widgetWithText(InkWell, 'app');
      expect(tester.getSize(header).height, greaterThanOrEqualTo(48));
      expect(
        tester.getSemantics(header),
        isSemantics(isHeader: true, isButton: true, isExpanded: true),
      );

      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(find.text('window 0'), findsNothing);
      // Collapsing leaves the default host shortcuts under no project.
      expect(find.text('Studio'), findsOneWidget);
      expect(find.text('Linux'), findsOneWidget);
      expect(find.text('2 hosts'), findsOneWidget);
      expect(tester.getSemantics(header), isSemantics(isExpanded: false));
      expect(home.routes, isEmpty);
      expect(await saved(), '["app"]');

      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(find.text('window 0'), findsOneWidget);
      expect(find.text('Linux'), findsNWidgets(2));
      expect(await saved(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('remembered windows change only once they are confirmed', (
      tester,
    ) async {
      final pinned = <String>[];
      await pump(
        tester,
        listDelay: const Duration(seconds: 5),
        onPinWindow: pinned.add,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final header = find.widgetWithText(InkWell, 'app');
      await tester.tap(header);
      await tester.pumpAndSettle();
      await tester.tap(header);
      await tester.pump();
      await tester.pump();
      // Listed from memory. The workspace may have been recreated since, and
      // its new windows can reuse these IDs.
      expect(find.text('window 1'), findsOneWidget);
      await tester.longPress(find.text('window 1'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Pin to top'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(pinned, isEmpty);
      expect(find.textContaining('still loading'), findsOneWidget);
      await tester.tap(findTooltip('Close window “window 1”'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('window 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pin to top'));
      await tester.pumpAndSettle();
      expect(pinned, ['@1']);
      await tester.tap(findTooltip('Close window “window 1”'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a menu opened on a remembered window cannot change it later', (
      tester,
    ) async {
      final pinned = <String>[];
      await pump(
        tester,
        listDelay: const Duration(seconds: 5),
        onPinWindow: pinned.add,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final header = find.widgetWithText(InkWell, 'app');
      for (final action in ['Pin to top', 'Close window']) {
        await tester.tap(header);
        await tester.pumpAndSettle();
        await tester.tap(header);
        await tester.pump();
        await tester.pump();
        await tester.longPress(find.text('window 1'));
        await tester.pump(const Duration(milliseconds: 300));
        // The host answers while the menu is open. Its window with this ID can
        // be another one than the menu was opened for.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        await tester.tap(find.text(action));
        await tester.pump(const Duration(milliseconds: 300));
        expect(pinned, isEmpty, reason: action);
        expect(find.byType(AlertDialog), findsNothing, reason: action);
        expect(find.textContaining('still loading'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('artifacts of remembered windows are only for viewing', (
      tester,
    ) async {
      final hidden = <String>[];
      var server = 'first';
      await pump(
        tester,
        live: [
          const LiveProject(1, 'app', [
            TmuxWindow(
              id: '@0',
              index: 0,
              name: 'agent',
              isActive: true,
              linkedArtifacts: [_pullRequest],
            ),
          ]),
        ],
        listDelay: const Duration(seconds: 5),
        onHideArtifact: hidden.add,
        serverId: () => server,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      final header = find.widgetWithText(InkWell, 'app');
      await tester.tap(header);
      await tester.pumpAndSettle();
      await tester.tap(header);
      await tester.pump();
      await tester.pump();

      Future<void> openArtifacts() async {
        await tester.longPress(find.text('agent'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Linked artifacts (1)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await openArtifacts();
      expect(findTooltip('Copy URL'), findsOneWidget);
      // The sheet can stay open until the host lists other windows under
      // these IDs, so it must not offer the change at all.
      expect(findTooltip('Hide from this chat'), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(195, 20));
      await tester.pumpAndSettle();
      await openArtifacts();
      // Another server can use this ID for another window.
      server = 'second';
      await tester.tap(findTooltip('Hide from this chat'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(hidden, isEmpty);
      expect(find.text('Could not hide artifact'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(195, 20));
      await tester.pumpAndSettle();
      await openArtifacts();
      await tester.tap(findTooltip('Hide from this chat'));
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(hidden, ['@0']);

      // The host answers while the menu of a remembered window is open.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(195, 20));
      await tester.pumpAndSettle();
      await tester.tap(header);
      await tester.pumpAndSettle();
      await tester.tap(header);
      await tester.pump();
      await tester.pump();
      await tester.longPress(find.text('agent'));
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Linked artifacts (1)'));
      await tester.pumpAndSettle();
      expect(findTooltip('Copy URL'), findsOneWidget);
      expect(findTooltip('Hide from this chat'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a collapsed project names its only host', (tester) async {
      await pump(
        tester,
        live: [
          LiveProject(1, 'docs', [_window(0, 'shell')]),
        ],
        collapsed: ['docs', 'app'],
      );
      final docs = tester.getCenter(find.text('docs')).dy;
      expect(
        tester.getCenter(inProject('docs', 'Studio')).dy,
        closeTo(docs, 2),
      );
      expect(find.text('shell'), findsNothing);
      // A saved project on two hosts collapses too.
      expect(find.text('app'), findsOneWidget);
      expect(find.text('/srv/app'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('search looks inside collapsed projects', (tester) async {
      await pump(tester, collapsed: ['app']);
      expect(find.text('/srv/app'), findsNothing);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'linux');
      await tester.pumpAndSettle();
      expect(find.text('/srv/app'), findsOneWidget);
      // Every match shows, so there is nothing to collapse.
      expect(find.byIcon(Icons.expand_less), findsNothing);
      expect(
        tester.widget<InkWell>(find.widgetWithText(InkWell, 'app')).onTap,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'window search opens a hit past the fold in a collapsed project',
      (tester) async {
        final listed = <String>[];
        final home = await pump(
          tester,
          collapsed: ['app'],
          pinned: ['app'],
          onListWindows: listed.add,
          live: [
            LiveProject(1, 'app', [
              for (var i = 0; i < 7; i++) _window(i, 'other $i'),
              const TmuxWindow(
                id: '@7',
                index: 7,
                name: 'codex',
                agentSessionTitle: 'Review deployment',
                isActive: false,
                taskStatus: MuxTaskStatus.settled,
              ),
            ]),
          ],
        );
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Search projects'));
        await tester.pumpAndSettle();
        listed.clear();
        await tester.enterText(find.byType(TextField), '  DEPLOY  ');
        await tester.pumpAndSettle();
        expect(find.text('Review deployment'), findsOneWidget);
        expect(find.text('pinned'), findsOneWidget);
        expect(find.text('app'), findsOneWidget);
        expect(find.text('Studio'), findsOneWidget);
        expect(find.text('Linux'), findsNothing);
        expect(find.text('other 0'), findsNothing);

        await tester.enterText(find.byType(TextField), 'unrelated');
        await tester.pumpAndSettle();
        expect(find.text('No matching projects'), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'review');
        await tester.pumpAndSettle();
        expect(listed, ['app']);
        final result = find.text('Review deployment');
        final mux = ProviderScope.containerOf(
          tester.element(result),
          listen: false,
        ).read(monkeyMuxServiceProvider);
        await tester.tap(result);
        await tester.pumpAndSettle();
        verify(() => mux.selectWindow(any(), 'app', 7, windowId: '@7'))
            .called(1);
        expect(home.routes.last, '/terminal/1?connectionId=1');
        GoRouter.of(tester.element(find.text('terminal page'))).pop();
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Close search'));
        await tester.pumpAndSettle();
        expect(find.text('2 hosts'), findsOneWidget);
        expect(find.text('Review deployment'), findsNothing);
        expect(find.text('~/app'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('window search waits for confirmation of remembered IDs', (
      tester,
    ) async {
      const delay = Duration(seconds: 5);
      final windows = [_window(0, 'Previous title')];
      await pump(
        tester,
        listDelay: delay,
        live: [LiveProject(1, 'app', windows)],
      );
      await tester.pump(delay);
      await tester.pumpAndSettle();
      expect(find.text('Previous title'), findsOneWidget);
      await tester.tap(find.widgetWithText(InkWell, 'app'));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'title');
      await tester.pump();
      expect(find.text('Previous title'), findsNothing);
      windows[0] = _window(0, 'Replacement title');
      await tester.pump(delay);
      await tester.pumpAndSettle();
      expect(find.text('Previous title'), findsNothing);
      expect(find.text('Replacement title'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('window search lists a default tmux workspace once per login', (
      tester,
    ) async {
      LiveProject login(String user) => LiveProject(
        1,
        'studio',
        [_window(0, 'Studio logs')],
        username: user,
        assigned: RemoteMuxBackend.tmux,
        attached: RemoteMuxBackend.tmux,
      );
      await pump(tester, live: [login('old'), login('dev'), login('dev')]);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'logs');
      await tester.pumpAndSettle();
      expect(find.text('Studio logs'), findsNWidgets(2));
      expect(find.text('Connection #1'), findsOneWidget);
      expect(find.text('Connection #2'), findsNothing);
      expect(find.text('Connection #3'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'studio');
      await tester.pumpAndSettle();
      expect(find.text('Connection #2'), findsOneWidget);
      expect(find.text('Studio logs'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'window search retries only failed lists and keeps other hits',
      (tester) async {
        await pump(
          tester,
          live: [
            LiveProject(1, 'app', [_window(0, 'Build logs')]),
            LiveProject(
              1,
              'studio',
              [_window(0, 'Cached logs')],
              assigned: RemoteMuxBackend.tmux,
              attached: RemoteMuxBackend.tmux,
            ),
          ],
        );
        final tmux = ProviderScope.containerOf(
          tester.element(find.byType(HomeScreen)),
          listen: false,
        ).read(tmuxServiceProvider);
        var available = false;
        when(() => tmux.freshWindows(any(), 'studio')).thenAnswer((_) async {
          if (!available) throw TimeoutException('offline');
          return [_window(0, 'Server logs')];
        });
        await tester.tap(findTooltip('Search projects'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'server');
        await tester.pumpAndSettle();
        expect(find.text('No matching projects'), findsNothing);
        expect(find.text('Retry'), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'logs');
        await tester.pumpAndSettle();
        expect(find.text('Build logs'), findsOneWidget);
        expect(find.text('Cached logs'), findsNothing);
        available = true;
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.text('Server logs'), findsOneWidget);
        expect(find.text('Build logs'), findsOneWidget);
        expect(find.text('Retry'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('browsing shares tmux lists and search confirms them once', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(
            1,
            'app',
            [_window(0, 'Cached logs')],
            assigned: RemoteMuxBackend.tmux,
            attached: RemoteMuxBackend.tmux,
          ),
        ],
      );
      final tmux = ProviderScope.containerOf(
        tester.element(find.byType(HomeScreen)),
        listen: false,
      ).read(tmuxServiceProvider);
      verify(() => tmux.listWindows(any(), 'app')).called(1);
      verifyNever(() => tmux.freshWindows(any(), 'app'));
      expect(find.text('Cached logs'), findsOneWidget);

      when(() => tmux.freshWindows(any(), 'app'))
          .thenAnswer((_) async => [_window(0, 'Confirmed logs')]);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'logs');
      await tester.pumpAndSettle();
      expect(find.text('Cached logs'), findsNothing);
      expect(find.text('Confirmed logs'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'confirmed');
      await tester.pumpAndSettle();
      verify(() => tmux.freshWindows(any(), 'app')).called(1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('window search includes default workspaces under no project', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          LiveProject(1, 'studio', [_window(0, 'build logs')]),
          LiveProject(3, 'router', [
            _window(0, 'system logs'),
          ], isAssigned: false),
        ],
        presets: const {
          '3': AgentLaunchPreset(
            tool: AgentLaunchTool.claudeCode,
            tmuxSessionName: 'router',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ),
        },
      );
      expect(find.text('build logs'), findsNothing);
      expect(find.text('system logs'), findsNothing);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'logs');
      await tester.pumpAndSettle();
      expect(find.text('build logs'), findsOneWidget);
      expect(find.text('system logs'), findsOneWidget);
      expect(find.text('Studio'), findsOneWidget);
      expect(find.text('Router'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('window search follows renames even with no results', (
      tester,
    ) async {
      final worktree = AgentWorktreeRecord(
        hostId: 1,
        repository: '/srv/app',
        path: '/srv/app.worktrees/topic',
        branch: 'topic',
        baseCommit: 'abc',
        createdAt: DateTime.utc(2026),
      );
      await pump(tester, collapsed: ['app'], worktree: worktree);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeScreen)),
        listen: false,
      );
      final mux = container.read(monkeyMuxServiceProvider);
      final viewers = container.read(windowTitleViewersProvider);
      expect(viewers.contains(1), isFalse);
      final changes = StreamController<TmuxWindowChangeEvent>();
      addTearDown(changes.close);
      when(() => mux.watchWindowChanges(any(), 'app'))
          .thenAnswer((_) => changes.stream);
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'deploy');
      await tester.pumpAndSettle();
      expect(find.text('No matching projects'), findsOneWidget);

      expect(viewers.contains(1), isTrue);
      TmuxWindow inactive(String name) => TmuxWindow(
        id: '@1',
        index: 1,
        name: name,
        isActive: false,
        currentPath: worktree.path,
      );
      final logs = inactive('Deployment logs');
      changes.add(TmuxWindowSnapshotEvent(logs));
      await tester.pumpAndSettle();
      expect(find.text('Deployment logs'), findsOneWidget);
      changes.add(TmuxWindowSnapshotEvent(inactive('Archive')));
      await tester.pumpAndSettle();
      expect(find.text('No matching projects'), findsOneWidget);
      changes.add(TmuxWindowSnapshotEvent(logs));
      final close = Completer<void>();
      when(() => mux.killWindow(any(), 'app', 1, windowId: '@1'))
          .thenAnswer((_) => close.future);
      await tester.pumpAndSettle();
      expect(find.text('Deployment logs'), findsOneWidget);
      await tester.tap(findTooltip('Close window “Deployment logs”'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();
      changes.add(TmuxWindowListEvent([_window(0, 'window 0')]));
      await tester.pumpAndSettle();
      expect(find.text('No matching projects'), findsOneWidget);
      close.complete();
      await tester.pumpAndSettle();
      expect(find.text('Remove worktree?'), findsOneWidget);
      await tester.tap(find.byKey(agentWorktreeKeepButtonKey));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Close search'));
      await tester.pumpAndSettle();
      expect(changes.hasListener, isFalse);
      expect(viewers.contains(1), isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('window search uses tmux pane and native chat titles', (
      tester,
    ) async {
      await pump(
        tester,
        live: [
          const LiveProject(1, 'app', [
            TmuxWindow(
              id: '@1',
              index: 1,
              name: 'agent',
              agentSessionTitle: 'Original chat title',
              isActive: true,
              nativeAcpBridgeId: 'bridge',
              nativeAcpProviderId: 'builtin:claude-code',
              nativeAcpSessionId: 'main',
            ),
          ]),
          LiveProject(1, 'docs', [_window(0, 'unrelated')]),
          const LiveProject(
            2,
            'app',
            [
              TmuxWindow(
                id: '@1',
                index: 1,
                name: 'worker',
                paneTitle: 'release logs',
                isActive: true,
              ),
            ],
            assigned: RemoteMuxBackend.tmux,
            attached: RemoteMuxBackend.tmux,
          ),
        ],
        chats: [
          fakeAcpSession(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'builtin:claude-code',
              bridgeId: 'bridge',
              acpSessionId: 'main',
            ),
            title: 'Prepare release',
          ),
          fakeAcpSession(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'builtin:claude-code',
              bridgeId: 'bridge',
              acpSessionId: 'fork',
            ),
            title: 'Other fork',
          ),
        ],
        listBridges: (_) async => [
          MonkeyMuxAcpBridgeMetadata(
            id: 'bridge',
            providerId: 'builtin:claude-code',
            sessionId: 'main',
            sessionTitle: 'Server title',
            provider: 'Claude Code',
            commandHash: 'hash',
            state: MonkeyMuxAcpProviderState.running,
            clientCount: 0,
            pendingRequestCount: 0,
            inFlightTurnCount: 0,
            lastActivity: DateTime(2026),
            startedAt: DateTime(2026),
            nextSequence: 1,
          ),
        ],
      );
      await tester.tap(findTooltip('Search projects'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'release');
      await tester.pumpAndSettle();
      expect(find.text('Prepare release'), findsOneWidget);
      expect(find.text('worker'), findsOneWidget);
      expect(find.text('docs'), findsNothing);
      await tester.enterText(find.byType(TextField), 'server title');
      await tester.pumpAndSettle();
      expect(find.text('Prepare release'), findsOneWidget);
      expect(find.text('Other fork'), findsNothing);
      await tester.enterText(find.byType(TextField), 'original chat');
      await tester.pumpAndSettle();
      expect(find.text('Prepare release'), findsOneWidget);
      expect(find.text('Other fork'), findsNothing);
      await tester.enterText(find.byType(TextField), 'work');
      await tester.pumpAndSettle();
      expect(find.text('worker'), findsOneWidget);
      expect(find.text('Studio'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a collapsed project counts the windows that wait', (
      tester,
    ) async {
      AcpSessionKey chat(String session) => AcpSessionKey.of(
        hostId: 1,
        providerId: 'builtin:claude-code',
        bridgeId: 'bridge-app',
        acpSessionId: session,
      );
      await pump(
        tester,
        collapsed: ['app', 'docs'],
        live: [
          LiveProject(1, 'app', [
            _blocked(0),
            TmuxWindow(
              id: '@1',
              index: 1,
              name: 'chat',
              isActive: true,
              nativeAcpBridgeId: chat('main').bridgeId,
              nativeAcpProviderId: chat('main').providerId,
            ),
          ]),
          LiveProject(1, 'docs', [_window(0, 'shell')]),
        ],
        chats: [
          // Forks share a bridge but have a row each. Two requests in one
          // chat count once.
          for (final (session, requests) in [
            ('main', ['r1', 'r2']),
            ('fork', ['r3']),
          ])
            fakeAcpSession(
              key: chat(session),
              title: 'Ship it',
              pendingPermissions: [
                for (final request in requests)
                  AcpPendingPermission(
                    requestKey: request,
                    sessionId: session,
                    toolCallId: request,
                    options: const [],
                    requestedAt: DateTime(2026),
                  ),
              ],
            ),
        ],
      );
      final count = find.byKey(const ValueKey('connection-attention-count'));
      expect(count, findsOneWidget);
      expect(find.descendant(of: count, matching: find.text('3')), findsOne);
      expect(
        tester.getCenter(count).dy,
        closeTo(tester.getCenter(find.text('app')).dy, 2),
      );
      expect(find.bySemanticsLabel(RegExp('3 windows need')), findsOne);

      // It stays while a menu covers the page.
      await tester.longPress(find.text('Router'));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate((widget) => widget is PopupMenuItem),
        findsWidgets,
      );
      expect(count, findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('pins from the header and from the menu of a saved project', (
      tester,
    ) async {
      final home = await pump(tester, size: const Size(390, 1100));
      Future<String?> saved() =>
          SettingsService(home.db).getString(SettingKeys.homePinnedProjects);
      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      expect(find.text('pinned'), findsNothing);

      await tester.tap(findTooltip('Actions for docs on Studio'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pin to top'));
      await tester.pumpAndSettle();
      expect(await saved(), '["docs"]');
      var order = ['pinned', 'docs', 'open', 'app', 'no project', 'Router'];
      expect(order.map(top).toList(), order.map(top).toList()..sort());
      expect(find.text('saved'), findsNothing);

      await tester.tap(findTooltip('Pin to top: app'));
      await tester.pumpAndSettle();
      // By name, with its windows, although only one of them is open.
      order = ['pinned', 'app', 'window 0', 'docs', 'no project', 'Router'];
      expect(order.map(top).toList(), order.map(top).toList()..sort());
      expect(find.text('open'), findsNothing);

      await tester.tap(findTooltip('Unpin: app'));
      await tester.pumpAndSettle();
      expect(await saved(), '["docs"]');
      expect(top('app'), greaterThan(top('open')));
      await tester.tap(findTooltip('Actions for docs on Studio'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unpin'));
      await tester.pumpAndSettle();
      expect(await saved(), isNull);
      expect(find.text('pinned'), findsNothing);
      expect(home.routes, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('collapsing a scrolled project keeps its header in place', (
      tester,
    ) async {
      const names = ['alpha', 'beta', 'delta', 'gamma', 'kappa'];
      await pump(
        tester,
        hosts: [
          projectHost(
            1,
            'Studio',
            projects: [for (final name in names) project(name)],
          ),
        ],
        live: [
          for (final name in names)
            LiveProject(1, name, [
              for (var i = 0; i < 6; i++) _window(i, '$name $i'),
            ]),
        ],
      );
      final position = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      double top(String name) =>
          tester.getTopLeft(find.widgetWithText(InkWell, name)).dy;
      final viewport = tester.getTopLeft(find.byType(CustomScrollView)).dy;
      // Scroll until only beta's last windows are left under its header.
      position.jumpTo(position.pixels + top('beta') - viewport + 250);
      await tester.pumpAndSettle();
      expect(top('beta'), closeTo(viewport, 0.01));
      // Its first window has scrolled past the top.
      expect(tester.getTopLeft(find.text('beta 0')).dy, lessThan(viewport));

      await tester.tap(find.widgetWithText(InkWell, 'beta'));
      await tester.pump();
      await tester.pump();
      expect(top('beta'), closeTo(viewport, 0.01));
      expect(top('delta'), closeTo(viewport + 49, 1));

      // A header that is not stuck leaves the scroll position alone.
      final pixels = position.pixels;
      await tester.tap(find.widgetWithText(InkWell, 'delta'));
      await tester.pumpAndSettle();
      expect(position.pixels, pixels);
      expect(top('delta'), closeTo(viewport + 49, 1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('collapsing the last project keeps its header in place', (
      tester,
    ) async {
      const names = ['alpha', 'omega'];
      await pump(
        tester,
        // Leave room for the default host below the collapsed header.
        size: const Size(390, 600),
        hosts: [
          projectHost(
            1,
            'Studio',
            projects: [for (final name in names) project(name)],
          ),
        ],
        live: [
          for (final name in names)
            LiveProject(1, name, [
              for (var i = 0; i < 6; i++) _window(i, '$name $i'),
            ]),
        ],
      );
      final position = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      final header = find.widgetWithText(InkWell, 'omega');
      double top() => tester.getTopLeft(header).dy;
      final viewport = tester.getTopLeft(find.byType(CustomScrollView)).dy;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      final full = position.maxScrollExtent;
      expect(top(), closeTo(viewport, 0.01));
      expect(tester.getTopLeft(find.text('omega 0')).dy, lessThan(viewport));

      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(top(), closeTo(viewport, 0.01));
      // The space that holds it there never scrolls further.
      expect(position.maxScrollExtent, closeTo(position.pixels, 0.01));

      // Scrolling back uses the space up, and the rows follow the finger.
      position.jumpTo(position.pixels - 100);
      await tester.pumpAndSettle();
      expect(top(), closeTo(viewport + 100, 0.01));
      expect(position.maxScrollExtent, closeTo(position.pixels, 0.01));

      // It holds a header in the middle of the screen as well.
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(position.maxScrollExtent, closeTo(full, 0.01));
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(top(), closeTo(viewport + 100, 0.01));
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(position.maxScrollExtent, lessThan(position.viewportDimension));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a long host name leaves room for the project on a wide '
        'screen', (tester) async {
      await pump(
        tester,
        size: const Size(2560, 900),
        hosts: [
          projectHost(1, 'studio-' * 30, projects: [project('app')]),
        ],
        collapsed: ['app'],
      );
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.text('app')).width, greaterThan(300));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'Inbox groups every project window before the regular five-row cutoff',
      (tester) async {
        TmuxWindow item(int index, String name, MuxTaskStatus status) =>
            TmuxWindow(
              id: '@$index',
              index: index,
              name: name,
              isActive: false,
              taskStatus: status,
            );
        final home = await pump(
          tester,
          live: [
            LiveProject(1, 'app', [
              _window(0, 'Selected'),
              for (var i = 1; i <= 5; i++)
                item(i, 'Check $i', MuxTaskStatus.watching),
              item(6, 'Merged change', MuxTaskStatus.settled),
              item(7, 'Review release', MuxTaskStatus.needsInput),
            ]),
            LiveProject(1, 'docs', [
              item(0, 'Publish guide', MuxTaskStatus.watching),
            ]),
          ],
        );
        expect(find.text('3 more windows'), findsOneWidget);
        expect(find.text('Review release'), findsNothing);
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
        expect(find.text('3 more windows'), findsNothing);
        expect(find.text('Review release'), findsOneWidget);
        expect(find.text('Selected'), findsOneWidget);
        expect(find.text('Working'), findsNWidgets(2));
        expect(find.text('Settled'), findsOneWidget);
        expect(find.text('Check 1'), findsNothing);
        expect(find.text('Merged change'), findsNothing);
        expect(find.text('Publish guide'), findsNothing);
        await tester.tap(find.text('Working').first);
        await tester.pumpAndSettle();
        expect(find.text('Check 5'), findsOneWidget);
        expect(find.text('Publish guide'), findsNothing);
        await tester.tap(find.text('Working').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settled'));
        await tester.pumpAndSettle();
        expect(find.text('Merged change'), findsOneWidget);
        expect(
          await SettingsService(home.db).getBool(SettingKeys.muxInboxView),
          isTrue,
        );
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
        expect(find.text('3 more windows'), findsOneWidget);
        expect(find.text('Working'), findsNothing);
        expect(find.text('Settled'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'collapsed project Inbox counts agent requests without duplicating live alerts',
      (tester) async {
        await pump(
          tester,
          collapsed: ['app'],
          live: [
            const LiveProject(1, 'app', [
              TmuxWindow(
                id: '@1',
                index: 1,
                name: 'Release',
                isActive: false,
                taskStatus: MuxTaskStatus.needsInput,
              ),
              TmuxWindow(
                id: '@2',
                index: 2,
                name: 'Approval',
                isActive: false,
                taskStatus: MuxTaskStatus.needsInput,
                programStatus: TerminalProgramStatus(
                  state: TerminalProgramState.blocked,
                  kind: TerminalProgramBlockedKind.permission,
                ),
              ),
              TmuxWindow(
                id: '@3',
                index: 3,
                name: 'Deploy',
                isActive: false,
                taskStatus: MuxTaskStatus.needsInput,
                nativeAcpBridgeId: 'bridge',
                nativeAcpProviderId: 'builtin:claude-code',
                nativeAcpSessionId: 'main',
              ),
              TmuxWindow(
                id: '@4',
                index: 4,
                name: 'Plan',
                isActive: false,
                taskStatus: MuxTaskStatus.needsInput,
                nativeAcpBridgeId: 'other',
                nativeAcpProviderId: 'builtin:claude-code',
              ),
            ]),
          ],
          chats: [
            fakeAcpSession(
              key: AcpSessionKey.of(
                hostId: 1,
                providerId: 'builtin:claude-code',
                bridgeId: 'bridge',
                acpSessionId: 'main',
              ),
              pendingPermissions: [
                AcpPendingPermission(
                  requestKey: 'deploy',
                  sessionId: 'main',
                  toolCallId: 'deploy',
                  options: const [],
                  requestedAt: DateTime(2026),
                ),
              ],
            ),
          ],
        );
        expect(find.bySemanticsLabel(RegExp('2 windows need')), findsOne);
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel(RegExp('4 windows need')), findsOne);
        expect(find.text('Release'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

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
        await pump(tester, windows: 8, size: size, pinned: ['docs']);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('app'));
        await tester.pumpAndSettle();
        expect(find.text('window 0'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('app'));
        await tester.pumpAndSettle();
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });
}
