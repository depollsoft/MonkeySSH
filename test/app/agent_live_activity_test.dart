import 'dart:async';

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
import 'package:monkeyssh/domain/services/push/push_event.dart';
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

class _Timeout extends AutoLockTimeoutNotifier {
  @override
  int build() => 1;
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
  int clients = 0,
  String? primary = 'session-1',
  int? decisions,
  Set<String>? busy,
}) => MonkeyMuxAcpBridgeMetadata(
  id: id,
  provider: 'private',
  providerId: 'custom',
  sessionId: primary,
  commandHash: 'private',
  state: MonkeyMuxAcpProviderState.running,
  clientCount: clients,
  pendingPermissionCount: decisions,
  pendingInputCount: decisions == null ? null : 0,
  inFlightSessionRefs: busy
      ?.map((s) => pushNativeChat(id, s)!.sessionRef)
      .toSet(),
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

  test('busy references identify the right fork and preserve ambiguity', () {
    final a = fakeAcpSession(
      key: fakeAcpKey(acpSessionId: 'a'),
      status: AcpConnectionStatus.detached,
    );
    final b = a.copyWith(key: fakeAcpKey(acpSessionId: 'b'));
    AgentActivitySummary busy(Set<String> ids, {bool attached = false}) =>
        _summary(
          sessions: [
            a,
            if (attached) b.copyWith(status: AcpConnectionStatus.ready) else b,
          ],
          bridges: [
            _bridge('bridge-1', primary: 'b', turns: ids.length, busy: ids),
          ],
        );
    for (final attached in [false, true]) {
      final report = busy({'a'}, attached: attached);
      expect(report.running, 1);
      expect(Uri.parse(report.location!).queryParameters['s'], 'a');
    }
    expect(busy({'a', 'b'}).running, 2);
    expect(busy({'a', 'b'}).location, isNull);
    expect(busy({'unknown'}).location, isNull);
    final legacy = _summary(bridges: [_bridge('legacy', turns: 1)]);
    expect(legacy.running, 1);
    expect(legacy.location, isNull);
    expect(
      _summary(
        sessions: [a],
        bridges: [_bridge('bridge-1', primary: null, turns: 1)],
      ).location,
      contains('s=a'),
    );
  });

  test(
    'shared decisions count once and never pick a fork by iteration order',
    () {
      final a = waiting.copyWith(pendingPermissions: [_permission('one')]);
      final b = a.copyWith(
        key: fakeAcpKey(acpSessionId: 'b'),
        status: AcpConnectionStatus.detached,
      );
      for (final first in [
        a,
        a.copyWith(status: AcpConnectionStatus.detached),
      ]) {
        for (final sessions in [
          [first, b],
          [b, first],
        ]) {
          final report = _summary(
            sessions: sessions,
            bridges: [
              _bridge(
                'bridge-1',
                pending: 4,
                decisions: 2,
                clients: first.isLive ? 1 : 0,
              ),
            ],
          );
          expect(report.requests, 2);
          expect(report.location, isNull);
        }
      }
      final sibling = _summary(
        sessions: [fakeAcpSession()],
        bridges: [
          _bridge(
            'bridge-1',
            primary: 'b',
            pending: 3,
            decisions: 1,
            clients: 1,
          ),
        ],
      );
      expect(sibling.requests, 1);
      expect(Uri.parse(sibling.location!).queryParameters['s'], 'b');
    },
  );

  test('shared decisions exclude local writes from the typed subtotal', () {
    final writing = fakeAcpSession(
      pendingWrites: [
        AcpPendingWrite(
          requestKey: 'write',
          sessionId: 'session-1',
          path: 'private',
          contentByteLength: 1,
          requestedAt: DateTime(2026),
        ),
      ],
    );
    final result = _summary(
      sessions: [writing],
      bridges: [
        _bridge('bridge-1', primary: 'b', clients: 1, pending: 2, decisions: 1),
      ],
    );
    expect(result.requests, 2);
    expect(result.location, isNull);
  });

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
        'observedAtMs': report.observedAt.millisecondsSinceEpoch,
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
      final resumed = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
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
            if (polls > 1) return resumed.future;
            return [_bridge('detached', pending: 1)];
          }),
        ],
      );
      addTearDown(manager.dispose);

      container
        ..read(authStateProvider)
        ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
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
      manager.emit(
        AcpSessionManagerState(sessions: [fakeAcpSession(title: 'changed')]),
      );
      await tester.pump(Duration.zero);
      expect(polls, 1);
      expect(subscription.read(), same(report));
      manager.emit(AcpSessionManagerState(sessions: [working]));
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.running, 1);
      expect(subscription.read().summary.requests, 1);
      expect(subscription.read().observedAt, report.observedAt);
      expect(subscription.read().tapId, report.tapId);
      manager.emit(AcpSessionManagerState(sessions: [fakeAcpSession()]));
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.requests, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      container.invalidate(liveActivitiesAvailableProvider);
      await tester.pump(Duration.zero);
      expect(polls, 2);
      expect(
        subscription.read().resolve(report.tapId),
        report.summary.location,
      );
      resumed.complete([]);
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.requests, 0);
      container.dispose();
    },
  );

  testWidgets(
    'fresh foreground reports refresh at a bounded cadence and expire while hidden',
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
            return [_bridge('other', pending: 1)];
          }),
        ],
      );
      addTearDown(manager.dispose);
      container
        ..read(authStateProvider)
        ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final subscription = container.listen(
        agentActivityReportProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      final initial = subscription.read();
      expect(initial.summary.requests, 1);
      await tester.pump(const Duration(seconds: 30));
      expect(polls, 2);
      expect(subscription.read(), same(initial));
      await tester.pump(const Duration(seconds: 90));
      final refreshed = subscription.read();
      expect(
        refreshed.observedAt,
        initial.observedAt.add(const Duration(minutes: 2)),
      );
      expect(refreshed.resolve(refreshed.tapId), initial.summary.location);
      expect(polls, 5);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 3));
      expect(polls, 5);
      expect(subscription.read().resolve(refreshed.tapId), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      final resumed = subscription.read();
      expect(resumed.tapId, isNot(refreshed.tapId));
      expect(resumed.resolve(resumed.tapId), initial.summary.location);
      final visible = container.listen(
        connectionBridgeMetadataProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      expect(polls, 7, reason: 'The visible surface refreshes immediately.');
      await tester.pump(connectionAttentionPollInterval);
      expect(polls, 8);
      visible.close();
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
        autoLockTimeoutNotifierProvider.overrideWith(_Timeout.new),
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
    final initial = reports.last;
    await tester.pump(const Duration(minutes: 1));
    final first = reports.last;
    expect(
      first.observedAt,
      initial.observedAt.add(const Duration(minutes: 1)),
    );
    expect(first.resolve(first.tapId), initial.summary.location);
    manager.emit(
      AcpSessionManagerState(sessions: [working.copyWith(title: 'private')]),
    );
    await tester.pump(Duration.zero);
    expect(reports.last, same(first));
    manager.emit(AcpSessionManagerState(sessions: [waiting]));
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 2);
    expect(reports.last.protect, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    expect(reports.last.tapId, isNull);
    auth.current = AuthState.locked;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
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
