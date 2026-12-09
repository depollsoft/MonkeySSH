// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_executable_probe.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

class _MockExecSession extends Mock implements SSHSession {}

class _MockDiscovery extends Mock implements AgentSessionDiscoveryService {}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

class _MockMonkeyMuxInstaller extends Mock
    implements MonkeyMuxInstallerService {}

SSHSession _execOutput(String output, {int exitCode = 0}) {
  final exec = _MockExecSession();
  when(() => exec.channel).thenReturn(MockUnderlyingSshChannel());
  when(() => exec.stdout).thenAnswer(
    (_) => Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(output))),
  );
  when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
  when(() => exec.done).thenAnswer((_) async {});
  when(() => exec.exitCode).thenReturn(exitCode);
  when(exec.close).thenReturn(null);
  return exec;
}

class _MemoryRecentSessions extends Fake implements AcpRecentSessionsService {
  final List<AcpRecentSessionRef> items = <AcpRecentSessionRef>[];
  AcpSessionKey? lastSelected;

  @override
  Future<List<AcpRecentSessionRef>> list() async => List.of(items);

  @override
  Future<void> record(AcpRecentSessionRef ref) async {
    items.removeWhere((e) => e.key == ref.key);
    items.insert(0, ref);
  }

  @override
  Future<void> remove(AcpSessionKey key) async {
    items.removeWhere((e) => e.key == key);
  }

  @override
  Future<AcpSessionKey?> getLastSelected() async => lastSelected;

  @override
  Future<void> setLastSelected(AcpSessionKey? key) async {
    lastSelected = key;
  }
}

class _LoopbackAcpTransport implements AcpTransport {
  _LoopbackAcpTransport({
    required Stream<List<int>> incoming,
    required StreamController<List<int>> outgoing,
    required Future<void> Function() onClose,
  }) : _incoming = incoming,
       _outgoing = outgoing,
       _onClose = onClose;

  final Stream<List<int>> _incoming;
  final StreamController<List<int>> _outgoing;
  final Future<void> Function() _onClose;
  bool _closed = false;

  @override
  Stream<List<int>> get incoming => _incoming;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed || _outgoing.isClosed) {
      throw const AcpTransportClosedException();
    }
    _outgoing.add(bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _onClose();
  }
}

class _InMemoryBridge {
  _InMemoryBridge(
    this.id, {
    required this.version,
    this.loadSession = true,
    this.holdPrompt,
  });

  final String id;
  final String version;
  final bool loadSession;
  final Completer<void>? holdPrompt;

  final List<String> loadedSessionIds = <String>[];
  // ignore: close_sinks
  final StreamController<MonkeyMuxAcpTransportState> transportStates =
      StreamController<MonkeyMuxAcpTransportState>.broadcast();
  // ignore: close_sinks
  final StreamController<MonkeyMuxAcpBridgeException> transportErrors =
      StreamController<MonkeyMuxAcpBridgeException>.broadcast();

  AcpBridgeSession createSession() {
    final c2a = StreamController<List<int>>();
    final a2c = StreamController<List<int>>();
    Future<void> closePair() async {
      if (!c2a.isClosed) await c2a.close();
      if (!a2c.isClosed) await a2c.close();
    }

    final clientConn = AcpJsonRpcConnection(
      transport: _LoopbackAcpTransport(
        incoming: a2c.stream,
        outgoing: c2a,
        onClose: closePair,
      ),
    );
    final agentConn = AcpJsonRpcConnection(
      transport: _LoopbackAcpTransport(
        incoming: c2a.stream,
        outgoing: a2c,
        onClose: closePair,
      ),
    );
    agentConn.serverRequests.listen((request) async {
      switch (request.method) {
        case 'initialize':
          await request.respond(<String, Object?>{
            'protocolVersion': 1,
            'agentInfo': <String, Object?>{
              'name': 'copilot',
              'version': version,
            },
            'agentCapabilities': <String, Object?>{'loadSession': loadSession},
          });
        case 'session/new':
          await request.respond(<String, Object?>{'sessionId': 'sess-1'});
        case 'session/load':
          final id =
              (request.params! as Map<String, Object?>)['sessionId']! as String;
          loadedSessionIds.add(id);
          await request.respond(<String, Object?>{'sessionId': id});
        case 'session/prompt':
          final gate = holdPrompt;
          if (gate != null) {
            await gate.future;
          }
          await request.respond(<String, Object?>{'stopReason': 'end_turn'});
        default:
          await request.respondError(-32601, 'Method not found');
      }
    });
    final client = AcpClient(clientConn);
    return AcpBridgeSession(
      client: client,
      readStatus: () async => MonkeyMuxAcpBridgeMetadata(
        id: id,
        provider: 'Copilot CLI',
        commandHash: 'a' * 64,
        state: MonkeyMuxAcpProviderState.running,
        clientCount: 1,
        pendingRequestCount: 0,
        inFlightTurnCount: 0,
        lastActivity: DateTime.utc(2026, 12, 8),
        startedAt: DateTime.utc(2026, 12, 8),
        nextSequence: 1,
      ),
      transportStates: transportStates.stream,
      transportErrors: transportErrors.stream,
      onClose: () async {
        await client.close();
        await agentConn.close();
      },
      isTransportConnected: () => true,
    );
  }
}

class _RestartTestConnector
    implements AcpBridgeConnector, AcpInPlaceBridgeReplacementConnector {
  _RestartTestConnector({this.inPlaceSupported = true});

  final bool inPlaceSupported;
  int _nextId = 1;
  final List<String> versionsToLaunch = <String>['0.0.410', '0.0.415'];
  bool loadSession = true;
  Completer<void>? holdPrompt;

  final Map<String, _InMemoryBridge> bridges = <String, _InMemoryBridge>{};
  final List<String> stoppedBridges = <String>[];
  final List<String> replacedBridges = <String>[];
  final List<List<String>> startedArgvs = <List<String>>[];
  final List<List<String>> replacedArgvs = <List<String>>[];
  final List<bool> replaceRefreshFlags = <bool>[];
  final List<String> events = <String>[];
  final List<bool> legacyGuardReleaseFlags = <bool>[];
  bool failNextStartBridge = false;
  final List<({int hostId, String providerId, List<String> launchArgv})>
  resolvedRestartArgvs =
      <({int hostId, String providerId, List<String> launchArgv})>[];
  FutureOr<List<String>?> Function(
    int hostId,
    String providerId,
    List<String> argv,
  )?
  onResolveRestartLaunchArgv;
  Future<void> Function(int hostId, String? cwd)?
  onAcquireLegacyRestartWorkspaceGuard;
  FutureOr<List<MonkeyMuxAcpBridgeMetadata>> Function(int hostId)?
  onListBridges;
  int listBridgesCalls = 0;

  String _allocateBridgeId() => (_nextId++).toRadixString(16).padLeft(32, '0');

  _InMemoryBridge _spawnBridge() {
    final id = _allocateBridgeId();
    final version = versionsToLaunch.isNotEmpty
        ? versionsToLaunch.removeAt(0)
        : '0.0.415';
    final bridge = _InMemoryBridge(
      id,
      version: version,
      loadSession: loadSession,
      holdPrompt: holdPrompt,
    );
    bridges[id] = bridge;
    return bridge;
  }

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    events.add('startBridge');
    if (failNextStartBridge) {
      failNextStartBridge = false;
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperProcess,
        'Simulated bridge start failure',
      );
    }
    startedArgvs.add(List<String>.of(launchArgv));
    return MonkeyMuxAcpBridgeStartResult(bridgeId: _spawnBridge().id);
  }

  @override
  Future<List<String>> resolveRestartLaunchArgv({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
  }) async {
    events.add('resolveRestartLaunchArgv');
    resolvedRestartArgvs.add((
      hostId: hostId,
      providerId: providerId,
      launchArgv: List<String>.of(launchArgv),
    ));
    final handler = onResolveRestartLaunchArgv;
    if (handler != null) {
      return await handler(hostId, providerId, launchArgv) ?? launchArgv;
    }
    return launchArgv;
  }

  @override
  Future<bool> supportsInPlaceBridgeReplacement(int hostId) async =>
      inPlaceSupported;

  @override
  Future<AcpLegacyRestartWorkspaceRelease?> acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    String? cwd,
  }) async {
    events.add('acquireLegacyGuard');
    final hook = onAcquireLegacyRestartWorkspaceGuard;
    if (hook != null) {
      await hook(hostId, cwd);
    }
    return ({required bool replacementStarted}) async {
      events.add('releaseLegacyGuard:$replacementStarted');
      legacyGuardReleaseFlags.add(replacementStarted);
    };
  }

  @override
  Future<MonkeyMuxAcpBridgeStartResult> replaceBridge({
    required int hostId,
    required String replaceBridgeId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    bool refreshExecutable = true,
  }) async {
    events.add('replaceBridge');
    replacedBridges.add(replaceBridgeId);
    replacedArgvs.add(List<String>.of(launchArgv));
    replaceRefreshFlags.add(refreshExecutable);
    return MonkeyMuxAcpBridgeStartResult(bridgeId: _spawnBridge().id);
  }

  @override
  Future<void> stopBridge(int hostId, String bridgeId) async {
    events.add('stopBridge');
    stoppedBridges.add(bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) => bridges[bridgeId]!.createSession();

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    listBridgesCalls++;
    final handler = onListBridges;
    if (handler != null) {
      return await handler(hostId);
    }
    return const [];
  }

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => throw UnimplementedError();

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;
}

void main() {
  group('AgentManagementService.probeInstalledVersion', () {
    test('probes locally without Pro gate, caches, and emits stream', () async {
      final client = MockSshClient();
      var execCount = 0;
      String? reportedPath = '/usr/local/bin/claude';
      var reportedVersion = '2.1.50';
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        _,
      ) async {
        execCount++;
        return _execOutput(
          '__monkeyssh_agent_runtime__=cli:claude\n'
          '__monkeyssh_agent_path__=${reportedPath ?? ''}\n'
          '__monkeyssh_agent_version__=${reportedPath == null ? '' : '$reportedVersion (Claude Code)'}\n'
          '__monkeyssh_agent_runtime_end__\n',
        );
      });

      final service = AgentManagementService(
        _MockDiscovery(),
        // Free user: full checkForUpdates is gated, local single-agent probe is not.
        canManageAgents: () async => false,
      );
      final session = SshSession(
        connectionId: 42,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'host.example.com',
          port: 22,
          username: 'dev',
        ),
      );
      final claude = agentCliRuntimeDefinitionForTool(
        AgentLaunchTool.claudeCode,
      )!;
      final events = <({int connectionId, Map<String, String?> versions})>[];
      final sub = service.installedVersionsStream.listen(events.add);
      addTearDown(sub.cancel);

      final first = await service.probeInstalledVersion(session, claude);
      expect(first, '2.1.50');
      expect(service.cachedInstalledVersion(session, claude), '2.1.50');
      expect(execCount, 1);

      // Second call within TTL hits cache.
      final cached = await service.probeInstalledVersion(session, claude);
      expect(cached, '2.1.50');
      expect(execCount, 1);

      // Force refresh sees updated version and emits it.
      reportedVersion = '2.1.55';
      final refreshed = await service.probeInstalledVersion(
        session,
        claude,
        forceRefresh: true,
      );
      expect(refreshed, '2.1.55');
      expect(execCount, 2);

      // Removing the executable emits a null invalidation so screens clear
      // stale restart offers.
      reportedPath = null;
      final removed = await service.probeInstalledVersion(
        session,
        claude,
        forceRefresh: true,
      );
      expect(removed, isNull);
      expect(service.cachedInstalledVersion(session, claude), isNull);
      expect(execCount, 3);
      await Future<void>.delayed(Duration.zero);
      expect(events.map((e) => e.versions.containsKey('cli:claude')), [
        true,
        true,
        true,
      ]);
      expect(events.map((e) => e.versions['cli:claude']), [
        '2.1.50',
        '2.1.55',
        null,
      ]);
    });
  });

  group('AcpSessionManager.restartSession', () {
    test(
      'restarts in place and resumes the same ACP session on new version',
      () async {
        final connector = _RestartTestConnector()
          ..onResolveRestartLaunchArgv = (hostId, providerId, argv) => [
            '/new/bin/copilot',
            ...argv.skip(1),
          ];
        final recents = _MemoryRecentSessions();
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: recents,
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/work',
        );
        expect(started, isA<AcpSessionLaunchStarted>());
        final oldKey = (started as AcpSessionLaunchStarted).key;
        expect(
          manager.state
              .byKeyValue(oldKey.value)
              ?.initialization
              ?.agentInfo
              ?.version,
          '0.0.410',
        );

        final restarted = await manager.restartSession(oldKey);
        expect(restarted, isA<AcpSessionLaunchStarted>());
        final nextKey = (restarted as AcpSessionLaunchStarted).key;
        expect(nextKey.bridgeId, isNot(oldKey.bridgeId));
        expect(nextKey.acpSessionId, oldKey.acpSessionId);

        // In-place replacement avoided an out-of-band stopBridge call and
        // passed the already-refreshed argv without re-probing.
        expect(connector.replacedBridges, [oldKey.bridgeId]);
        expect(connector.replacedArgvs.single.first, '/new/bin/copilot');
        expect(connector.replaceRefreshFlags, [false]);
        expect(connector.stoppedBridges, isEmpty);
        expect(connector.listBridgesCalls, 0);
        expect(connector.bridges[nextKey.bridgeId]!.loadedSessionIds, [
          'sess-1',
        ]);
        expect(
          manager.state
              .byKeyValue(nextKey.value)
              ?.initialization
              ?.agentInfo
              ?.version,
          '0.0.415',
        );
        expect(manager.state.byKeyValue(oldKey.value), isNull);
      },
    );

    test('falls back to stopBridge + startBridge when in-place unsupported and uses refreshed argv', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false)
        ..onResolveRestartLaunchArgv = (hostId, providerId, argv) => [
          '/opt/homebrew/bin/copilot',
          ...argv.skip(1),
        ];
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;

      final restarted = await manager.restartSession(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      expect(connector.replacedBridges, isEmpty);
      expect(connector.stoppedBridges, [oldKey.bridgeId]);
      expect(connector.resolvedRestartArgvs, hasLength(1));
      expect(connector.startedArgvs.last.first, '/opt/homebrew/bin/copilot');
    });

    test(
      'keeps live session intact when executable refresh fails before stopping',
      () async {
        final copilot = acpBuiltinProviderForId(
          AcpBuiltinProviderIds.copilotCli,
        )!;
        final connector = _RestartTestConnector()
          ..onResolveRestartLaunchArgv = (_, _, _) =>
              throw AcpProviderSupportUnavailable(
                provider: copilot,
                probeFailed: false,
              );
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _MemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/work',
        );
        final oldKey = (started as AcpSessionLaunchStarted).key;

        final result = await manager.restartSession(oldKey);
        expect(result, isA<AcpSessionLaunchFailed>());
        expect(connector.replacedBridges, isEmpty);
        expect(connector.stoppedBridges, isEmpty);
        expect(manager.state.byKeyValue(oldKey.value), isNotNull);
      },
    );

    test('refuses custom provider restart if a prompt starts while resolving launch', () async {
      final promptGate = Completer<void>();
      final lookupStarted = Completer<void>();
      final lookupGate = Completer<void>();
      final custom = AcpCustomProviderDefinition.create(
        id: 'goose',
        label: 'Goose',
        launchCommand: AcpLaunchCommand(
          executable: '/opt/goose/bin/goose',
          arguments: const ['acp'],
        ),
      ).approve();
      var lookupCalls = 0;
      final lookup = _GatedCustomProviderLookup(
        custom,
        onLookup: () async {
          lookupCalls++;
          if (lookupCalls == 2) {
            lookupStarted.complete();
            await lookupGate.future;
          }
        },
      );
      final connector = _RestartTestConnector()..holdPrompt = promptGate;
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        customProviders: lookup,
        isProUnlocked: () => true,
      );
      addTearDown(() async {
        if (!lookupGate.isCompleted) lookupGate.complete();
        if (!promptGate.isCompleted) promptGate.complete();
        await manager.dispose();
      });

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: custom.id,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;

      final restartFuture = manager.restartSession(key);
      await lookupStarted.future;

      // A prompt arrives while _resolveLaunch is awaiting custom lookup.
      final promptFuture = manager.prompt(key, const []);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      lookupGate.complete();

      final result = await restartFuture;
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.message,
        contains('Wait for the current turn'),
      );
      expect(connector.replacedBridges, isEmpty);
      expect(connector.stoppedBridges, isEmpty);

      promptGate.complete();
      await promptFuture;
    });

    test('refuses restart while a turn is streaming', () async {
      final gate = Completer<void>();
      final connector = _RestartTestConnector()..holdPrompt = gate;
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await manager.dispose();
      });

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;

      unawaited(manager.prompt(key, const []));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final result = await manager.restartSession(key);
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.message,
        contains('Wait for the current turn'),
      );
      expect(connector.replacedBridges, isEmpty);
      expect(connector.stoppedBridges, isEmpty);
    });

    test('refuses restart when agent cannot resume stored sessions', () async {
      final connector = _RestartTestConnector()..loadSession = false;
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;

      final result = await manager.restartSession(key);
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.kind,
        AcpSessionErrorKind.unsupportedCapability,
      );
    });

    test(
      'legacy fallback holds workspace keep-alive guard across stop and start',
      () async {
        final connector = _RestartTestConnector(inPlaceSupported: false);
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _MemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/work',
        );
        final oldKey = (started as AcpSessionLaunchStarted).key;
        connector.events.clear();

        final result = await manager.restartSession(oldKey);
        expect(result, isA<AcpSessionLaunchStarted>());
        expect(connector.events, [
          'resolveRestartLaunchArgv',
          'acquireLegacyGuard',
          'stopBridge',
          'startBridge',
          'releaseLegacyGuard:true',
        ]);

        // If replacement fails after stopping the old bridge, the guard is
        // released with replacementStarted=false so sole-window cleanup does
        // not shut down the workspace.
        final secondKey = (result as AcpSessionLaunchStarted).key;
        connector.events.clear();
        connector.failNextStartBridge = true;
        final failed = await manager.restartSession(secondKey);
        expect(failed, isA<AcpSessionLaunchFailed>());
        expect(connector.events, [
          'resolveRestartLaunchArgv',
          'acquireLegacyGuard',
          'stopBridge',
          'startBridge',
          'releaseLegacyGuard:false',
        ]);
      },
    );

    test('aborts restart without stopping bridge when another device takes over during executable refresh', () async {
      final probeStarted = Completer<void>();
      final probeGate = Completer<void>();
      final connector = _RestartTestConnector()
        ..onResolveRestartLaunchArgv = (hostId, providerId, argv) async {
          probeStarted.complete();
          await probeGate.future;
          return argv;
        };
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(() async {
        if (!probeGate.isCompleted) probeGate.complete();
        await manager.dispose();
      });

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;
      final bridge = connector.bridges[key.bridgeId]!;

      final restartFuture = manager.restartSession(key);
      await probeStarted.future;

      // Another device takes over the bridge while preflight is awaited.
      bridge.transportStates.add(
        MonkeyMuxAcpTransportState(
          status: MonkeyMuxAcpTransportStatus.heldElsewhere,
          bridgeId: bridge.id,
          lastDeliveredSequence: 1,
          writer: MonkeyMuxAcpRemoteWriter(
            label: 'iPad',
            lastActiveAt: DateTime.utc(2026, 12, 8),
            leaseLost: true,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      probeGate.complete();

      final result = await restartFuture;
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.kind,
        AcpSessionErrorKind.bridgeUnavailable,
      );
      expect(connector.replacedBridges, isEmpty);
      expect(connector.stoppedBridges, isEmpty);
      expect(manager.state.byKeyValue(key.value), isNotNull);
    });

    test('aborts legacy restart and releases keep-alive guard when takeover happens while creating guard', () async {
      final guardStarted = Completer<void>();
      final guardGate = Completer<void>();
      final connector = _RestartTestConnector(inPlaceSupported: false)
        ..onAcquireLegacyRestartWorkspaceGuard = (hostId, cwd) async {
          guardStarted.complete();
          await guardGate.future;
        };
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(() async {
        if (!guardGate.isCompleted) guardGate.complete();
        await manager.dispose();
      });

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;
      final bridge = connector.bridges[key.bridgeId]!;

      final restartFuture = manager.restartSession(key);
      await guardStarted.future;

      bridge.transportStates.add(
        MonkeyMuxAcpTransportState(
          status: MonkeyMuxAcpTransportStatus.heldElsewhere,
          bridgeId: bridge.id,
          lastDeliveredSequence: 1,
          writer: MonkeyMuxAcpRemoteWriter(
            label: 'iPad',
            lastActiveAt: DateTime.utc(2026, 12, 8),
            leaseLost: true,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      guardGate.complete();

      final result = await restartFuture;
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.kind,
        AcpSessionErrorKind.bridgeUnavailable,
      );
      expect(connector.stoppedBridges, isEmpty);
      expect(connector.legacyGuardReleaseFlags, [false]);
    });

    test('legacy fallback waits for old bridge to disappear from listBridges before starting replacement', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        legacyBridgeStopTimeout: const Duration(milliseconds: 500),
        legacyBridgeStopPollInterval: const Duration(milliseconds: 5),
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      var poll = 0;
      connector.events.clear();
      connector.onListBridges = (_) {
        poll++;
        connector.events.add('listBridges:$poll');
        if (poll == 1) {
          return [
            MonkeyMuxAcpBridgeMetadata(
              id: oldKey.bridgeId,
              provider: 'Copilot CLI',
              commandHash: 'a' * 64,
              state: MonkeyMuxAcpProviderState.stopped,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: DateTime.utc(2026, 12, 8),
              startedAt: DateTime.utc(2026, 12, 8),
              nextSequence: 1,
            ),
          ];
        }
        if (poll == 2) {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
            'Transient SSH blip',
          );
        }
        return const [];
      };

      final restarted = await manager.restartSession(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      expect(connector.events, [
        'resolveRestartLaunchArgv',
        'acquireLegacyGuard',
        'stopBridge',
        'listBridges:1',
        'listBridges:2',
        'listBridges:3',
        'startBridge',
        'releaseLegacyGuard:true',
      ]);
    });

    test('legacy fallback fails with timeout without starting replacement if old bridge never exits', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        legacyBridgeStopTimeout: const Duration(milliseconds: 30),
        legacyBridgeStopPollInterval: const Duration(milliseconds: 5),
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      connector.events.clear();
      connector.onListBridges = (_) => [
        MonkeyMuxAcpBridgeMetadata(
          id: oldKey.bridgeId,
          provider: 'Copilot CLI',
          commandHash: 'a' * 64,
          state: MonkeyMuxAcpProviderState.stopped,
          clientCount: 0,
          pendingRequestCount: 0,
          inFlightTurnCount: 0,
          lastActivity: DateTime.utc(2026, 12, 8),
          startedAt: DateTime.utc(2026, 12, 8),
          nextSequence: 1,
        ),
      ];

      final result = await manager.restartSession(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      final failed = result as AcpSessionLaunchFailed;
      expect(failed.error.kind, AcpSessionErrorKind.timeout);
      expect(failed.error.retryable, isTrue);
      expect(connector.listBridgesCalls, greaterThanOrEqualTo(2));
      expect(connector.events, [
        'resolveRestartLaunchArgv',
        'acquireLegacyGuard',
        'stopBridge',
        'releaseLegacyGuard:false',
      ]);
      expect(connector.startedArgvs, hasLength(1));
    });

    test('restartAfterSignIn legacy fallback waits for old bridge exit before starting replacement', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        legacyBridgeStopTimeout: const Duration(milliseconds: 500),
        legacyBridgeStopPollInterval: const Duration(milliseconds: 5),
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      var poll = 0;
      connector.events.clear();
      connector.onListBridges = (_) {
        poll++;
        connector.events.add('listBridges:$poll');
        if (poll <= 2) {
          return [
            MonkeyMuxAcpBridgeMetadata(
              id: oldKey.bridgeId,
              provider: 'Copilot CLI',
              commandHash: 'a' * 64,
              state: MonkeyMuxAcpProviderState.stopped,
              clientCount: 0,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: DateTime.utc(2026, 12, 8),
              startedAt: DateTime.utc(2026, 12, 8),
              nextSequence: 1,
            ),
          ];
        }
        return const [];
      };

      final restarted = await manager.restartAfterSignIn(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      expect(connector.events, [
        'acquireLegacyGuard',
        'stopBridge',
        'listBridges:1',
        'listBridges:2',
        'listBridges:3',
        'startBridge',
        'releaseLegacyGuard:true',
      ]);
    });

    test('restartAfterSignIn legacy fallback times out without starting replacement if old bridge stays alive', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        legacyBridgeStopTimeout: const Duration(milliseconds: 30),
        legacyBridgeStopPollInterval: const Duration(milliseconds: 5),
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      connector.events.clear();
      connector.onListBridges = (_) => [
        MonkeyMuxAcpBridgeMetadata(
          id: oldKey.bridgeId,
          provider: 'Copilot CLI',
          commandHash: 'a' * 64,
          state: MonkeyMuxAcpProviderState.stopped,
          clientCount: 0,
          pendingRequestCount: 0,
          inFlightTurnCount: 0,
          lastActivity: DateTime.utc(2026, 12, 8),
          startedAt: DateTime.utc(2026, 12, 8),
          nextSequence: 1,
        ),
      ];

      final result = await manager.restartAfterSignIn(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      final failed = result as AcpSessionLaunchFailed;
      expect(failed.error.kind, AcpSessionErrorKind.timeout);
      expect(failed.error.retryable, isTrue);
      expect(connector.listBridgesCalls, greaterThanOrEqualTo(2));
      expect(connector.events, [
        'acquireLegacyGuard',
        'stopBridge',
        'releaseLegacyGuard:false',
      ]);
      expect(connector.startedArgvs, hasLength(1));
    });
  });

  group('MonkeyMuxAcpBridgeConnector.acquireLegacyRestartWorkspaceGuard', () {
    test('creates a temporary window, closes it on success or non-sole failure, and preserves it when sole window on failure', () async {
      final monkeyMux = _MockMonkeyMuxService();
      final bridgeService = MonkeyMuxAcpBridgeService(
        installer: _MockMonkeyMuxInstaller(),
        monkeyMuxService: monkeyMux,
      );
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      final session =
          SshSession(
              connectionId: 42,
              hostId: 7,
              client: client,
              config: const SshConnectionConfig(
                hostname: 'dev.example.com',
                port: 22,
                username: 'alice',
              ),
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';

      const tempWindow = TmuxWindow(
        id: 'w-temp',
        index: 1,
        name: 'zsh',
        isActive: true,
      );
      when(
        () => monkeyMux.createTemporaryWindow(
          session,
          'work',
          workingDirectory: '/srv/app',
        ),
      ).thenAnswer((_) async => tempWindow);
      when(() => monkeyMux.killWindow(session, 'work', 1, windowId: 'w-temp'))
          .thenAnswer((_) async {});

      final connector = MonkeyMuxAcpBridgeConnector(
        bridgeService: bridgeService,
        monkeyMux: monkeyMux,
        sessionResolver: (_) async => session,
      );

      // 1) Success path closes the temporary window unconditionally.
      final releaseOnSuccess = await connector
          .acquireLegacyRestartWorkspaceGuard(7, cwd: '/srv/app');
      expect(releaseOnSuccess, isNotNull);
      await releaseOnSuccess!(replacementStarted: true);
      verify(() => monkeyMux.killWindow(session, 'work', 1, windowId: 'w-temp'))
          .called(1);
      verifyNever(() => monkeyMux.refreshWindows(session, 'work'));

      // 2) Failure path with another window still present closes temp window.
      when(() => monkeyMux.refreshWindows(session, 'work')).thenAnswer(
        (_) async => const [
          TmuxWindow(id: 'w-other', index: 0, name: 'bash', isActive: false),
          tempWindow,
        ],
      );
      final releaseWithOther = await connector
          .acquireLegacyRestartWorkspaceGuard(7, cwd: '/srv/app');
      await releaseWithOther!(replacementStarted: false);
      verify(() => monkeyMux.killWindow(session, 'work', 1, windowId: 'w-temp'))
          .called(1);

      // 3) Failure path when temp window is the sole remaining window keeps
      // it open so the MonkeyMux workspace does not shut down.
      when(() => monkeyMux.refreshWindows(session, 'work'))
          .thenAnswer((_) async => const [tempWindow]);
      final releaseSole = await connector.acquireLegacyRestartWorkspaceGuard(
        7,
        cwd: '/srv/app',
      );
      await releaseSole!(replacementStarted: false);
      verifyNever(
        () => monkeyMux.killWindow(session, 'work', 1, windowId: 'w-temp'),
      );
    });
  });

  group('MonkeyMux window snapshot parsing', () {
    test('parses agentVersion and agentResumable from MonkeyMux JSON', () {
      final window = parseMonkeyMuxWindowSnapshotForTesting({
        'id': '@3',
        'index': 1,
        'name': 'claude',
        'active': true,
        'agentTool': 'claude',
        'agentSessionId': '11111111-1111-4111-8111-111111111111',
        'agentVersion': '2.1.50',
        'agentResumable': true,
      });
      expect(window, isNotNull);
      expect(window!.agentVersion, '2.1.50');
      expect(window.agentResumable, isTrue);

      final nonResumable = parseMonkeyMuxWindowSnapshotForTesting({
        'id': '@4',
        'index': 2,
        'name': 'claude',
        'active': false,
        'agentTool': 'claude',
        'agentVersion': '2.1.50',
        'agentResumable': false,
      });
      expect(nonResumable!.agentResumable, isFalse);

      final legacyServer = parseMonkeyMuxWindowSnapshotForTesting({
        'id': '@5',
        'index': 3,
        'name': 'claude',
        'active': false,
        'agentTool': 'claude',
      });
      expect(legacyServer!.agentVersion, isNull);
      expect(legacyServer.agentResumable, isNull);

      const status = MonkeyMuxServerStatus(
        version: '0.1.295',
        capabilities: {monkeyMuxWindowRestartCapability},
      );
      expect(status.supportsWindowRestart, isTrue);
    });
  });

  group('TmuxService.restartAgentWindow', () {
    test(
      'respawns a fresh login shell and sends the agent resume script',
      () async {
        final executedCommands = <String>[];
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          executedCommands.add(invocation.positionalArguments.first as String);
          return _execOutput('__flutty_tmux_exec_done__:0\n');
        });
        final session = SshSession(
          connectionId: 91,
          hostId: 7,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'dev.example.com',
            port: 22,
            username: 'alice',
          ),
        );
        const tmux = TmuxService();
        addTearDown(() => tmux.clearCache(session.connectionId));

        await tmux.restartAgentWindow(
          session,
          'work',
          window: const TmuxWindow(
            id: '@2',
            index: 2,
            name: 'claude',
            isActive: true,
            currentCommand: 'claude',
            currentPath: '/srv/app',
            agentTool: AgentLaunchTool.claudeCode,
            activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
          ),
          startInYoloMode: false,
        );

        expect(executedCommands, hasLength(3));
        expect(executedCommands[0], contains('command -v'));
        expect(
          executedCommands[1],
          contains("respawn-pane -k -t '@2' -c '/srv/app'"),
        );
        expect(executedCommands[1], contains(r'exec "$s" -l'));
        expect(executedCommands[1], isNot(contains('claude')));
        expect(executedCommands[2], contains("send-keys -t '@2'"));
        expect(executedCommands[2], contains('claude --resume'));
        expect(
          executedCommands[2],
          contains('11111111-1111-4111-8111-111111111111'),
        );
        expect(executedCommands[2], contains('|| claude'));
        expect(executedCommands[2], contains('Enter'));
      },
    );

    test('refreshes executable detection before respawn-pane for probeable tools', () async {
      final executedCommands = <String>[];
      var detectedBinaries = '/usr/local/bin/opencode\n';
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final cmd = invocation.positionalArguments.first as String;
            executedCommands.add(cmd);
            if (cmd.contains('command -v')) {
              return _execOutput(
                '$detectedBinaries\n__flutty_tmux_exec_done__:0\n',
              );
            }
            return _execOutput('__flutty_tmux_exec_done__:0\n');
          });
      final session = SshSession(
        connectionId: 92,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() => tmux.clearCache(session.connectionId));

      // Populate cache before upgrade (only v1 `opencode` is installed).
      await tmux.detectInstalledAgentTools(session);
      executedCommands.clear();

      // Upgrade installs preferred `opencode2`.
      detectedBinaries = '/usr/local/bin/opencode\n/usr/local/bin/opencode2\n';

      await tmux.restartAgentWindow(
        session,
        'work',
        window: const TmuxWindow(
          id: '@3',
          index: 3,
          name: 'opencode',
          isActive: true,
          currentCommand: 'opencode',
          currentPath: '/srv/app',
          agentTool: AgentLaunchTool.openCode,
          activeAgentSessionId: 'ses_abc123',
        ),
        startInYoloMode: false,
      );

      expect(executedCommands, hasLength(3));
      // Fresh executable detection runs BEFORE respawn-pane destroys the pane.
      expect(executedCommands[0], contains('command -v'));
      expect(
        executedCommands[1],
        contains("respawn-pane -k -t '@3' -c '/srv/app'"),
      );
      expect(executedCommands[2], contains("send-keys -t '@3'"));
      expect(executedCommands[2], contains('opencode2'));
      expect(executedCommands[2], contains('ses_abc123'));
    });

    test('refuses to respawn a shell pane retaining fixed agent window name and metadata', () async {
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        executedCommands.add(invocation.positionalArguments.first as String);
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 93,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() => tmux.clearCache(session.connectionId));

      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: const TmuxWindow(
            id: '@4',
            index: 4,
            name: 'claude',
            isActive: true,
            currentCommand: 'zsh',
            currentPath: '/srv/app',
            agentTool: AgentLaunchTool.claudeCode,
            activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            activeAgentProcessPid: 8123,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);
    });

    test('preserves explicit Hermes profile in both resume and fallback launch commands', () async {
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        executedCommands.add(invocation.positionalArguments.first as String);
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 94,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() => tmux.clearCache(session.connectionId));

      await tmux.restartAgentWindow(
        session,
        'work',
        window: const TmuxWindow(
          id: '@5',
          index: 5,
          name: 'Hermes · work',
          isActive: true,
          currentCommand: 'hermes',
          currentPath: '/srv/app',
          paneStartCommand:
              'hermes --profile work --resume 20250305_091523_a1b2',
        ),
        startInYoloMode: true,
      );

      expect(executedCommands, hasLength(3));
      expect(
        executedCommands[2],
        contains(
          r"hermes --profile '\''work'\'' --yolo --resume '\''20250305_091523_a1b2'\'' || hermes --profile '\''work'\'' --yolo",
        ),
      );
    });

    test('refuses to respawn plain-tmux Hermes when its launch profile cannot be determined', () async {
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        executedCommands.add(invocation.positionalArguments.first as String);
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 95,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() => tmux.clearCache(session.connectionId));

      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: const TmuxWindow(
            id: '@6',
            index: 6,
            name: 'hermes',
            isActive: true,
            currentCommand: 'hermes',
            currentPath: '/srv/app',
            paneStartCommand: '/bin/zsh',
            agentTool: AgentLaunchTool.hermes,
            activeAgentSessionId: '20250305_091523_a1b2',
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: const TmuxWindow(
            id: '@7',
            index: 7,
            name: 'hermes',
            isActive: true,
            currentCommand: 'hermes',
            currentPath: '/srv/app',
            paneStartCommand:
                r'hermes --profile "$TEAM" --resume 20250305_091523_a1b2',
            agentTool: AgentLaunchTool.hermes,
            activeAgentSessionId: '20250305_091523_a1b2',
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);
    });
  });

  group('resolveBuiltinAcpRestartLaunchArgv', () {
    test('re-resolves approved absolute overrides while keeping YOLO and base args', () async {
      final copilot = acpBuiltinProviderForId(
        AcpBuiltinProviderIds.copilotCli,
      )!;
      final claude = acpBuiltinProviderForId(
        AcpBuiltinProviderIds.claudeAgent,
      )!;

      // Fail-closed built-in with an absolute override and YOLO flags.
      final copilotYolo = applyAcpAgentLaunchSettings(
        provider: copilot,
        command: AcpLaunchCommand(
          executable: '/old/nvm/bin/copilot',
          arguments: copilot.launchCommand.arguments,
        ),
        startInYoloMode: true,
      );
      final copilotArgv = await resolveBuiltinAcpRestartLaunchArgv(
        null,
        copilot,
        copilotYolo.argv,
        loadExecutables: () async => const {'copilot': '/new/nvm/bin/copilot'},
        resolveExecutable: (found) async => found['copilot']!,
      );
      expect(copilotArgv, ['/new/nvm/bin/copilot', ...copilotYolo.arguments]);

      // Non-fail-closed built-in with an absolute override refreshes too.
      final claudeArgv = await resolveBuiltinAcpRestartLaunchArgv(
        null,
        claude,
        const ['/old/bin/claude-agent-acp'],
        loadExecutables: () async => const {
          'claude-agent-acp': '/opt/homebrew/bin/claude-agent-acp',
        },
        resolveExecutable: (found) async => found['claude-agent-acp']!,
      );
      expect(claudeArgv, ['/opt/homebrew/bin/claude-agent-acp']);

      // Adapter fallback refreshes npx path when no global adapter exists.
      final fallback = claude.adapterFallbackCommand!;
      final refreshedFallback = await resolveBuiltinAcpRestartLaunchArgv(
        null,
        claude,
        ['/old/bin/${fallback.executable}', ...fallback.arguments],
        loadExecutables: () async => {
          fallback.executable: '/new/bin/${fallback.executable}',
        },
        resolveExecutable: (_) => throw AcpProviderSupportUnavailable(
          provider: claude,
          probeFailed: false,
        ),
      );
      expect(refreshedFallback, [
        '/new/bin/${fallback.executable}',
        ...fallback.arguments,
      ]);

      // Unapproved argv is returned unchanged without probing.
      var probed = false;
      final unapproved = await resolveBuiltinAcpRestartLaunchArgv(
        null,
        claude,
        const ['/custom/wrapper', '--flag'],
        loadExecutables: () async {
          probed = true;
          return const {};
        },
      );
      expect(probed, isFalse);
      expect(unapproved, ['/custom/wrapper', '--flag']);

      // Fail-closed provider propagates unavailability errors.
      final failClosedProvider = acpBuiltinProviders.firstWhere(
        (provider) => provider.supportCheck?.failClosed ?? false,
      );
      await expectLater(
        resolveBuiltinAcpRestartLaunchArgv(
          null,
          failClosedProvider,
          [
            '/old/bin/${failClosedProvider.launchCommand.executable}',
            ...failClosedProvider.launchCommand.arguments,
          ],
          loadExecutables: () async => const {},
          resolveExecutable: (_) => throw AcpProviderSupportUnavailable(
            provider: failClosedProvider,
            probeFailed: false,
          ),
        ),
        throwsA(isA<AcpProviderSupportUnavailable>()),
      );
    });
  });

  group('activeAgentProcessPid parsing and preservation', () {
    test('parses foreground process pid from metadata output and preserves/clears on snapshots', () {
      final parsed = parseAgentActiveSessionMetadataOutput(
        'claude\x1fsess-1\x1f8123\x1f4242\x1fhigh\x1fRefactor\n',
        const {4242},
      );
      expect(parsed[4242]?.processPid, 8123);

      const initial = TmuxWindow(
        id: '@1',
        index: 0,
        panePid: 4242,
        name: 'claude',
        isActive: true,
        currentCommand: 'claude',
        agentTool: AgentLaunchTool.claudeCode,
        activeAgentSessionId: 'sess-1',
        activeAgentProcessPid: 8123,
      );

      // Routine tmux snapshot omits activeAgentProcessPid; merge preserves it.
      const routineSnapshot = TmuxWindow(
        id: '@1',
        index: 0,
        panePid: 4242,
        name: 'claude',
        isActive: true,
        currentCommand: 'claude',
        agentTool: AgentLaunchTool.claudeCode,
      );
      final preserved = applyTmuxWindowChangeEvent(const [
        initial,
      ], const TmuxWindowSnapshotEvent(routineSnapshot));
      expect(preserved.single.activeAgentProcessPid, 8123);

      // Exiting the agent back to a shell drops the stale process PID even
      // when the window keeps its fixed agent name and launch metadata.
      const shellSnapshot = TmuxWindow(
        id: '@1',
        index: 0,
        panePid: 4242,
        name: 'claude',
        isActive: true,
        currentCommand: 'zsh',
        agentTool: AgentLaunchTool.claudeCode,
      );
      final cleared = applyTmuxWindowChangeEvent(
        preserved,
        const TmuxWindowSnapshotEvent(shellSnapshot),
      );
      expect(cleared.single.activeAgentProcessPid, isNull);

      // An empty live probe also clears stale activeAgentProcessPid even when
      // high-confidence session metadata is retained (e.g. a node pane that
      // stopped running the agent).
      const highConfidenceNode = TmuxWindow(
        id: '@1',
        index: 0,
        panePid: 4242,
        name: 'copilot',
        isActive: true,
        currentCommand: 'node',
        agentTool: AgentLaunchTool.copilotCli,
        activeAgentSessionId: 'sess-1',
        activeAgentSessionConfidence: AgentSessionConfidence.high,
        activeAgentProcessPid: 8123,
      );
      const tmux = TmuxService();
      final afterEmptyTmuxProbe = tmux.applyAgentSessionMetadataForTesting(
        const [highConfidenceNode],
        '',
      );
      expect(afterEmptyTmuxProbe.single.activeAgentProcessPid, isNull);
      expect(afterEmptyTmuxProbe.single.activeAgentSessionId, 'sess-1');

      final afterEmptyMuxProbe = applyMonkeyMuxAgentMetadataForTesting(const [
        highConfidenceNode,
      ], '');
      expect(afterEmptyMuxProbe.single.activeAgentProcessPid, isNull);
    });
  });
}

class _GatedCustomProviderLookup implements AcpCustomProviderLookup {
  _GatedCustomProviderLookup(this.definition, {required this.onLookup});

  final AcpCustomProviderDefinition definition;
  final Future<void> Function() onLookup;

  @override
  Future<AcpCustomProviderDefinition?> getCustomProvider(String id) async {
    await onLookup();
    return id == definition.id ? definition : null;
  }
}
