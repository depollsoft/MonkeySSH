// ignore_for_file: public_member_api_docs, directives_ordering, avoid_redundant_argument_values

import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/notification_navigation.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/domain/models/acp_native_preview.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_preview.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/agent_worktree_registry.dart';
import 'package:monkeyssh/domain/services/agent_worktree_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/hidden_agent_tools.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_osc_color_overrides.dart';
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/screens/snippet_edit_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_native_badge.dart';
import 'package:monkeyssh/presentation/widgets/keyboard_list_navigation.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/agent_worktree_removal.dart';
import 'package:monkeyssh/presentation/widgets/ai_session_picker.dart';
import 'package:monkeyssh/presentation/widgets/connection_preview_snippet.dart';
import 'package:monkeyssh/presentation/widgets/display_fold.dart';
import 'package:monkeyssh/presentation/widgets/mono_header_title.dart';
import 'package:monkeyssh/presentation/widgets/panel_header.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';
import 'package:xterm/xterm.dart' hide TerminalThemes;

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/fake_agent_worktree.dart';

import '../support/settings_import_test_helpers.dart'
    show FakeAuthService, MockAuthStateNotifier;
import '../helpers/tooltip_finder.dart';
import 'home_screen_projects_cases.dart';

MockMonkeyMuxService _homeMonkeyMuxService() {
  final service = MockMonkeyMuxService();
  when(() => service.watchWindowStatusChanges(any(), any()))
      .thenAnswer((_) => _idleWindowChanges());
  return service;
}

Stream<TmuxWindowChangeEvent> _idleWindowChanges() {
  // Keep cancellation futures in the widget test's fake-async zone. Empty
  // streams and broadcast controllers can return a cached root-zone future.
  final controller = StreamController<TmuxWindowChangeEvent>(
    onCancel: () async {},
  );
  addTearDown(controller.close);
  return controller.stream;
}

class _CountingSettingsService extends SettingsService {
  _CountingSettingsService(super.db);

  int preferenceReads = 0;
  int presetSubscriptions = 0;

  @override
  Future<Map<String, dynamic>?> getJson(String key) {
    if (key == SettingKeys.agentLaunchPresets ||
        key == SettingKeys.hostCliLaunchPreferences) {
      preferenceReads++;
    }
    return super.getJson(key);
  }

  @override
  Stream<String?> watchString(String key) {
    if (key == SettingKeys.agentLaunchPresets) presetSubscriptions++;
    return super.watchString(key);
  }
}

class _TestActiveSessionsNotifier extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{};

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;

  @override
  List<int> getConnectionsForHost(int hostId) => const [];

  @override
  ActiveConnection? getActiveConnection(int connectionId) => null;
}

class _MutableActiveSessionsNotifier extends ActiveSessionsNotifier {
  _MutableActiveSessionsNotifier({
    List<ActiveConnection> initialConnections = const <ActiveConnection>[],
    List<SshSession> initialSessions = const <SshSession>[],
  }) {
    _connections.addEntries(
      initialConnections.map(
        (connection) => MapEntry(connection.connectionId, connection),
      ),
    );
    _sessions.addEntries(
      initialSessions.map((session) => MapEntry(session.connectionId, session)),
    );
  }

  final Map<int, ActiveConnection> _connections = <int, ActiveConnection>{};
  final Map<int, SshSession> _sessions = <int, SshSession>{};
  final disconnectedConnectionIds = <int>[];
  final closedHostIds = <int>[];

  @override
  void dismissLostConnectionsOfHost(int hostId) => closedHostIds.add(hostId);

  @override
  Future<void> disconnect(int connectionId) async {
    disconnectedConnectionIds.add(connectionId);
  }

  @override
  Map<int, SshConnectionState> build() => {
    for (final connection in _connections.values)
      connection.connectionId: connection.state,
  };

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;

  @override
  List<int> getConnectionsForHost(int hostId) => _connections.values
      .where((connection) => connection.hostId == hostId)
      .map((connection) => connection.connectionId)
      .toList(growable: false);

  @override
  ActiveConnection? getActiveConnection(int connectionId) {
    // Production reads notifier state here, which Riverpod forbids in selectors.
    if (!state.containsKey(connectionId)) return null;
    return _connections[connectionId];
  }

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  List<ActiveConnection> getActiveConnections() =>
      _connections.values.toList(growable: false);

  @override
  void updateConnectionSessionTitle(int connectionId, String? sessionTitle) {
    final existing = _connections[connectionId];
    if (existing == null) return;
    final normalizedTitle = sessionTitle?.trim();
    final nextSessionTitle = normalizedTitle == null || normalizedTitle.isEmpty
        ? null
        : normalizedTitle;
    if (existing.sessionTitle == nextSessionTitle) return;
    _connections[connectionId] = ActiveConnection(
      connectionId: existing.connectionId,
      hostId: existing.hostId,
      state: existing.state,
      createdAt: existing.createdAt,
      config: existing.config,
      preview: existing.preview,
      previewSnapshot: existing.previewSnapshot,
      terminalTheme: existing.terminalTheme,
      sessionTitle: nextSessionTitle,
      windowTitle: existing.windowTitle,
      iconName: existing.iconName,
      workingDirectory: existing.workingDirectory,
      shellStatus: existing.shellStatus,
      lastExitCode: existing.lastExitCode,
      remoteMuxBackend: existing.remoteMuxBackend,
      remoteMuxSessionName: existing.remoteMuxSessionName,
      terminalThemeLightId: existing.terminalThemeLightId,
      terminalThemeDarkId: existing.terminalThemeDarkId,
    );
    state = {...state};
  }

  void setActiveConnections(List<ActiveConnection> connections) {
    _connections
      ..clear()
      ..addEntries(
        connections.map(
          (connection) => MapEntry(connection.connectionId, connection),
        ),
      );
    state = {
      for (final connection in connections)
        connection.connectionId: connection.state,
    };
  }

  void setSessions(List<SshSession> sessions) {
    _sessions
      ..clear()
      ..addEntries(
        sessions.map((session) => MapEntry(session.connectionId, session)),
      );
    state = {...state};
  }

  /// Updates the live preview metadata for [connection] and bumps only its
  /// preview revision without replacing [activeSessionsProvider.state].
  void updatePreviewOnly(ActiveConnection connection) {
    _connections[connection.connectionId] = connection;
    ref
        .read(connectionPreviewRevisionProvider.notifier)
        .bump(connection.connectionId);
  }
}

class _RecordingTerminalPage extends StatefulWidget {
  const _RecordingTerminalPage({
    required this.route,
    required this.openedRoutes,
  });

  final String route;
  final List<String> openedRoutes;

  @override
  State<_RecordingTerminalPage> createState() => _RecordingTerminalPageState();
}

class _RecordingTerminalPageState extends State<_RecordingTerminalPage> {
  @override
  void initState() {
    super.initState();
    widget.openedRoutes.add(widget.route);
  }

  @override
  Widget build(BuildContext context) =>
      Scaffold(body: Text('Terminal ${widget.route}'));
}

class _TerminalThemeOverridePage extends ConsumerStatefulWidget {
  const _TerminalThemeOverridePage();

  @override
  ConsumerState<_TerminalThemeOverridePage> createState() =>
      _TerminalThemeOverridePageState();
}

class _TerminalThemeOverridePageState
    extends ConsumerState<_TerminalThemeOverridePage> {
  final Object _overrideOwner = Object();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      ref
          .read(terminalAppThemeOverrideProvider.notifier)
          .activeOverride = TerminalAppThemeOverride(
        owner: _overrideOwner,
        darkThemeId: 'active-terminal-theme',
        lightThemeId: 'active-terminal-theme',
      );
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Text('Terminal route'));
}

class _ThemeOverrideTestApp extends ConsumerWidget {
  const _ThemeOverrideTestApp({required this.router});

  final GoRouter router;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasTerminalOverride =
        ref.watch(terminalAppThemeOverrideProvider) != null;
    final onSurface = hasTerminalOverride ? Colors.white : Colors.black;
    final surface = hasTerminalOverride ? Colors.black : Colors.white;
    final colorScheme = ColorScheme.light(
      primary: Colors.blue,
      surface: surface,
      onSurface: onSurface,
    );
    final textTheme = TextTheme(
      titleMedium: TextStyle(color: onSurface),
      bodyMedium: TextStyle(color: onSurface),
      labelMedium: TextStyle(color: onSurface),
    );

    return MediaQuery(
      data: const MediaQueryData(size: Size(400, 800)),
      child: MaterialApp.router(
        theme: ThemeData(
          colorScheme: colorScheme,
          scaffoldBackgroundColor: surface,
          textTheme: textTheme,
        ),
        routerConfig: router,
      ),
    );
  }
}

Host _buildHost({
  required int id,
  required String label,
  required int sortOrder,
  String? autoConnectCommand,
  String? tmuxSessionName,
  String? tmuxExtraFlags,
  RemoteMuxBackend? remoteMuxBackend,
  String? tags,
  String? terminalThemeLightId,
  String? terminalThemeDarkId,
}) => Host(
  id: id,
  label: label,
  hostname: '$label.example.com',
  port: 22,
  username: 'root',
  password: null,
  keyId: null,
  groupId: null,
  jumpHostId: null,
  isFavorite: false,
  color: null,
  notes: null,
  tags: tags,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoForwardPorts: false,
  lastConnectedAt: null,
  terminalThemeLightId: terminalThemeLightId,
  terminalThemeDarkId: terminalThemeDarkId,
  terminalFontFamily: null,
  autoConnectCommand: autoConnectCommand,
  autoConnectSnippetId: null,
  autoConnectRequiresConfirmation: false,
  tmuxSessionName: tmuxSessionName,
  tmuxWorkingDirectory: null,
  tmuxExtraFlags: tmuxExtraFlags,
  remoteMuxBackend: remoteMuxBackend?.storageValue,
  sortOrder: sortOrder,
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

/// A display pose with a system vertical bar: the window size, its safe area,
/// the bar, and the fold.
typedef _DuoPose = ({
  Size size,
  EdgeInsets padding,
  SystemVerticalBar bar,
  List<DisplayFeature> features,
});

ActiveConnection _buildActiveConnection({
  required int connectionId,
  required int hostId,
  SshConnectionState state = SshConnectionState.connected,
  String? preview,
  TerminalPreviewSnapshot? previewSnapshot,
  AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot,
  TerminalThemeData? terminalTheme,
  TerminalOscColorOverridesSnapshot? terminalColorOverrides,
  String? sessionTitle,
  String? windowTitle,
  String? iconName,
  Uri? workingDirectory,
  RemoteMuxBackend? remoteMuxBackend,
  String? remoteMuxSessionName,
}) => ActiveConnection(
  connectionId: connectionId,
  hostId: hostId,
  state: state,
  createdAt: DateTime(2026),
  config: const SshConnectionConfig(
    hostname: 'alpha.example.com',
    port: 22,
    username: 'root',
  ),
  preview: preview,
  previewSnapshot: previewSnapshot,
  nativeAcpPreviewSnapshot: nativeAcpPreviewSnapshot,
  terminalTheme: terminalTheme,
  terminalColorOverrides: terminalColorOverrides,
  sessionTitle: sessionTitle,
  windowTitle: windowTitle,
  iconName: iconName,
  workingDirectory: workingDirectory,
  remoteMuxBackend: remoteMuxBackend,
  remoteMuxSessionName: remoteMuxSessionName,
);

SshSession _badgeSession({int hostId = 1}) => SshSession(
  connectionId: 7,
  hostId: hostId,
  client: MockSshClient(),
  config: _buildActiveConnection(connectionId: 7, hostId: hostId).config,
);

TerminalPreviewSnapshot _buildStyledPreviewSnapshot() {
  final terminal = Terminal(maxLines: 100)..write('\x1b[31mready\x1b[0m');
  return SshSession.buildTerminalPreviewSnapshot(terminal)!;
}

const _proMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.pro(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

void main() {
  setUpAll(() {
    registerFallbackValue(<int>[]);
    registerFallbackValue(MockSshSession());
    registerFallbackValue(MonetizationFeature.agentLaunchPresets);
  });

  registerHomeProjectsCases();

  Widget buildMobileHomeScreen({
    required AppDatabase db,
    required List overrides,
    Size size = const Size(400, 800),
    HomeScreenTab initialTab = HomeScreenTab.hosts,
    Widget? child,
    bool stubLaunchPresets = true,
    MediaQueryData mediaQueryData = const MediaQueryData(),
  }) => ProviderScope(
    overrides: [
      databaseProvider.overrideWithValue(db),
      // Badge tests control presets independently of Drift's stream lifecycle.
      if (stubLaunchPresets)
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
      ...overrides,
    ],
    child: MediaQuery(
      data: mediaQueryData.copyWith(size: size),
      child: child ?? MaterialApp(home: HomeScreen(initialTab: initialTab)),
    ),
  );

  testWidgets('a themed primary session alone keeps the normal host preview', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final host =
        _buildHost(
          id: 1,
          label: 'Studio',
          sortOrder: 0,
          tmuxSessionName: 'main',
          remoteMuxBackend: RemoteMuxBackend.tmux,
        ).copyWith(
          projectDirectories: Value(
            encodeHostProjects([], primary: (light: null, dark: 'midnight')),
          ),
        );
    final sessions = _MutableActiveSessionsNotifier(
      initialConnections: [
        _buildActiveConnection(connectionId: 1, hostId: 1, preview: 'ready'),
      ],
    );
    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessions),
          allHostsProvider.overrideWith((ref) => Stream.value([host])),
        ],
        child: const MaterialApp(home: Scaffold(body: HostsPanel())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Projects'), findsNothing);
    expect(find.text('main'), findsNothing);
    expect(find.byType(ConnectionPreviewStack), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HostsPanel)),
    );
    expect(container.read(previewedConnectionsProvider).contains(1), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'host projects show one shared SSH connection and route by workspace',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final host =
          _buildHost(
            id: 1,
            label: 'Alpha',
            sortOrder: 0,
            tmuxSessionName: 'app',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ).copyWith(
            tmuxWorkingDirectory: const Value('~/src/app'),
            projectDirectories: const Value(
              '[{"name":"api & docs","directory":"~/src/api"}]',
            ),
          );
      final client = MockSshClient();
      final connections = [
        for (final (index, project) in ['app', 'api & docs'].indexed)
          _buildActiveConnection(
            connectionId: index + 1,
            hostId: 1,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            remoteMuxSessionName: project,
          ),
      ];
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: connections,
        initialSessions: [
          for (final connection in connections)
            SshSession(
              connectionId: connection.connectionId,
              hostId: 1,
              client: client,
              config: connection.config,
            ),
        ],
      );
      final routes = <String>[];
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: HostsPanel()),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (_, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: routes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('app'), findsNothing);
      expect(find.text('~/src/app'), findsNothing);
      expect(find.text('api & docs'), findsOneWidget);
      expect(find.text('1 SSH connection'), findsOneWidget);
      // Matching workspace names on independent logins don't resume projects.
      expect(find.text('Resume'), findsNothing);
      sessions.setSessions([
        for (final (i, connection) in connections.indexed)
          SshSession(
            connectionId: connection.connectionId,
            hostId: 1,
            client: client,
            config: connection.config,
            project: host.projects[i],
            projectBackend: host.projectBackend,
          ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Resume'), findsNWidgets(2));
      await tester.tap(find.text('~/src/api'));
      await tester.pumpAndSettle();
      expect(Uri.parse(routes.single).queryParameters, {
        'project': 'api & docs',
      });
      router.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Alpha'));
      await tester.pumpAndSettle();
      expect(routes.last, '/terminal/1?project=app');
      await tester.pumpWidget(const SizedBox());
    },
  );

  group('project actions', () {
    late MockTmuxService tmux;
    late MockMonkeyMuxService mux;
    ActiveConnection attached(int id, String name) => _buildActiveConnection(
      connectionId: id,
      hostId: 1,
      remoteMuxBackend: RemoteMuxBackend.monkeyMux,
      remoteMuxSessionName: name,
    );
    // The first two terminals have switched workspaces. A third independent
    // login with the same workspace name does not belong to the project.
    final connections = [
      attached(1, 'api'),
      attached(2, 'app'),
      attached(3, 'api'),
    ];

    Future<_MutableActiveSessionsNotifier> pumpProjects(
      WidgetTester tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final host =
          _buildHost(
            id: 1,
            label: 'Studio',
            sortOrder: 0,
            tmuxSessionName: 'app',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ).copyWith(
            projectDirectories: const Value(
              '[{"name":"api","directory":"/api"},{"name":"docs","directory":"/docs"}]',
            ),
          );
      final shared = MockSshClient();
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: connections,
        initialSessions: [
          for (final (i, connection) in connections.indexed)
            SshSession(
              connectionId: connection.connectionId,
              hostId: host.id,
              client: i == 2 ? MockSshClient() : shared,
              config: connection.config,
              project: i == 2 ? null : host.projects[i],
              projectBackend: i == 2 ? null : host.projectBackend,
            ),
        ],
      );
      tmux = MockTmuxService();
      mux = _homeMonkeyMuxService();
      when(() => tmux.clearCache(any())).thenAnswer((_) async {});
      when(() => mux.clearCache(any())).thenAnswer((_) async {});
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            tmuxServiceProvider.overrideWithValue(tmux),
            monkeyMuxServiceProvider.overrideWithValue(mux),
          ],
          child: const MaterialApp(home: Scaffold(body: HostsPanel())),
        ),
      );
      await tester.pumpAndSettle();
      return sessions;
    }

    testWidgets('long press disconnects only the selected live workspace', (
      tester,
    ) async {
      final sessions = await pumpProjects(tester);
      expect(find.text('Resume'), findsNWidgets(2));
      await tester.longPress(find.text('/api'));
      await tester.pumpAndSettle();
      expect(find.text('Disconnect project'), findsOneWidget);
      expect(find.text('Disconnect all'), findsNothing);
      expect(sessions.disconnectedConnectionIds, isEmpty);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, isEmpty);

      await tester.longPress(find.text('api'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [1]);
      verify(() => tmux.clearCache(1)).called(1);
      verify(() => mux.clearCache(1)).called(1);

      sessions.setActiveConnections(connections.skip(1).toList());
      await tester.pumpAndSettle();
      expect(find.text('Resume'), findsOneWidget);
      await tester.longPress(find.text('api'));
      await tester.pumpAndSettle();
      expect(find.text('Connect'), findsOneWidget);
      expect(find.text('Disconnect project'), findsNothing);
      expect(find.text('Disconnect all'), findsNothing);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Studio'));
      await tester.pumpAndSettle();
      expect(find.text('Disconnect all'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('the host menu can disconnect just its primary workspace', (
      tester,
    ) async {
      final sessions = await pumpProjects(tester);
      await tester.longPress(find.text('Studio'));
      await tester.pumpAndSettle();
      expect(find.text('Disconnect all'), findsOneWidget);
      await tester.tap(find.text('Disconnect “app”'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [2]);
      verify(() => tmux.clearCache(2)).called(1);
      verify(() => mux.clearCache(2)).called(1);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    for (final clearingMux in [false, true]) {
      testWidgets(
        'project switch during cache cleanup (MonkeyMux=$clearingMux)',
        (tester) async {
          final sessions = await pumpProjects(tester);
          final gate = Completer<void>();
          if (clearingMux) {
            when(() => mux.clearCache(1)).thenAnswer((_) => gate.future);
          } else {
            when(() => tmux.clearCache(1)).thenAnswer((_) => gate.future);
          }
          await tester.longPress(find.text('api'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Disconnect project'));
          await tester.pumpAndSettle();
          verify(() => tmux.clearCache(1)).called(1);
          if (clearingMux) verify(() => mux.clearCache(1)).called(1);
          sessions.setActiveConnections([
            attached(1, 'docs'),
            ...connections.skip(1),
          ]);
          gate.complete();
          await tester.pumpAndSettle();
          expect(sessions.disconnectedConnectionIds, isEmpty);
          if (!clearingMux) verifyNever(() => mux.clearCache(1));
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets('right click ignores a workspace that has since changed', (
      tester,
    ) async {
      final sessions = await pumpProjects(tester);
      // Do not disconnect a terminal that switched workspaces while the
      // project menu was open.
      final click = await tester.startGesture(
        tester.getCenter(find.text('api')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump(const Duration(milliseconds: 200));
      await click.up();
      await tester.pumpAndSettle();
      expect(find.text('Disconnect all'), findsNothing);
      sessions.setActiveConnections([
        attached(1, 'docs'),
        ...connections.skip(1),
      ]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect project'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, isEmpty);
      verifyNever(() => tmux.clearCache(any()));
      verifyNever(() => mux.clearCache(any()));

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('multiple attachments offer individual disconnect actions', (
      tester,
    ) async {
      final sessions = await pumpProjects(tester);
      sessions.setActiveConnections([
        connections.first,
        attached(2, 'api'),
        connections.last,
      ]);
      await tester.pumpAndSettle();
      await tester.longPress(find.text('api'));
      await tester.pumpAndSettle();
      expect(find.text('Disconnect #1'), findsOneWidget);
      expect(find.text('Disconnect #3'), findsNothing);
      await tester.tap(find.text('Disconnect #2'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [2]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('a plain project stays resumable after starting tmux manually', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final host = _buildHost(id: 1, label: 'Studio', sortOrder: 0).copyWith(
      projectDirectories: const Value(
        '[{"name":"api","directory":"/src/api"}]',
      ),
    );
    final connection = _buildActiveConnection(
      connectionId: 1,
      hostId: host.id,
      remoteMuxBackend: RemoteMuxBackend.tmux,
      remoteMuxSessionName: 'manual',
    );
    final sessions = _MutableActiveSessionsNotifier(
      initialConnections: [connection],
      initialSessions: [
        SshSession(
            connectionId: 1,
            hostId: host.id,
            client: MockSshClient(),
            config: connection.config,
            project: host.projects.single,
          )
          ..remoteMuxBackend = RemoteMuxBackend.tmux
          ..remoteMuxSessionName = 'manual',
      ],
    );
    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessions),
          allHostsProvider.overrideWith((ref) => Stream.value([host])),
        ],
        child: const MaterialApp(home: Scaffold(body: HostsPanel())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('/src/api'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
    await tester.longPress(find.text('/src/api'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disconnect project'));
    await tester.pumpAndSettle();
    expect(sessions.disconnectedConnectionIds, [1]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'Connections groups a restored login as soon as a project claims its ID',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final client = MockSshClient();
      final connection = _buildActiveConnection(connectionId: 1, hostId: 1);
      SshSession restored({HostProject? project}) => SshSession(
        connectionId: connection.connectionId,
        hostId: connection.hostId,
        client: client,
        config: connection.config,
        isAutoRestored: true,
        project: project,
      );
      final before = restored();
      final claimed = restored(
        project: const HostProject(name: 'api', directory: '~/api'),
      );
      final tmux = MockTmuxService();
      for (final login in [before, claimed]) {
        when(() => tmux.currentSessionName(login))
            .thenAnswer((_) async => null);
      }
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: [connection],
        initialSessions: [before],
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          initialTab: HomeScreenTab.connections,
          overrides: [
            tmuxServiceProvider.overrideWithValue(tmux),
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Studio', sortOrder: 0),
              ]),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('1 project'), findsNothing);
      sessions.setSessions([claimed]);
      await tester.pumpAndSettle();
      expect(find.text('1 project'), findsOneWidget);
      expect(find.text('~/api'), findsOneWidget);
      expect(findTooltip('Close project'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Connections groups only projects on the same SSH client and scopes close actions',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(400, 1000);
      addTearDown(tester.view.reset);
      final shared = MockSshClient();
      final standalone = MockSshClient();
      final connections = [
        for (final id in [1, 2, 3])
          _buildActiveConnection(
            connectionId: id,
            hostId: 1,
            preview: 'output $id',
          ),
      ];
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: connections,
        initialSessions: [
          for (final c in connections)
            SshSession(
              connectionId: c.connectionId,
              hostId: 1,
              client: c.connectionId == 2 ? standalone : shared,
              config: c.config,
              project: c.connectionId == 3
                  ? const HostProject(name: 'api', directory: '~/api')
                  : const HostProject(name: 'app', directory: '~/app'),
            ),
        ],
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          initialTab: HomeScreenTab.connections,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Studio', sortOrder: 0),
              ]),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Studio'), findsNWidgets(2));
      expect(find.text('2 projects'), findsOneWidget);
      expect(find.text('1 project'), findsOneWidget);
      expect(find.text('#1'), findsOneWidget);
      expect(find.text('#2'), findsOneWidget);
      expect(find.text('#3'), findsNothing);
      expect(find.text('Connection #1'), findsNothing);
      expect(
        tester.getTopLeft(find.text('~/api')).dy,
        lessThan(tester.getTopLeft(find.text('1 project')).dy),
      );
      await tester.tap(find.byKey(const ValueKey('connection-disconnect-3')));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [3]);
      expect(sessions.closedHostIds, isEmpty);
      sessions.disconnectedConnectionIds.clear();
      await tester.tap(findTooltip('Connection actions').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect all projects'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [1, 3]);
      expect(sessions.closedHostIds, [1]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Connections groups a default shell sharing an SSH client with a project and scopes close actions',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(400, 1000);
      addTearDown(tester.view.reset);
      final shared = MockSshClient();
      final standalone = MockSshClient();
      final connections = [
        for (final id in [1, 2, 3])
          _buildActiveConnection(
            connectionId: id,
            hostId: 1,
            preview: 'output $id',
          ),
      ];
      final initialSessions = [
        SshSession(
          connectionId: 1,
          hostId: 1,
          client: shared,
          config: connections[0].config,
          canShareWithProjects: true,
        ),
        SshSession(
          connectionId: 2,
          hostId: 1,
          client: standalone,
          config: connections[1].config,
        ),
        SshSession(
          connectionId: 3,
          hostId: 1,
          client: shared,
          config: connections[2].config,
          project: const HostProject(name: 'api', directory: '~/api'),
        ),
      ];
      final tmux = MockTmuxService();
      when(() => tmux.clearCache(any())).thenAnswer((_) async {});
      for (final login in initialSessions) {
        when(() => tmux.currentSessionName(login))
            .thenAnswer((_) async => null);
      }
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: connections,
        initialSessions: initialSessions,
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          initialTab: HomeScreenTab.connections,
          overrides: [
            tmuxServiceProvider.overrideWithValue(tmux),
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Studio', sortOrder: 0),
              ]),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('2 sessions'), findsOneWidget);
      expect(find.text('Shell'), findsOneWidget);
      expect(find.text('~'), findsOneWidget);
      expect(find.text('api'), findsOneWidget);
      expect(findTooltip('Close shell'), findsOneWidget);
      expect(findTooltip('Close project'), findsOneWidget);
      expect(find.text('#2'), findsOneWidget);
      sessions.updatePreviewOnly(
        _buildActiveConnection(
          connectionId: 1,
          hostId: 1,
          preview: 'output 1',
          workingDirectory: Uri.parse('file:///srv/app'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('connection-header-1')),
          matching: find.text('/srv/app'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('connection-disconnect-1')));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [1]);
      sessions.disconnectedConnectionIds.clear();
      await tester.tap(findTooltip('Connection actions').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Disconnect all'));
      await tester.pumpAndSettle();
      expect(sessions.disconnectedConnectionIds, [1, 3]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final tab in [HomeScreenTab.hosts, HomeScreenTab.keys]) {
    testWidgets(
      '${tab.name} export shows unreadable secrets without reporting an error',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final host = _buildHost(id: 1, label: 'Alpha', sortOrder: 0);
        final key = SshKey(
          id: 1,
          name: 'Alpha key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 test',
          privateKey: '',
          fingerprint: 'SHA256:test',
          createdAt: DateTime(2026),
        );
        final transferService = MockSecureTransferService();
        final message = tab == HomeScreenTab.hosts
            ? 'Cannot export: re-enter the password for host "Alpha".'
            : 'Cannot export: re-enter the private key for SSH key "Alpha key".';
        final createPayload = tab == HomeScreenTab.hosts
            ? () => transferService.createHostPayload(
                host: host,
                transferPassphrase: 'transfer-passphrase',
                includeReferencedKey: false,
              )
            : () => transferService.createKeyPayload(
                key: key,
                transferPassphrase: 'transfer-passphrase',
              );
        when(createPayload)
            .thenAnswer((_) async => throw FormatException(message));
        final billing = MockMonetizationService();
        when(() => billing.currentState).thenReturn(_proMonetizationState);
        when(
          () => billing.canUseFeature(MonetizationFeature.encryptedTransfers),
        ).thenAnswer((_) async => true);
        try {
          await tester.pumpWidget(
            buildMobileHomeScreen(
              db: db,
              initialTab: tab,
              overrides: [
                activeSessionsProvider.overrideWith(
                  _TestActiveSessionsNotifier.new,
                ),
                allHostsProvider.overrideWith((ref) => Stream.value([host])),
                allKeysProvider.overrideWith((ref) => Stream.value([key])),
                authServiceProvider.overrideWithValue(FakeAuthService()),
                authStateProvider.overrideWith(MockAuthStateNotifier.new),
                secureTransferServiceProvider.overrideWithValue(
                  transferService,
                ),
                monetizationServiceProvider.overrideWithValue(billing),
                monetizationStateProvider.overrideWith(
                  (ref) => Stream.value(_proMonetizationState),
                ),
              ],
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          if (tab == HomeScreenTab.hosts) {
            await tester.tap(findTooltip('Host actions'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            await tester.tap(find.text('Export Encrypted File (Pro)'));
          } else {
            await tester.tap(findTooltip('Key actions'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Export encrypted'));
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsOneWidget);
          await tester.enterText(
            find.widgetWithText(TextField, 'Transfer passphrase'),
            'transfer-passphrase',
          );
          final reportedErrors = <FlutterErrorDetails>[];
          final originalOnError = FlutterError.onError;
          addTearDown(() => FlutterError.onError = originalOnError);
          FlutterError.onError = reportedErrors.add;
          try {
            await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
            await tester.pump();
            // Exercise a frame during dismissal, when the TextField still needs
            // its controller, then finish the dialog and SnackBar animations.
            await tester.pump(const Duration(milliseconds: 100));
            await tester.pump(const Duration(milliseconds: 200));
            await tester.pump();
          } finally {
            FlutterError.onError = originalOnError;
          }

          expect(
            reportedErrors,
            isEmpty,
            reason: reportedErrors.map((error) => error.toString()).join('\n'),
          );

          verify(createPayload).called(1);
          expect(find.widgetWithText(SnackBar, message), findsOneWidget);
          expect(find.text('Export failed. Try again.'), findsNothing);
          expect(find.byType(AlertDialog), findsNothing);
          expect(find.byType(HomeScreen), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          // Pump cleanup inside the test's fake async zone, before database
          // teardown, and resolve any dialog left open by a failed assertion.
          final navigators = find.byType(Navigator);
          if (navigators.evaluate().isNotEmpty) {
            tester
                .state<NavigatorState>(navigators)
                .popUntil((route) => route.isFirst);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
      timeout: const Timeout(Duration(seconds: 30)),
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('navigating to a tab selects it after a manual switch', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    late GoRouter router;
    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(_TestActiveSessionsNotifier.new),
          allHostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
          authServiceProvider.overrideWithValue(FakeAuthService()),
          authStateProvider.overrideWith(MockAuthStateNotifier.new),
        ],
        child: Consumer(
          builder: (context, ref, _) => MaterialApp.router(
            routerConfig: router = ref.watch(routerProvider),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    HomeScreenTab selectedTab() =>
        HomeScreenTab.values[tester
            .widget<NavigationBar>(
              find.byType(NavigationBar, skipOffstage: false),
            )
            .selectedIndex];
    Future<void> tapTab(String label) async {
      await tester.tap(find.widgetWithText(NavigationDestination, label));
      await settle();
    }

    await settle();
    router.go(buildTmuxAlertHomeLocation());
    await settle();
    expect(selectedTab(), HomeScreenTab.connections);

    // A page opened over home and closed again leaves the tab alone.
    await tapTab('Keys');
    unawaited(router.push<void>('/terminal/none'));
    await settle();
    expect(selectedTab(), HomeScreenTab.keys);

    // Both with that page above home and from home itself.
    router.go(buildTmuxAlertHomeLocation());
    await settle();
    expect(selectedTab(), HomeScreenTab.connections);
    await tapTab('Hosts');
    router.go(buildTmuxAlertHomeLocation());
    await settle();
    expect(selectedTab(), HomeScreenTab.connections);

    // Going home without naming a tab keeps the one the user switched to.
    router.go(buildHomeTabLocation('hosts'));
    await settle();
    await tapTab('Keys');
    router.go('/');
    await settle();
    expect(selectedTab(), HomeScreenTab.keys);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  group('HomeScreen mobile insets', () {
    const systemNavigationBarHeight = 24.0;
    const staleKeyboardInset = 240.0;
    const insetMediaQueryData = MediaQueryData(
      padding: EdgeInsets.zero,
      viewPadding: EdgeInsets.only(bottom: systemNavigationBarHeight),
      viewInsets: EdgeInsets.only(bottom: staleKeyboardInset),
    );

    testWidgets('keeps navigation destinations above the system bar', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          mediaQueryData: insetMediaQueryData,
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value(const <Host>[]),
            ),
          ],
        ),
      );
      await tester.pump();

      final scaffoldRect = tester.getRect(find.byType(Scaffold).first);
      final hostsDestinationRect = tester.getRect(find.text('Hosts').last);

      expect(
        hostsDestinationRect.bottom,
        lessThanOrEqualTo(scaffoldRect.bottom - systemNavigationBarHeight),
      );
    });

    testWidgets('does not shrink the home content for a stale keyboard inset', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          mediaQueryData: insetMediaQueryData,
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value(const <Host>[]),
            ),
          ],
        ),
      );
      await tester.pump();

      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
      final bodyRect = tester.getRect(find.byWidget(scaffold.body!));
      final navigationBarRect = tester.getRect(find.byType(NavigationBar));

      expect(bodyRect.bottom, closeTo(navigationBarRect.top, 0.01));
    });

    // iPhone Duo lays the status bar and camera out in a strip along one side.
    const sideStripPadding = EdgeInsets.only(right: 84, bottom: 34);

    void useViewSize(WidgetTester tester, Size size) {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    for (final width in [300.0, 320.0, 360.0, 390.0, 420.0]) {
      testWidgets(
        'narrow Home at $width keeps Connections on one accessible line',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final size = Size(width, 740);
          useViewSize(tester, size);
          // Ahem makes every glyph a full em wide, including the panel headings.
          await tester.runAsync(() async {
            for (final (name, file) in const [
              ('JetBrains Mono', 'JetBrainsMono'),
              ('Inter', 'Inter'),
            ]) {
              final loader = FontLoader(name)
                ..addFont(rootBundle.load('assets/fonts/$file.ttf'));
              await loader.load();
            }
          });
          await tester.pumpWidget(
            buildMobileHomeScreen(
              db: db,
              size: size,
              child: MaterialApp(
                theme: FluttyTheme.dark,
                home: const HomeScreen(),
              ),
              mediaQueryData: const MediaQueryData(
                textScaler: TextScaler.linear(1.45),
              ),
              overrides: [
                activeSessionsProvider.overrideWith(
                  _TestActiveSessionsNotifier.new,
                ),
                allHostsProvider.overrideWith(
                  (ref) => Stream.value([
                    _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                  ]),
                ),
              ],
            ),
          );
          await tester.pump();

          final add = findTooltip('Add Host');
          final button = find.ancestor(
            of: add,
            matching: find.byType(IconButton),
          );
          expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(44));
          final plus = tester.widget<Icon>(
            find.descendant(of: add, matching: find.byIcon(Icons.add)),
          );
          expect(
            contrastRatio(plus.color!, FluttyTheme.dark.colorScheme.primary),
            greaterThanOrEqualTo(3),
          );
          if (width == 320) {
            expect(
              tester.getTopLeft(find.text('Alpha.example.com:22')).dy,
              greaterThan(tester.getTopLeft(find.text('root@')).dy),
            );
            expect(
              tester.getSemantics(find.text('root@')).label,
              contains('root@Alpha.example.com:22'),
            );
          }

          final bar = find.byType(NavigationBar);
          final label = find.descendant(
            of: bar,
            matching: find.text('Connections'),
          );
          final target = findTooltip('Connections');
          void checkLabel() {
            final paragraph = tester.renderObject<RenderParagraph>(label);
            expect(paragraph.maxLines, 1);
            final rect = tester.getRect(label);
            final bounds = tester.getRect(bar);
            expect(rect.top, greaterThanOrEqualTo(bounds.top));
            expect(rect.bottom, lessThanOrEqualTo(bounds.bottom));
            expect(rect.left, greaterThanOrEqualTo(bounds.left));
            expect(rect.right, lessThanOrEqualTo(bounds.right));
            expect(paragraph.didExceedMaxLines, width == 300);
            expect(paragraph.overflow, TextOverflow.ellipsis);
            expect(paragraph.textScaler.scale(12), greaterThanOrEqualTo(12));
            if (width >= 360) {
              expect(paragraph.textScaler.scale(12), greaterThan(12));
            }
            expect(tester.getSemantics(label).label, contains('Connections'));
            expect(
              tester.getSize(target).shortestSide,
              greaterThanOrEqualTo(48),
            );
          }

          checkLabel();
          await tester.tap(target);
          await tester.pumpAndSettle();
          expect(tester.widget<NavigationBar>(bar).selectedIndex, 1);
          checkLabel();
          expect(tester.takeException(), isNull);
        },
      );
    }

    for (final (size, scale) in [
      (const Size(640, 320), 1.0),
      (const Size(844, 390), 2.0),
      (const Size(1024, 768), 2.0),
      (const Size(320, 568), 1.5),
      (const Size(390, 844), 2.0),
    ]) {
      testWidgets('Home fits $size with text scale $scale', (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        useViewSize(tester, size);
        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            size: size,
            mediaQueryData: MediaQueryData(
              textScaler: TextScaler.linear(scale),
            ),
            overrides: [
              activeSessionsProvider.overrideWith(
                _TestActiveSessionsNotifier.new,
              ),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(
                    id: 1,
                    label: 'production-build-runner',
                    sortOrder: 0,
                  ),
                ]),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: const HomeScreen(),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        if (size.width >= 600) {
          final settings = find.text('Settings');
          await tester.ensureVisible(settings);
          await tester.pump();
          expect(settings.hitTestable(), findsOneWidget);
          expect(
            tester.getRect(settings).bottom,
            lessThanOrEqualTo(size.height),
          );
        }
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('keeps rows clear of a side status bar strip', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      useViewSize(tester, const Size(466, 678));

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          size: const Size(466, 678),
          mediaQueryData: const MediaQueryData(
            padding: sideStripPadding,
            viewPadding: sideStripPadding,
          ),
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
        ),
      );
      await tester.pump();

      expect(
        tester.getRect(findTooltip('Host actions')).right,
        lessThanOrEqualTo(466 - 84),
      );
      expect(
        tester.getRect(find.text('Add Host')).right,
        lessThanOrEqualTo(466 - 84),
      );
      // Without a vertical bar, Add Host stays in the panel header.
      expect(findTooltip('Add host'), findsNothing);
    });

    testWidgets('keeps the wide sidebar whole beside a side strip', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      useViewSize(tester, const Size(951, 669));

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          size: const Size(951, 669),
          mediaQueryData: const MediaQueryData(
            padding: sideStripPadding,
            viewPadding: sideStripPadding,
          ),
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value(const <Host>[]),
            ),
          ],
        ),
      );
      await tester.pump();

      // The sidebar keeps its full width; only the content clears the strip.
      expect(tester.takeException(), isNull);
      expect(
        tester.getRect(find.text('Connections')).right,
        lessThanOrEqualTo(230),
      );
      // The panel header's Add Host action, ahead of the empty state's.
      expect(
        tester.getRect(find.text('Add Host').first).right,
        lessThanOrEqualTo(951 - 84),
      );
    });

    testWidgets(
      'splits home across a book fold with connections on the right',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        useViewSize(tester, const Size(951, 669));

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            size: const Size(951, 669),
            initialTab: HomeScreenTab.connections,
            mediaQueryData: const MediaQueryData(
              padding: sideStripPadding,
              viewPadding: sideStripPadding,
              displayFeatures: [
                DisplayFeature(
                  bounds: Rect.fromLTWH(475, 0, 0, 669),
                  type: DisplayFeatureType.fold,
                  state: DisplayFeatureState.postureHalfOpened,
                ),
              ],
            ),
            overrides: [
              activeSessionsProvider.overrideWith(
                _TestActiveSessionsNotifier.new,
              ),
              allHostsProvider.overrideWith(
                (ref) => Stream.value(const <Host>[]),
              ),
            ],
          ),
        );
        await tester.pump();

        // The left page is the phone layout without its Connections tab.
        final navigationBar = find.byType(NavigationBar);
        expect(tester.getRect(navigationBar).right, closeTo(475, 0.01));
        expect(
          find.descendant(
            of: navigationBar,
            matching: find.text('Connections'),
          ),
          findsNothing,
        );
        expect(
          tester.widget<NavigationBar>(navigationBar).selectedIndex,
          0,
          reason: 'the hidden Connections tab falls back to Hosts',
        );
        expect(
          tester.getRect(find.text('no hosts yet')).right,
          lessThanOrEqualTo(475),
        );

        // The right page always shows connections, clear of the side strip.
        final connectionsEmpty = find.text('no active sessions');
        expect(
          tester.getRect(connectionsEmpty).left,
          greaterThanOrEqualTo(475),
        );
        expect(
          tester.getRect(find.byType(PanelHeader).last).right,
          lessThanOrEqualTo(951 - 84),
        );

        // Both pages' headers sit on one line, with Settings at the top
        // right of the spread.
        expect(
          tester.getRect(find.byType(PanelHeader).first).top,
          tester.getRect(find.byType(PanelHeader).last).top,
        );
        final settings = findTooltip('Settings');
        expect(settings, findsOneWidget);
        expect(tester.getRect(settings).left, greaterThanOrEqualTo(475));

        // A hardware keyboard drives the connections as it does on the tab.
        expect(
          find.ancestor(
            of: connectionsEmpty,
            matching: find.byWidgetPredicate(
              (widget) => widget is KeyboardListNavigation && widget.autofocus,
            ),
          ),
          findsOneWidget,
        );
      },
    );
  });

  group('HomeScreen on a display with a system vertical bar', () {
    // iPhone Duo's outer display: the status bar and the bar items native
    // apps put beside it run down the right edge.
    const outerDisplay = Size(466, 678);
    const outerPadding = EdgeInsets.only(right: 84, bottom: 34);
    const verticalBar = SystemVerticalBar(
      edge: SystemVerticalBarEdge.right,
      itemColumn: Rect.fromLTRB(396, 174, 440, 644),
    );

    testWidgets('puts the tabs and Settings in the vertical bar', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view
        ..physicalSize = outerDisplay
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          size: outerDisplay,
          mediaQueryData: const MediaQueryData(
            padding: outerPadding,
            viewPadding: outerPadding,
          ),
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
            allKeysProvider.overrideWith(
              (ref) => Stream.value(const <SshKey>[]),
            ),
          ],
          child: MaterialApp(
            builder: (context, navigator) =>
                SystemVerticalBarScope(bar: verticalBar, child: navigator!),
            home: const HomeScreen(),
          ),
        ),
      );
      await tester.pump();

      // No bars across the top and bottom: the list gets the full height.
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.byType(AppBar), findsNothing);
      expect(tester.getRect(find.byType(PanelHeader)).top, 0);
      expect(
        tester.getRect(find.byType(PanelHeader)).right,
        lessThanOrEqualTo(466 - 84),
      );

      final settings = tester.getRect(findTooltip('Settings'));
      expect(settings.top, 174);
      expect(settings.center.dx, verticalBar.itemColumn.center.dx);
      final tabs = tester.getRect(find.byType(VerticalBarTabs));
      expect(tabs.bottom, 644);
      expect(tabs.center.dx, verticalBar.itemColumn.center.dx);

      Finder panelTitled(String title) => find.byWidgetPredicate(
        (widget) => widget is MonoHeaderTitle && widget.title == title,
      );
      expect(panelTitled('hosts'), findsOneWidget);
      await tester.tap(find.text('Keys'));
      await tester.pump();
      expect(panelTitled('keys'), findsOneWidget);
      expect(panelTitled('hosts'), findsNothing);
    });

    const closed = (
      size: outerDisplay,
      padding: outerPadding,
      bar: verticalBar,
      features: <DisplayFeature>[],
    );
    // The other poses with a vertical bar: the inner display held wide,
    // half open like a book or open flat (which arrives as the fold's centre
    // line), and the outer display turned with the camera on the left.
    const innerPadding = EdgeInsets.only(right: 84, bottom: 34);
    const innerBar = SystemVerticalBar(
      edge: SystemVerticalBarEdge.right,
      itemColumn: Rect.fromLTRB(881, 124, 925, 635),
    );
    const book = (
      size: Size(951, 669),
      padding: innerPadding,
      bar: innerBar,
      features: [
        DisplayFeature(
          bounds: Rect.fromLTRB(455.5, 0, 495.5, 669),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ],
    );
    const flat = (
      size: Size(951, 669),
      padding: innerPadding,
      bar: innerBar,
      features: [
        DisplayFeature(
          bounds: Rect.fromLTWH(475.5, 0, 0, 669),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureFlat,
        ),
      ],
    );
    const outerLandscape = (
      size: Size(678, 466),
      padding: EdgeInsets.only(left: 84, bottom: 21),
      bar: SystemVerticalBar(
        edge: SystemVerticalBarEdge.left,
        itemColumn: Rect.fromLTRB(26, 82, 70, 432),
      ),
      features: <DisplayFeature>[],
    );

    // The routes home's add actions open, each a page naming its location
    // and the snippet folder it was opened for.
    GoRouter addRouter(HomeScreenTab initialTab) {
      Widget opened(GoRouterState state) => Text(
        'opened ${state.uri} '
        '${(state.extra as SnippetEditPrefill?)?.folderId}',
      );
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => HomeScreen(initialTab: initialTab),
          ),
          for (final path in ['/hosts/add', '/keys/add', '/snippets/add'])
            GoRoute(
              path: path,
              builder: (context, state) => Scaffold(body: opened(state)),
            ),
        ],
      );
      addTearDown(router.dispose);
      return router;
    }

    Future<ValueNotifier<_DuoPose>> pumpInPose(
      WidgetTester tester,
      _DuoPose pose, {
      List overrides = const [],
      HomeScreenTab initialTab = HomeScreenTab.hosts,
      TextScaler textScaler = TextScaler.noScaling,
      GoRouter? router,
      List<Host> hosts = const [],
    }) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view
        ..physicalSize = pose.size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final current = ValueNotifier(pose);
      Widget withPose(BuildContext context, Widget? navigator) =>
          ValueListenableBuilder(
            valueListenable: current,
            builder: (context, pose, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                size: pose.size,
                padding: pose.padding,
                viewPadding: pose.padding,
                displayFeatures: pose.features,
                textScaler: textScaler,
              ),
              child: SystemVerticalBarScope(bar: pose.bar, child: navigator!),
            ),
          );

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          size: pose.size,
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith((ref) => Stream.value(hosts)),
            allKeysProvider.overrideWith(
              (ref) => Stream.value(const <SshKey>[]),
            ),
            ...overrides,
          ],
          child: router == null
              ? MaterialApp(
                  builder: withPose,
                  home: HomeScreen(initialTab: initialTab),
                )
              : MaterialApp.router(builder: withPose, routerConfig: router),
        ),
      );
      await tester.pump();
      return current;
    }

    Future<void> changePose(
      WidgetTester tester,
      ValueNotifier<_DuoPose> current,
      _DuoPose pose,
    ) async {
      tester.view.physicalSize = pose.size;
      current.value = pose;
      await tester.pump();
    }

    // A panel header's filled add button, apart from the empty state's.
    Finder headerAddButton() => find.descendant(
      of: find.byType(PanelHeader),
      matching: find.textContaining('Add '),
    );

    List<String> tabLabels(WidgetTester tester) => [
      for (final tab
          in tester.widget<VerticalBarTabs>(find.byType(VerticalBarTabs)).tabs)
        tab.label,
    ];

    // Settings and the tabs stand in the bar, with no app bar, tab bar or
    // sidebar (whose Settings item is the only labelled one).
    void expectBarNavigation(WidgetTester tester, SystemVerticalBar bar) {
      expect(find.byType(NavigationBar), findsNothing);
      expect(find.byType(AppBar), findsNothing);
      expect(find.text('Settings'), findsNothing);
      final settings = findTooltip('Settings');
      expect(settings.hitTestable(), findsOneWidget);
      expect(tester.getRect(settings).top, bar.itemColumn.top);
      expect(tester.getRect(settings).center.dx, bar.itemColumn.center.dx);
      final tabs = tester.getRect(find.byType(VerticalBarTabs));
      expect(tabs.bottom, bar.itemColumn.bottom);
      expect(tabs.center.dx, bar.itemColumn.center.dx);
      for (final label in tabLabels(tester)) {
        expect(
          find
              .descendant(
                of: find.byType(VerticalBarTabs),
                matching: find.text(label),
              )
              .hitTestable(),
          findsOneWidget,
          reason: label,
        );
      }
    }

    testWidgets('keeps Settings and the tabs in the bar across a book fold', (
      tester,
    ) async {
      await pumpInPose(tester, book, initialTab: HomeScreenTab.connections);

      expectBarNavigation(tester, innerBar);
      // Connections has the right page, so the tabs skip it and the
      // selection falls back to Hosts.
      expect(tabLabels(tester), ['Hosts', 'Keys', 'Snippets']);
      expect(
        tester
            .widget<VerticalBarTabs>(find.byType(VerticalBarTabs))
            .selectedIndex,
        0,
      );
      expect(
        tester.getRect(find.text('no hosts yet')).right,
        lessThanOrEqualTo(455.5),
      );
      final connectionsEmpty = find.text('no active sessions');
      expect(
        tester.getRect(connectionsEmpty).left,
        greaterThanOrEqualTo(495.5),
      );
      expect(
        tester.getRect(find.byType(PanelHeader).last).right,
        lessThanOrEqualTo(951 - 84),
      );
      // Both pages' headers sit on one line at the top of the spread.
      expect(tester.getRect(find.byType(PanelHeader).first).top, 0);
      expect(tester.getRect(find.byType(PanelHeader).last).top, 0);
      // A hardware keyboard drives the connections as it does on the tab.
      expect(
        find.ancestor(
          of: connectionsEmpty,
          matching: find.byWidgetPredicate(
            (widget) => widget is KeyboardListNavigation && widget.autofocus,
          ),
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Keys'));
      await tester.pump();
      expect(
        tester
            .getRect(
              find.byWidgetPredicate(
                (widget) => widget is MonoHeaderTitle && widget.title == 'keys',
              ),
            )
            .right,
        lessThanOrEqualTo(455.5),
      );
      expect(connectionsEmpty, findsOneWidget);
    });

    testWidgets('splits the flat inner display at its fold, with the bar', (
      tester,
    ) async {
      await pumpInPose(tester, flat);

      expectBarNavigation(tester, innerBar);
      expect(tabLabels(tester), ['Hosts', 'Keys', 'Snippets']);
      // Text keeps clear of the crease on both pages.
      expect(
        tester.getRect(find.text('Add Host').first).right,
        lessThanOrEqualTo(475.5 - displayFoldContentGutter),
      );
      expect(
        tester.getRect(find.text('no active sessions')).left,
        greaterThanOrEqualTo(475.5 + displayFoldContentGutter),
      );
      expect(
        tester
            .getRect(
              find.byWidgetPredicate(
                (widget) =>
                    widget is MonoHeaderTitle && widget.title == 'connections',
              ),
            )
            .left,
        greaterThanOrEqualTo(475.5 + displayFoldContentGutter),
      );
    });

    testWidgets(
      'keeps every tab in the short bar of the turned outer display',
      (tester) async {
        await pumpInPose(tester, outerLandscape);

        expectBarNavigation(tester, outerLandscape.bar);
        expect(tabLabels(tester), ['Hosts', 'Connections', 'Keys', 'Snippets']);
        expect(
          tester.getSize(find.byType(VerticalBarTabs)).height,
          VerticalBarTabs.extentFor(4),
        );
        expect(
          tester.getRect(find.byType(PanelHeader)).left,
          greaterThanOrEqualTo(84),
        );
        // The add key would need 4 pt more, so Add Host stays in the header.
        expect(findTooltip('Add host'), findsNothing);
        expect(headerAddButton(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('keeps the tabs reachable when a Live Activity shortens the '
        'bar', (tester) async {
      final semantics = tester.ensureSemantics();
      _DuoPose shortened(double top) => (
        size: outerLandscape.size,
        padding: outerLandscape.padding,
        bar: SystemVerticalBar(
          edge: SystemVerticalBarEdge.left,
          itemColumn: Rect.fromLTRB(26, top, 70, 432),
        ),
        features: const <DisplayFeature>[],
      );
      final pose = await pumpInPose(tester, shortened(150));
      // The labels give way first, and Settings fits above the tabs.
      for (final (top, showsSettings) in [(150.0, true), (200.0, false)]) {
        await changePose(tester, pose, shortened(top));
        final tabs = find.byType(VerticalBarTabs);
        expect(tester.widget<VerticalBarTabs>(tabs).showsLabels, isFalse);
        expect(
          tester.getSize(tabs).height,
          VerticalBarTabs.extentFor(4, showsLabels: false),
        );
        expect(tester.getRect(tabs).bottom, 432);
        for (final label in ['Hosts', 'Connections', 'Keys', 'Snippets']) {
          expect(
            find.semantics.byLabel(RegExp('^$label\n')),
            findsOne,
            reason: '$label at $top',
          );
        }
        expect(
          findTooltip('Settings').hitTestable(),
          showsSettings ? findsOneWidget : findsNothing,
          reason: 'at $top',
        );
      }

      // In a bar too short for even those, the tabs run across the bottom.
      await changePose(tester, pose, shortened(264));
      expect(
        432 - 264,
        lessThan(VerticalBarTabs.extentFor(4, showsLabels: false)),
      );
      expect(find.byType(VerticalBarTabs), findsNothing);
      for (final label in ['Hosts', 'Connections', 'Keys', 'Snippets']) {
        expect(
          find.descendant(
            of: find.byType(NavigationBar),
            matching: find.text(label),
          ),
          findsOne,
          reason: label,
        );
      }
      expect(findTooltip('Settings').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    testWidgets('keeps the hosts list where it was across layouts and tabs', (
      tester,
    ) async {
      final pose = await pumpInPose(
        tester,
        closed,
        hosts: [
          for (var index = 0; index < 40; index += 1)
            _buildHost(id: index + 1, label: 'Host $index', sortOrder: index),
        ],
      );
      await tester.pump();
      double offset() => tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(ReorderableListView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position
          .pixels;
      await tester.drag(
        find.byType(ReorderableListView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      final scrolled = offset();
      expect(scrolled, greaterThan(0));

      // Opened like a book, then beside a bar too short for the tabs.
      await changePose(tester, pose, book);
      expect(offset(), scrolled);
      await changePose(tester, pose, (
        size: outerLandscape.size,
        padding: outerLandscape.padding,
        bar: const SystemVerticalBar(
          edge: SystemVerticalBarEdge.left,
          itemColumn: Rect.fromLTRB(26, 264, 70, 432),
        ),
        features: const <DisplayFeature>[],
      ));
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(offset(), scrolled);

      await changePose(tester, pose, closed);
      await tester.tap(find.text('Keys'));
      await tester.pump();
      await tester.tap(find.text('Hosts'));
      await tester.pump();
      expect(offset(), scrolled);
      expect(tester.takeException(), isNull);
    });

    MockSnippetRepository snippetsInFolder() {
      final snippetRepository = MockSnippetRepository();
      when(snippetRepository.watchAll).thenAnswer(
        (_) => Stream.value([
          _buildSnippet(id: 1, name: 'deploy app', sortOrder: 0, folderId: 1),
          _buildSnippet(id: 2, name: 'tail logs', sortOrder: 1),
        ]),
      );
      when(snippetRepository.watchAllFolders).thenAnswer(
        (_) => Stream.value([
          SnippetFolder(
            id: 1,
            name: 'Deploy',
            sortOrder: 0,
            createdAt: DateTime(2026),
          ),
        ]),
      );
      return snippetRepository;
    }

    Future<void> openRoute(WidgetTester tester, Finder control) async {
      await tester.tap(control);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> goBack(WidgetTester tester, GoRouter router) async {
      router.pop();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('holds the add action in a filled key just above the tabs', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final router = addRouter(HomeScreenTab.hosts);
      await pumpInPose(
        tester,
        closed,
        router: router,
        overrides: [
          snippetRepositoryProvider.overrideWithValue(snippetsInFolder()),
        ],
      );
      final colorScheme = Theme.of(tester.element(find.byType(HomeScreen)))
          .colorScheme;

      for (final (tab, name, route) in [
        ('Hosts', 'Add host', '/hosts/add'),
        ('Keys', 'Add key', '/keys/add'),
        ('Snippets', 'Add snippet', '/snippets/add'),
      ]) {
        await tester.tap(find.text(tab));
        await tester.pump();

        final key = findTooltip(name);
        expect(key.hitTestable(), findsOneWidget, reason: tab);
        expect(headerAddButton(), findsNothing, reason: tab);
        final rect = tester.getRect(key);
        expect(rect.size, const Size.square(verticalBarItemExtent));
        expect(
          rect.bottom,
          tester.getRect(find.byType(VerticalBarTabs)).top - verticalBarItemGap,
          reason: tab,
        );
        expect(rect.center.dx, verticalBar.itemColumn.center.dx);
        expect(
          tester.getSemantics(key),
          isSemantics(tooltip: name, isButton: true, hasTapAction: true),
        );
        // Filled in the accent, like the header button it replaces.
        expect(
          tester
              .widget<Material>(
                find.ancestor(of: key, matching: find.byType(Material)).first,
              )
              .color,
          colorScheme.primary,
        );
        expect(
          IconTheme.of(
            tester.element(
              find.descendant(of: key, matching: find.byIcon(Icons.add)),
            ),
          ).color,
          colorScheme.onPrimary,
        );

        await openRoute(tester, key);
        expect(find.text('opened $route null'), findsOneWidget, reason: tab);
        await goBack(tester, router);
      }

      // A snippet added from the key goes in the folder on show, as one
      // added from the header does.
      await tester.ensureVisible(find.text('Deploy (1)'));
      await tester.tap(find.text('Deploy (1)'));
      await tester.pump();
      await openRoute(tester, findTooltip('Add snippet'));
      expect(find.text('opened /snippets/add 1'), findsOneWidget);
      await goBack(tester, router);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });

    testWidgets('leaves the add key out on Connections without moving the '
        'rail', (tester) async {
      await pumpInPose(tester, closed);
      final tabs = tester.getRect(find.byType(VerticalBarTabs));
      final settings = tester.getRect(findTooltip('Settings'));
      expect(findTooltip('Add host'), findsOneWidget);

      await tester.tap(find.text('Connections'));
      await tester.pump();

      expect(findTooltip(RegExp('^Add ')), findsNothing);
      expect(headerAddButton(), findsNothing);
      expect(tester.getRect(find.byType(VerticalBarTabs)), tabs);
      expect(
        tester
            .widget<VerticalBarTabs>(find.byType(VerticalBarTabs))
            .showsLabels,
        isTrue,
      );
      expect(tester.getRect(findTooltip('Settings')), settings);
    });

    for (final (name, pose) in [('book', book), ('flat', flat)]) {
      testWidgets('adds to the left page across a $name fold', (tester) async {
        final router = addRouter(HomeScreenTab.connections);
        await pumpInPose(tester, pose, router: router);

        // Connections has the right page, so the key adds hosts, as the
        // left page shows them.
        final addHost = findTooltip('Add host');
        expect(addHost.hitTestable(), findsOneWidget);
        expect(
          tester.getRect(addHost).bottom,
          tester.getRect(find.byType(VerticalBarTabs)).top - verticalBarItemGap,
        );
        expect(
          tester.getRect(addHost).center.dx,
          innerBar.itemColumn.center.dx,
        );
        expect(headerAddButton(), findsNothing);

        await tester.tap(find.text('Keys'));
        await tester.pump();
        await openRoute(tester, findTooltip('Add key'));
        expect(find.text('opened /keys/add null'), findsOneWidget);
      });
    }

    testWidgets('gives up the add key first in a short bar, returning its '
        'button to the header', (tester) async {
      _DuoPose shortened(double height) => (
        size: closed.size,
        padding: closed.padding,
        bar: SystemVerticalBar(
          edge: SystemVerticalBarEdge.right,
          itemColumn: Rect.fromLTRB(396, 644 - height, 440, 644),
        ),
        features: const <DisplayFeature>[],
      );
      final pose = await pumpInPose(tester, closed);
      // Settings, the key and the labelled tabs take 354 pt; the labelled
      // tabs and Settings 302 pt; the bare tabs and Settings 246 pt.
      for (final (height, showsKey, showsLabels, showsSettings) in [
        (354.0, true, true, true),
        (353.0, false, true, true),
        (301.0, false, false, true),
        (245.0, false, false, false),
      ]) {
        await changePose(tester, pose, shortened(height));
        final reason = 'at $height pt';
        expect(
          findTooltip('Add host').hitTestable(),
          showsKey ? findsOneWidget : findsNothing,
          reason: reason,
        );
        expect(
          headerAddButton(),
          showsKey ? findsNothing : findsOneWidget,
          reason: reason,
        );
        expect(
          tester
              .widget<VerticalBarTabs>(find.byType(VerticalBarTabs))
              .showsLabels,
          showsLabels,
          reason: reason,
        );
        expect(tester.getRect(find.byType(VerticalBarTabs)).bottom, 644);
        expect(
          findTooltip('Settings').hitTestable(),
          showsSettings ? findsOneWidget : findsNothing,
          reason: reason,
        );
      }
      expect(tester.takeException(), isNull);
    });

    test('fills the add key legibly in every built-in theme', () {
      for (final (name, theme) in [
        ('default dark', FluttyTheme.dark),
        ('default light', FluttyTheme.light),
        for (final terminalTheme in TerminalThemes.all)
          (
            terminalTheme.id,
            FluttyTheme.fromTerminalTheme(
              terminalTheme,
              brightness: terminalTheme.isDark
                  ? Brightness.dark
                  : Brightness.light,
            ),
          ),
      ]) {
        expect(
          contrastRatio(theme.colorScheme.onPrimary, theme.colorScheme.primary),
          greaterThanOrEqualTo(3),
          reason: name,
        );
      }
    });

    testWidgets('keeps the chosen snippet folder as the device folds', (
      tester,
    ) async {
      final pose = await pumpInPose(
        tester,
        closed,
        initialTab: HomeScreenTab.snippets,
        overrides: [
          snippetRepositoryProvider.overrideWithValue(snippetsInFolder()),
        ],
        // The test font sets every glyph a full em wide, so the snippets
        // header needs a smaller scale to fit the book's 455 pt page, as it
        // does at full size with Inter.
        textScaler: const TextScaler.linear(0.6),
      );
      await tester.pump();

      await tester.ensureVisible(find.text('Deploy (1)'));
      await tester.tap(find.text('Deploy (1)'));
      await tester.pump();
      expect(find.text('tail logs'), findsNothing);

      for (final (name, next) in [
        ('book', book),
        ('flat', flat),
        ('closed', closed),
      ]) {
        await changePose(tester, pose, next);
        expect(tester.takeException(), isNull, reason: name);
        expect(
          tester
              .widget<FilterChip>(find.widgetWithText(FilterChip, 'Deploy (1)'))
              .selected,
          isTrue,
          reason: name,
        );
        expect(find.text('deploy app'), findsOneWidget, reason: name);
        expect(find.text('tail logs'), findsNothing, reason: name);
      }
    });
  });

  group('HomeScreen snippet display', () {
    testWidgets('an upgraded snippet shows and copies as it reads', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final snippetRepository = MockSnippetRepository();
      when(snippetRepository.watchAll).thenAnswer(
        (_) => Stream.value([
          Snippet(
            id: 1,
            name: 'Index',
            command: r'db.c.createIndex(\{key:1})',
            autoExecute: false,
            createdAt: DateTime(2026),
            usageCount: 0,
            sortOrder: 0,
          ),
        ]),
      );
      when(snippetRepository.watchAllFolders)
          .thenAnswer((_) => Stream.value(const <SnippetFolder>[]));
      when(() => snippetRepository.incrementUsage(any()))
          .thenAnswer((_) async => true);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            snippetRepositoryProvider.overrideWithValue(snippetRepository),
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value(const <Host>[]),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Snippets').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // The row shows the text the snippet types, without the escape.
      expect(find.text('db.c.createIndex({key:1})'), findsOneWidget);
      expect(find.text(r'db.c.createIndex(\{key:1})'), findsNothing);

      await tester.tap(findTooltip('Snippet actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy command'));
      await tester.pumpAndSettle();

      expect(copied, ['db.c.createIndex({key:1})']);
    });
  });

  group('HomeScreen empty states', () {
    testWidgets('hosts empty state offers first-run actions', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(
              _TestActiveSessionsNotifier.new,
            ),
            allHostsProvider.overrideWith(
              (ref) => Stream.value(const <Host>[]),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('no hosts yet'), findsOneWidget);
      expect(find.text('Import config'), findsNothing);
      expect(find.text('Paste SSH URL'), findsOneWidget);
      expect(find.text('Try local test host'), findsNothing);
    });

    testWidgets('repeated connection taps push one terminal route', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final openedRoutes = <String>[];
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            state: SshConnectionState.connecting,
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: openedRoutes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          stubLaunchPresets: false,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final connectionPosition = tester.getCenter(find.text('Alpha'));
      await tester.tapAt(connectionPosition);
      await tester.tapAt(connectionPosition);
      await tester.pumpAndSettle();

      expect(openedRoutes, ['/terminal/1?connectionId=7']);
      expect(find.text('Terminal /terminal/1?connectionId=7'), findsOneWidget);

      router.pop();
      await tester.pumpAndSettle();

      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('Terminal /terminal/1?connectionId=7'), findsNothing);
    });

    testWidgets('terminal opens again after the route is removed via go()', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final openedRoutes = <String>[];
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            state: SshConnectionState.connecting,
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: openedRoutes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          stubLaunchPresets: false,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tapAt(tester.getCenter(find.text('Alpha')));
      await tester.pumpAndSettle();

      expect(openedRoutes, ['/terminal/1?connectionId=7']);

      // Returning home via go(...) removes the terminal route without popping,
      // which orphans the push future. The open guard must still be released so
      // the connection can be reopened instead of becoming permanently stuck.
      router.go('/');
      await tester.pumpAndSettle();

      expect(find.text('Alpha'), findsOneWidget);

      await tester.tapAt(tester.getCenter(find.text('Alpha')));
      await tester.pumpAndSettle();

      expect(openedRoutes, [
        '/terminal/1?connectionId=7',
        '/terminal/1?connectionId=7',
      ]);
    });

    testWidgets('connections preview tap opens terminal route', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final openedRoutes = <String>[];
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            state: SshConnectionState.connecting,
            preview: 'ready',
            previewSnapshot: _buildStyledPreviewSnapshot(),
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: openedRoutes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          stubLaunchPresets: false,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final previewed = ProviderScope.containerOf(
        tester.element(find.byType(HomeScreen)),
      ).read(previewedConnectionsProvider);
      expect(previewed.contains(7), isTrue);
      var changes = 0;
      void count() => changes++;
      previewed.addListener(count);
      sessionsNotifier.updatePreviewOnly(
        _buildActiveConnection(
          connectionId: 7,
          hostId: 1,
          state: SshConnectionState.connecting,
          preview: 'more',
          previewSnapshot: _buildStyledPreviewSnapshot(),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(changes, 0, reason: 'an update leaves the card on screen');
      previewed.removeListener(count);

      await tester.tap(
        find
            .descendant(
              of: find.byType(ConnectionPreviewStack),
              matching: find.byType(CustomPaint),
            )
            .last,
      );
      await tester.pumpAndSettle();

      expect(openedRoutes, ['/terminal/1?connectionId=7']);

      // Nobody sees the preview behind another screen.
      expect(previewed.contains(7), isFalse);
      router.pop();
      await tester.pumpAndSettle();
      expect(previewed.contains(7), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(previewed.contains(7), isFalse);
    });

    testWidgets('arrows and Return open a connection from the keyboard', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final openedRoutes = <String>[];
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            state: SshConnectionState.connecting,
          ),
          _buildActiveConnection(
            connectionId: 8,
            hostId: 1,
            state: SshConnectionState.connecting,
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: openedRoutes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          stubLaunchPresets: false,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // The list holds focus on open: Up starts at the last connection.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(openedRoutes, ['/terminal/1?connectionId=8']);

      router.pop();
      await tester.pumpAndSettle();
      // Back home, Up as far as it goes reaches the first connection.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(openedRoutes, [
        '/terminal/1?connectionId=8',
        '/terminal/1?connectionId=7',
      ]);
    });

    testWidgets(
      'terminal route return clears the app theme override immediately',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 7,
              hostId: 1,
              state: SshConnectionState.connecting,
              preview: 'ready',
              previewSnapshot: _buildStyledPreviewSnapshot(),
            ),
          ],
        );
        final router = GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) =>
                  const HomeScreen(initialTab: HomeScreenTab.connections),
            ),
            GoRoute(
              path: '/terminal/:hostId',
              builder: (context, state) => const _TerminalThemeOverridePage(),
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            stubLaunchPresets: false,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                ]),
              ),
            ],
            child: _ThemeOverrideTestApp(router: router),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        Finder connectionsHeader() => find.byWidgetPredicate(
          (widget) =>
              widget is Text &&
              (widget.textSpan?.toPlainText().startsWith('connections') ??
                  false),
        );
        Color? connectionsHeaderColor() {
          final span =
              tester.widget<Text>(connectionsHeader()).textSpan! as TextSpan;
          return span.children!.first.style?.color;
        }

        expect(connectionsHeaderColor(), Colors.black);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(HomeScreen)),
        );

        await tester.tap(
          find
              .descendant(
                of: find.byType(ConnectionPreviewStack),
                matching: find.byType(CustomPaint),
              )
              .last,
        );
        await tester.pumpAndSettle();

        expect(container.read(terminalAppThemeOverrideProvider), isNotNull);

        router.pop();
        await tester.pumpAndSettle();

        expect(container.read(terminalAppThemeOverrideProvider), isNull);
        expect(connectionsHeaderColor(), Colors.black);
      },
    );

    testWidgets('hosts preview tap opens terminal route', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final openedRoutes = <String>[];
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            state: SshConnectionState.connecting,
            preview: 'ready',
            previewSnapshot: _buildStyledPreviewSnapshot(),
          ),
        ],
      );
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(path: '/', builder: (context, state) => const HomeScreen()),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) => _RecordingTerminalPage(
              route: state.uri.toString(),
              openedRoutes: openedRoutes,
            ),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          stubLaunchPresets: false,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(
        find
            .descendant(
              of: find.byType(ConnectionPreviewStack),
              matching: find.byType(CustomPaint),
            )
            .last,
      );
      await tester.pumpAndSettle();

      expect(openedRoutes, ['/terminal/1?connectionId=7']);
    });
    testWidgets('connection chooser rebuilds after its host row is removed', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hosts = StreamController<List<Host>>();
      addTearDown(hosts.close);
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: [
          for (var id = 1; id <= 2; id++)
            _buildActiveConnection(
              connectionId: id,
              hostId: 1,
              state: SshConnectionState.connecting,
            ),
        ],
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith((ref) => hosts.stream),
          ],
        ),
      );
      await tester.pump();
      hosts.add([_buildHost(id: 1, label: 'Alpha', sortOrder: 0)]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final row = tester.element(find.text('Alpha'));
      await tester.tap(find.text('Alpha'));
      await tester.pumpAndSettle();
      expect(find.text('2 active connections'), findsOneWidget);

      hosts.add([]);
      await tester.pumpAndSettle();
      expect(row.mounted, isFalse);
      // Re-run the route builder after the originating Consumer is disposed.
      tester.element(find.byType(BottomSheet)).markNeedsBuild();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('Connection #1'), findsOneWidget);
      expect(find.text('Connection #2'), findsOneWidget);
      await tester.tap(find.text('Connection #1'));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'connection chooser renders live preview updates without activeSessionsProvider rebuilds',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final host = _buildHost(id: 1, label: 'Alpha', sortOrder: 0);
        final sessions = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 1,
              hostId: 1,
              state: SshConnectionState.connected,
              preview: 'initial output line',
              windowTitle: 'Initial Title',
            ),
            _buildActiveConnection(
              connectionId: 2,
              hostId: 1,
              state: SshConnectionState.connected,
              preview: 'second shell',
            ),
          ],
        );

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessions),
              allHostsProvider.overrideWith((ref) => Stream.value([host])),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final previewed = ProviderScope.containerOf(
          tester.element(find.byType(HomeScreen)),
        ).read(previewedConnectionsProvider);
        var viewerChanges = 0;
        void countViewerChange() => viewerChanges++;
        Future<void> expectCountedThroughUpdates(String reason) async {
          expect(previewed.contains(1), isTrue, reason: reason);
          expect(previewed.contains(2), isTrue, reason: reason);
          viewerChanges = 0;
          previewed.addListener(countViewerChange);
          for (final id in [1, 2]) {
            sessions.updatePreviewOnly(sessions.getActiveConnection(id)!);
          }
          await tester.pump();
          await tester.pump();
          previewed.removeListener(countViewerChange);
          expect(viewerChanges, 0, reason: reason);
        }

        await expectCountedThroughUpdates('host row');

        await tester.tap(find.text('Alpha'));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        await expectCountedThroughUpdates('chooser');
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('initial output line'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('Active: Initial Title'),
          ),
          findsOneWidget,
        );

        // Simulate a decoupled live preview tick (bumps preview revision only).
        sessions.updatePreviewOnly(
          _buildActiveConnection(
            connectionId: 1,
            hostId: 1,
            state: SshConnectionState.connected,
            preview: 'live updated output',
            windowTitle: 'Updated Title',
          ),
        );
        await tester.pump();

        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('live updated output'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('initial output line'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('Active: Updated Title'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'connection chooser scrolls to old connections on a short viewport',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(400, 500));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final openedRoutes = <String>[];
        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            for (var id = 1; id <= 12; id++)
              _buildActiveConnection(
                connectionId: id,
                hostId: 1,
                state: SshConnectionState.connecting,
                preview: 'connection $id',
                previewSnapshot: _buildStyledPreviewSnapshot(),
              ),
          ],
        );
        final router = GoRouter(
          initialLocation: '/',
          routes: [
            GoRoute(path: '/', builder: (context, state) => const HomeScreen()),
            GoRoute(
              path: '/terminal/:hostId',
              builder: (context, state) => _RecordingTerminalPage(
                route: state.uri.toString(),
                openedRoutes: openedRoutes,
              ),
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            stubLaunchPresets: false,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                ]),
              ),
            ],
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        await tester.ensureVisible(find.text('Alpha'));
        await tester.tap(find.text('Alpha'));
        await tester.pumpAndSettle();

        expect(find.text('12 active connections'), findsOneWidget);
        expect(tester.takeException(), isNull);
        final list = find
            .descendant(
              of: find.byType(BottomSheet),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('New connection'),
          250,
          scrollable: list,
        );
        expect(find.text('New connection').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        final oldest = find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Connection #1'),
        );
        await tester.ensureVisible(oldest);
        await tester.tap(oldest);
        await tester.pumpAndSettle();
        expect(openedRoutes, ['/terminal/1?connectionId=1']);
      },
    );
  });

  testWidgets('context menu triggers expose semantics labels', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(_TestActiveSessionsNotifier.new),
          allHostsProvider.overrideWith(
            (ref) =>
                Stream.value([_buildHost(id: 1, label: 'Alpha', sortOrder: 0)]),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            widget.properties.label == 'Host actions' &&
            (widget.properties.button ?? false) &&
            widget.properties.onTap != null,
      ),
      findsOneWidget,
    );
  });

  testWidgets('updates the tmux badge when host session info loads later', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final tmuxService = MockTmuxService();

    final hostsController = StreamController<List<Host>>.broadcast();
    addTearDown(hostsController.close);

    final session = _badgeSession();
    final sessionsNotifier = _MutableActiveSessionsNotifier(
      initialConnections: [_buildActiveConnection(connectionId: 7, hostId: 1)],
      initialSessions: [session],
    );

    when(() => tmuxService.currentSessionName(session))
        .thenAnswer((_) async => 'wrong-session');
    when(() => tmuxService.watchWindowChanges(session, any()))
        .thenAnswer((_) => _idleWindowChanges());
    when(() => tmuxService.listWindows(session, any())).thenAnswer(
      (_) async => const <TmuxWindow>[
        TmuxWindow(index: 0, name: 'editor', isActive: true),
      ],
    );

    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessionsNotifier),
          allHostsProvider.overrideWith((ref) => hostsController.stream),
          tmuxServiceProvider.overrideWithValue(tmuxService),
        ],
      ),
    );
    hostsController.add(<Host>[]);
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connections').first);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('wrong-session · 1 window'), findsOneWidget);

    hostsController.add([
      _buildHost(
        id: 1,
        label: 'Alpha',
        sortOrder: 0,
        tmuxSessionName: 'correct-session',
      ),
    ]);
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('correct-session · 1 window'), findsOneWidget);
    expect(find.text('wrong-session · 1 window'), findsNothing);
  });

  for (final backend in [RemoteMuxBackend.tmux, RemoteMuxBackend.monkeyMux]) {
    testWidgets('failed ${backend.name} badge query waits for retry timer', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmux = MockTmuxService();
      final monkeyMux = _homeMonkeyMuxService();
      final session = _badgeSession()
        ..remoteMuxBackend = backend
        ..remoteMuxSessionName = 'work';
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            remoteMuxBackend: backend,
          ),
        ],
        initialSessions: [session],
      );
      when(() => tmux.watchWindowChanges(session, any()))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => monkeyMux.watchWindowChanges(session, any()))
          .thenAnswer((_) => _idleWindowChanges());
      var queries = 0;
      final listWindows = backend == RemoteMuxBackend.monkeyMux
          ? () => monkeyMux.listWindows(session, any())
          : () => tmux.listWindows(session, any());
      when(listWindows).thenAnswer((_) async {
        queries++;
        if (queries == 1) {
          throw const MonkeyMuxInstallConfirmationRequiredException();
        }
        return const [TmuxWindow(index: 0, name: 'editor', isActive: true)];
      });
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          initialTab: HomeScreenTab.connections,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(
                  id: 1,
                  label: 'Alpha',
                  sortOrder: 0,
                  remoteMuxBackend: backend,
                ),
              ]),
            ),
            tmuxServiceProvider.overrideWithValue(tmux),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
            acpSessionManagerProvider.overrideWithValue(
              FakeAcpSessionManager(),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(queries, 1);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(queries, 1);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(queries, 2);
      expect(find.text('work · 1 window'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'preview updates reuse preferences and saved ${backend.name} presets refresh the badge',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final settings = _CountingSettingsService(db);
        final presets = AgentLaunchPresetService(settings);
        final tmux = MockTmuxService();
        final monkeyMux = _homeMonkeyMuxService();
        final session = _badgeSession();
        final sessions = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(connectionId: 7, hostId: 1),
          ],
          initialSessions: [session],
        );
        when(() => tmux.currentSessionName(session))
            .thenAnswer((_) async => 'shell');
        when(() => tmux.watchWindowChanges(session, any()))
            .thenAnswer((_) => _idleWindowChanges());
        when(() => monkeyMux.watchWindowChanges(session, any()))
            .thenAnswer((_) => _idleWindowChanges());
        const windows = [TmuxWindow(index: 0, name: 'editor', isActive: true)];
        var queries = 0;
        when(() => tmux.listWindows(session, any())).thenAnswer((_) async {
          queries++;
          return windows;
        });
        when(() => monkeyMux.listWindows(session, any())).thenAnswer((_) async {
          queries++;
          return windows;
        });
        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            initialTab: HomeScreenTab.connections,
            stubLaunchPresets: false,
            overrides: [
              settingsServiceProvider.overrideWithValue(settings),
              activeSessionsProvider.overrideWith(() => sessions),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                ]),
              ),
              tmuxServiceProvider.overrideWithValue(tmux),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
              acpSessionManagerProvider.overrideWithValue(
                FakeAcpSessionManager(),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('shell · 1 window'), findsOneWidget);
        expect(queries, 1);
        expect(settings.preferenceReads, 0);
        expect(settings.presetSubscriptions, 1);

        for (var update = 0; update < 5; update++) {
          sessions.setActiveConnections([
            _buildActiveConnection(
              connectionId: 7,
              hostId: 1,
              preview: 'output $update',
            ),
          ]);
          await tester.pump();
        }
        expect(settings.preferenceReads, 0);
        expect(settings.presetSubscriptions, 1);
        expect(queries, 1);

        final preset = AgentLaunchPreset(
          tool: AgentLaunchTool.codex,
          tmuxSessionName: ' saved-session ',
          remoteMuxBackend: backend,
        );
        await presets.setPresetForHost(1, preset);
        await tester.pumpAndSettle();
        expect(find.text('saved-session · 1 window'), findsOneWidget);
        expect(queries, 2);
        if (backend == RemoteMuxBackend.monkeyMux) {
          verify(() => monkeyMux.listWindows(session, 'saved-session'))
              .called(1);
        } else {
          verify(() => tmux.listWindows(session, 'saved-session')).called(1);
        }
        await presets.setPresetForHost(2, preset);
        await presets.setPresetForHost(
          1,
          AgentLaunchPreset(
            tool: preset.tool,
            tmuxSessionName: preset.tmuxSessionName,
            remoteMuxBackend: preset.remoteMuxBackend,
            workingDirectory: '~/another-directory',
          ),
        );
        await tester.pumpAndSettle();
        expect(queries, 2);
        expect(settings.presetSubscriptions, 1);
        await presets.deletePresetForHost(1);
        await tester.pumpAndSettle();
        expect(find.text('shell · 1 window'), findsOneWidget);
        expect(queries, 3);
        await tester.pumpWidget(const SizedBox.shrink());
        // Cancelling the real settings stream schedules Drift's zero-duration
        // cache cleanup timer. A pump without a duration only flushes microtasks.
        await tester.pump(Duration.zero);
      },
    );
  }

  for (final duringCancellation in [false, true]) {
    testWidgets(
      'stops tmux work after disposal during ${duringCancellation ? 'cancellation' : 'preferences'}',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final cliLaunchPreferencesService =
            MockHostCliLaunchPreferencesService();
        final tmuxService = MockTmuxService();
        final presetCompleter = Completer<Map<String, AgentLaunchPreset>>();
        final cancellation = Completer<void>();
        var cancelling = false;
        final changes = StreamController<TmuxWindowChangeEvent>(
          onCancel: () {
            cancelling = true;
            return cancellation.future;
          },
        );
        addTearDown(() {
          if (!cancellation.isCompleted) cancellation.complete();
          if (!presetCompleter.isCompleted) presetCompleter.complete(const {});
          if (!cancelling && !changes.hasListener) {
            unawaited(changes.stream.listen((_) {}).cancel());
          }
          return changes.close();
        });

        var presetLoadStarted = false;
        final session = _badgeSession();
        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(connectionId: 7, hostId: 1),
          ],
          initialSessions: [session],
        );

        when(() => tmuxService.currentSessionName(session))
            .thenAnswer((_) async => 'work');
        when(() => tmuxService.watchWindowChanges(session, 'work')).thenAnswer(
          (_) => duringCancellation ? changes.stream : _idleWindowChanges(),
        );
        when(() => tmuxService.listWindows(session, 'work'))
            .thenAnswer((_) async => const <TmuxWindow>[]);

        try {
          await tester.pumpWidget(
            buildMobileHomeScreen(
              db: db,
              stubLaunchPresets: false,
              overrides: [
                activeSessionsProvider.overrideWith(() => sessionsNotifier),
                allHostsProvider.overrideWith(
                  (ref) => Stream.value([
                    _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                  ]),
                ),
                agentLaunchPresetMapProvider.overrideWith((ref) {
                  presetLoadStarted = true;
                  return Stream.fromFuture(
                    duringCancellation
                        ? Future.value(const <String, AgentLaunchPreset>{})
                        : presetCompleter.future,
                  );
                }),
                hostCliLaunchPreferencesServiceProvider.overrideWithValue(
                  cliLaunchPreferencesService,
                ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
              ],
            ),
          );
          await tester.pump();
          await tester.tap(find.text('Connections').first);
          await tester.pump();
          // The preset event schedules a provider rebuild and then a query
          // after that frame; flush both before inspecting service calls.
          await tester.pump();
          await tester.pump();
          expect(presetLoadStarted, isTrue);
          if (duringCancellation) {
            verify(() => tmuxService.watchWindowChanges(session, 'work'))
                .called(1);
            verify(() => tmuxService.listWindows(session, 'work')).called(1);
            expect(cancelling, isFalse);
            // Empty windows schedule a retry that replaces the subscription.
            await tester.pump(const Duration(seconds: 10));
            await tester.pump();
            expect(cancelling, isTrue);
            expect(cancellation.isCompleted, isFalse);
          }

          await tester.pumpWidget(const SizedBox.shrink());
          if (duringCancellation) {
            cancellation.complete();
          } else {
            presetCompleter.complete(const {});
          }
          await tester.pump();
          await tester.pump();

          expect(tester.takeException(), isNull);
          verifyNever(() => tmuxService.watchWindowChanges(session, 'work'));
          verifyNever(() => tmuxService.listWindows(session, 'work'));
          if (!duringCancellation) {
            verifyNever(() => tmuxService.currentSessionName(session));
            verifyNever(
              () => cliLaunchPreferencesService.getPreferencesForHost(any()),
            );
          }
        } finally {
          // Dispose providers and cancel retry timers even if an assertion fails.
          await tester.pumpWidget(const SizedBox.shrink());
          if (!cancellation.isCompleted) cancellation.complete();
          if (!presetCompleter.isCompleted) presetCompleter.complete(const {});
          await tester.pump();
          await tester.pump();
        }
      },
    );
  }

  testWidgets('attention count keeps a gap before the workspace chevron', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final session = _badgeSession()
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'workspace';
    final sessions = _MutableActiveSessionsNotifier(
      initialConnections: [
        _buildActiveConnection(
          connectionId: 7,
          hostId: 1,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          remoteMuxSessionName: 'workspace',
        ),
      ],
      initialSessions: [session],
    );
    final mux = _homeMonkeyMuxService();
    when(() => mux.watchWindowChanges(session, 'workspace'))
        .thenAnswer((_) => _idleWindowChanges());
    when(() => mux.listWindows(session, 'workspace')).thenAnswer(
      (_) async => const [
        TmuxWindow(id: '@1', index: 0, name: 'shell', isActive: true),
        TmuxWindow(
          id: '@2',
          index: 1,
          name: 'build',
          isActive: false,
          flags: '!',
        ),
      ],
    );
    final manager = FakeAcpSessionManager();
    addTearDown(manager.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        initialTab: HomeScreenTab.connections,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessions),
          allHostsProvider.overrideWith(
            (ref) =>
                Stream.value([_buildHost(id: 1, label: 'Alpha', sortOrder: 0)]),
          ),
          monetizationServiceProvider.overrideWithValue(
            createMockMonetizationService(),
          ),
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(freeMonetizationState),
          ),
          monkeyMuxServiceProvider.overrideWithValue(mux),
          acpSessionManagerProvider.overrideWithValue(manager),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final count = find.byKey(const ValueKey('connection-attention-count'));
    final row = find.ancestor(of: count, matching: find.byType(Row)).first;
    // A sole workspace starts expanded in Quiet Terminal.
    final chevron = find.descendant(
      of: row,
      matching: find.byIcon(Icons.expand_less),
    );
    double gap() =>
        tester.getTopLeft(chevron).dx - tester.getTopRight(count).dx;
    expect(gap(), greaterThanOrEqualTo(4));
    tester.view.physicalSize = const Size(320, 700);
    await tester.pumpAndSettle();
    expect(gap(), greaterThanOrEqualTo(4));
    expect(tester.takeException(), isNull);
  });

  for (final backend in [RemoteMuxBackend.tmux, RemoteMuxBackend.monkeyMux]) {
    testWidgets(
      '${backend.name} badge switches and closes using the stable window ID',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final tmuxService = MockTmuxService();
        final monkeyMuxService = _homeMonkeyMuxService();
        final acpManager = FakeAcpSessionManager();
        addTearDown(acpManager.dispose);
        const sessionName = 'work';
        final session = _badgeSession()
          ..remoteMuxBackend = backend
          ..remoteMuxSessionName = sessionName;
        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 7,
              hostId: 1,
              remoteMuxBackend: backend,
              remoteMuxSessionName: sessionName,
            ),
          ],
          initialSessions: [session],
        );
        final watchWindows = backend == RemoteMuxBackend.monkeyMux
            ? () => monkeyMuxService.watchWindowChanges(session, sessionName)
            : () => tmuxService.watchWindowChanges(session, sessionName);
        final listWindows = backend == RemoteMuxBackend.monkeyMux
            ? () => monkeyMuxService.listWindows(session, sessionName)
            : () => tmuxService.listWindows(session, sessionName);
        final selectWindow = backend == RemoteMuxBackend.monkeyMux
            ? () => monkeyMuxService.selectWindow(
                session,
                sessionName,
                1,
                windowId: '@42',
              )
            : () => tmuxService.selectWindow(
                session,
                sessionName,
                1,
                windowId: '@42',
              );
        final killWindow = backend == RemoteMuxBackend.monkeyMux
            ? () => monkeyMuxService.killWindow(
                session,
                sessionName,
                1,
                windowId: '@42',
              )
            : () => tmuxService.killWindow(
                session,
                sessionName,
                1,
                windowId: '@42',
              );
        when(watchWindows).thenAnswer((_) => _idleWindowChanges());
        when(listWindows).thenAnswer(
          (_) async => const [
            TmuxWindow(id: '@1', index: 0, name: 'shell', isActive: true),
            TmuxWindow(id: '@42', index: 1, name: 'target', isActive: false),
          ],
        );
        when(selectWindow).thenAnswer((_) async {});
        when(killWindow).thenAnswer((_) async {});

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(
                    id: 1,
                    label: 'Alpha',
                    sortOrder: 0,
                    tmuxSessionName: sessionName,
                    remoteMuxBackend: backend,
                  ),
                ]),
              ),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
              acpSessionManagerProvider.overrideWithValue(acpManager),
            ],
          ),
        );
        await tester.pump();
        await tester.tap(find.text('Connections').first);
        await tester.pump();
        await tester.pumpAndSettle();
        expect(
          find.text('Set up agent chat'),
          backend == RemoteMuxBackend.monkeyMux ? findsOneWidget : findsNothing,
        );
        // A sole connection exposes the switcher on arrival. Users can
        // still collapse and reopen it without changing the active window.
        expect(find.text('target'), findsOneWidget);
        await tester.tap(find.text('$sessionName · 2 windows'));
        await tester.pump();
        expect(find.text('target'), findsNothing);
        await tester.tap(find.text('$sessionName · 2 windows'));
        await tester.pump();

        await tester.tap(find.text('target'));
        await tester.pump();
        verify(selectWindow).called(1);

        Future<void> tapClose() async {
          final targetRow = find
              .ancestor(of: find.text('target'), matching: find.byType(InkWell))
              .first;
          await tester.tap(
            find.descendant(of: targetRow, matching: find.byIcon(Icons.close)),
          );
          await tester.pumpAndSettle();
        }

        // The enabled "confirm before closing" preference guards Home too.
        await tapClose();
        expect(find.text('Close window?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        verifyNever(killWindow);
        expect(find.text('target'), findsOneWidget);

        await tapClose();
        await tester.tap(find.text('Close window'));
        await tester.pumpAndSettle();
        verify(killWindow).called(1);
        expect(find.text('target'), findsNothing);
        expect(find.text('shell'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'closing the last MonkeyMux window from the badge offers its worktree '
    'even when the close loses its answer',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();
      final monkeyMuxService = _homeMonkeyMuxService();
      final acpManager = FakeAcpSessionManager();
      addTearDown(acpManager.dispose);
      const sessionName = 'work';
      const worktreePath = '/work/project.worktrees/agent';
      final session = _badgeSession()
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = sessionName;
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            remoteMuxSessionName: sessionName,
          ),
        ],
        initialSessions: [session],
      );
      final worktree = AgentWorktreeRecord(
        hostId: 1,
        repository: '/work/project',
        path: worktreePath,
        branch: 'agent/claude-1',
        baseCommit: 'abc',
        createdAt: DateTime.utc(2026),
      );
      final registry = MemoryAgentWorktreeRegistry()..records.add(worktree);
      final worktrees = FakeAgentWorktreeService();
      when(() => monkeyMuxService.watchWindowChanges(session, sessionName))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => monkeyMuxService.listWindows(session, sessionName)).thenAnswer(
        (_) async => const [
          TmuxWindow(
            id: '@1',
            index: 0,
            name: 'target',
            isActive: true,
            currentPath: worktreePath,
          ),
        ],
      );
      // The session ends with its last window and closes the control
      // channel before the close is answered.
      when(
        () => monkeyMuxService.killWindow(
          session,
          sessionName,
          0,
          windowId: '@1',
        ),
      ).thenAnswer(
        (_) async => throw const MonkeyMuxInstallException(
          'MonkeyMux control channel closed.',
        ),
      );
      when(() => tmuxService.clearCache(7)).thenAnswer((_) async {});
      when(() => monkeyMuxService.clearCache(7)).thenAnswer((_) async {});

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(
                  id: 1,
                  label: 'Alpha',
                  sortOrder: 0,
                  tmuxSessionName: sessionName,
                  remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                ),
              ]),
            ),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            acpSessionManagerProvider.overrideWithValue(acpManager),
            agentWorktreeRegistryProvider.overrideWithValue(registry),
            agentWorktreeServiceProvider.overrideWithValue(worktrees),
          ],
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('$sessionName · 1 window'), findsOneWidget);

      final row = find
          .ancestor(of: find.text('target'), matching: find.byType(InkWell))
          .first;
      await tester.tap(
        find.descendant(of: row, matching: find.byIcon(Icons.close)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close window'));
      await tester.pumpAndSettle();

      expect(find.text('Remove worktree?'), findsOneWidget);
      expect(sessionsNotifier.disconnectedConnectionIds, isEmpty);

      await tester.tap(find.byKey(agentWorktreeRemoveButtonKey));
      await tester.pumpAndSettle();

      expect(worktrees.removed, [worktree]);
      expect(sessionsNotifier.disconnectedConnectionIds, [7]);
      expect(
        find.text(
          'Terminal window action failed. Check the session and try again.',
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'loads the current tmux query after an overlapping stale refresh finishes',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();
      final preferences = StreamController<Map<String, AgentLaunchPreset>>();
      final oldWindows = Completer<List<TmuxWindow>>();
      final oldSubscriptionCancellation = Completer<void>();
      final windowChangeControllers =
          <StreamController<TmuxWindowChangeEvent>>[];
      var oldSubscriptionCancellationStarted = false;
      var currentSessionName = 'old-session';
      final session = _badgeSession();
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 7, hostId: 1),
        ],
        initialSessions: [session],
      );
      when(() => tmuxService.currentSessionName(session))
          .thenAnswer((_) async => currentSessionName);
      when(() => tmuxService.watchWindowChanges(session, any())).thenAnswer((
        invocation,
      ) {
        // Cancelling Stream.empty() returns a root-zone future that tester.pump
        // cannot flush. Keep cancellation futures in this test's fake-async zone.
        final controller = StreamController<TmuxWindowChangeEvent>(
          onCancel: () async {
            if (invocation.positionalArguments[1] == 'old-session') {
              oldSubscriptionCancellationStarted = true;
              await oldSubscriptionCancellation.future;
            }
          },
        );
        windowChangeControllers.add(controller);
        return controller.stream;
      });
      when(() => tmuxService.listWindows(session, 'old-session'))
          .thenAnswer((_) => oldWindows.future);
      when(() => tmuxService.listWindows(session, 'new-session')).thenAnswer(
        (_) async => const [
          TmuxWindow(index: 0, name: 'current-window', isActive: true),
        ],
      );

      try {
        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            stubLaunchPresets: false,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                ]),
              ),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              agentLaunchPresetMapProvider.overrideWith(
                (ref) => preferences.stream,
              ),
            ],
          ),
        );
        preferences.add(const {});
        await tester.pump();
        await tester.tap(find.text('Connections').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        verify(() => tmuxService.listWindows(session, 'old-session')).called(1);

        // A saved tool change starts a query while the old windows load.
        currentSessionName = 'new-session';
        preferences.add(const {
          '1': AgentLaunchPreset(tool: AgentLaunchTool.codex),
        });
        await tester.pump();
        await tester.pump();
        verify(() => tmuxService.currentSessionName(session)).called(2);
        expect(oldSubscriptionCancellationStarted, isTrue);
        verifyNever(
          () => tmuxService.watchWindowChanges(session, 'new-session'),
        );

        // Let the new query subscribe and queue its initial window load while
        // the old query's listWindows call is still outstanding.
        oldSubscriptionCancellation.complete();
        await tester.pump();
        await tester.pump();
        verify(() => tmuxService.watchWindowChanges(session, 'new-session'))
            .called(1);
        expect(oldWindows.isCompleted, isFalse);
        verifyNever(() => tmuxService.listWindows(session, 'new-session'));

        oldWindows.complete(const [
          TmuxWindow(index: 0, name: 'stale-window', isActive: true),
        ]);
        await tester.pump();
        await tester.pump();
        verify(() => tmuxService.listWindows(session, 'new-session')).called(1);
        expect(find.text('new-session · 1 window'), findsOneWidget);
        expect(find.text('old-session · 1 window'), findsNothing);
        expect(find.text('new-session · 1 window'), findsOneWidget);
        expect(find.text('current-window'), findsOneWidget);
        expect(find.text('stale-window'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        unawaited(preferences.close());
        if (!oldWindows.isCompleted) oldWindows.complete(const []);
        if (!oldSubscriptionCancellation.isCompleted) {
          oldSubscriptionCancellation.complete();
        }
        for (final controller in windowChangeControllers) {
          unawaited(controller.close());
        }
        await tester.pump();
      }
    },
  );

  for (final source in ['restored', 'attached', 'switched', 'unsaved']) {
    testWidgets(
      'project windows in Connections match the workspace ($source)',
      (tester) async {
        final restored = source == 'restored';
        final workspace = source == 'unsaved' ? 'scratch' : 'api';
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final host =
            _buildHost(
              id: 1,
              label: 'Studio',
              sortOrder: 0,
              tmuxSessionName: 'app',
              remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            ).copyWith(
              projectDirectories: const Value(
                '[{"name":"api","directory":"/api"}]',
              ),
            );
        final connection = _buildActiveConnection(
          connectionId: 7,
          hostId: host.id,
          remoteMuxBackend: restored ? null : host.projectBackend,
          remoteMuxSessionName: restored ? null : workspace,
        );
        final session =
            SshSession(
                connectionId: 7,
                hostId: host.id,
                client: MockSshClient(),
                config: connection.config,
                project: source == 'switched'
                    ? host.projects.first
                    : host.projects.last,
                projectBackend: host.projectBackend,
                isAutoRestored: restored,
              )
              ..remoteMuxBackend = connection.remoteMuxBackend
              ..remoteMuxSessionName = connection.remoteMuxSessionName;
        final sessions = _MutableActiveSessionsNotifier(
          initialConnections: [connection],
          initialSessions: [session],
        );
        final manager = FakeAcpSessionManager(
          sessions: [fakeAcpSession(title: 'Sibling task')],
        );
        addTearDown(manager.dispose);
        final mux = _homeMonkeyMuxService();
        when(() => mux.watchWindowChanges(session, any()))
            .thenAnswer((_) => _idleWindowChanges());
        for (final name in ['app', workspace]) {
          when(() => mux.listWindows(session, name)).thenAnswer(
            (_) async => [
              TmuxWindow(index: 0, name: '$name shell', isActive: true),
            ],
          );
        }
        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            initialTab: HomeScreenTab.connections,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessions),
              allHostsProvider.overrideWith((ref) => Stream.value([host])),
              monkeyMuxServiceProvider.overrideWithValue(mux),
              acpSessionManagerProvider.overrideWithValue(manager),
            ],
          ),
        );
        await tester.pumpAndSettle();
        verifyNever(() => mux.listWindows(session, 'app'));
        expect(find.text('Sibling task'), findsNothing);
        expect(find.text('$workspace shell'), findsOneWidget);
        expect(find.text('$workspace · 1 window'), findsOneWidget);
        expect(find.text(workspace), findsOneWidget);
        expect(
          find.text('/api'),
          source == 'unsaved' ? findsNothing : findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'connection badge includes native windows in MonkeyMux window list',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();
      final monkeyMuxService = _homeMonkeyMuxService();

      final acpManager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            title: 'Native task',
            providerLabel: 'Copilot CLI',
            cwd: '/home/dev/project',
          ),
        ],
      );
      addTearDown(acpManager.dispose);
      const sessionName = 'mmux-work';
      final session = _badgeSession()
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = sessionName;
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            remoteMuxSessionName: sessionName,
          ),
        ],
        initialSessions: [session],
      );

      when(
        () => monkeyMuxService.watchWindowChanges(
          session,
          sessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) => _idleWindowChanges());
      when(
        () => monkeyMuxService.listWindows(
          session,
          sessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(index: 0, name: 'monkey', isActive: true),
        ],
      );

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(
                  id: 1,
                  label: 'Alpha',
                  sortOrder: 0,
                  tmuxSessionName: sessionName,
                  remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                ),
              ]),
            ),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            acpSessionManagerProvider.overrideWithValue(acpManager),
          ],
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('$sessionName · 2 windows'), findsOneWidget);
      expect(find.text('Native task'), findsOneWidget);
      final nativeIndicator = find.byKey(
        ValueKey('connection-native-acp-indicator-${fakeAcpKey().value}'),
      );
      expect(nativeIndicator, findsOneWidget);
      final nativeRow = find.byKey(
        ValueKey('connection-native-acp-window-${fakeAcpKey().value}'),
      );
      expect(nativeRow, findsOneWidget);
      final nativeIcon = tester.widget<AgentToolIcon>(
        find.byKey(
          ValueKey('connection-native-acp-agent-icon-${fakeAcpKey().value}'),
        ),
      );
      expect(
        nativeIcon.color,
        Theme.of(tester.element(nativeRow)).colorScheme.onSurfaceVariant,
      );
      await tester.pump(const Duration(seconds: 1));
      verify(
        () => monkeyMuxService.listWindows(
          session,
          sessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).called(greaterThanOrEqualTo(1));
      verifyNever(() => tmuxService.listWindows(session, any()));
    },
  );

  testWidgets(
    'connection badge shows tool icon and native badge for untracked native windows',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();
      final monkeyMuxService = _homeMonkeyMuxService();
      final acpManager = FakeAcpSessionManager();
      addTearDown(acpManager.dispose);

      const sessionName = 'mmux-work';
      final session = _badgeSession()
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = sessionName;
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            remoteMuxSessionName: sessionName,
          ),
        ],
        initialSessions: [session],
      );

      const untrackedNativeWindow = TmuxWindow(
        index: 1,
        id: 'w1',
        name: 'claude-task',
        isActive: false,
        nativeAcpBridgeId: 'bridge-untracked',
        nativeAcpProviderId: 'builtin:claude-agent-acp',
      );
      when(
        () => monkeyMuxService.watchWindowChanges(
          session,
          sessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) => _idleWindowChanges());
      when(
        () => monkeyMuxService.listWindows(
          session,
          sessionName,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(index: 0, id: 'w0', name: 'shell', isActive: true),
          untrackedNativeWindow,
        ],
      );

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(
                  id: 1,
                  label: 'Alpha',
                  sortOrder: 0,
                  tmuxSessionName: sessionName,
                  remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                ),
              ]),
            ),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            acpSessionManagerProvider.overrideWithValue(acpManager),
          ],
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('$sessionName · 2 windows'), findsOneWidget);

      final badgeFinder = find.byKey(
        ValueKey(
          'connection-native-acp-window-indicator-'
          '${untrackedNativeWindow.stableKey}',
        ),
      );
      expect(badgeFinder, findsOneWidget);
      final overlayFinder = find.ancestor(
        of: badgeFinder,
        matching: find.byType(AcpNativeBadgeOverlay),
      );
      final icon = tester.widget<AgentToolIcon>(
        find.descendant(
          of: overlayFinder,
          matching: find.byType(AgentToolIcon),
        ),
      );
      expect(icon.tool, AgentLaunchTool.claudeCode);
      expect(icon.fallbackIcon, Icons.smart_toy_outlined);
    },
  );

  testWidgets(
    'connection preview prefers active agent session title from mux',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();

      const sessionName = 'work';
      final session = _badgeSession();
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(
            connectionId: 7,
            hostId: 1,
            preview: 'ready',
            windowTitle: 'Designing app prompt',
            iconName: 'Designing app prompt',
          ),
        ],
        initialSessions: [session],
      );

      when(() => tmuxService.watchWindowChanges(session, sessionName))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => tmuxService.listWindows(session, sessionName)).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(
            index: 0,
            name: 'codex',
            isActive: true,
            agentSessionTitle: 'Implement onboarding',
          ),
        ],
      );

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(
                  id: 1,
                  label: 'Alpha',
                  sortOrder: 0,
                  tmuxSessionName: sessionName,
                ),
              ]),
            ),
            tmuxServiceProvider.overrideWithValue(tmuxService),
          ],
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('Connection #7 • Implement onboarding'), findsOneWidget);
      expect(find.text('Connection #7 • Designing app prompt'), findsNothing);
    },
  );

  testWidgets(
    'ignores stale tmux retries after host session info loads later',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tmuxService = MockTmuxService();

      final hostsController = StreamController<List<Host>>.broadcast();
      addTearDown(hostsController.close);

      final delayedWindows = Completer<List<TmuxWindow>>();
      final session = _badgeSession();
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 7, hostId: 1),
        ],
        initialSessions: [session],
      );

      when(() => tmuxService.currentSessionName(session))
          .thenAnswer((_) async => null);
      when(() => tmuxService.watchWindowChanges(session, any()))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => tmuxService.listWindows(session, 'correct-session'))
          .thenAnswer((_) => delayedWindows.future);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith((ref) => hostsController.stream),
            tmuxServiceProvider.overrideWithValue(tmuxService),
          ],
        ),
      );
      hostsController.add(<Host>[]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.pump();
      verify(() => tmuxService.currentSessionName(session)).called(1);

      hostsController.add([
        _buildHost(
          id: 1,
          label: 'Alpha',
          sortOrder: 0,
          tmuxSessionName: 'correct-session',
        ),
      ]);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.pump(const Duration(seconds: 2));

      delayedWindows.complete(const <TmuxWindow>[
        TmuxWindow(index: 0, name: 'editor', isActive: true),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('correct-session · 1 window'), findsOneWidget);
      verifyNever(() => tmuxService.currentSessionName(session));
      verify(() => tmuxService.listWindows(session, 'correct-session'))
          .called(1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets('refreshes tmux badge when host extra flags change', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final tmuxService = MockTmuxService();

    final hostsController = StreamController<List<Host>>.broadcast();
    addTearDown(hostsController.close);

    final session = _badgeSession();
    final sessionsNotifier = _MutableActiveSessionsNotifier(
      initialConnections: [_buildActiveConnection(connectionId: 7, hostId: 1)],
      initialSessions: [session],
    );

    const oldFlags = '-S /tmp/old.sock';
    const newFlags = '-S /tmp/new.sock';
    for (final (flags, name) in [
      (oldFlags, 'old-server'),
      (newFlags, 'new-server'),
    ]) {
      when(
        () =>
            tmuxService.watchWindowChanges(session, 'work', extraFlags: flags),
      ).thenAnswer((_) => _idleWindowChanges());
      when(() => tmuxService.listWindows(session, 'work', extraFlags: flags))
          .thenAnswer(
            (_) async => [TmuxWindow(index: 0, name: name, isActive: true)],
          );
    }

    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessionsNotifier),
          allHostsProvider.overrideWith((ref) => hostsController.stream),
          tmuxServiceProvider.overrideWithValue(tmuxService),
        ],
      ),
    );
    await tester.pump();
    hostsController.add([
      _buildHost(
        id: 1,
        label: 'Alpha',
        sortOrder: 0,
        tmuxSessionName: 'work',
        tmuxExtraFlags: oldFlags,
      ),
    ]);
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connections').first);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('work · 1 window'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('old-server'), findsOneWidget);

    hostsController.add([
      _buildHost(
        id: 1,
        label: 'Alpha',
        sortOrder: 0,
        tmuxSessionName: 'work',
        tmuxExtraFlags: newFlags,
      ),
    ]);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('new-server'), findsOneWidget);
    expect(find.text('old-server'), findsNothing);
    verify(() => tmuxService.listWindows(session, 'work', extraFlags: oldFlags))
        .called(1);
    verify(() => tmuxService.listWindows(session, 'work', extraFlags: newFlags))
        .called(1);
  });

  testWidgets(
    'home tmux badge uses latest host yolo preference when resuming a session',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settingsService = SettingsService(db);
      final cliLaunchPreferencesService = HostCliLaunchPreferencesService(
        settingsService,
      );
      final tmuxService = MockTmuxService();
      final discoveryService = MockAgentSessionDiscoveryService();
      final monetizationService = MockMonetizationService();

      final host = _buildHost(
        id: 1,
        label: 'Alpha',
        sortOrder: 0,
        tmuxSessionName: 'work',
      );
      final session = _badgeSession(hostId: host.id);
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 7, hostId: host.id),
        ],
        initialSessions: [session],
      );
      const codexSession = ToolSessionInfo(
        toolName: 'Codex',
        sessionId: 'codex-session',
        workingDirectory: '/home/demo/project',
        summary: 'Resume codex work',
      );

      when(() => monetizationService.currentState)
          .thenReturn(_proMonetizationState);
      when(() => monetizationService.states)
          .thenAnswer((_) => Stream.value(_proMonetizationState));
      when(monetizationService.initialize)
          .thenAnswer((_) => Future<void>.value());
      when(() => monetizationService.canUseFeature(any()))
          .thenAnswer((_) async => true);
      when(() => tmuxService.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => tmuxService.listWindows(session, 'work')).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: true),
        ],
      );
      when(
        () => tmuxService.createWindow(
          session,
          'work',
          command: any(named: 'command'),
          name: any(named: 'name'),
          workingDirectory: any(named: 'workingDirectory'),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async {});
      when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
        (_) async => const <AgentLaunchTool>{
          AgentLaunchTool.codex,
          AgentLaunchTool.pi,
        },
      );
      when(
        () => discoveryService.discoverSessionsStream(
          session,
          workingDirectory: any(named: 'workingDirectory'),
          maxPerTool: any(named: 'maxPerTool'),
          toolName: any(named: 'toolName'),
          tools: any(named: 'tools'),
        ),
      ).thenAnswer((invocation) {
        final toolName = invocation.namedArguments[#toolName] as String?;
        return Stream<DiscoveredSessionsResult>.value(
          DiscoveredSessionsResult(
            sessions: toolName == 'Codex'
                ? const <ToolSessionInfo>[codexSession]
                : const <ToolSessionInfo>[],
            attemptedTools: toolName == null ? const <String>[] : [toolName],
          ),
        );
      });
      when(
        () => discoveryService.buildResumeCommand(
          codexSession,
          startInYoloMode: true,
        ),
      ).thenReturn("codex --yolo resume 'codex-session'");

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            settingsServiceProvider.overrideWithValue(settingsService),
            monetizationServiceProvider.overrideWithValue(monetizationService),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            agentSessionDiscoveryServiceProvider.overrideWithValue(
              discoveryService,
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      await tester.tap(find.text('Connections').first);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('work · 1 window'), findsOneWidget);

      await cliLaunchPreferencesService.setPreferencesForHost(
        host.id,
        const HostCliLaunchPreferences(startInYoloMode: true),
      );

      expect(find.text('work · 1 window'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('AI Sessions'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('Claude Code'), findsNothing);
      await tester.drag(find.text('work · 1 window'), const Offset(0, -120));
      await tester.pump();
      await tester.tap(find.text('Pi'));
      await tester.pumpAndSettle();
      expect(find.text('Resume codex work'), findsNothing);
      await tester.tap(find.widgetWithText(ChoiceChip, 'All agents'));
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Resume codex work'));
      await tester.tap(find.text('Resume codex work'));
      await tester.pump();
      await tester.pumpAndSettle();

      verify(
        () => discoveryService.buildResumeCommand(
          codexSession,
          startInYoloMode: true,
        ),
      ).called(1);
      verify(
        () => tmuxService.createWindow(
          session,
          'work',
          command: "codex --yolo resume 'codex-session'",
          name: 'Codex',
          workingDirectory: '/home/demo/project',
          extraFlags: null,
        ),
      ).called(1);
    },
  );

  testWidgets('resumes recent AI sessions with windows flag on Windows hosts', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final settingsService = SettingsService(db);
    final tmuxService = MockTmuxService();
    final discoveryService = MockAgentSessionDiscoveryService();
    final monetizationService = MockMonetizationService();

    final host = _buildHost(
      id: 1,
      label: 'WinHost',
      sortOrder: 0,
      tmuxSessionName: 'work',
    );
    final client = MockSshClient();
    when(() => client.remoteVersion)
        .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
    final session = SshSession(
      connectionId: 7,
      hostId: host.id,
      client: client,
      config: _buildActiveConnection(connectionId: 7, hostId: host.id).config,
    );
    final sessionsNotifier = _MutableActiveSessionsNotifier(
      initialConnections: [
        _buildActiveConnection(connectionId: 7, hostId: host.id),
      ],
      initialSessions: [session],
    );
    const codexSession = ToolSessionInfo(
      toolName: 'Codex',
      sessionId: 'win-codex-session',
      workingDirectory: r'C:\Users\demo\project',
      summary: 'Resume Windows codex work',
    );

    when(() => monetizationService.currentState)
        .thenReturn(_proMonetizationState);
    when(() => monetizationService.states)
        .thenAnswer((_) => Stream.value(_proMonetizationState));
    when(monetizationService.initialize)
        .thenAnswer((_) => Future<void>.value());
    when(() => monetizationService.canUseFeature(any()))
        .thenAnswer((_) async => true);
    when(() => tmuxService.watchWindowChanges(session, 'work'))
        .thenAnswer((_) => _idleWindowChanges());
    when(() => tmuxService.listWindows(session, 'work')).thenAnswer(
      (_) async => const <TmuxWindow>[
        TmuxWindow(index: 0, name: 'shell', isActive: true),
      ],
    );
    when(
      () => tmuxService.createWindow(
        session,
        'work',
        command: any(named: 'command'),
        name: any(named: 'name'),
        workingDirectory: any(named: 'workingDirectory'),
        extraFlags: any(named: 'extraFlags'),
      ),
    ).thenAnswer((_) async {});
    when(
      () => tmuxService.detectInstalledAgentTools(session),
    ).thenAnswer((_) async => const <AgentLaunchTool>{AgentLaunchTool.codex});
    when(
      () => discoveryService.discoverSessionsStream(
        session,
        workingDirectory: any(named: 'workingDirectory'),
        maxPerTool: any(named: 'maxPerTool'),
        toolName: any(named: 'toolName'),
        tools: any(named: 'tools'),
      ),
    ).thenAnswer((invocation) {
      final toolName = invocation.namedArguments[#toolName] as String?;
      return Stream<DiscoveredSessionsResult>.value(
        DiscoveredSessionsResult(
          sessions: toolName == 'Codex'
              ? const <ToolSessionInfo>[codexSession]
              : const <ToolSessionInfo>[],
          attemptedTools: toolName == null ? const <String>[] : [toolName],
        ),
      );
    });
    when(
      () => discoveryService.buildResumeCommand(
        codexSession,
        startInYoloMode: false,
        windows: true,
      ),
    ).thenReturn('codex resume "win-codex-session"');

    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          settingsServiceProvider.overrideWithValue(settingsService),
          monetizationServiceProvider.overrideWithValue(monetizationService),
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(_proMonetizationState),
          ),
          activeSessionsProvider.overrideWith(() => sessionsNotifier),
          allHostsProvider.overrideWith((ref) => Stream.value([host])),
          tmuxServiceProvider.overrideWithValue(tmuxService),
          agentSessionDiscoveryServiceProvider.overrideWithValue(
            discoveryService,
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Connections').first);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('work · 1 window'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI Sessions'));
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.drag(find.text('work · 1 window'), const Offset(0, -120));
    await tester.pump();
    await tester.tap(find.text('Codex'));
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Resume Windows codex work'));
    await tester.tap(find.text('Resume Windows codex work'));
    await tester.pump();
    await tester.pumpAndSettle();

    verify(
      () => discoveryService.buildResumeCommand(
        codexSession,
        startInYoloMode: false,
        windows: true,
      ),
    ).called(1);
    verify(
      () => tmuxService.createWindow(
        session,
        'work',
        command: 'codex resume "win-codex-session"',
        name: 'Codex',
        workingDirectory: r'C:\Users\demo\project',
        extraFlags: null,
      ),
    ).called(1);
  });

  testWidgets(
    'Connections tab AI Sessions shows only installed resumable agents and retries after failure',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settingsService = SettingsService(db);
      final tmuxService = MockTmuxService();
      final discoveryService = MockAgentSessionDiscoveryService();
      final monetizationService = MockMonetizationService();

      final host = _buildHost(
        id: 1,
        label: 'DevBox',
        sortOrder: 0,
        tmuxSessionName: 'work',
      );
      final session = SshSession(
        connectionId: 9,
        hostId: host.id,
        client: MockSshClient(),
        config: _buildActiveConnection(connectionId: 9, hostId: host.id).config,
      );
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 9, hostId: host.id),
        ],
        initialSessions: [session],
      );

      when(() => monetizationService.currentState)
          .thenReturn(_proMonetizationState);
      when(() => monetizationService.states)
          .thenAnswer((_) => Stream.value(_proMonetizationState));
      when(monetizationService.initialize)
          .thenAnswer((_) => Future<void>.value());
      when(() => monetizationService.canUseFeature(any()))
          .thenAnswer((_) async => true);
      when(() => tmuxService.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => tmuxService.listWindows(session, 'work')).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(index: 0, name: 'shell', isActive: true),
        ],
      );

      var refreshAttempt = 0;
      when(() => tmuxService.detectInstalledAgentTools(session))
          .thenAnswer((_) async => throw StateError('probe failed'));
      when(() => tmuxService.refreshInstalledAgentTools(session))
          .thenAnswer((_) async {
            refreshAttempt++;
            if (refreshAttempt == 1) {
              return const <AgentLaunchTool>{AgentLaunchTool.openclaw};
            }
            if (refreshAttempt == 2) {
              throw StateError('refresh failed after empty');
            }
            return const <AgentLaunchTool>{
              AgentLaunchTool.claudeCode,
              AgentLaunchTool.openclaw,
            };
          });
      Iterable<AgentLaunchTool>? probedTools;
      when(
        () => discoveryService.discoverSessionsStream(
          session,
          workingDirectory: any(named: 'workingDirectory'),
          maxPerTool: any(named: 'maxPerTool'),
          toolName: any(named: 'toolName'),
          tools: any(named: 'tools'),
        ),
      ).thenAnswer((invocation) {
        probedTools =
            invocation.namedArguments[#tools] as Iterable<AgentLaunchTool>?;
        return Stream<DiscoveredSessionsResult>.value(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[],
            attemptedTools: const <String>['Claude Code'],
          ),
        );
      });

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            settingsServiceProvider.overrideWithValue(settingsService),
            monetizationServiceProvider.overrideWithValue(monetizationService),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            agentSessionDiscoveryServiceProvider.overrideWithValue(
              discoveryService,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Connections').first);
      await tester.pumpAndSettle();
      expect(find.text('work · 1 window'), findsOneWidget);
      await tester.pumpAndSettle();

      verifyNever(() => tmuxService.detectInstalledAgentTools(session));

      // Attempt 1: detection fails -> shows retry row without probing sessions.
      await tester.tap(find.text('AI Sessions'));
      await tester.pumpAndSettle();
      expect(
        find.text('Could not detect installed CLIs. Tap to retry.'),
        findsOneWidget,
      );
      expect(probedTools, isNull);

      // Attempt 2: only non-resumable OpenClaw installed -> shows tappable empty state.
      await tester.tap(
        find.text('Could not detect installed CLIs. Tap to retry.'),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          'No installed agents with resumable sessions. Tap to refresh.',
        ),
        findsOneWidget,
      );
      expect(probedTools, isNull);

      // Attempt 3: refresh fails after empty -> retry row returns.
      await tester.tap(
        find.text(
          'No installed agents with resumable sessions. Tap to refresh.',
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Could not detect installed CLIs. Tap to retry.'),
        findsOneWidget,
      );

      // Attempt 4: retry succeeds with Claude Code + OpenClaw -> only Claude Code shown & probed.
      await tester.tap(
        find.text('Could not detect installed CLIs. Tap to retry.'),
      );
      await tester.pumpAndSettle();

      expect(probedTools, const [AgentLaunchTool.claudeCode]);
      expect(find.text('Claude Code'), findsOneWidget);
      expect(find.text('Codex'), findsNothing);
      expect(find.text('OpenClaw'), findsNothing);
      verifyNever(
        () => tmuxService.invalidateInstalledAgentTools(session.connectionId),
      );
    },
  );

  testWidgets(
    'Connections tab AI Sessions surfaces a live MonkeyMux session when history scan is empty',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settingsService = SettingsService(db);
      final tmuxService = MockTmuxService();
      final monkeyMuxService = _homeMonkeyMuxService();
      final discoveryService = MockAgentSessionDiscoveryService();
      final monetizationService = MockMonetizationService();

      final host = _buildHost(
        id: 1,
        label: 'MuxBox',
        sortOrder: 0,
        tmuxSessionName: 'work',
        remoteMuxBackend: RemoteMuxBackend.monkeyMux,
      );
      final session =
          SshSession(
              connectionId: 10,
              hostId: host.id,
              client: MockSshClient(),
              config: _buildActiveConnection(
                connectionId: 10,
                hostId: host.id,
              ).config,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 10, hostId: host.id),
        ],
        initialSessions: [session],
      );

      when(() => monetizationService.currentState)
          .thenReturn(_proMonetizationState);
      when(() => monetizationService.states)
          .thenAnswer((_) => Stream.value(_proMonetizationState));
      when(monetizationService.initialize)
          .thenAnswer((_) => Future<void>.value());
      when(() => monetizationService.canUseFeature(any()))
          .thenAnswer((_) async => true);
      when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(
            index: 0,
            name: 'pi',
            isActive: true,
            currentCommand: 'pi',
            currentPath: '/home/dev/project',
            agentTool: AgentLaunchTool.pi,
            activeAgentSessionId: 'pi-live-99',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            agentSessionTitle: 'Live Pi work',
          ),
        ],
      );
      when(() => tmuxService.detectInstalledAgentTools(session))
          .thenAnswer((_) async => const <AgentLaunchTool>{});
      when(
        () => discoveryService.discoverSessionsStream(
          session,
          workingDirectory: any(named: 'workingDirectory'),
          maxPerTool: any(named: 'maxPerTool'),
          toolName: any(named: 'toolName'),
          tools: any(named: 'tools'),
        ),
      ).thenAnswer(
        (_) => Stream<DiscoveredSessionsResult>.value(
          DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
        ),
      );

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            settingsServiceProvider.overrideWithValue(settingsService),
            monetizationServiceProvider.overrideWithValue(monetizationService),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            agentSessionDiscoveryServiceProvider.overrideWithValue(
              discoveryService,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Connections').first);
      await tester.pumpAndSettle();
      expect(find.text('work · 1 window'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('AI Sessions'));
      await tester.pumpAndSettle();

      final piProviderRow = find.byKey(
        const ValueKey<String>('ai-session-provider-Pi'),
      );
      expect(piProviderRow, findsOneWidget);
      expect(
        find.descendant(of: piProviderRow, matching: find.text('ready')),
        findsOneWidget,
      );

      final container = ProviderScope.containerOf(
        tester.element(piProviderRow),
      );
      final visibility = container.read(
        hiddenAgentToolsProvider(host.id).notifier,
      );
      await visibility.setHidden(AgentLaunchTool.pi, hidden: true);
      await tester.pumpAndSettle();
      expect(piProviderRow, findsNothing);
      expect(find.text('work · 1 window'), findsOneWidget);
      await visibility.setHidden(AgentLaunchTool.pi, hidden: false);
      await tester.pumpAndSettle();

      await tester.tap(piProviderRow);
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AiSessionPickerSheet),
          matching: find.text('Live Pi work'),
        ),
        findsOneWidget,
      );
      expect(find.text('No recent sessions found.'), findsNothing);
    },
  );

  group('Connections tab AI Sessions resume parser and focus handling', () {
    setUpAll(() {
      registerFallbackValue(AgentLaunchTool.pi);
      registerFallbackValue(
        const ToolSessionInfo(toolName: 'Pi', sessionId: 'fallback'),
      );
    });

    Future<
      ({
        SshSession session,
        Completer<void> createGate,
        List<String> opened,
        List<({AcpSessionKey? nativeKey, bool explicitTerminal, bool paused})>
        navigationSnapshots,
      })
    >
    startResume(WidgetTester tester, {required bool initiallyPaused}) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settingsService = SettingsService(db);
      final tmuxService = MockTmuxService();
      final monkeyMuxService = _homeMonkeyMuxService();
      final discoveryService = MockAgentSessionDiscoveryService();
      final monetizationService = MockMonetizationService();
      final createGate = Completer<void>();
      final opened = <String>[];
      final navigationSnapshots =
          <({AcpSessionKey? nativeKey, bool explicitTerminal, bool paused})>[];

      final host = _buildHost(
        id: 1,
        label: 'MuxBox',
        sortOrder: 0,
        tmuxSessionName: 'work',
        remoteMuxBackend: RemoteMuxBackend.monkeyMux,
      );
      final nativeKey = fakeAcpKey(hostId: host.id);
      final session =
          SshSession(
              connectionId: 10,
              hostId: host.id,
              client: MockSshClient(),
              config: _buildActiveConnection(
                connectionId: 10,
                hostId: host.id,
              ).config,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work'
            ..activeNativeAcpSessionKey = nativeKey
            ..hasExplicitTerminalSelection = false
            ..setTerminalParsingPaused(paused: initiallyPaused);
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [
          _buildActiveConnection(connectionId: 10, hostId: host.id),
        ],
        initialSessions: [session],
      );

      when(() => monetizationService.currentState)
          .thenReturn(_proMonetizationState);
      when(() => monetizationService.states)
          .thenAnswer((_) => Stream.value(_proMonetizationState));
      when(monetizationService.initialize)
          .thenAnswer((_) => Future<void>.value());
      when(() => monetizationService.canUseFeature(any()))
          .thenAnswer((_) async => true);
      when(() => monkeyMuxService.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => _idleWindowChanges());
      when(() => monkeyMuxService.listWindows(session, 'work')).thenAnswer(
        (_) async => const <TmuxWindow>[
          TmuxWindow(
            index: 0,
            name: 'pi',
            isActive: true,
            currentCommand: 'pi',
            currentPath: '/home/dev/project',
            agentTool: AgentLaunchTool.pi,
            activeAgentSessionId: 'pi-live-99',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            agentSessionTitle: 'Live Pi work',
          ),
        ],
      );
      when(
        () => monkeyMuxService.createWindow(
          session,
          'work',
          command: any(named: 'command'),
          name: any(named: 'name'),
          workingDirectory: any(named: 'workingDirectory'),
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) => createGate.future);
      when(() => tmuxService.detectInstalledAgentTools(session))
          .thenAnswer((_) async => const <AgentLaunchTool>{});
      when(() => tmuxService.resolveAgentToolExecutable(session, any()))
          .thenAnswer((_) async => 'pi');
      when(
        () => discoveryService.discoverSessionsStream(
          session,
          workingDirectory: any(named: 'workingDirectory'),
          maxPerTool: any(named: 'maxPerTool'),
          toolName: any(named: 'toolName'),
          tools: any(named: 'tools'),
        ),
      ).thenAnswer(
        (_) => Stream<DiscoveredSessionsResult>.value(
          DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
        ),
      );
      when(
        () => discoveryService.buildResumeCommand(
          any(),
          startInYoloMode: any(named: 'startInYoloMode'),
          launchProfile: any(named: 'launchProfile'),
          windows: any(named: 'windows'),
          executable: any(named: 'executable'),
        ),
      ).thenReturn('pi --resume pi-live-99');

      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) =>
                const HomeScreen(initialTab: HomeScreenTab.connections),
          ),
          GoRoute(
            path: '/terminal/:hostId',
            builder: (context, state) {
              opened.add(state.uri.toString());
              navigationSnapshots.add((
                nativeKey: session.activeNativeAcpSessionKey,
                explicitTerminal: session.hasExplicitTerminalSelection,
                paused: session.terminalParsingPaused,
              ));
              return const Scaffold(body: Text('terminal'));
            },
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            settingsServiceProvider.overrideWithValue(settingsService),
            monetizationServiceProvider.overrideWithValue(monetizationService),
            monetizationStateProvider.overrideWith(
              (ref) => Stream.value(_proMonetizationState),
            ),
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith((ref) => Stream.value([host])),
            tmuxServiceProvider.overrideWithValue(tmuxService),
            monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            agentSessionDiscoveryServiceProvider.overrideWithValue(
              discoveryService,
            ),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('AI Sessions'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('ai-session-provider-Pi')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AiSessionPickerSheet),
          matching: find.text('Live Pi work'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      return (
        session: session,
        createGate: createGate,
        opened: opened,
        navigationSnapshots: navigationSnapshots,
      );
    }

    testWidgets(
      'unpauses during createWindow and records explicit terminal selection before navigating',
      (tester) async {
        final harness = await startResume(tester, initiallyPaused: true);

        expect(harness.session.terminalParsingPaused, isFalse);
        expect(harness.opened, isEmpty);

        harness.createGate.complete();
        await tester.pumpAndSettle();

        expect(harness.opened, ['/terminal/1?connectionId=10']);
        expect(harness.navigationSnapshots.single, (
          nativeKey: null,
          explicitTerminal: true,
          paused: false,
        ));
      },
    );

    testWidgets('restores an existing pause when createWindow fails', (
      tester,
    ) async {
      final harness = await startResume(tester, initiallyPaused: true);

      expect(harness.session.terminalParsingPaused, isFalse);

      harness.createGate.completeError(Exception('create failed'));
      await tester.pumpAndSettle();

      expect(harness.opened, isEmpty);
      expect(harness.session.activeNativeAcpSessionKey, isNotNull);
      expect(harness.session.hasExplicitTerminalSelection, isFalse);
      expect(harness.session.terminalParsingPaused, isTrue);
    });

    testWidgets(
      'preserves a running parser when createWindow fails for an unpaused chat',
      (tester) async {
        final harness = await startResume(tester, initiallyPaused: false);

        expect(harness.session.terminalParsingPaused, isFalse);

        harness.createGate.completeError(Exception('create failed'));
        await tester.pumpAndSettle();

        expect(harness.opened, isEmpty);
        expect(harness.session.activeNativeAcpSessionKey, isNotNull);
        expect(harness.session.hasExplicitTerminalSelection, isFalse);
        expect(harness.session.terminalParsingPaused, isFalse);
      },
    );

    testWidgets(
      'restores an existing pause when the badge disposes during createWindow',
      (tester) async {
        final harness = await startResume(tester, initiallyPaused: true);

        expect(harness.session.terminalParsingPaused, isFalse);

        // Switch away from Connections so _TmuxConnectionBadge disposes before
        // createWindow finishes.
        await tester.tap(find.text('Hosts').first);
        await tester.pumpAndSettle();

        harness.createGate.complete();
        await tester.pumpAndSettle();

        expect(harness.opened, isEmpty);
        expect(harness.session.activeNativeAcpSessionKey, isNotNull);
        expect(harness.session.hasExplicitTerminalSelection, isFalse);
        expect(harness.session.terminalParsingPaused, isTrue);
      },
    );
  });

  testWidgets('returns to Hosts when the last active connection disappears', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final sessionsNotifier = _MutableActiveSessionsNotifier(
      initialConnections: [
        _buildActiveConnection(
          connectionId: 7,
          hostId: 1,
          state: SshConnectionState.connecting,
        ),
      ],
    );

    await tester.pumpWidget(
      buildMobileHomeScreen(
        db: db,
        overrides: [
          activeSessionsProvider.overrideWith(() => sessionsNotifier),
          allHostsProvider.overrideWith(
            (ref) =>
                Stream.value([_buildHost(id: 1, label: 'Alpha', sortOrder: 0)]),
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.text('Connections').first);
    await tester.pump();
    expect(find.text('no active sessions'), findsNothing);

    sessionsNotifier.setActiveConnections(const <ActiveConnection>[]);
    await tester.pump();
    await tester.pump();

    expect(find.text('no active sessions'), findsNothing);
  });

  for (final tab in [HomeScreenTab.hosts, HomeScreenTab.connections]) {
    testWidgets('${tab.name} isolates live preview updates by connection', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final connectionA = _buildActiveConnection(
        connectionId: 1,
        hostId: 1,
        preview: 'A unchanged',
      );
      ActiveConnection connectionB(String preview) =>
          _buildActiveConnection(connectionId: 2, hostId: 2, preview: preview);
      final sessions = _MutableActiveSessionsNotifier(
        initialConnections: [connectionA, connectionB('B before')],
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          initialTab: tab,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessions),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                _buildHost(id: 2, label: 'Beta', sortOrder: 1),
              ]),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final previewA = find.ancestor(
        of: find.text('A unchanged'),
        matching: find.byType(ConnectionPreviewStack),
      );
      final beforeA = tester.widget<ConnectionPreviewStack>(previewA);
      final list = find.byKey(const PageStorageKey('home-connections'));
      final beforeList = tab == HomeScreenTab.connections
          ? tester.widget(list)
          : null;
      expect(find.text('B before'), findsOneWidget);

      sessions.setActiveConnections([connectionA, connectionB('B after')]);
      await tester.pump();
      expect(tester.widget<ConnectionPreviewStack>(previewA), same(beforeA));
      expect(find.text('B before'), findsNothing);
      expect(find.text('B after'), findsOneWidget);
      if (tab == HomeScreenTab.connections) {
        expect(tester.widget(list), same(beforeList));
        sessions.setActiveConnections([connectionB('B after'), connectionA]);
        await tester.pump();
        expect(
          tester.getTopLeft(find.text('B after')).dy,
          lessThan(tester.getTopLeft(find.text('A unchanged')).dy),
        );
        sessions.setActiveConnections([connectionA]);
        await tester.pump();
        expect(find.text('A unchanged'), findsOneWidget);
        expect(find.text('B after'), findsNothing);
      }

      // Connected rows without SSH sessions leave tmux discovery retries pending.
      // Unmount before completing their delay so they cannot schedule more work.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });
  }

  group('hostRowDataProvider per-host isolation', () {
    testWidgets('preview ticks rebuild only rows whose inputs changed', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final first = _buildActiveConnection(
        connectionId: 1,
        hostId: 1,
        preview: 'one',
      );
      final second = _buildActiveConnection(
        connectionId: 2,
        hostId: 2,
        preview: 'two',
      );
      final sessionsNotifier = _MutableActiveSessionsNotifier(
        initialConnections: [first, second],
      );
      await tester.pumpWidget(
        buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                _buildHost(id: 2, label: 'Beta', sortOrder: 1),
              ]),
            ),
          ],
        ),
      );
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeScreen)),
      );
      ProviderSubscription<HostRowData> listenHost(int hostId) {
        final subscription = container.listen(
          hostRowDataProvider((
            hostId: hostId,
            lightThemeId: null,
            darkThemeId: null,
            isDark: false,
          )),
          (_, _) {},
        );
        addTearDown(subscription.close);
        return subscription;
      }

      final alpha = listenHost(1);
      final beta = listenHost(2);
      final alphaRow = alpha.read();
      final betaRow = beta.read();

      // A preview tick republishes the sessions map with nothing changed.
      sessionsNotifier.setActiveConnections([first, second]);
      expect(alpha.read(), same(alphaRow));
      expect(beta.read(), same(betaRow));

      sessionsNotifier.setActiveConnections([
        _buildActiveConnection(connectionId: 1, hostId: 1, preview: 'one!'),
        second,
      ]);
      expect(alpha.read().previewEntries.single.body, 'one!');
      expect(beta.read(), same(betaRow));
    });

    testWidgets(
      'adding a connection to host B does not remove host A connection badge',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 1,
              hostId: 1,
              state: SshConnectionState.connected,
            ),
          ],
        );

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
                  _buildHost(id: 2, label: 'Beta', sortOrder: 1),
                ]),
              ),
            ],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('1'), findsOneWidget);

        // Add a connection for host 2. Host 1's badge must still be present.
        sessionsNotifier.setActiveConnections([
          _buildActiveConnection(
            connectionId: 1,
            hostId: 1,
            state: SshConnectionState.connected,
          ),
          _buildActiveConnection(
            connectionId: 2,
            hostId: 2,
            state: SshConnectionState.connected,
          ),
        ]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Both hosts should now show a connection count badge.
        expect(find.text('1'), findsNWidgets(2));
      },
    );

    testWidgets(
      'host, connections, and chooser previews switch immediately between light and dark mode',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        // Both connections still carry stale themes from the opposite mode,
        // as happens after switching appearance without re-entering them.
        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 1,
              hostId: 1,
              preview: 'ready',
              previewSnapshot: _buildStyledPreviewSnapshot(),
              terminalTheme: TerminalThemes.defaultLightTheme,
            ),
            _buildActiveConnection(
              connectionId: 2,
              hostId: 1,
              preview: 'native output',
              nativeAcpPreviewSnapshot: AcpNativePreviewSnapshot(
                lines: const [
                  AcpNativePreviewLine(
                    kind: AcpNativePreviewKind.agent,
                    text: 'Native preview line',
                  ),
                ],
              ),
              terminalTheme: TerminalThemes.defaultLightTheme,
            ),
          ],
        );

        Widget buildApp({
          required ThemeMode themeMode,
          required HomeScreenTab initialTab,
        }) => buildMobileHomeScreen(
          db: db,
          overrides: [
            activeSessionsProvider.overrideWith(() => sessionsNotifier),
            allHostsProvider.overrideWith(
              (ref) => Stream.value([
                _buildHost(id: 1, label: 'Alpha', sortOrder: 0),
              ]),
            ),
          ],
          child: MaterialApp(
            theme: FluttyTheme.light,
            darkTheme: FluttyTheme.dark,
            themeMode: themeMode,
            home: HomeScreen(initialTab: initialTab),
          ),
        );

        List<Color?> previewCardBackgrounds() => tester
            .widgetList<Container>(
              find.descendant(
                of: find.byType(ConnectionPreviewStack),
                matching: find.byType(Container),
              ),
            )
            .map((container) => container.decoration)
            .whereType<BoxDecoration>()
            .map((decoration) => decoration.color)
            .where((color) => color != null)
            .toList(growable: false);

        List<Color?> sheetCardBackgrounds() => tester
            .widgetList<Container>(
              find.descendant(
                of: find.byType(ConnectionPreviewSnippet),
                matching: find.byType(Container),
              ),
            )
            .map((container) => container.decoration)
            .whereType<BoxDecoration>()
            .map((decoration) => decoration.color)
            .where((color) => color != null)
            .toList(growable: false);

        Color styledPainterBackground() {
          final finder = find.byWidgetPredicate(
            (widget) =>
                widget is CustomPaint &&
                widget.painter.runtimeType.toString().contains(
                  '_TerminalPreviewPainter',
                ),
          );
          expect(finder, findsOneWidget);
          // ignore: avoid_dynamic_calls, the preview painter class is private.
          final dynamic previewPainter = tester
              .widget<CustomPaint>(finder)
              .painter;
          // ignore: avoid_dynamic_calls
          return previewPainter.painter.theme.background as Color;
        }

        // 1. Hosts tab: start in light mode, then switch to dark mode.
        await tester.pumpWidget(
          buildApp(themeMode: ThemeMode.light, initialTab: HomeScreenTab.hosts),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final hostsLightBackgrounds = previewCardBackgrounds();
        expect(hostsLightBackgrounds, hasLength(2));
        expect(
          hostsLightBackgrounds,
          everyElement(TerminalThemes.defaultLightTheme.background),
        );
        expect(
          styledPainterBackground(),
          TerminalThemes.defaultLightTheme.background,
        );

        await tester.pumpWidget(
          buildApp(themeMode: ThemeMode.dark, initialTab: HomeScreenTab.hosts),
        );
        await tester.pumpAndSettle();
        final hostsDarkBackgrounds = previewCardBackgrounds();
        expect(hostsDarkBackgrounds, hasLength(2));
        expect(
          hostsDarkBackgrounds,
          everyElement(TerminalThemes.defaultDarkTheme.background),
        );
        expect(
          styledPainterBackground(),
          TerminalThemes.defaultDarkTheme.background,
        );

        // 2. Multi-connection chooser sheet from Hosts tab: starts dark, then
        // switches to light while the sheet remains open.
        await tester.tap(find.text('Alpha'));
        await tester.pumpAndSettle();
        final sheetDarkBackgrounds = sheetCardBackgrounds();
        expect(sheetDarkBackgrounds, hasLength(2));
        expect(
          sheetDarkBackgrounds,
          everyElement(TerminalThemes.defaultDarkTheme.background),
        );

        await tester.pumpWidget(
          buildApp(themeMode: ThemeMode.light, initialTab: HomeScreenTab.hosts),
        );
        await tester.pumpAndSettle();
        final sheetLightBackgrounds = sheetCardBackgrounds();
        expect(sheetLightBackgrounds, hasLength(2));
        expect(
          sheetLightBackgrounds,
          everyElement(TerminalThemes.defaultLightTheme.background),
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 3. Connections tab: dark mode, then switch back to light mode even
        // when connections carry a stale dark theme.
        sessionsNotifier.setActiveConnections([
          _buildActiveConnection(
            connectionId: 1,
            hostId: 1,
            preview: 'ready',
            previewSnapshot: _buildStyledPreviewSnapshot(),
            terminalTheme: TerminalThemes.defaultDarkTheme,
          ),
          _buildActiveConnection(
            connectionId: 2,
            hostId: 1,
            preview: 'native output',
            nativeAcpPreviewSnapshot: AcpNativePreviewSnapshot(
              lines: const [
                AcpNativePreviewLine(
                  kind: AcpNativePreviewKind.agent,
                  text: 'Native preview line',
                ),
              ],
            ),
            terminalTheme: TerminalThemes.defaultDarkTheme,
          ),
        ]);
        await tester.pumpWidget(
          buildApp(
            themeMode: ThemeMode.dark,
            initialTab: HomeScreenTab.connections,
          ),
        );
        await tester.pumpAndSettle();
        final connectionsDarkBackgrounds = previewCardBackgrounds();
        expect(connectionsDarkBackgrounds, hasLength(2));
        expect(
          connectionsDarkBackgrounds,
          everyElement(TerminalThemes.defaultDarkTheme.background),
        );
        expect(
          styledPainterBackground(),
          TerminalThemes.defaultDarkTheme.background,
        );

        await tester.pumpWidget(
          buildApp(
            themeMode: ThemeMode.light,
            initialTab: HomeScreenTab.connections,
          ),
        );
        await tester.pumpAndSettle();
        final connectionsLightBackgrounds = previewCardBackgrounds();
        expect(connectionsLightBackgrounds, hasLength(2));
        expect(
          connectionsLightBackgrounds,
          everyElement(TerminalThemes.defaultLightTheme.background),
        );
        expect(
          styledPainterBackground(),
          TerminalThemes.defaultLightTheme.background,
        );
      },
    );

    testWidgets(
      'chooser sheet reacts to custom themes loading, applies OSC overrides, and gates host themes by Pro',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final customDark = TerminalThemes.defaultDarkTheme.copyWith(
          id: 'custom-sheet-dark',
          name: 'Custom Sheet Dark',
          background: const Color(0xFF101828),
          isCustom: true,
        );
        final themesCompleter = Completer<List<TerminalThemeData>>();
        final monetizationController = StreamController<MonetizationState>();
        addTearDown(monetizationController.close);
        final oscOverrides = TerminalOscColorOverrides()
          ..handle('11', const ['#223344']);

        final sessionsNotifier = _MutableActiveSessionsNotifier(
          initialConnections: [
            _buildActiveConnection(
              connectionId: 1,
              hostId: 1,
              preview: 'plain terminal',
              terminalTheme: TerminalThemes.defaultLightTheme,
            ),
            _buildActiveConnection(
              connectionId: 2,
              hostId: 1,
              preview: 'osc terminal',
              terminalTheme: TerminalThemes.defaultLightTheme,
              terminalColorOverrides: oscOverrides.snapshot(),
            ),
          ],
        );

        await tester.pumpWidget(
          buildMobileHomeScreen(
            db: db,
            overrides: [
              activeSessionsProvider.overrideWith(() => sessionsNotifier),
              allTerminalThemesProvider.overrideWith(
                (ref) => themesCompleter.future,
              ),
              monetizationStateProvider.overrideWith(
                (ref) => monetizationController.stream,
              ),
              allHostsProvider.overrideWith(
                (ref) => Stream.value([
                  _buildHost(
                    id: 1,
                    label: 'Alpha',
                    sortOrder: 0,
                    terminalThemeDarkId: customDark.id,
                  ),
                ]),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.light,
              darkTheme: FluttyTheme.dark,
              themeMode: ThemeMode.dark,
              home: const HomeScreen(),
            ),
          ),
        );
        monetizationController.add(_proMonetizationState);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        List<Color?> sheetCardBackgrounds() => tester
            .widgetList<Container>(
              find.descendant(
                of: find.byType(ConnectionPreviewSnippet),
                matching: find.byType(Container),
              ),
            )
            .map((container) => container.decoration)
            .whereType<BoxDecoration>()
            .map((decoration) => decoration.color)
            .where((color) => color != null)
            .toList(growable: false);

        // Open sheet while custom themes are still loading.
        await tester.tap(find.text('Alpha'));
        await tester.pumpAndSettle();

        // Connection #2 has OSC 11 (#223344); Connection #1 falls back to the
        // built-in dark theme while the custom theme catalog is pending.
        expect(sheetCardBackgrounds(), [
          const Color(0xFF223344),
          TerminalThemes.defaultDarkTheme.background,
        ]);

        // Finish loading the custom theme catalog while the sheet stays open.
        themesCompleter.complete([...TerminalThemes.all, customDark]);
        await tester.pumpAndSettle();
        expect(sheetCardBackgrounds(), [
          const Color(0xFF223344),
          customDark.background,
        ]);

        // Without Pro entitlement, the host dark override is ignored.
        monetizationController.add(
          MonetizationState.initial(debugUnlockAvailable: false),
        );
        await tester.pumpAndSettle();
        expect(sheetCardBackgrounds(), [
          const Color(0xFF223344),
          TerminalThemes.defaultDarkTheme.background,
        ]);
      },
    );
  });
}
