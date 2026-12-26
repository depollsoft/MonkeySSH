import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart' show MethodCall;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/app_review_demo_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/host_setup_checklist_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/providers/host_setup_checklist_providers.dart';
import 'package:monkeyssh/presentation/widgets/connection_agent_onboarding.dart';
import 'package:monkeyssh/presentation/widgets/connection_window_status.dart';

import '../helpers/mocks.dart';
import '../helpers/permission_channel_test_helper.dart';
import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

const _shell = TmuxWindow(index: 0, name: 'shell', isActive: true);
const _native = TmuxWindow(
  index: 1,
  name: 'chat',
  isActive: true,
  nativeAcpProviderId: 'builtin:copilot-cli',
  nativeAcpBridgeId: 'bridge-1',
);
const _working = TmuxWindow(
  index: 2,
  name: 'work',
  isActive: true,
  agentTool: AgentLaunchTool.claudeCode,
  programStatus: TerminalProgramStatus(state: TerminalProgramState.working),
);
const _available = PushNotificationState(available: true, loaded: true);

// Keep all configured switches on while varying the effective delivery policy.
class _EffectivePrefs extends HostNotificationPrefs {
  const _EffectivePrefs(this.allowed);

  final Set<HostNotificationKind> allowed;

  @override
  bool allows(HostNotificationKind kind, {DateTime? now}) =>
      allowed.contains(kind);
}

class _SlowSettings extends SettingsService {
  _SlowSettings(super.db);

  final save = Completer<void>();
  Completer<String?>? checklistRead;

  @override
  Future<String?> getString(String key) {
    if (key == SettingKeys.hostSetupChecklist && checklistRead != null) {
      return checklistRead!.future;
    }
    return super.getString(key);
  }

  @override
  Future<void> setBool(String key, {required bool value}) async {
    if (key == SettingKeys.agentAlertOfferDismissed) await save.future;
    await super.setBool(key, value: value);
  }
}

class _Push extends PushNotificationController {
  @override
  Future<PushTestResult> sendTestWithResult() async =>
      const PushTestResult(PushTestOutcome.hostNeedsUpdate);

  int calls = 0;

  @override
  PushNotificationState build() => _available;

  PushNotificationState get snapshot => state;
  set snapshot(PushNotificationState next) => state = next;

  @override
  Future<PushSetupFailure?> enable() async {
    calls++;
    state = state.copyWith(enabled: true);
    return null;
  }
}

class _Sessions extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => {
    7: SshConnectionState.connected,
    9: SshConnectionState.connected,
  };

  @override
  List<int> getConnectionsForHost(int hostId) => hostId == 2 ? [9] : _ids;

  List<int> _ids = [7];

  void addSecondConnection() {
    _ids = [7, 8];
    state = {...state, 8: SshConnectionState.connected};
  }

  void change(SshConnectionState next) => state = {7: next};
}

void main() {
  final setup = find.text('Set up agent chat');
  final alerts = find.text('Background alert settings');
  late AppDatabase db;
  late SettingsService settings;
  late SshSession session;
  late _Sessions sessions;
  late _Push push;
  late FakeAcpSessionManager manager;
  late ValueNotifier<List<ConnectionWindowEntry>> entries;
  late Host host;
  late List<MethodCall> permissionCalls;
  var allowNotifications = true;
  var probes = 0;
  var installed = false;

  void show(TmuxWindow window, [AcpSessionState? chat]) {
    entries.value = buildConnectionWindowEntries(
      windows: [window],
      sessions: [?chat],
    );
  }

  setUp(() {
    allowNotifications = true;
    permissionCalls = answerPermissionChannel((_) async => allowNotifications);
    probes = 0;
    installed = false;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsService(db);
    entries = ValueNotifier([]);
    show(_shell);
    host = testHost(password: 'password', lastConnectedAt: DateTime(2026));
    session =
        SshSession(
            connectionId: 7,
            hostId: host.id,
            client: MockSshClient(),
            config: SshConnectionConfig.fromHost(host),
          )
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'work';
    manager = FakeAcpSessionManager()
      ..startNewSessionResult = AcpSessionLaunchStarted(fakeAcpKey());
    addTearDown(manager.dispose);
    addTearDown(entries.dispose);
    addTearDown(db.close);
  });

  Future<void> pump(
    WidgetTester tester, {
    bool available = true,
    bool preset = false,
    bool secondHost = false,
  }) async {
    final ssh = MockSshService();
    when(() => ssh.getSession(7)).thenReturn(session);
    when(() => ssh.getSessionsForHost(1)).thenReturn([session]);
    when(() => ssh.allSessions).thenReturn([session]);
    final mux = MockMonkeyMuxService();
    when(
      () => mux.runClientCommand(
        session,
        'work',
        any(),
        priority: SshExecPriority.low,
      ),
    ).thenAnswer(
      (_) async => const TerminalClientCommandResult(
        output: 'copilot\u001f/usr/bin/copilot\n',
        exitCode: 0,
      ),
    );
    sessions = _Sessions();
    push = _Push();
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Scaffold(
            body: ListView(
              children: [
                ValueListenableBuilder(
                  valueListenable: entries,
                  builder: (_, value, _) => ConnectionAgentOnboarding(
                    session: session,
                    workspace: 'work',
                    entries: value,
                  ),
                ),
                if (secondHost)
                  ConnectionAgentOnboarding(
                    session:
                        SshSession(
                            connectionId: 9,
                            hostId: 2,
                            client: MockSshClient(),
                            config: session.config,
                          )
                          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
                          ..remoteMuxSessionName = 'other',
                    workspace: 'other',
                    entries: buildConnectionWindowEntries(
                      windows: const [_working],
                      sessions: const [],
                    ),
                  ),
              ],
            ),
          ),
        ),
        GoRoute(
          path: '/terminal/:id',
          builder: (_, state) => Scaffold(
            body: Text(
              'chat ${state.pathParameters['id']} ${state.uri.queryParameters['b']}',
            ),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsServiceProvider.overrideWithValue(settings),
          allHostsProvider.overrideWith(
            (ref) => Stream.value([host, if (secondHost) testHost(id: 2)]),
          ),
          activeSessionsProvider.overrideWith(() => sessions),
          agentLaunchPresetMapProvider.overrideWith(
            (ref) => Stream.value({
              if (preset)
                '1': const AgentLaunchPreset(tool: AgentLaunchTool.claudeCode),
            }),
          ),
          sshServiceProvider.overrideWithValue(ssh),
          tmuxServiceProvider.overrideWithValue(MockTmuxService()),
          monkeyMuxServiceProvider.overrideWithValue(mux),
          acpSessionManagerProvider.overrideWithValue(manager),
          acpProvidersProvider.overrideWith(
            (ref) => Stream.value([acpCopilotCliProvider]),
          ),
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(freeMonetizationState),
          ),
          pushNotificationsAvailableProvider.overrideWithValue(available),
          pushNotificationControllerProvider.overrideWith(() => push),
          hostSetupProberProvider.overrideWithValue(
            HostSetupProber(
              probeMonkeyMux: (_) async {
                probes++;
                return true;
              },
              probeAgents: (_) async => installed,
            ),
          ),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
  }

  test(
    'effective mute overrides enabled switches for eligibility and wording',
    () {
      const muted = _EffectivePrefs({});
      expect(muted.agentAttention && muted.agentFinished, isTrue);
      expect(agentAlertSuggestionDetail(muted), isNull);
      const finishedOnly = _EffectivePrefs({
        HostNotificationKind.agentFinished,
      });
      final detail = agentAlertSuggestionDetail(finishedOnly);
      expect(detail, endsWith('finishes a turn.'));
      expect(detail, isNot(contains('needs you')));
    },
  );

  testWidgets(
    'free chat from a password host probes only on tap and follows the launch',
    (tester) async {
      await pump(tester);
      expect(setup, findsOneWidget);
      expect(probes, 0);
      final dismiss = findTooltip('Hide agent setup for this host');
      expect(tester.getSize(dismiss).shortestSide, greaterThanOrEqualTo(48));
      await tester.tap(setup);
      await tester.pumpAndSettle();
      expect(probes, 1);
      expect(find.text('install a coding agent'), findsOneWidget);
      expect(find.text('Set up SSH key (optional)'), findsOneWidget);
      expect(find.text('Open Agent Management (Pro)'), findsOneWidget);
      installed = true;
      await tester.tap(find.text('Check again'));
      await tester.pumpAndSettle();
      expect(probes, 2);
      expect(find.text('sign in to an agent'), findsOneWidget);
      expect(
        find.text(
          'You’re connected over SSH. Start a chat and sign in to the agent if prompted.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('SSH password'), findsNothing);
      expect(find.text('Agent signed in'), findsNothing);
      final required = find.text('Agent sign-in');
      final optional = find.text('Set up SSH key (optional)');
      expect(
        tester.getTopLeft(required).dy,
        lessThan(tester.getTopLeft(optional).dy),
      );
      expect(
        tester.getTopLeft(optional).dy,
        lessThan(tester.getTopLeft(find.text('Start Agent Chat')).dy),
      );
      await tester.tap(find.text('Start Agent Chat'));
      await tester.pumpAndSettle();
      expect(find.text('new agent session'), findsOneWidget);
      expect(find.text(host.label), findsOneWidget);
      expect(manager.starts, isEmpty);
      final start = find.widgetWithText(FilledButton, 'Start session');
      await tester.ensureVisible(start);
      await tester.pumpAndSettle();
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(manager.starts.single.hostId, host.id);
      expect(find.text('chat 1 bridge-1'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('host setup'), findsNothing);
      expect(setup, findsNothing);
      await pump(tester);
      expect(setup, findsNothing);
      expect(push.calls, 0);
    },
  );

  testWidgets(
    'hides setup across reconnection, rebuild and a fresh provider scope',
    (tester) async {
      await pump(tester);
      sessions.change(SshConnectionState.disconnected);
      await tester.pumpAndSettle();
      expect(setup, findsNothing);
      sessions.change(SshConnectionState.connected);
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Hide agent setup for this host'));
      await tester.pumpAndSettle();
      expect(setup, findsNothing);
      await pump(tester);
      expect(setup, findsNothing);
      expect(probes, 0);
    },
  );

  testWidgets(
    'a mounted setup suggestion tracks CLI preferences on host save',
    (tester) async {
      await pump(tester);
      final container = ProviderScope.containerOf(
        tester.element(setup),
        listen: false,
      );
      final cli = container.read(hostCliLaunchPreferencesServiceProvider);
      for (final enabled in [true, false]) {
        await tester.runAsync(
          () => cli.setPreferencesForHost(
            host.id,
            HostCliLaunchPreferences(startInYoloMode: enabled),
          ),
        );
        container.invalidate(allHostsProvider);
        await tester.pumpAndSettle();
        expect(setup, enabled ? findsNothing : findsOneWidget);
      }
      expect(probes, 0);
      expect(permissionCalls, isEmpty);
    },
  );

  testWidgets(
    'never overrides terminal mode, a launch preset, or an older dismissal',
    (tester) async {
      await pump(tester, preset: true);
      expect(setup, findsNothing);
      await tester.runAsync(
        () => settings.setString(
          SettingKeys.agentWindowModePreference,
          AgentWindowModePreference.preferTerminal.storageValue,
        ),
      );
      await pump(tester);
      expect(setup, findsNothing);
      await tester.runAsync(() async {
        await settings.delete(SettingKeys.agentWindowModePreference);
        await settings.setString(
          SettingKeys.hostCliLaunchPreferences,
          '{"1":{"startInYoloMode":true}}',
        );
      });
      await pump(tester);
      expect(setup, findsNothing);
      await tester.runAsync(() async {
        await settings.delete(SettingKeys.hostCliLaunchPreferences);
        await settings.setString(
          SettingKeys.hostSetupChecklist,
          '{"1":{"dismissed":true}}',
        );
      });
      await pump(tester);
      expect(setup, findsNothing);
      expect(probes, 0);
    },
  );

  testWidgets(
    'a dismissed setup stays hidden during a reload and retained-data error',
    (tester) async {
      final slow = _SlowSettings(db);
      settings = slow;
      await tester.runAsync(
        () => settings.setString(
          SettingKeys.hostSetupChecklist,
          '{"1":{"dismissed":true}}',
        ),
      );
      await pump(tester);
      expect(setup, findsNothing);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold)),
        listen: false,
      );
      final read = slow.checklistRead = Completer<String?>();
      container.invalidate(settingsGenerationProvider);
      await tester.pump();
      expect(setup, findsNothing);
      await tester.pumpAndSettle();
      final loading = container.read(hostSetupPersistedStateProvider);
      expect(loading.isLoading, isTrue);
      expect(loading.value?[host.id]?.dismissed, isTrue);
      expect(setup, findsNothing);
      read.completeError(StateError('reload failed'));
      await tester.pump();
      expect(setup, findsNothing);
      await tester.pumpAndSettle();
      final failed = container.read(hostSetupPersistedStateProvider);
      expect(failed.hasError, isTrue);
      expect(failed.value?[host.id]?.dismissed, isTrue);
      expect(setup, findsNothing);
      // A successful replacement without a record for this host is different.
      slow.checklistRead = Completer<String?>()..complete('{}');
      container.invalidate(settingsGenerationProvider);
      await tester.pumpAndSettle();
      expect(setup, findsOneWidget);
      expect(probes, 0);
    },
  );

  testWidgets('plain SSH, tmux, another workspace and demo hosts stay quiet', (
    tester,
  ) async {
    for (final backend in [null, RemoteMuxBackend.tmux]) {
      session.remoteMuxBackend = backend;
      show(_shell);
      await pump(tester);
      expect(setup, findsNothing);
      show(_working);
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
    }
    session
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'other';
    await pump(tester);
    expect(alerts, findsNothing);
    session.remoteMuxSessionName = 'work';
    host = testHost(
      label: '${AppReviewDemoService.demoHostLabelPrefix} Host',
      tags: 'app-review,demo',
    );
    await pump(tester);
    expect(alerts, findsNothing);
    show(_shell);
    await tester.pumpAndSettle();
    expect(setup, findsNothing);
  });

  testWidgets('no suggestions with competing connections for one host', (
    tester,
  ) async {
    await pump(tester);
    sessions.addSecondConnection();
    await tester.pumpAndSettle();
    expect(setup, findsNothing);
    show(_working);
    await tester.pumpAndSettle();
    expect(alerts, findsNothing);
  });

  testWidgets('cancelling the launch leaves the checklist available', (
    tester,
  ) async {
    installed = true;
    await pump(tester);
    await tester.tap(setup);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start Agent Chat'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Start Agent Chat'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(setup, findsOneWidget);
    expect(manager.starts, isEmpty);
    expect(push.calls, 0);
  });

  testWidgets('a real native turn offers settings until idle or detached', (
    tester,
  ) async {
    await pump(tester);
    final agent = fakeAcpSession(promptStatus: AcpPromptStatus.streaming);
    show(_shell, agent);
    await tester.pumpAndSettle();
    expect(alerts, findsNothing);
    expect(setup, findsNothing);
    show(_native, agent);
    await tester.pumpAndSettle();
    expect(alerts, findsOneWidget);
    for (final next in [
      agent.copyWith(promptStatus: AcpPromptStatus.idle),
      agent.copyWith(promptStatus: AcpPromptStatus.cancelling),
      agent.copyWith(attached: false),
      agent.copyWith(status: AcpConnectionStatus.reconnecting),
    ]) {
      show(_native, next);
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
      expect(setup, findsNothing);
    }
    expect(push.calls, 0);
  });

  testWidgets(
    'a reporting terminal agent offers the existing opt-in, never enables on open',
    (tester) async {
      host = testHost(notifyAgentFinished: false);
      show(_working);
      await pump(tester);
      expect(find.textContaining('needs you.'), findsOneWidget);
      await tester.tap(alerts);
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('push-settings-enabled'));
      expect(find.textContaining('all eligible hosts'), findsOneWidget);
      expect(
        find.textContaining('You may need to allow notifications'),
        findsOneWidget,
      );
      expect(find.textContaining('Choose which hosts'), findsNothing);
      expect(find.textContaining('send a test'), findsNothing);
      expect(find.byKey(const ValueKey('push-settings-test')), findsNothing);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      expect(push.calls, 0);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(push.calls, 1);
      expect(push.snapshot.enabled, isTrue);
      // The embedded route has no second editor for the host choices.
      final choice = find.byKey(ValueKey('push-settings-host-${host.id}'));
      expect(choice, findsOneWidget);
      expect(tester.widget<SwitchListTile>(choice).value, isTrue);
      expect(find.textContaining('Choose which hosts'), findsOneWidget);
      expect(
        find.textContaining('You may need to allow notifications'),
        findsNothing,
      );
      final test = find.byKey(const ValueKey('push-settings-test'));
      await tester.ensureVisible(test);
      await tester.pumpAndSettle();
      await tester.tap(test);
      await tester.pumpAndSettle();
      expect(
        find
            .descendant(
              of: test,
              matching: find.textContaining(
                'Update MonkeyMux on the connected host',
              ),
            )
            .hitTestable(),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
    },
  );

  testWidgets(
    'dismissal lasts across runs without changing notification preferences',
    (tester) async {
      show(_working);
      await pump(tester);
      await tester.tap(findTooltip('Hide background alert suggestion'));
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
      expect(push.calls, 0);
      expect(
        await tester.runAsync(() => hasPushNotificationChoice(settings)),
        isFalse,
      );
      await pump(tester);
      expect(alerts, findsNothing);
    },
  );

  testWidgets(
    'backing out of alert settings retires the suggestion without opting in',
    (tester) async {
      show(_working);
      await pump(tester);
      await tester.tap(alerts);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
      expect(push.calls, 0);
      expect(
        permissionCalls.map((call) => call.method),
        everyElement('canOfferNotifications'),
      );
      expect(
        await tester.runAsync(() => hasPushNotificationChoice(settings)),
        isFalse,
      );
      await pump(tester);
      expect(alerts, findsNothing);
    },
  );

  testWidgets(
    'a persisted opt-out marker alone suppresses the offer across restarts',
    (tester) async {
      show(_working);
      await tester.runAsync(
        () =>
            settings.setBool('push_notifications_opt_out_pending', value: true),
      );
      await pump(tester);
      expect(alerts, findsNothing);
      settings = SettingsService(db);
      await pump(tester);
      expect(alerts, findsNothing);
      expect(permissionCalls, isEmpty);
      expect(push.calls, 0);
    },
  );

  testWidgets(
    'terminal agents without a reported turn never suggest undeliverable alerts',
    (tester) async {
      show(
        const TmuxWindow(
          index: 1,
          name: 'agent',
          isActive: true,
          agentTool: AgentLaunchTool.claudeCode,
        ),
      );
      await pump(tester);
      expect(setup, findsNothing);
      expect(alerts, findsNothing);
      for (final window in [
        const TmuxWindow(
          index: 1,
          name: 'agent',
          isActive: true,
          agentTool: AgentLaunchTool.claudeCode,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.idle,
          ),
        ),
        const TmuxWindow(
          index: 2,
          name: 'unknown',
          isActive: true,
          hasUnsupportedAgentTool: true,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.working,
          ),
        ),
      ]) {
        show(window);
        await tester.pumpAndSettle();
        expect(alerts, findsNothing);
        expect(setup, findsNothing);
      }
      expect(permissionCalls, isEmpty);
    },
  );

  testWidgets(
    'a chat started elsewhere stays completed after recents are cleared',
    (tester) async {
      await pump(tester);
      final container = ProviderScope.containerOf(tester.element(setup));
      final recents = container.read(acpRecentSessionsServiceProvider);
      final recent = AcpRecentSessionRef(
        hostId: host.id,
        providerId: 'copilot',
        bridgeId: 'bridge',
        acpSessionId: 'test',
        createdAt: DateTime(2026),
        lastActivityAt: DateTime(2026),
      );
      // No intervening UI frame. A user can start and delete a chat without
      // ever returning to Connections in between.
      await tester.runAsync(() async {
        await recents.record(recent);
        await recents.remove(recent.key);
      });
      await tester.pumpAndSettle();
      expect(setup, findsNothing);
      await pump(tester);
      expect(setup, findsNothing);
    },
  );

  Future<void> resumeApp(WidgetTester tester) async {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
  }

  testWidgets('resume during a slow dismissal cannot offer alerts again', (
    tester,
  ) async {
    final slow = _SlowSettings(db);
    settings = slow;
    show(_working);
    await pump(tester, secondHost: true);
    expect(alerts, findsNWidgets(2));
    await tester.tap(findTooltip('Hide background alert suggestion').first);
    await tester.pumpAndSettle();
    expect(alerts, findsNothing);
    await resumeApp(tester);
    final visibleDuringSave = alerts.evaluate().length;
    slow.save.complete();
    await tester.pumpAndSettle();
    expect(visibleDuringSave, 0);
    expect(alerts, findsNothing);
    expect(push.calls, 0);
  });

  testWidgets(
    'previous local denial hides the offer and resume rechecks without prompting',
    (tester) async {
      show(_working);
      allowNotifications = false;
      await pump(tester);
      expect(alerts, findsNothing);
      expect(permissionCalls.single.method, 'canOfferNotifications');
      allowNotifications = true;
      await resumeApp(tester);
      expect(alerts, findsOneWidget);
      expect(
        permissionCalls.map((call) => call.method),
        everyElement('canOfferNotifications'),
      );
      expect(push.calls, 0);
    },
  );

  testWidgets(
    'dismissal survives idle, resume and a new turn during a slow save',
    (tester) async {
      final slow = _SlowSettings(db);
      settings = slow;
      show(_working);
      await pump(tester);
      await tester.tap(findTooltip('Hide background alert suggestion'));
      show(_native, fakeAcpSession());
      await tester.pumpAndSettle();
      await tester.pump();
      await resumeApp(tester);
      show(_working);
      await tester.pumpAndSettle();
      final duringSave = alerts.evaluate().length;
      slow.save.complete();
      await tester.pumpAndSettle();
      expect(duringSave, 0);
      expect(alerts, findsNothing);
      expect(push.calls, 0);
    },
  );

  testWidgets(
    'dismissal reaches a second host even if the first turn ends during the save',
    (tester) async {
      final slow = _SlowSettings(db);
      settings = slow;
      show(_working);
      await pump(tester, secondHost: true);
      expect(alerts, findsNWidgets(2));
      await tester.tap(findTooltip('Hide background alert suggestion').first);
      show(_native, fakeAcpSession());
      await tester.pumpAndSettle();
      slow.save.complete();
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
      expect(push.calls, 0);
    },
  );

  testWidgets('respects host, device, registration and permission choices', (
    tester,
  ) async {
    show(_working);
    await pump(tester, available: false);
    expect(alerts, findsNothing);
    for (final disabled in [
      testHost(pushWhenClosed: false),
      testHost(notifyAgentAttention: false, notifyAgentFinished: false),
    ]) {
      host = disabled;
      await pump(tester);
      expect(alerts, findsNothing);
    }
    host = testHost(notifyAgentAttention: false);
    await pump(tester);
    expect(find.textContaining('finishes a turn.'), findsOneWidget);
    for (final state in [
      _available.copyWith(loaded: false),
      _available.copyWith(enabled: true),
      _available.copyWith(busy: true),
      _available.copyWith(failure: PushSetupFailure.permissionDenied),
      _available.copyWith(registeredHostIds: {1}),
      _available.copyWith(disabledHostIds: {1}),
    ]) {
      push.snapshot = state;
      await tester.pumpAndSettle();
      expect(alerts, findsNothing);
    }
    await tester.runAsync(
      () => settings.setBool('push_notifications_enabled', value: false),
    );
    await pump(tester);
    expect(alerts, findsNothing);
    expect(push.calls, 0);
  });
}
