// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_outdated_restart.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/agent_outdated_restart_banner.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _FakeAgentManagementService extends Fake
    implements AgentManagementService {
  final StreamController<({int connectionId, Map<String, String?> versions})>
  controller =
      StreamController<
        ({int connectionId, Map<String, String?> versions})
      >.broadcast();

  String? installedVersion;

  @override
  Stream<({int connectionId, Map<String, String?> versions})>
  get installedVersionsStream => controller.stream;

  @override
  String? cachedInstalledVersion(
    SshSession session,
    AgentRuntimeDefinition definition,
  ) => installedVersion;

  @override
  Future<String?> probeInstalledVersion(
    SshSession session,
    AgentRuntimeDefinition definition, {
    bool forceRefresh = false,
    SshExecPriority priority = SshExecPriority.low,
  }) async => installedVersion;

  void emitVersion(int connectionId, String definitionId, String? version) {
    installedVersion = version;
    controller.add((
      connectionId: connectionId,
      versions: {definitionId: version},
    ));
  }

  Future<void> dispose() => controller.close();
}

class _FakeSshService extends Fake implements SshService {
  _FakeSshService(this.activeSessions);

  final List<SshSession> activeSessions;

  @override
  List<SshSession> getSessionsForHost(int hostId) =>
      activeSessions.where((session) => session.hostId == hostId).toList();
}

AcpSessionKey _key({
  String bridgeId = '0123456789abcdef0123456789abcdef',
  String sessionId = 'sess-1',
}) => AcpSessionKey.of(
  hostId: 1,
  providerId: AcpBuiltinProviderIds.copilotCli,
  bridgeId: bridgeId,
  acpSessionId: sessionId,
);

AcpSessionState _session({
  required AcpSessionKey key,
  String version = '0.0.410',
  bool loadSession = true,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
}) {
  final now = DateTime.utc(2026, 12, 8);
  return AcpSessionState(
    key: key,
    providerLabel: 'Copilot CLI',
    cwd: '/work',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    initialization: AcpInitializeResult(
      protocolVersion: 1,
      agentCapabilities: AcpAgentCapabilities(loadSession: loadSession),
      agentInfo: AcpImplementation(name: 'copilot', version: version),
    ),
  );
}

Widget _wrapChat(
  FakeAcpSessionManager manager, {
  required AcpSessionKey key,
  _FakeAgentManagementService? agentManagement,
  SshService? sshService,
  bool embedded = false,
  ValueChanged<AcpSessionKey>? onSessionChanged,
  void Function(AcpSessionKey from, AcpSessionKey to)? onSessionRekeyed,
}) {
  final effectiveAgentManagement =
      agentManagement ?? _FakeAgentManagementService();
  final effectiveSshService = sshService ?? _FakeSshService(const []);
  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      settingsServiceProvider.overrideWithValue(MemorySettingsService()),
      agentManagementServiceProvider.overrideWithValue(
        effectiveAgentManagement,
      ),
      hostAgentFeaturesProvider.overrideWith(
        (_, _) => Stream.value(const HostAgentFeatures()),
      ),
      sshServiceProvider.overrideWithValue(effectiveSshService),
    ],
    child: MaterialApp(
      theme: FluttyTheme.dark,
      home: AgentChatScreen(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        embedded: embedded,
        connectOnMount: false,
        onSessionChanged: onSessionChanged,
        onSessionRekeyed: onSessionRekeyed,
      ),
    ),
  );
}

Future<void> _sendDraft(WidgetTester tester, String text) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(AcpComposer),
      matching: find.byType(TextField),
    ),
    text,
  );
  await tester.pump();
  final sendButton = findTooltip('Send');
  await tester.tap(
    sendButton.evaluate().isNotEmpty
        ? sendButton
        : findTooltip('Queue message'),
  );
  await tester.pump();
}

void main() {
  setUpAll(() {
    FluttyTheme.debugUseSystemFonts = true;
  });

  group('AgentOutdatedRestartBanner', () {
    testWidgets(
      'renders versions, handles Restart and Dismiss, and stacks narrowly',
      (tester) async {
        var restarted = 0;
        var dismissed = 0;
        const offer = AgentOutdatedRestartOffer(
          agentLabel: 'Claude Code',
          runningVersion: '2.1.50',
          installedVersion: '2.1.55',
          dismissalKey: 'term:@1:42:2.1.50->2.1.55',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 280,
                  child: AgentOutdatedRestartBanner(
                    offer: offer,
                    onRestart: () => restarted++,
                    onDismiss: () => dismissed++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsOneWidget,
        );
        expect(
          find.textContaining('2.1.55', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('2.1.50', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('acp-notice-stacked')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('agent-outdated-restart-action')),
        );
        await tester.tap(
          find.byKey(const ValueKey('agent-outdated-restart-dismiss')),
        );
        expect(restarted, 1);
        expect(dismissed, 1);
      },
    );

    testWidgets('shows progress and disables actions while restarting', (
      tester,
    ) async {
      var restarted = 0;
      const offer = AgentOutdatedRestartOffer(
        agentLabel: 'Claude Code',
        runningVersion: '2.1.50',
        installedVersion: '2.1.55',
        dismissalKey: 'term:@1:42:2.1.50->2.1.55',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Scaffold(
            body: AgentOutdatedRestartBanner(
              offer: offer,
              restarting: true,
              onRestart: () => restarted++,
              onDismiss: () {},
            ),
          ),
        ),
      );
      expect(find.text('Restarting Claude Code…'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('agent-outdated-restart-action')),
      );
      expect(restarted, 0);
    });
  });

  group('AgentChatScreen /restart and outdated banner', () {
    testWidgets(
      '/restart rekeys embedded host immediately on publish and resumes session',
      (tester) async {
        final oldKey = _key();
        final nextKey = _key(bridgeId: 'fedcba9876543210fedcba9876543210');
        final gate = Completer<void>();
        final manager = FakeAcpSessionManager(sessions: [_session(key: oldKey)])
          ..restartPublishedKey = nextKey
          ..restartSessionGate = gate
          ..restartSessionState = _session(key: nextKey, version: '0.0.415');
        final changed = <AcpSessionKey>[];
        final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];

        await tester.pumpWidget(
          _wrapChat(
            manager,
            key: oldKey,
            embedded: true,
            onSessionChanged: changed.add,
            onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          ),
        );
        await tester.pumpAndSettle();

        await _sendDraft(tester, '/restart');
        await tester.pump();

        // Embedded host is rekeyed in place as soon as the new session is
        // published, before restart completion.
        expect(rekeyed, [(oldKey, nextKey)]);
        expect(changed, isEmpty);

        gate.complete();
        await tester.pumpAndSettle();

        expect(manager.restartedSessions, [oldKey]);
        expect(manager.sentPrompts, isEmpty);
        expect(rekeyed, [(oldKey, nextKey)]);
        expect(changed, isEmpty);
        expect(find.text('Restarted Copilot CLI (0.0.415).'), findsOneWidget);
      },
    );

    testWidgets(
      '/restart follows provisional key to a fresh session id for empty sessions',
      (tester) async {
        final oldKey = _key(sessionId: 'sess-empty');
        const nextBridgeId = 'fedcba9876543210fedcba9876543210';
        final provisionalKey = _key(bridgeId: nextBridgeId, sessionId: '');
        final finalKey = _key(bridgeId: nextBridgeId, sessionId: 'sess-fresh');
        final gate = Completer<void>();
        final manager = FakeAcpSessionManager(sessions: [_session(key: oldKey)])
          ..restartPublishedKey = provisionalKey
          ..restartSessionGate = gate
          ..restartSessionState = _session(key: finalKey, version: '0.0.415');
        final changed = <AcpSessionKey>[];
        final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];

        await tester.pumpWidget(
          _wrapChat(
            manager,
            key: oldKey,
            embedded: true,
            onSessionChanged: changed.add,
            onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          ),
        );
        await tester.pumpAndSettle();

        await _sendDraft(tester, '/restart');
        await tester.pump();

        expect(rekeyed, [(oldKey, provisionalKey)]);
        expect(changed, isEmpty);

        gate.complete();
        await tester.pumpAndSettle();

        expect(manager.restartedSessions, [oldKey]);
        expect(rekeyed, [(oldKey, provisionalKey), (provisionalKey, finalKey)]);
        expect(changed, isEmpty);
        expect(find.text('Restarted Copilot CLI (0.0.415).'), findsOneWidget);
      },
    );

    testWidgets(
      '/restart failure after publish shows setup failure with retry on new key',
      (tester) async {
        final oldKey = _key();
        final nextKey = _key(bridgeId: '11223344556677881122334455667788');
        const error = AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message: 'Session load failed.',
        );
        final manager = FakeAcpSessionManager(sessions: [_session(key: oldKey)])
          ..restartPublishedKey = nextKey
          ..restartSessionError = error;
        manager.setupFailures[nextKey.value] = const AcpSetupFailure(
          providerLabel: 'Copilot CLI',
          error: error,
        );
        final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];

        await tester.pumpWidget(
          _wrapChat(
            manager,
            key: oldKey,
            embedded: true,
            onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          ),
        );
        await tester.pumpAndSettle();

        await _sendDraft(tester, '/restart');
        await tester.pumpAndSettle();

        expect(rekeyed, [(oldKey, nextKey)]);
        expect(find.text('Session load failed.'), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);
      },
    );

    testWidgets('/restart refuses cleanly while a turn is streaming', (
      tester,
    ) async {
      final key = _key();
      final manager = FakeAcpSessionManager(
        sessions: [_session(key: key, promptStatus: AcpPromptStatus.streaming)],
      );

      await tester.pumpWidget(_wrapChat(manager, key: key));
      await tester.pump();

      await _sendDraft(tester, '/restart');
      await tester.pump();

      expect(manager.restartedSessions, isEmpty);
      expect(manager.sentPrompts, isEmpty);
      expect(
        find.text('Wait for the current turn to finish before restarting.'),
        findsOneWidget,
      );
    });

    testWidgets('non-resumable agent does not offer /restart', (tester) async {
      final key = _key();
      final manager = FakeAcpSessionManager(
        sessions: [_session(key: key, loadSession: false)],
      );

      await tester.pumpWidget(_wrapChat(manager, key: key));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.descendant(
          of: find.byType(AcpComposer),
          matching: find.byType(TextField),
        ),
        '/res',
      );
      await tester.pump();

      expect(find.text('/restart'), findsNothing);
    });

    testWidgets(
      'gently offers restart when outdated, hides while busy, and supports dismiss & restart',
      (tester) async {
        final oldKey = _key();
        final nextKey = _key(bridgeId: 'abcdef0123456789abcdef0123456789');
        final manager = FakeAcpSessionManager(sessions: [_session(key: oldKey)])
          ..restartSessionState = _session(key: nextKey, version: '0.0.415');
        final agentManagement = _FakeAgentManagementService()
          ..installedVersion = '0.0.415';
        addTearDown(agentManagement.dispose);

        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        final sshSession = SshSession(
          connectionId: 9,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'dev.example.com',
            port: 22,
            username: 'dev',
          ),
        );

        await tester.pumpWidget(
          _wrapChat(
            manager,
            key: oldKey,
            agentManagement: agentManagement,
            sshService: _FakeSshService([sshSession]),
          ),
        );
        await tester.pumpAndSettle();

        // Offer appears when idle, resumable, and outdated.
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsOneWidget,
        );

        // Hides immediately when a turn starts.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              _session(key: oldKey, promptStatus: AcpPromptStatus.streaming),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsNothing,
        );

        // Returns when idle again.
        manager.emit(AcpSessionManagerState(sessions: [_session(key: oldKey)]));
        await tester.pump();
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsOneWidget,
        );

        // Dismiss hides this version transition.
        await tester.tap(
          find.byKey(const ValueKey('agent-outdated-restart-dismiss')),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsNothing,
        );

        // An even newer installed version re-offers gently.
        agentManagement.emitVersion(9, 'cli:copilot', '0.0.420');
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsOneWidget,
        );

        // Removing the executable emits null and hides the restart offer.
        agentManagement.emitVersion(9, 'cli:copilot', null);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsNothing,
        );

        // Reinstalling the newer version restores the offer.
        agentManagement.emitVersion(9, 'cli:copilot', '0.0.420');
        await tester.pump();
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsOneWidget,
        );

        // Tapping Restart restarts onto the newer session.
        manager.restartSessionState = _session(
          key: nextKey,
          version: '0.0.420',
        );
        await tester.tap(
          find.byKey(const ValueKey('agent-outdated-restart-action')),
        );
        await tester.pumpAndSettle();

        expect(manager.restartedSessions, [oldKey]);
        expect(
          find.byKey(const ValueKey('agent-outdated-restart-banner')),
          findsNothing,
        );
      },
    );
  });
}
