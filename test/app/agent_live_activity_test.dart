import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/agent_live_activity.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/background_ssh_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';

import '../support/fake_acp_session_manager.dart';

class _Client extends Mock implements SSHClient {}

class _Auth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unknown;

  AuthState get current => state;

  set current(AuthState value) => state = value;
}

class _Enabled extends BooleanSettingsNotifier {
  _Enabled() : super(SettingKeys.agentLiveActivity, defaultValue: false);

  @override
  bool build() => false;

  bool get current => state;

  set current(bool value) => state = value;
}

class _Connections extends ActiveSessionsNotifier {
  final session = SshSession(
    connectionId: 42,
    hostId: 1,
    client: _Client(),
    config: const SshConnectionConfig(
      hostname: 'secret.test',
      port: 22,
      username: 'private',
    ),
  );

  @override
  Map<int, SshConnectionState> build() => {42: SshConnectionState.connected};

  @override
  SshSession? getSession(int connectionId) => session;

  void dropConnection() => state = {};
}

AcpPendingPermission _permission(String id) => AcpPendingPermission(
  requestKey: id,
  sessionId: 'private',
  toolCallId: 'call',
  options: const [],
  requestedAt: DateTime(2026),
);

MonkeyMuxAcpBridgeMetadata _bridge(
  String id, {
  int pending = 0,
  int turns = 0,
}) => MonkeyMuxAcpBridgeMetadata(
  id: id,
  provider: 'private',
  providerId: 'custom',
  sessionId: 'session-1',
  commandHash: 'private',
  state: MonkeyMuxAcpProviderState.running,
  clientCount: 0,
  pendingRequestCount: pending,
  inFlightTurnCount: turns,
  lastActivity: DateTime(2026),
  startedAt: DateTime(2026),
  nextSequence: 1,
);

AgentActivitySummary _summary({
  List<AcpSessionState> sessions = const [],
  List<MonkeyMuxAcpBridgeMetadata> bridges = const [],
  List<TmuxWindow> windows = const [],
  HostNotificationPrefs prefs = const HostNotificationPrefs(),
}) => summarizeAgentActivity(
  sessions: sessions,
  bridges: HostBridgeMetadata({
    1: HostBridges(connectionId: 42, bridges: bridges),
  }),
  connectedHosts: {1: prefs},
  workspaces: [
    for (final connectionId in [42, 43])
      (
        hostId: 1,
        connectionId: connectionId,
        name: 'private',
        windows: windows,
      ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final working = fakeAcpSession(promptStatus: AcpPromptStatus.streaming);
  final waiting = working.copyWith(
    title: 'sensitive prompt',
    pendingPermissions: [_permission('first'), _permission('second')],
  );

  test('counts decisions once, prefers the waiting chat and ignores disconnected hosts', () {
    final summary = _summary(
      sessions: [
        waiting,
        working.copyWith(key: fakeAcpKey(hostId: 2)),
        working.copyWith(key: fakeAcpKey(bridgeId: 'other')),
        fakeAcpSession(key: fakeAcpKey(bridgeId: 'idle')),
      ],
      bridges: [_bridge('bridge-1', pending: 2, turns: 1)],
      windows: const [
        TmuxWindow(
          index: 3,
          id: '@5',
          name: 'private',
          isActive: false,
          nativeAcpBridgeId: 'bridge-1',
          nativeAcpProviderId: 'builtin:copilot-cli',
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.working,
          ),
        ),
      ],
    );
    expect(summary.requests, 2);
    expect(summary.running, 1);
    final uri = Uri.parse(summary.location!);
    expect(uri.path, '/terminal/1');
    expect(uri.queryParameters, containsPair('connectionId', '42'));
    expect(uri.queryParameters, containsPair('tmuxWindowId', '@5'));
    expect(uri.queryParameters, containsPair('s', 'session-1'));
  });

  test(
    'retained requests need a current bridge, idle live state overrides a poll',
    () {
      final detached = waiting.copyWith(status: AcpConnectionStatus.detached);
      expect(_summary(sessions: [detached]).requests, 0);
      expect(
        _summary(
          sessions: [detached],
          bridges: [_bridge('bridge-1', pending: 1)],
        ).requests,
        1,
      );
      expect(
        _summary(
          sessions: [fakeAcpSession()],
          bridges: [_bridge('bridge-1', turns: 1)],
        ).running,
        0,
      );
      final summary = _summary(
        bridges: [_bridge('a', pending: 1), _bridge('b', turns: 1)],
      );
      expect(summary.requests, 1);
      expect(summary.running, 1);
      expect(
        _summary(
          sessions: [working],
          bridges: [_bridge('b', turns: 1)],
        ).location,
        isNull,
      );
    },
  );

  test(
    'only explicit terminal signals count, once across shared workspaces',
    () {
      const windows = [
        TmuxWindow(
          index: 1,
          id: '@1',
          name: 'private',
          isActive: false,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            message: 'private',
          ),
        ),
        TmuxWindow(
          index: 2,
          id: '@2',
          name: 'private',
          isActive: false,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.working,
          ),
        ),
        TmuxWindow(index: 3, name: 'private', isActive: true, idleSeconds: 0),
      ];
      final summary = _summary(windows: windows);
      expect(summary.requests, 1);
      expect(summary.running, 1);
      expect(
        Uri.parse(summary.location!).queryParameters['tmuxWindowId'],
        '@1',
      );
      expect(_summary(sessions: [waiting], windows: windows).location, isNull);
      expect(
        _summary(
          sessions: [waiting],
          windows: windows,
          prefs: const HostNotificationPrefs(agentAttention: false),
        ).requests,
        0,
      );
      expect(
        _summary(
          sessions: [working],
          windows: windows,
          prefs: const HostNotificationPrefs(agentFinished: false),
        ).running,
        0,
      );
    },
  );

  test(
    'the channel contains only counts and a random, expiring lookup key',
    () async {
      const channel = MethodChannel('xyz.depollsoft.monkeyssh/ssh_service');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      addTearDown(() {
        BackgroundSshService.debugIsSupportedPlatformOverride = null;
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
      });
      BackgroundSshService.debugIsSupportedPlatformOverride = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final summary = _summary(sessions: [waiting]);
      final report = AgentActivityReport(summary);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await report.publish();
      expect(calls, isEmpty);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await report.publish();
      expect(calls.single.method, 'updateAgentStatus');
      expect(calls.single.arguments, {
        'running': 0,
        'requests': 2,
        'tapId': report.tapId,
      });
      expect(report.tapId, hasLength(36));
      expect(report.resolve(report.tapId), summary.location);
      expect(report.resolve(AgentActivityReport(summary).tapId), isNull);
      expect(
        report.resolve(
          report.tapId,
          now: DateTime.now().add(const Duration(minutes: 2)),
        ),
        isNull,
      );
      await AgentActivityReport(_summary()).publish();
      expect(calls.last.arguments, {'running': 0, 'requests': 0});
      messenger.setMockMethodCallHandler(channel, null);
      expect(await BackgroundSshService.liveActivitiesEnabled(), isFalse);
    },
  );

  testWidgets(
    'hiding preserves the last report without continuing host polls',
    (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final connections = _Connections();
      final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
      var polls = 0;
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith(() => auth),
          agentLiveActivityEnabledProvider.overrideWith(() => enabled),
          liveActivitiesAvailableProvider.overrideWith((_) async => true),
          activeSessionsProvider.overrideWith(() => connections),
          acpSessionManagerProvider.overrideWithValue(manager),
          hostNotificationPrefsProvider(1)
              .overrideWith((_) => Stream.value(const HostNotificationPrefs())),
          connectionBridgeListerProvider.overrideWithValue((_) async {
            polls++;
            return [_bridge('detached', pending: polls == 1 ? 1 : 0)];
          }),
        ],
      );
      addTearDown(manager.dispose);

      container
        ..read(authStateProvider)
        ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.unlocked;
      enabled.current = true;
      final subscription = container.listen(
        agentActivityReportProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      final report = subscription.read();
      expect(report.summary.requests, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(connectionAttentionPollInterval * 3);
      expect(polls, 1);
      expect(subscription.read(), same(report));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      expect(polls, 2);
      expect(subscription.read().summary.requests, 0);
      container.dispose();
    },
  );

  testWidgets('opt-in, OS permission, auth and connection gate updates', (
    tester,
  ) async {
    final auth = _Auth();
    final enabled = _Enabled();
    final connections = _Connections();
    final manager = FakeAcpSessionManager(sessions: [working]);
    var available = false;
    final container = ProviderContainer(
      overrides: [
        authStateProvider.overrideWith(() => auth),
        agentLiveActivityEnabledProvider.overrideWith(() => enabled),
        liveActivitiesAvailableProvider.overrideWith((_) async => available),
        activeSessionsProvider.overrideWith(() => connections),
        acpSessionManagerProvider.overrideWithValue(manager),
        hostNotificationPrefsProvider(1)
            .overrideWith((_) => Stream.value(const HostNotificationPrefs())),
        connectionBridgeListerProvider.overrideWithValue((_) async => []),
      ],
    );
    addTearDown(manager.dispose);

    final reports = <AgentActivityReport>[];
    container.listen(
      agentActivityReportProvider,
      (_, next) => reports.add(next),
      fireImmediately: true,
    );
    expect(reports.single.summary.running, 0);
    expect(container.read(agentLiveActivityEnabledProvider), isFalse);
    auth.current = AuthState.unlocked;
    await tester.pump(Duration.zero);
    expect(container.read(activeSessionsProvider.exists), isFalse);
    enabled.current = true;
    await tester.pump(Duration.zero);
    expect(container.read(activeSessionsProvider.exists), isFalse);
    available = true;
    container.invalidate(liveActivitiesAvailableProvider);
    await tester.pump(Duration.zero);
    expect(reports.last.summary.running, 1);
    final first = reports.last;
    manager.emit(
      AcpSessionManagerState(sessions: [working.copyWith(title: 'private')]),
    );
    await tester.pump(Duration.zero);
    expect(reports.last, same(first));
    manager.emit(AcpSessionManagerState(sessions: [waiting]));
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 2);
    auth.current = AuthState.locked;
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    expect(reports.last.tapId, isNull);
    auth.current = AuthState.unlocked;
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 2);
    enabled.current = false;
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    enabled.current = true;
    await tester.pump(Duration.zero);
    connections.dropConnection();
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    container.dispose();
  });
}
