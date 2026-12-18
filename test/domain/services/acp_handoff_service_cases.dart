// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/acp_handoff_agent_discovery.dart';
import 'package:monkeyssh/domain/services/acp_handoff_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/hidden_agent_tools.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/acp_test_fakes.dart';
import '../../helpers/mocks.dart';

class _MutableActiveSessionsNotifier extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => const <int, SshConnectionState>{};

  Map<int, SshConnectionState> get states => state;

  set states(Map<int, SshConnectionState> next) {
    state = next;
  }
}

class _Agents implements AcpHandoffAgents {
  final calls = <({int hostId, bool yolo})>[];
  Exception? error;
  List<AcpHandoffAgent>? customAgents;

  @override
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  }) async {
    calls.add((hostId: hostId, yolo: startInYoloMode));
    if (error case final error?) throw error;
    if (customAgents case final custom?) return custom;
    return [
      AcpHandoffAgent(
        id: 'codex',
        providerId: AcpBuiltinProviderIds.codex,
        label: 'Codex',
        aliases: const ['codex-cli'],
        command: startInYoloMode ? 'exec codex-acp --yolo' : 'exec codex-acp',
      ),
      const AcpHandoffAgent.unavailable(
        id: 'antigravity',
        providerId: AcpBuiltinProviderIds.antigravity,
        label: 'Antigravity',
        problem: 'Antigravity is not set up for native chat.',
      ),
    ];
  }
}

Future<void> _pump() => pumpAcpEventLoop();

/// Registers tests for the agent handoff service.
void registerDomainServicesAcpHandoffServiceTests() {
  group('acp_handoff_service', () {
    late AppDatabase database;
    late FakeAcpBridgeConnector connector;
    late AcpSessionManager manager;
    late AcpHandoffService service;
    late _Agents agents;
    late DateTime now;
    final hidden = <int, Set<AgentLaunchTool>>{};
    var enabled = true;
    var turnsInFlight = 0;
    var bridgeOffersHandoff = true;

    void build() {
      connector = FakeAcpBridgeConnector(
        supportsAgentHandoff: bridgeOffersHandoff,
        metadataBuilder: (bridgeId) =>
            fakeAcpBridgeMetadata(bridgeId, inFlightTurnCount: turnsInFlight),
      );
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 10),
        handoffRetryBaseDelay: const Duration(milliseconds: 25),
      );
      service = AcpHandoffService(
        manager: manager,
        agents: agents,
        isEnabledForHost: (_) => enabled,
        hiddenToolsForHost: (hostId) async => hidden[hostId] ?? const {},
        diagnostics: const NoopDiagnosticsLogger(),
        clock: () => now,
      );
    }

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      enabled = true;
      turnsInFlight = 0;
      bridgeOffersHandoff = true;
      now = DateTime(2026, 12);
      hidden.clear();
      agents = _Agents();
      build();
      addTearDown(() async {
        service.dispose();
        await manager.dispose();
        await database.close();
      });
    });

    Future<AcpSessionKey> start({
      bool autoApprove = false,
      String providerId = AcpBuiltinProviderIds.copilotCli,
    }) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: providerId,
        cwd: '/repo',
        autoApprovePermissions: autoApprove,
      );
      await _pump();
      return (result as AcpSessionLaunchStarted).key;
    }

    FakeAcpTransport wireOf(AcpSessionKey key) =>
        connector.transports[key.bridgeId]!;

    Map<String, Object?>? handoffServer(FakeAcpTransport wire) {
      final servers =
          (wire.paramsFor('session/new').single['mcpServers']! as List)
              .cast<Map>();
      return servers
          .where((server) => server['command'] == kAcpHandoffMarkerCommand)
          .firstOrNull
          ?.cast<String, Object?>();
    }

    List<Map<String, Object?>> configs(FakeAcpTransport wire) => [
      for (final notification in wire.notifications)
        if (notification.method == kAcpHandoffConfigureMethod)
          notification.params,
    ];

    AcpSessionState stateOf(AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)!;

    test('a chat is given the handoff server and its bridge is told how to '
        'start the other agents', () async {
      final key = await start();
      final wire = wireOf(key);

      final server = handoffServer(wire)!;
      expect(server['name'], kAcpHandoffServerName);
      expect(
        (server['args']! as List).single,
        matches(RegExp(r'^[0-9a-f]{32}$')),
      );

      final config = configs(wire).single;
      expect(config['enabled'], isTrue);
      expect(config['autoApprove'], isFalse);
      expect(config['agents'], [
        {
          'id': 'codex',
          'label': 'Codex',
          'aliases': ['codex-cli'],
          'providerId': AcpBuiltinProviderIds.codex,
          'command': 'exec codex-acp',
        },
        {
          'id': 'antigravity',
          'label': 'Antigravity',
          'providerId': AcpBuiltinProviderIds.antigravity,
          'problem': 'Antigravity is not set up for native chat.',
        },
      ]);
      // The bridge starts agents while the app is away, so what it announces
      // leaves out what only an attached app can serve.
      final initialize = config['initialize']! as Map;
      expect(initialize['protocolVersion'], 1);
      final capabilities = initialize['clientCapabilities']! as Map;
      expect(capabilities.containsKey('fs'), isFalse);
      expect(capabilities['terminal'], isNot(true));
      expect(agents.calls, [(hostId: 1, yolo: false)]);
    });

    test(
      'handoff applies host visibility to warm caches in both permission modes',
      () async {
        Future<List<String>> offered(int hostId, {bool auto = false}) async {
          final config = await service.configFor(hostId, autoApprove: auto);
          return config.agents.map((agent) => agent.id).toList();
        }

        const all = ['codex', 'antigravity'];
        expect(await offered(1), all);
        expect(await offered(1, auto: true), all);
        hidden[1] = {AgentLaunchTool.codex};
        expect(await offered(1), ['antigravity']);
        expect(await offered(2), all);
        hidden[1]!.add(AgentLaunchTool.antigravity);
        expect(await offered(1, auto: true), isEmpty);
        hidden.clear();
        expect(await offered(1), all);
        expect(agents.calls, hasLength(3));
      },
    );

    test('a handed-off chat is started as permissive as the chat that hands '
        'off, and no more', () async {
      final key = await start(autoApprove: true);
      final wire = wireOf(key);
      final config = configs(wire).single;
      expect(config['autoApprove'], isTrue);
      expect(
        ((config['agents']! as List).first as Map)['command'],
        'exec codex-acp --yolo',
      );

      await manager.setAutoApprovePermissions(key, enabled: false);
      await _pump();
      final updated = configs(wire).last;
      expect(updated['autoApprove'], isFalse);
      expect(
        ((updated['agents']! as List).first as Map)['command'],
        'exec codex-acp',
      );
    });

    test('nothing is offered while the setting is off, and open chats are '
        'told when it changes', () async {
      enabled = false;
      final off = await start();
      expect(handoffServer(wireOf(off)), isNull);
      expect(configs(wireOf(off)).single, containsPair('enabled', false));
      expect(agents.calls, isEmpty);

      enabled = true;
      service.settingChanged();
      await _pump();
      expect(configs(wireOf(off)).last, containsPair('enabled', true));

      enabled = false;
      service.settingChanged();
      await _pump();
      expect(configs(wireOf(off)).last, containsPair('enabled', false));
    });

    test('a bridge that cannot hand off is sent nothing', () async {
      service.dispose();
      await manager.dispose();
      bridgeOffersHandoff = false;
      build();
      final key = await start();
      expect(handoffServer(wireOf(key)), isNull);
      expect(configs(wireOf(key)), isEmpty);
      expect(agents.calls, isEmpty);
    });

    test(
      'a host is asked for its agents once for chats opened together',
      () async {
        await start();
        await start();
        expect(agents.calls, hasLength(1));

        now = now.add(service.cacheFor + const Duration(seconds: 1));
        await start();
        expect(agents.calls, hasLength(2));
      },
    );

    test(
      'a host that cannot be asked offers no agents and is asked again',
      () async {
        agents.error = Exception('offline');
        final first = await start();
        final config = configs(wireOf(first)).single;
        expect(config['enabled'], isTrue);
        expect(config['agents'], isEmpty);

        agents.error = null;
        final second = await start();
        expect(configs(wireOf(second)).single['agents'], hasLength(2));
      },
    );

    test('a prompt the bridge sent shows in the chat, and the chat waits for '
        'that turn before sending its own', () async {
      final key = await start();
      final wire = wireOf(key);
      turnsInFlight = 1;
      wire.notify(kAcpHostPromptMethod, {
        'sessionId': key.acpSessionId,
        'prompt': [
          {'type': 'text', 'text': '[MonkeySSH] Codex finished task t1.'},
        ],
      });
      await _pump();

      final shown = stateOf(key).timeline.entries.whereType<AcpMessageEntry>();
      expect(shown.single.role, AcpMessageRole.user);
      expect(
        shown.single.content.whereType<AcpTextContent>().single.text,
        '[MonkeySSH] Codex finished task t1.',
      );
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      // The user's own message waits for the agent to finish that turn.
      final sent = manager.prompt(key, const [AcpTextContent('and then?')]);
      await _pump();
      expect(wire.paramsFor('session/prompt'), isEmpty);
      // The turn was watched as it ran, so nothing is loaded again after it.
      expect(wire.methods, isNot(contains('session/load')));

      turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(wire.paramsFor('session/prompt'), hasLength(1));
      expect(wire.methods, isNot(contains('session/load')));
      sent.ignore();
    });

    test('a prompt the bridge sent another session is ignored', () async {
      final key = await start();
      wireOf(key).notify(kAcpHostPromptMethod, {
        'sessionId': 'another-session',
        'prompt': [
          {'type': 'text', 'text': 'not for this chat'},
        ],
      });
      await _pump();
      expect(stateOf(key).timeline.entries, isEmpty);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('AcpHandoffAgent serializes safeCommand only when present', () {
      const withSafe = AcpHandoffAgent(
        id: 'copilot',
        providerId: AcpBuiltinProviderIds.copilotCli,
        label: 'Copilot CLI',
        command: 'exec copilot --yolo --acp',
        safeCommand: 'exec copilot --acp',
      );
      expect(withSafe.toJson()['safeCommand'], 'exec copilot --acp');

      const withoutSafe = AcpHandoffAgent(
        id: 'codex',
        providerId: AcpBuiltinProviderIds.codex,
        label: 'Codex',
        command: 'exec codex-acp',
      );
      expect(withoutSafe.toJson().containsKey('safeCommand'), isFalse);
    });

    test('downgraded handoff child keeps Ask policy under YOLO parent and '
        'parent policy toggles', () async {
      final key = await start(autoApprove: true);
      final wire = wireOf(key);
      const childSessionId = 'handoff-bridge-t1';

      // Bridge announces a downgraded child with _meta.monkeyssh.permissionPolicy=ask.
      wire.notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'subagent_update',
          'sessionId': childSessionId,
          'title': 'Codex · Careful review',
          'state': {'state': 'running'},
          'capabilities': <String, Object?>{'cancel': <String, Object?>{}},
          '_meta': {
            'monkeyssh': {'permissionPolicy': 'ask'},
          },
        },
      });
      await _pump();

      // Parent toggles Ask -> YOLO; downgraded child must remain Ask.
      await manager.setPermissionPolicy(key, AcpPermissionPolicy.ask);
      await manager.setPermissionPolicy(key, AcpPermissionPolicy.yolo);
      await _pump();

      // Relayed permission request from the downgraded child must NOT be
      // auto-approved; it must surface in pendingPermissions for user approval.
      wire.sendServerRequest('session/request_permission', {
        'sessionId': childSessionId,
        'toolCall': {
          'toolCallId': 'tc-1',
          'title': 'Run command',
          'kind': 'execute',
        },
        'options': [
          {
            'optionId': 'allow-once',
            'kind': 'allow_once',
            'name': 'Allow once',
          },
          {'optionId': 'reject-once', 'kind': 'reject_once', 'name': 'Reject'},
        ],
        '_meta': {
          'monkeyssh': {'permissionPolicy': 'ask'},
        },
      });
      await _pump();

      final pending = stateOf(key).pendingPermissions;
      expect(pending, hasLength(1));
      expect(pending.single.sessionId, childSessionId);

      // Clean up the pending request so teardown finishes cleanly.
      await manager.respondToPermission(
        key,
        pending.single.requestKey,
        'reject-once',
      );
      await _pump();
      expect(stateOf(key).pendingPermissions, isEmpty);

      // A nested subagent spawned under the downgraded child must also inherit
      // the Ask override (even without _meta on the nested permission request).
      const nestedSessionId = 'nested-subagent-1';
      wire.notify('session/update', {
        'sessionId': childSessionId,
        'update': {
          'sessionUpdate': 'subagent_update',
          'sessionId': nestedSessionId,
          'title': 'Nested helper',
          'state': {'state': 'running'},
        },
      });
      await _pump();

      wire.sendServerRequest('session/request_permission', {
        'sessionId': nestedSessionId,
        'toolCall': {
          'toolCallId': 'tc-nested',
          'title': 'Nested command',
          'kind': 'execute',
        },
        'options': [
          {
            'optionId': 'allow-once',
            'kind': 'allow_once',
            'name': 'Allow once',
          },
          {'optionId': 'reject-once', 'kind': 'reject_once', 'name': 'Reject'},
        ],
      });
      await _pump();

      final nestedPending = stateOf(key).pendingPermissions;
      expect(nestedPending, hasLength(1));
      expect(nestedPending.single.sessionId, nestedSessionId);

      await manager.respondToPermission(
        key,
        nestedPending.single.requestKey,
        'reject-once',
      );
      await _pump();
      expect(stateOf(key).pendingPermissions, isEmpty);
    });

    test(
      'handoff is scoped per host and settingChanged targets one host',
      () async {
        final enabledHosts = <int>{1};
        service.dispose();
        service = AcpHandoffService(
          manager: manager,
          agents: agents,
          isEnabledForHost: enabledHosts.contains,
          diagnostics: const NoopDiagnosticsLogger(),
          clock: () => now,
        );

        final host1Result = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        final host2Result = await manager.startNewSession(
          hostId: 2,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/repo',
        );
        await _pump();
        final key1 = (host1Result as AcpSessionLaunchStarted).key;
        final key2 = (host2Result as AcpSessionLaunchStarted).key;

        expect(handoffServer(wireOf(key1)), isNotNull);
        expect(configs(wireOf(key1)).last['enabled'], isTrue);
        expect(handoffServer(wireOf(key2)), isNull);
        expect(configs(wireOf(key2)).last['enabled'], isFalse);

        final host2ConfigsBefore = configs(wireOf(key2)).length;
        enabledHosts.remove(1);
        service.settingChanged(hostId: 1);
        await _pump();
        expect(configs(wireOf(key1)).last['enabled'], isFalse);
        expect(configs(wireOf(key2)).length, host2ConfigsBefore);
      },
    );

    test('hostAgentFeaturesReaderProvider fails closed on database read error '
        'instead of reusing a prior grant', () async {
      final mockRepo = MockHostRepository();
      var shouldThrow = false;
      when(() => mockRepo.getAgentFeatures(7)).thenAnswer((_) async {
        if (shouldThrow) {
          throw StateError('db temporarily unavailable');
        }
        return const HostAgentFeatures(
          agentHandoff: true,
          agentOrchestrator: true,
        );
      });

      final container = ProviderContainer(
        overrides: [hostRepositoryProvider.overrideWithValue(mockRepo)],
      );
      addTearDown(container.dispose);

      final readFeatures = container.read(hostAgentFeaturesReaderProvider);
      final first = await readFeatures(7);
      expect(first.agentHandoff, isTrue);
      expect(first.agentOrchestrator, isTrue);

      shouldThrow = true;
      final failed = await readFeatures(7);
      expect(failed.agentHandoff, isFalse);
      expect(failed.agentOrchestrator, isFalse);
    });

    test('hostOrchestratorSyncProvider pushes updates only when '
        'agentOrchestrator changes', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);

      final mockSsh = MockSshService();
      final mockSession = MockSshSession();
      when(() => mockSession.isClosing).thenReturn(false);
      when(() => mockSession.remoteMuxBackend)
          .thenReturn(RemoteMuxBackend.monkeyMux);
      when(() => mockSession.remoteMuxSessionName).thenReturn('work');
      when(() => mockSsh.getSessionsForHost(1)).thenReturn([mockSession]);
      when(() => mockSsh.getSessionsForHost(2)).thenReturn(const []);

      final mockMux = MockMonkeyMuxService();
      when(
        () => mockMux.setOrchestratorMcp(
          mockSession,
          'work',
          enabled: any(named: 'enabled'),
          unverified: any(named: 'unverified'),
        ),
      ).thenAnswer((_) async => true);

      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<void>(
        hostOrchestratorSyncProvider,
        (_, _) {},
      );
      addTearDown(sub.close);

      // Initial emission establishes baseline without pushing.
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      verifyZeroInteractions(mockMux);

      // Handoff-only change must NOT push set_orchestrator_mcp.
      controller.add(const {1: HostAgentFeatures(agentHandoff: true)});
      await _pump();
      verifyZeroInteractions(mockMux);

      // Enabling orchestrator pushes once with enabled: true.
      controller.add(const {
        1: HostAgentFeatures(agentHandoff: true, agentOrchestrator: true),
      });
      await _pump();
      verify(
        () => mockMux.setOrchestratorMcp(mockSession, 'work', enabled: true),
      ).called(1);

      // Disabling orchestrator pushes once with enabled: false.
      controller.add(const {1: HostAgentFeatures(agentHandoff: true)});
      await _pump();
      verify(
        () => mockMux.setOrchestratorMcp(mockSession, 'work', enabled: false),
      ).called(1);
    });

    test('hostOrchestratorSyncProvider updates host-wide policy on SSH '
        'connections without an attached MonkeyMux workspace', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);

      final mockSsh = MockSshService();
      final detachedSession = MockSshSession();
      when(() => detachedSession.isClosing).thenReturn(false);
      when(() => detachedSession.remoteMuxBackend)
          .thenReturn(RemoteMuxBackend.monkeyMux);
      when(() => detachedSession.remoteMuxSessionName).thenReturn(null);
      when(() => mockSsh.getSessionsForHost(1)).thenReturn([detachedSession]);

      final mockMux = MockMonkeyMuxService();
      when(
        () => mockMux.setHostOrchestratorMcp(
          detachedSession,
          enabled: any(named: 'enabled'),
          unverified: any(named: 'unverified'),
        ),
      ).thenAnswer((_) async => true);

      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<void>(
        hostOrchestratorSyncProvider,
        (_, _) {},
      );
      addTearDown(sub.close);

      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      verifyZeroInteractions(mockMux);

      // Disabling orchestrator on a detached SSH / direct ACP host must still
      // revoke remote policy via setHostOrchestratorMcp.
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      verify(
        () => mockMux.setHostOrchestratorMcp(detachedSession, enabled: false),
      ).called(1);

      // Stream error after an enabled snapshot fails closed and recovers once
      // the database stream emits again.
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      verify(
        () => mockMux.setHostOrchestratorMcp(detachedSession, enabled: true),
      ).called(1);

      controller.addError(StateError('db read failed'));
      await _pump();
      verify(
        () => mockMux.setHostOrchestratorMcp(
          detachedSession,
          enabled: false,
          unverified: true,
        ),
      ).called(1);

      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      verify(
        () => mockMux.setHostOrchestratorMcp(detachedSession, enabled: true),
      ).called(1);
    });

    test('hostOrchestratorSyncProvider serializes per-host updates so a '
        'delayed enable never overwrites a newer disable or stream error', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);

      final mockSsh = MockSshService();
      final attachedSession = MockSshSession();
      when(() => attachedSession.isClosing).thenReturn(false);
      when(() => attachedSession.remoteMuxBackend)
          .thenReturn(RemoteMuxBackend.monkeyMux);
      when(() => attachedSession.remoteMuxSessionName).thenReturn('work');

      final fallbackSession = MockSshSession();
      when(() => fallbackSession.isClosing).thenReturn(false);
      when(() => fallbackSession.remoteMuxBackend)
          .thenReturn(RemoteMuxBackend.monkeyMux);
      when(() => fallbackSession.remoteMuxSessionName).thenReturn(null);

      when(() => mockSsh.getSessionsForHost(1))
          .thenReturn([attachedSession, fallbackSession]);

      final mockMux = MockMonkeyMuxService();
      final appliedValues = <bool>[];
      Completer<bool>? pendingEnable;

      when(
        () => mockMux.setOrchestratorMcp(
          attachedSession,
          'work',
          enabled: any(named: 'enabled'),
          unverified: any(named: 'unverified'),
        ),
      ).thenAnswer((invocation) async {
        final enabled = invocation.namedArguments[#enabled] as bool;
        if (enabled && pendingEnable != null) {
          final completer = pendingEnable!;
          pendingEnable = null;
          final ok = await completer.future;
          if (ok) appliedValues.add(true);
          return ok;
        }
        appliedValues.add(enabled);
        return true;
      });
      for (final session in [fallbackSession, attachedSession]) {
        when(
          () => mockMux.setHostOrchestratorMcp(
            session,
            enabled: any(named: 'enabled'),
            unverified: any(named: 'unverified'),
          ),
        ).thenAnswer((invocation) async {
          final enabled = invocation.namedArguments[#enabled] as bool;
          appliedValues.add(enabled);
          return true;
        });
      }

      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<void>(
        hostOrchestratorSyncProvider,
        (_, _) {},
      );
      addTearDown(sub.close);

      // Baseline: disabled.
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      expect(appliedValues, isEmpty);

      // Case 1: stalled enable fails on attached session while a newer disable
      // arrives. The stale enable must NOT fall back to writing `true`, and
      // the serialized disable must apply afterward.
      final firstEnable = Completer<bool>();
      pendingEnable = firstEnable;
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();

      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      expect(appliedValues, isEmpty);

      firstEnable.complete(false);
      await _pump();
      expect(appliedValues, [false]);
      verifyNever(
        () => mockMux.setHostOrchestratorMcp(fallbackSession, enabled: true),
      );
      verifyNever(
        () => mockMux.setHostOrchestratorMcp(attachedSession, enabled: true),
      );

      // Case 2: stalled enable succeeds late after a stream error; the
      // serialized fail-closed disable must still run strictly after it, and
      // recovery must run strictly after that disable.
      appliedValues.clear();
      final secondEnable = Completer<bool>();
      pendingEnable = secondEnable;
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();

      controller.addError(StateError('db read failed'));
      await _pump();
      expect(appliedValues, isEmpty);

      secondEnable.complete(true);
      await _pump();
      expect(appliedValues, [true, false]);

      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      expect(appliedValues, [true, false, true]);
    });

    test(
      'hostOrchestratorSyncProvider syncs saved policy when a plain SSH '
      'session connects after an offline disable or before features load',
      () async {
        final controller = StreamController<Map<int, HostAgentFeatures>>();
        addTearDown(controller.close);

        final mockRepo = MockHostRepository();
        when(mockRepo.watchAllAgentFeatures)
            .thenAnswer((_) => controller.stream);

        final mockSsh = MockSshService();
        final plainSession = MockSshSession();
        when(() => plainSession.hostId).thenReturn(1);
        when(() => plainSession.isClosing).thenReturn(false);
        when(() => plainSession.remoteMuxBackend).thenReturn(null);
        when(() => plainSession.remoteMuxSessionName).thenReturn(null);

        var host1Sessions = <SshSession>[];
        when(() => mockSsh.getSessionsForHost(1))
            .thenAnswer((_) => host1Sessions);
        when(() => mockSsh.getSession(42)).thenReturn(plainSession);

        final mockMux = MockMonkeyMuxService();
        when(
          () => mockMux.setHostOrchestratorMcp(
            plainSession,
            enabled: any(named: 'enabled'),
            unverified: any(named: 'unverified'),
          ),
        ).thenAnswer((_) async => true);

        final activeSessions = _MutableActiveSessionsNotifier();
        final container = ProviderContainer(
          overrides: [
            hostRepositoryProvider.overrideWithValue(mockRepo),
            sshServiceProvider.overrideWithValue(mockSsh),
            monkeyMuxServiceProvider.overrideWithValue(mockMux),
            activeSessionsProvider.overrideWith(() => activeSessions),
          ],
        );
        addTearDown(container.dispose);

        final sub = container.listen<void>(
          hostOrchestratorSyncProvider,
          (_, _) {},
        );
        addTearDown(sub.close);

        // Host 1 starts enabled, then is disabled while disconnected.
        controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
        await _pump();
        controller.add(const {1: HostAgentFeatures()});
        await _pump();
        verifyZeroInteractions(mockMux);

        // Reconnecting to a plain SSH shell without a MonkeyMux attach must
        // synchronize the saved disabled policy to the remote host.
        host1Sessions = [plainSession];
        activeSessions.states = const {42: SshConnectionState.connected};
        await _pump();
        verify(
          () => mockMux.setHostOrchestratorMcp(plainSession, enabled: false),
        ).called(1);

        // Preview-only state refreshes that keep connection 42 connected must
        // not re-trigger synchronization.
        activeSessions.states = const {42: SshConnectionState.connected};
        await _pump();
        verifyNoMoreInteractions(mockMux);

        // Disconnecting and reconnecting while the feature stream is in error
        // fails closed to disabled.
        host1Sessions = [];
        activeSessions.states = const {};
        await _pump();
        controller.addError(StateError('db offline'));
        await _pump();

        host1Sessions = [plainSession];
        activeSessions.states = const {42: SshConnectionState.connected};
        await _pump();
        verify(
          () => mockMux.setHostOrchestratorMcp(
            plainSession,
            enabled: false,
            unverified: true,
          ),
        ).called(1);
      },
    );

    test('hostOrchestratorSyncProvider queues connect sync when SSH connects '
        'before the initial feature snapshot arrives', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);

      final mockSsh = MockSshService();
      final plainSession = MockSshSession();
      when(() => plainSession.hostId).thenReturn(2);
      when(() => plainSession.isClosing).thenReturn(false);
      when(() => plainSession.remoteMuxBackend).thenReturn(null);
      when(() => plainSession.remoteMuxSessionName).thenReturn(null);
      when(() => mockSsh.getSession(99)).thenReturn(plainSession);
      when(() => mockSsh.getSessionsForHost(2)).thenReturn([plainSession]);

      final mockMux = MockMonkeyMuxService();
      when(
        () => mockMux.setHostOrchestratorMcp(
          plainSession,
          enabled: any(named: 'enabled'),
          unverified: any(named: 'unverified'),
        ),
      ).thenAnswer((_) async => true);

      final activeSessions = _MutableActiveSessionsNotifier();
      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
          activeSessionsProvider.overrideWith(() => activeSessions),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<void>(
        hostOrchestratorSyncProvider,
        (_, _) {},
      );
      addTearDown(sub.close);

      activeSessions.states = const {99: SshConnectionState.connected};
      await _pump();
      verifyZeroInteractions(mockMux);

      controller.add(const {2: HostAgentFeatures()});
      await _pump();
      verify(() => mockMux.setHostOrchestratorMcp(plainSession, enabled: false))
          .called(1);
    });

    test('orchestrator handshake verifies a transient read failure without '
        'reusing a cached grant', () async {
      const enabled = HostAgentFeatures(agentOrchestrator: true);
      final repository = MockHostRepository();
      when(repository.watchAllAgentFeatures)
          .thenAnswer((_) => Stream.value(const {1: enabled}));
      var attempts = 0;
      var failures = 1;
      HostAgentFeatures? saved = enabled;
      when(() => repository.getAgentFeatures(1)).thenAnswer((_) async {
        if (++attempts <= failures) throw StateError('temporary read failure');
        return saved;
      });
      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(repository),
          sshServiceProvider.overrideWithValue(MockSshService()),
          monkeyMuxServiceProvider.overrideWithValue(MockMonkeyMuxService()),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        hostOrchestratorPolicyCoordinatorProvider,
        (_, _) {},
      );
      addTearDown(subscription.close);
      await container.read(allHostAgentFeaturesProvider.future);
      final coordinator = subscription.read();

      Future<bool?> handshake({bool unverified = false}) async {
        final lease = await coordinator.acquirePolicyHandshake(1);
        expect(lease.unverified, unverified);
        lease.complete();
        return lease.enabled;
      }

      expect(await handshake(), isTrue);
      expect(attempts, 2);
      attempts = 0;
      failures = 2;
      expect(await handshake(unverified: true), isFalse);
      expect(attempts, 2);
      saved = const HostAgentFeatures();
      expect(await handshake(), isFalse);
      saved = null;
      expect(await handshake(), isFalse);
      expect(attempts, 4);
    });

    testWidgets(
      'unverified denial rechecks once without reconnect or a stream event',
      (tester) async {
        final ssh = MockSshService();
        final session = MockSshSession();
        when(() => ssh.getSessionsForHost(1)).thenReturn([session]);
        when(() => session.isClosing).thenReturn(false);
        when(() => session.remoteMuxBackend)
            .thenReturn(RemoteMuxBackend.monkeyMux);
        when(() => session.remoteMuxSessionName).thenReturn('work');
        final mux = MockMonkeyMuxService();
        when(() => mux.setOrchestratorMcp(session, 'work', enabled: true))
            .thenAnswer((_) async => true);
        const enabled = HostAgentFeatures(agentOrchestrator: true);
        var reads = 0;
        final coordinator = HostOrchestratorPolicyCoordinator(
          sshService: ssh,
          monkeyMux: mux,
          initialFeatures: const {1: enabled},
          readHostFeatures: (_) async {
            if (++reads <= 2) throw StateError('temporary read failure');
            return enabled;
          },
        );
        addTearDown(coordinator.dispose);
        final lease = await coordinator.acquirePolicyHandshake(1);
        expect(lease.enabled, isFalse);
        expect(lease.unverified, isTrue);
        lease.complete();
        verifyZeroInteractions(mux);
        await tester.pump(const Duration(seconds: 1));
        verify(() => mux.setOrchestratorMcp(session, 'work', enabled: true))
            .called(1);
        await tester.pump(const Duration(seconds: 5));
        expect(reads, 3);
        verifyNoMoreInteractions(mux);
      },
    );

    test('hostOrchestratorPolicyCoordinatorProvider coordinates policy-bearing '
        'handshakes with live revocations and stream errors', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      var savedEnabled = true;
      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);
      when(() => mockRepo.getAgentFeatures(1)).thenAnswer(
        (_) async => HostAgentFeatures(agentOrchestrator: savedEnabled),
      );

      final mockSsh = MockSshService();
      final session = MockSshSession();
      when(() => session.hostId).thenReturn(1);
      when(() => session.isClosing).thenReturn(false);
      when(() => session.remoteMuxBackend)
          .thenReturn(RemoteMuxBackend.monkeyMux);
      when(() => session.remoteMuxSessionName).thenReturn('work');
      when(() => mockSsh.getSessionsForHost(1)).thenReturn([session]);

      final mockMux = MockMonkeyMuxService();
      final synced = <bool>[];
      Completer<bool>? blockNextSync;
      when(
        () => mockMux.setOrchestratorMcp(
          session,
          'work',
          enabled: any(named: 'enabled'),
          unverified: any(named: 'unverified'),
        ),
      ).thenAnswer((invocation) async {
        final enabled = invocation.namedArguments[#enabled] as bool;
        if (blockNextSync != null) {
          final pending = blockNextSync!;
          blockNextSync = null;
          final ok = await pending.future;
          if (ok) synced.add(enabled);
          return ok;
        }
        synced.add(enabled);
        return true;
      });

      final container = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<HostOrchestratorPolicyCoordinator>(
        hostOrchestratorPolicyCoordinatorProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      final coordinator = sub.read();

      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      expect(synced, isEmpty);

      // Case 1: a live disable overlaps an in-flight handshake that already
      // acquired `enabled: true`. Live revocation applies immediately, AND
      // completing the handshake re-applies `false` strictly afterward so an
      // accepted hello cannot leave orchestration enabled.
      final inFlightGrant = await coordinator.acquirePolicyHandshake(1);
      expect(inFlightGrant.enabled, isTrue);

      savedEnabled = false;
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      expect(synced, [false]);

      inFlightGrant.complete();
      await _pump();
      expect(synced, [false, false]);

      // Case 2: a handshake starting while a live disable is still in flight
      // waits for the disable to finish and resolves `false` instead of racing
      // with a stale `true`.
      synced.clear();
      savedEnabled = true;
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      expect(synced, [true]);

      final disableGate = Completer<bool>();
      blockNextSync = disableGate;
      savedEnabled = false;
      controller.add(const {1: HostAgentFeatures()});
      await _pump();

      var acquired = false;
      final waitingHandshake = coordinator.acquirePolicyHandshake(1).then((
        lease,
      ) {
        acquired = true;
        return lease;
      });
      await _pump();
      expect(acquired, isFalse);

      disableGate.complete(true);
      final settledLease = await waitingHandshake;
      expect(settledLease.enabled, isFalse);
      settledLease.complete();
      await _pump();
      expect(synced, [true, false]);

      // Case 3: cancelling a lease before sending on the wire after a live
      // change does not trigger a redundant re-sync.
      synced.clear();
      savedEnabled = true;
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      expect(synced, [true]);

      final cancelledGrant = await coordinator.acquirePolicyHandshake(1);
      expect(cancelledGrant.enabled, isTrue);

      savedEnabled = false;
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      expect(synced, [true, false]);

      cancelledGrant.cancel();
      await _pump();
      expect(synced, [true, false]);

      // Case 4: a stream error during an in-flight grant handshake fails
      // closed immediately and re-applies disabled once the handshake settles.
      synced.clear();
      savedEnabled = true;
      controller.add(const {1: HostAgentFeatures(agentOrchestrator: true)});
      await _pump();
      expect(synced, [true]);

      final grantBeforeError = await coordinator.acquirePolicyHandshake(1);
      expect(grantBeforeError.enabled, isTrue);

      controller.addError(StateError('db read failed'));
      await _pump();
      expect(synced, [true, false]);

      grantBeforeError.complete();
      await _pump();
      expect(synced, [true, false, false]);

      // A pending unverified denial must not outlive recovery to a known off.
      final late = await coordinator.acquirePolicyHandshake(1);
      expect(late.unverified, isTrue);
      savedEnabled = false;
      controller.add(const {1: HostAgentFeatures()});
      await _pump();
      clearInteractions(mockMux);
      late.complete();
      await _pump();
      verify(() => mockMux.setOrchestratorMcp(session, 'work', enabled: false))
          .called(1);
    });

    test('acpHandoffServiceProvider invalidates cached grants and refreshes '
        'open chats when allHostAgentFeaturesProvider errors', () async {
      final controller = StreamController<Map<int, HostAgentFeatures>>();
      addTearDown(controller.close);

      final mockRepo = MockHostRepository();
      when(mockRepo.watchAllAgentFeatures).thenAnswer((_) => controller.stream);
      var dbReadable = true;
      when(() => mockRepo.getAgentFeatures(1)).thenAnswer((_) async {
        if (!dbReadable) {
          throw StateError('db unreadable');
        }
        return const HostAgentFeatures(agentHandoff: true);
      });

      final mockSsh = MockSshService();
      when(() => mockSsh.getSessionsForHost(any())).thenReturn(const []);
      final mockMux = MockMonkeyMuxService();
      final testConnector = FakeAcpBridgeConnector(
        supportsAgentHandoff: true,
        metadataBuilder: fakeAcpBridgeMetadata,
      );
      final testManager = AcpSessionManager(
        connector: testConnector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(testManager.dispose);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          hostRepositoryProvider.overrideWithValue(mockRepo),
          sshServiceProvider.overrideWithValue(mockSsh),
          monkeyMuxServiceProvider.overrideWithValue(mockMux),
          acpSessionManagerProvider.overrideWithValue(testManager),
        ],
      );
      addTearDown(container.dispose);

      final sub = container.listen<AcpHandoffService>(
        acpHandoffServiceProvider,
        (_, _) {},
      );
      addTearDown(sub.close);
      controller.add(const {1: HostAgentFeatures(agentHandoff: true)});
      await _pump();

      final firstResult = await testManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      await _pump();
      final firstKey = (firstResult as AcpSessionLaunchStarted).key;
      final firstWire = testConnector.transports[firstKey.bridgeId]!;
      expect(handoffServer(firstWire), isNotNull);
      expect(configs(firstWire).last['enabled'], isTrue);

      final before = configs(firstWire).length;
      await container
          .read(hiddenAgentToolsProvider(1).notifier)
          .setHidden(AgentLaunchTool.codex, hidden: true);
      await _pump();
      expect(configs(firstWire), hasLength(before + 1));

      // Database stream errors while DB is unreadable: cached grant must drop,
      // open chat refreshes to disabled, and new chats fail closed.
      dbReadable = false;
      controller.addError(StateError('db unreadable'));
      await _pump();
      expect(configs(firstWire).last['enabled'], isFalse);

      final secondResult = await testManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      await _pump();
      final secondKey = (secondResult as AcpSessionLaunchStarted).key;
      final secondWire = testConnector.transports[secondKey.bridgeId]!;
      expect(handoffServer(secondWire), isNull);
      expect(configs(secondWire).last['enabled'], isFalse);
    });

    test(
      'any-agent does not send empty agents on discovery failure and recovers '
      'via automatic retry',
      () async {
        agents.error = Exception('upgrade reset');
        final key = await start(providerId: kAcpAnyAgentProviderId);
        final wire = wireOf(key);
        expect(configs(wire), isEmpty);

        agents.error = null;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(configs(wire), hasLength(1));
        expect(configs(wire).single['enabled'], isTrue);
        expect(configs(wire).single['agents'], hasLength(2));
      },
    );

    test('any-agent keeps configured agents across transient refresh errors and '
        'still downgrades YOLO to Ask immediately', () async {
      final key = await start(
        providerId: kAcpAnyAgentProviderId,
        autoApprove: true,
      );
      final wire = wireOf(key);
      expect(configs(wire), hasLength(1));
      expect(configs(wire).single['agents'], hasLength(2));

      // A transient discovery failure during refresh after cache expiry must
      // not overwrite the router with an empty agent list.
      now = now.add(service.cacheFor + const Duration(seconds: 1));
      agents.error = Exception('transient');
      service.settingChanged(hostId: 1);
      await _pump();
      expect(configs(wire), hasLength(1));

      // Downgrading YOLO -> Ask while discovery is failing sends enabled=false
      // (dropping host auto-approval without forwarding empty agents to
      // any-agent), then retry restores the full agent list with Ask.
      await manager.setAutoApprovePermissions(key, enabled: false);
      await _pump();
      expect(configs(wire), hasLength(2));
      expect(configs(wire).last['enabled'], isFalse);
      expect(configs(wire).last['autoApprove'], isFalse);

      agents.error = null;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(configs(wire).last['enabled'], isTrue);
      expect(configs(wire).last['autoApprove'], isFalse);
      expect(configs(wire).last['agents'], hasLength(2));
    });

    test('reconnect configures handoff once the replacement transport completes '
        'its hello handshake', () async {
      final key = await start(providerId: kAcpAnyAgentProviderId);
      connector.stateControllers.last.add(
        MonkeyMuxAcpTransportState(
          bridgeId: key.bridgeId,
          status: MonkeyMuxAcpTransportStatus.connected,
          lastDeliveredSequence: 0,
        ),
      );
      await _pump();
      await manager.detachSession(key, reason: AcpDetachReason.connectionLost);

      // Simulate a new MonkeyMuxAcpTransport before its hello arrives:
      // supportsAgentHandoff is false while retained initialization resolves.
      connector.supportsAgentHandoff = false;
      final reconnectResult = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(reconnectResult, isA<AcpSessionLaunchStarted>());
      await _pump();

      final secondWire = wireOf(key);
      expect(configs(secondWire), isEmpty);

      // Bridge hello arrives advertising agent_handoff and transport connects.
      connector.supportsAgentHandoff = true;
      connector.stateControllers.last.add(
        MonkeyMuxAcpTransportState(
          bridgeId: key.bridgeId,
          status: MonkeyMuxAcpTransportStatus.connected,
          lastDeliveredSequence: 0,
        ),
      );
      await _pump();

      expect(configs(secondWire), hasLength(1));
      expect(configs(secondWire).single['enabled'], isTrue);
      expect(configs(secondWire).single['agents'], hasLength(2));
    });

    test(
      'transport reconnect after a drop immediately re-runs handoff discovery '
      'and recovers any-agent',
      () async {
        agents.error = Exception('MonkeyMuxInstallException');
        final key = await start(providerId: kAcpAnyAgentProviderId);
        final wire = wireOf(key);
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: key.bridgeId,
            status: MonkeyMuxAcpTransportStatus.connected,
            lastDeliveredSequence: 0,
          ),
        );
        await _pump();
        expect(configs(wire), isEmpty);

        // Simulate server_runtime_reset dropping and reconnecting the channel.
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: key.bridgeId,
            status: MonkeyMuxAcpTransportStatus.reconnecting,
            lastDeliveredSequence: 0,
          ),
        );
        agents.error = null;
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: key.bridgeId,
            status: MonkeyMuxAcpTransportStatus.connected,
            lastDeliveredSequence: 0,
          ),
        );
        await _pump();

        expect(configs(wire), hasLength(1));
        expect(configs(wire).single['enabled'], isTrue);
        expect(configs(wire).single['agents'], hasLength(2));
      },
    );

    test('prompting an any-agent chat with no selectable models re-configures '
        'handoff before sending session/prompt', () async {
      final key = await start(providerId: kAcpAnyAgentProviderId);
      // Simulate a bridge already stuck with empty any_agent_model options.
      final wire = wireOf(key)
        ..notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'config_option_update',
            'configOptions': [
              {
                'id': kAcpAnyAgentModelOptionId,
                'name': 'Model',
                'category': 'model',
                'type': 'select',
                'currentValue': '',
                'options': <Object?>[],
              },
            ],
          },
        });
      await _pump();

      final methodsBefore = wire.methods.length;
      final promptFuture = manager.prompt(key, const [
        AcpTextContent('Retry message'),
      ]);
      await _pump();

      final addedMethods = wire.methods.sublist(methodsBefore);
      final configureIndex = addedMethods.indexOf(kAcpHandoffConfigureMethod);
      final promptIndex = addedMethods.indexOf('session/prompt');
      expect(configureIndex, isNonNegative);
      expect(promptIndex, greaterThan(configureIndex));
      expect(configs(wire).last['agents'], hasLength(2));
      promptFuture.ignore();
    });

    test(
      'RemoteAcpHandoffAgents and AcpHandoffService do not cache missing SSH '
      'sessions or transient per-agent probe failures',
      () async {
        final noSessionService = AcpHandoffService(
          manager: manager,
          agents: RemoteAcpHandoffAgents(sessionFor: (_) => null),
          isEnabledForHost: (_) => true,
          diagnostics: const NoopDiagnosticsLogger(),
          clock: () => now,
        );
        addTearDown(noSessionService.dispose);
        final missing = await noSessionService.configFor(1, autoApprove: false);
        expect(missing.discoveryFailed, isTrue);
        expect(missing.agents, isEmpty);

        // Partial transient probe failure is returned without caching for 2m.
        agents.customAgents = const [
          AcpHandoffAgent(
            id: 'codex',
            providerId: AcpBuiltinProviderIds.codex,
            label: 'Codex',
            command: 'exec codex-acp',
          ),
          AcpHandoffAgent.unavailable(
            id: 'antigravity',
            providerId: AcpBuiltinProviderIds.antigravity,
            label: 'Antigravity',
            problem: 'Could not check host.',
            transientFailure: true,
          ),
        ];
        final partial = await service.configFor(1, autoApprove: false);
        expect(partial.discoveryFailed, isFalse);
        expect(partial.agents, hasLength(2));

        // Next lookup re-probes instead of reusing the partial failure cache.
        agents.customAgents = null;
        final recovered = await service.configFor(1, autoApprove: false);
        expect(recovered.discoveryFailed, isFalse);
        expect(agents.calls, hasLength(2));

        // When every discovered agent failed transiently, mark discoveryFailed.
        now = now.add(service.cacheFor + const Duration(seconds: 1));
        agents.customAgents = const [
          AcpHandoffAgent.unavailable(
            id: 'antigravity',
            providerId: AcpBuiltinProviderIds.antigravity,
            label: 'Antigravity',
            problem: 'Could not check host.',
            transientFailure: true,
          ),
        ];
        final allFailed = await service.configFor(1, autoApprove: false);
        expect(allFailed.discoveryFailed, isTrue);
        expect(allFailed.agents, isEmpty);
      },
    );
  });
}
