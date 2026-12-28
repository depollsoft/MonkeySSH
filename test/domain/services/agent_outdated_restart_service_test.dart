// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_outdated_restart.dart';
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
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';

import '../../helpers/host_script_shell.dart';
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
    this.resumeSession = false,
    this.holdPrompt,
    this.authMethods = const <Map<String, Object?>>[],
    this.newSessionId = 'sess-1',
    this.newSessionError,
    this.loadSessionError,
    this.resumeSessionError,
    this.onLoadSession,
  });

  final String id;
  final String version;
  final bool loadSession;
  final bool resumeSession;
  final Completer<void>? holdPrompt;
  final List<Map<String, Object?>> authMethods;
  final String newSessionId;
  ({int code, String message, Object? data})? newSessionError;
  ({int code, String message, Object? data})? loadSessionError;
  ({int code, String message, Object? data})? resumeSessionError;
  Future<void> Function(
    AcpJsonRpcConnection agentConn,
    AcpJsonRpcServerRequest request,
    String sessionId,
  )?
  onLoadSession;

  MonkeyMuxAcpProviderState state = MonkeyMuxAcpProviderState.running;
  int connectCount = 0;
  int promptCount = 0;
  Object? lastPrompt;
  int newSessionCount = 0;
  bool failPromptsWithAuthRequired = false;
  bool forkSession = false;
  String nextForkSessionId = 'sess-fork';
  AcpJsonRpcConnection? latestAgentConn;

  final List<String> loadedSessionIds = <String>[];
  final List<String> resumedSessionIds = <String>[];
  // ignore: close_sinks
  final StreamController<MonkeyMuxAcpTransportState> transportStates =
      StreamController<MonkeyMuxAcpTransportState>.broadcast();
  // ignore: close_sinks
  final StreamController<MonkeyMuxAcpBridgeException> transportErrors =
      StreamController<MonkeyMuxAcpBridgeException>.broadcast();

  MonkeyMuxAcpBridgeMetadata metadata() => MonkeyMuxAcpBridgeMetadata(
    id: id,
    provider: 'Copilot CLI',
    commandHash: 'a' * 64,
    state: state,
    clientCount: 1,
    pendingRequestCount: 0,
    inFlightTurnCount: 0,
    lastActivity: DateTime.utc(2026, 12, 8),
    startedAt: DateTime.utc(2026, 12, 8),
    nextSequence: 1,
  );

  AcpBridgeSession createSession() {
    connectCount++;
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
    latestAgentConn = agentConn;
    agentConn.serverRequests.listen((request) async {
      switch (request.method) {
        case 'initialize':
          await request.respond(<String, Object?>{
            'protocolVersion': 1,
            'agentInfo': <String, Object?>{
              'name': 'copilot',
              'version': version,
            },
            'agentCapabilities': <String, Object?>{
              'loadSession': loadSession,
              if (resumeSession || forkSession)
                'sessionCapabilities': <String, Object?>{
                  if (resumeSession) 'resume': <String, Object?>{},
                  if (forkSession) 'fork': <String, Object?>{},
                },
            },
            if (authMethods.isNotEmpty) 'authMethods': authMethods,
          });
        case 'session/fork':
          await request.respond(<String, Object?>{
            'sessionId': nextForkSessionId,
          });
        case 'session/new':
          newSessionCount++;
          if (newSessionError case final error?) {
            await request.respondError(
              error.code,
              error.message,
              data: error.data,
            );
            return;
          }
          await request.respond(<String, Object?>{'sessionId': newSessionId});
        case 'session/load':
          final id =
              (request.params! as Map<String, Object?>)['sessionId']! as String;
          loadedSessionIds.add(id);
          if (onLoadSession case final handler?) {
            await handler(agentConn, request, id);
            return;
          }
          if (loadSessionError case final error?) {
            await request.respondError(
              error.code,
              error.message,
              data: error.data,
            );
            return;
          }
          await request.respond(<String, Object?>{'sessionId': id});
        case 'session/resume':
          final id =
              (request.params! as Map<String, Object?>)['sessionId']! as String;
          resumedSessionIds.add(id);
          if (resumeSessionError case final error?) {
            await request.respondError(
              error.code,
              error.message,
              data: error.data,
            );
            return;
          }
          await request.respond(<String, Object?>{'sessionId': id});
        case 'session/prompt':
          if (failPromptsWithAuthRequired) {
            await request.respondError(-32000, 'Authentication required');
            return;
          }
          promptCount++;
          lastPrompt = (request.params! as Map<String, Object?>)['prompt'];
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
      readStatus: () async => metadata(),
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
  final List<String> sessionIdsToCreate = <String>[];
  bool loadSession = true;
  bool resumeSession = false;
  bool forkSession = false;
  ({int code, String message, Object? data})? nextNewSessionError;
  ({int code, String message, Object? data})? nextLoadSessionError;
  ({int code, String message, Object? data})? nextResumeSessionError;
  Future<void> Function(
    AcpJsonRpcConnection agentConn,
    AcpJsonRpcServerRequest request,
    String sessionId,
  )?
  nextOnLoadSession;
  Completer<void>? holdPrompt;
  List<Map<String, Object?>> authMethods = const <Map<String, Object?>>[];

  final Map<String, _InMemoryBridge> bridges = <String, _InMemoryBridge>{};
  final List<String> stoppedBridges = <String>[];
  void Function()? beforeStopDispatch;
  final List<bool> stopWaitFlags = <bool>[];
  final List<String> replacedBridges = <String>[];
  final List<List<String>> startedArgvs = <List<String>>[];
  final List<List<String>> replacedArgvs = <List<String>>[];
  final List<bool> replaceRefreshFlags = <bool>[];

  /// The session each in-place replacement named, in order.
  final List<String?> replaceResumeSessionIds = <String?>[];

  /// The bridge another device's restart of the chat began, which the host
  /// names instead of starting a second one.
  _InMemoryBridge? restartedElsewhere;
  final List<String> events = <String>[];
  final startConnections = <int?>[];
  final restartConnections = <int?>[];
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
  Future<void> Function(int hostId, String replaceBridgeId)? onReplaceBridge;
  Future<void> Function(int hostId, String bridgeId, bool waitForExit)?
  onStopBridge;
  FutureOr<List<MonkeyMuxAcpBridgeMetadata>> Function(int hostId)?
  onListBridges;
  int listBridgesCalls = 0;

  String _allocateBridgeId() => (_nextId++).toRadixString(16).padLeft(32, '0');

  _InMemoryBridge _spawnBridge() {
    final id = _allocateBridgeId();
    final version = versionsToLaunch.isNotEmpty
        ? versionsToLaunch.removeAt(0)
        : '0.0.415';
    final newSessionId = sessionIdsToCreate.isNotEmpty
        ? sessionIdsToCreate.removeAt(0)
        : 'sess-1';
    final newSessionError = nextNewSessionError;
    nextNewSessionError = null;
    final loadError = nextLoadSessionError;
    nextLoadSessionError = null;
    final resumeError = nextResumeSessionError;
    nextResumeSessionError = null;
    final onLoad = nextOnLoadSession;
    nextOnLoadSession = null;
    final bridge = _InMemoryBridge(
      id,
      version: version,
      loadSession: loadSession,
      resumeSession: resumeSession,
      holdPrompt: holdPrompt,
      authMethods: authMethods,
      newSessionId: newSessionId,
      newSessionError: newSessionError,
      loadSessionError: loadError,
      resumeSessionError: resumeError,
      onLoadSession: onLoad,
    )..forkSession = forkSession;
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
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    startConnections.add(origin?.connectionId);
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
    AcpWindowOrigin? origin,
  }) async {
    restartConnections.add(origin?.connectionId);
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
  Future<bool> supportsInPlaceBridgeReplacement(
    int hostId, {
    AcpWindowOrigin? origin,
  }) async {
    restartConnections.add(origin?.connectionId);
    return inPlaceSupported;
  }

  bool returnLegacyGuard = true;

  @override
  Future<AcpLegacyRestartWorkspaceRelease?> acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    AcpWindowOrigin? origin,
    String? cwd,
  }) async {
    restartConnections.add(origin?.connectionId);
    if (!returnLegacyGuard) return null;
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
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    bool refreshExecutable = true,
    String? resumeSessionId,
  }) async {
    restartConnections.add(origin?.connectionId);
    events.add('replaceBridge');
    replacedBridges.add(replaceBridgeId);
    replacedArgvs.add(List<String>.of(launchArgv));
    replaceRefreshFlags.add(refreshExecutable);
    replaceResumeSessionIds.add(resumeSessionId);
    final handler = onReplaceBridge;
    if (handler != null) {
      await handler(hostId, replaceBridgeId);
    }
    bridges[replaceBridgeId]?.state = MonkeyMuxAcpProviderState.stopped;
    if (restartedElsewhere case final theirs?) {
      return MonkeyMuxAcpBridgeStartResult(bridgeId: theirs.id, existing: true);
    }
    return MonkeyMuxAcpBridgeStartResult(bridgeId: _spawnBridge().id);
  }

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    beforeStopDispatch?.call();
    if (cancelled?.call() == true) throw StateError('cancelled before stop');
    events.add(waitForExit ? 'stopBridge:wait' : 'stopBridge');
    stoppedBridges.add(bridgeId);
    stopWaitFlags.add(waitForExit);
    final handler = onStopBridge;
    if (handler != null) {
      await handler(hostId, bridgeId, waitForExit);
    }
    bridges[bridgeId]?.state = MonkeyMuxAcpProviderState.stopped;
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
    return [for (final bridge in bridges.values) bridge.metadata()];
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

    test('retries obsolete probe results after invalidateResolvedPath and update publish', () async {
      final client = MockSshClient();
      final firstProbeGate = Completer<void>();
      var probeCalls = 0;
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            probeCalls++;
            if (probeCalls == 1) {
              await firstProbeGate.future;
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.1.50 (Claude Code)\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
              '__monkeyssh_agent_version__=2.1.55 (Claude Code)\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => false,
      );
      final session = SshSession(
        connectionId: 43,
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

      // Start an initial probe before an upgrade invalidates PATH/revision.
      final firstProbeFuture = service.probeInstalledVersion(session, claude);
      await Future<void>.delayed(Duration.zero);
      expect(probeCalls, 1);

      // Invalidate revision while the first probe is still pending.
      service.invalidateResolvedPath(session);

      // A caller arriving after invalidation must NOT join the obsolete probe;
      // it starts a fresh probe at the new revision and publishes 2.1.55.
      // Only one low-priority command runs at a time, so a second one would
      // wait here until the first had timed out.
      final postInvalidation = await service.probeInstalledVersion(
        session,
        claude,
        priority: SshExecPriority.normal,
      );
      expect(postInvalidation, '2.1.55');
      expect(probeCalls, 2);

      // Now let the obsolete first probe return 2.1.50. It must not return the
      // stale version or overwrite the cache — it retries against the current
      // revision and returns the published 2.1.55.
      firstProbeGate.complete();
      final firstProbeResult = await firstProbeFuture;
      expect(firstProbeResult, '2.1.55');
      expect(service.cachedInstalledVersion(session, claude), '2.1.55');
      expect(probeCalls, 2);
    });

    test('re-probes against the new revision when cache is still empty after invalidation', () async {
      final client = MockSshClient();
      final firstProbeGate = Completer<void>();
      var probeCalls = 0;
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            probeCalls++;
            if (probeCalls == 1) {
              await firstProbeGate.future;
              return _execOutput(
                '__monkeyssh_agent_runtime__=cli:claude\n'
                '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
                '__monkeyssh_agent_version__=2.1.50 (Claude Code)\n'
                '__monkeyssh_agent_runtime_end__\n',
              );
            }
            return _execOutput(
              '__monkeyssh_agent_runtime__=cli:claude\n'
              '__monkeyssh_agent_path__=/usr/local/bin/claude\n'
              '__monkeyssh_agent_version__=2.1.56 (Claude Code)\n'
              '__monkeyssh_agent_runtime_end__\n',
            );
          });

      final service = AgentManagementService(
        _MockDiscovery(),
        canManageAgents: () async => false,
      );
      final session = SshSession(
        connectionId: 44,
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

      final firstProbeFuture = service.probeInstalledVersion(session, claude);
      await Future<void>.delayed(Duration.zero);
      service.invalidateResolvedPath(session);
      firstProbeGate.complete();

      expect(await firstProbeFuture, '2.1.56');
      expect(probeCalls, 2);
      expect(service.cachedInstalledVersion(session, claude), '2.1.56');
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

        // Send a prompt so the session has conversation history to resume.
        await manager.prompt(oldKey, const []);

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

    test('starts a fresh session instead of resuming when restarting a session with no messages', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['sess-empty', 'sess-fresh']);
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
      final oldKey = (started as AcpSessionLaunchStarted).key;
      expect(oldKey.acpSessionId, 'sess-empty');

      // Simulate a real CLI whose session/load fails for an unpersisted session.
      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final published = <AcpSessionKey>[];
      final restarted = await manager.restartSession(
        oldKey,
        onSessionPublished: published.add,
      );
      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.bridgeId, isNot(oldKey.bridgeId));
      expect(nextKey.acpSessionId, 'sess-fresh');
      expect(published, hasLength(1));
      expect(published.single.bridgeId, nextKey.bridgeId);
      expect(published.single.acpSessionId, isEmpty);

      final nextBridge = connector.bridges[nextKey.bridgeId]!;
      expect(nextBridge.loadedSessionIds, isEmpty);
      expect(nextBridge.resumedSessionIds, isEmpty);
      expect(nextBridge.newSessionCount, 1);
      expect(
        manager.state
            .byKeyValue(nextKey.value)
            ?.initialization
            ?.agentInfo
            ?.version,
        '0.0.415',
      );
      expect(manager.state.byKeyValue(oldKey.value), isNull);
      expect(recents.items.any((item) => item.key == oldKey), isFalse);
      expect(recents.items.any((item) => item.key == nextKey), isTrue);
    });

    test('starts a fresh session on legacy restart when session has had no messages', () async {
      final connector = _RestartTestConnector(inPlaceSupported: false)
        ..sessionIdsToCreate.addAll(['sess-empty', 'sess-fresh']);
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

      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final restarted = await manager.restartSession(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.acpSessionId, 'sess-fresh');
      final nextBridge = connector.bridges[nextKey.bridgeId]!;
      expect(nextBridge.loadedSessionIds, isEmpty);
      expect(nextBridge.newSessionCount, 1);
    });

    test('falls back to a fresh session when resume-only restart reports missing session, but preserves existing ones', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true;
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      // Resume a stored session on a resume-only provider: the client has no
      // local transcript, so it must still try session/resume first.
      final opened = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'stored-1',
        cwd: '/work',
      );
      final firstKey = (opened as AcpSessionLaunchStarted).key;

      // 1) When the stored session exists on disk, restart preserves it.
      final preserved = await manager.restartSession(firstKey);
      expect(preserved, isA<AcpSessionLaunchStarted>());
      final secondKey = (preserved as AcpSessionLaunchStarted).key;
      expect(secondKey.acpSessionId, 'stored-1');
      expect(connector.bridges[secondKey.bridgeId]!.resumedSessionIds, [
        'stored-1',
      ]);
      expect(connector.bridges[secondKey.bridgeId]!.newSessionCount, 0);

      // 2) When the stored session is missing on disk, restart falls back to
      // session/new on the same fresh bridge.
      connector.sessionIdsToCreate.add('sess-fresh');
      connector.nextResumeSessionError = (
        code: -32603,
        message: 'Internal error',
        data: const <String, Object?>{
          'details': 'No conversation found with session ID: stored-1',
        },
      );
      final fallback = await manager.restartSession(secondKey);
      expect(fallback, isA<AcpSessionLaunchStarted>());
      final thirdKey = (fallback as AcpSessionLaunchStarted).key;
      expect(thirdKey.acpSessionId, 'sess-fresh');
      final thirdBridge = connector.bridges[thirdKey.bridgeId]!;
      expect(thirdBridge.resumedSessionIds, ['stored-1']);
      expect(thirdBridge.newSessionCount, 1);
    });

    test('does not silently fall back to a fresh session when session/load fails on a session with completed turns', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['sess-with-history', 'sess-unused']);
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
      await manager.prompt(oldKey, const []);

      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final result = await manager.restartSession(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      final nextBridge = connector.bridges.values.last;
      expect(nextBridge.loadedSessionIds, ['sess-with-history']);
      expect(nextBridge.newSessionCount, 0);
    });

    test('restartAfterSignIn falls back to a fresh session when unauthenticated prompt left session unpersisted', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['sess-unpersisted', 'sess-fresh'])
        ..authMethods = const [
          {'id': 'login', 'name': 'Sign in', 'type': 'terminal'},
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
      connector.bridges[oldKey.bridgeId]!.failPromptsWithAuthRequired = true;

      await expectLater(
        manager.prompt(oldKey, const []),
        throwsA(isA<AcpRemoteException>()),
      );

      // After signing in, the restarted CLI does not have the unpersisted
      // session ID on disk, so restartAfterSignIn falls back to session/new.
      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final restarted = await manager.restartAfterSignIn(
        oldKey,
        requireRestart: true,
      );
      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.acpSessionId, 'sess-fresh');
      final nextBridge = connector.bridges[nextKey.bridgeId]!;
      expect(nextBridge.loadedSessionIds, ['sess-unpersisted']);
      expect(nextBridge.newSessionCount, 1);
    });

    test('missing-session fallback does not swallow authentication errors during restart', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true
        ..authMethods = const [
          {'id': 'login', 'name': 'Sign in', 'type': 'terminal'},
        ];
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final opened = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'stored-1',
        cwd: '/work',
      );
      final oldKey = (opened as AcpSessionLaunchStarted).key;

      connector.nextResumeSessionError = (
        code: -32000,
        message: 'Authentication required',
        data: null,
      );
      final result = await manager.restartSession(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(
        (result as AcpSessionLaunchFailed).error.kind,
        AcpSessionErrorKind.authenticationRequired,
      );
      expect(connector.bridges.values.last.newSessionCount, 0);
    });

    test('does not fall back on restartAfterSignIn after a completed turn even when a later prompt fails pre-admission', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['sess-with-turn', 'sess-unused'])
        ..authMethods = const [
          {'id': 'login', 'name': 'Sign in', 'type': 'terminal'},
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!;

      // Turn 1 completes with no assistant output or usage.
      await manager.prompt(oldKey, const []);

      // Turn 2 clears lastStopReason on queue and fails pre-admission with
      // authenticationRequired.
      oldBridge.failPromptsWithAuthRequired = true;
      await expectLater(
        manager.prompt(oldKey, const []),
        throwsA(isA<AcpRemoteException>()),
      );
      expect(manager.state.byKeyValue(oldKey.value)?.lastStopReason, isNull);

      // Because Turn 1 already completed, restartAfterSignIn must NOT
      // silently replace the conversation when session/load reports missing.
      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final result = await manager.restartAfterSignIn(
        oldKey,
        requireRestart: true,
      );
      expect(result, isA<AcpSessionLaunchFailed>());
      final nextBridge = connector.bridges.values.last;
      expect(nextBridge.loadedSessionIds, ['sess-with-turn']);
      expect(nextBridge.newSessionCount, 0);
    });

    test('does not mark a synthetic replay_idle session/load result as confirmed empty', () async {
      final loadGate = Completer<void>();
      final connector = _RestartTestConnector()
        ..nextOnLoadSession = (agentConn, request, sessionId) async {
          // Emit a qualifying setup-only notification while session/load
          // stays pending so replay_idle completes before messages arrive.
          await agentConn.notify(
            'session/update',
            params: <String, Object?>{
              'sessionId': sessionId,
              'update': <String, Object?>{
                'sessionUpdate': 'available_commands_update',
                'availableCommands': const <Map<String, Object?>>[],
              },
            },
          );
          await loadGate.future;
          try {
            await request.respond(<String, Object?>{'sessionId': sessionId});
          } on AcpConnectionClosedException {
            // The first bridge was closed after restart replaced it.
          }
        };
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        sessionLoadReplayIdleGap: const Duration(milliseconds: 20),
      );
      addTearDown(() async {
        if (!loadGate.isCompleted) loadGate.complete();
        await manager.dispose();
      });

      final opened = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'stored-slow-load',
        cwd: '/work',
      );
      final key = (opened as AcpSessionLaunchStarted).key;
      expect(key.acpSessionId, 'stored-slow-load');

      final restarted = await manager.restartSession(key);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.acpSessionId, 'stored-slow-load');
      final nextBridge = connector.bridges[nextKey.bridgeId]!;
      expect(nextBridge.loadedSessionIds, ['stored-slow-load']);
      expect(nextBridge.newSessionCount, 0);
    });

    test('limits missing-session fallback and fresh-session auth override to initial setup, not later reconnects', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true;
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final opened = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'stored-missing',
        cwd: '/work',
      );
      final firstKey = (opened as AcpSessionLaunchStarted).key;

      // Initial restart falls back from missing stored-missing to sess-fresh.
      connector.sessionIdsToCreate.add('sess-fresh');
      connector.nextResumeSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final fallback = await manager.restartSession(firstKey);
      expect(fallback, isA<AcpSessionLaunchStarted>());
      final freshKey = (fallback as AcpSessionLaunchStarted).key;
      expect(freshKey.acpSessionId, 'sess-fresh');
      final freshBridge = connector.bridges[freshKey.bridgeId]!;
      expect(freshBridge.newSessionCount, 1);

      // Detach, then reconnect on the same bridge while resume rejects with
      // -32002: fallback permission must NOT survive initial setup.
      await manager.detachSession(freshKey);
      freshBridge.resumeSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final reconnected = await manager.reconnectSession(
        hostId: freshKey.hostId,
        providerId: freshKey.providerId,
        bridgeId: freshKey.bridgeId,
        acpSessionId: freshKey.acpSessionId,
        cwd: '/work',
      );
      expect(reconnected, isA<AcpSessionLaunchFailed>());
      expect(freshBridge.newSessionCount, 1);
    });

    test('fresh restartAfterSignIn publishes provisional session so failed session/new retains a working retry', () async {
      for (final inPlace in [true, false]) {
        final connector = _RestartTestConnector(inPlaceSupported: inPlace)
          ..sessionIdsToCreate.addAll(['sess-empty', 'sess-fail', 'sess-ok']);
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

        connector.nextNewSessionError = (
          code: -32603,
          message: 'Temporary startup error',
          data: null,
        );
        final failed = await manager.restartAfterSignIn(
          oldKey,
          requireRestart: true,
        );
        expect(failed, isA<AcpSessionLaunchFailed>());
        final failedKey = (failed as AcpSessionLaunchFailed).key;
        expect(failedKey, isNotNull);
        expect(manager.setupFailure(failedKey!), isNotNull);

        // Retrying the failed setup launches a fresh session cleanly.
        final retried = await manager.retrySetup(failedKey);
        expect(retried, isA<AcpSessionLaunchStarted>());
        final nextKey = (retried as AcpSessionLaunchStarted).key;
        expect(nextKey.acpSessionId, 'sess-ok');
        expect(manager.setupFailure(failedKey), isNull);
        expect(manager.state.byKeyValue(nextKey.value)?.isLive, isTrue);
      }
    });

    test('preserves confirmed-history evidence across consecutive restarts on resume-only providers', () async {
      for (final inPlace in [true, false]) {
        final connector = _RestartTestConnector(inPlaceSupported: inPlace)
          ..loadSession = false
          ..resumeSession = true
          ..sessionIdsToCreate.addAll(['sess-consec']);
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
        final key1 = (started as AcpSessionLaunchStarted).key;
        await manager.prompt(key1, const []);

        // First restart preserves sess-consec via session/resume (no transcript
        // is replayed because loadSession is false).
        final firstRestart = await manager.restartSession(key1);
        expect(firstRestart, isA<AcpSessionLaunchStarted>());
        final key2 = (firstRestart as AcpSessionLaunchStarted).key;
        expect(key2.acpSessionId, 'sess-consec');

        // Second restart must still know this conversation has confirmed
        // history and refuse to replace it with session/new on -32002.
        connector.nextResumeSessionError = (
          code: -32002,
          message: 'Session not found',
          data: null,
        );
        final secondRestart = await manager.restartSession(key2);
        expect(secondRestart, isA<AcpSessionLaunchFailed>());
        final lastBridge = connector.bridges.values.last;
        expect(lastBridge.resumedSessionIds, ['sess-consec']);
        expect(lastBridge.newSessionCount, 0);
      }
    });

    test('clears empty-session confirmation across detach and reconnect on resume-only providers', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true
        ..sessionIdsToCreate.addAll(['sess-initial', 'sess-unused']);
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
      expect(key.acpSessionId, 'sess-initial');

      // Detach and reconnect without loadSession: the session could have
      // advanced on another device while detached, so emptiness is no longer
      // confirmed and restart must try session/resume first.
      await manager.detachSession(key);
      final reconnected = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/work',
      );
      expect(reconnected, isA<AcpSessionLaunchStarted>());

      final restarted = await manager.restartSession(key);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.acpSessionId, 'sess-initial');
      final nextBridge = connector.bridges[nextKey.bridgeId]!;
      expect(nextBridge.resumedSessionIds, ['sess-initial']);
      expect(nextBridge.newSessionCount, 0);
    });

    test('rejects missing-session fallback when restored history contains replayed user messages', () async {
      final connector = _RestartTestConnector()
        ..nextOnLoadSession = (agentConn, request, sessionId) async {
          await agentConn.notify(
            'session/update',
            params: <String, Object?>{
              'sessionId': sessionId,
              'update': <String, Object?>{
                'sessionUpdate': 'user_message_chunk',
                'content': <String, Object?>{
                  'type': 'text',
                  'text': 'Earlier saved prompt',
                },
              },
            },
          );
          await request.respond(<String, Object?>{'sessionId': sessionId});
        };
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final opened = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'stored-user-only',
        cwd: '/work',
      );
      final key = (opened as AcpSessionLaunchStarted).key;
      expect(manager.state.byKeyValue(key.value)?.timeline.entries, isNotEmpty);

      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final result = await manager.restartSession(key);
      expect(result, isA<AcpSessionLaunchFailed>());
      final nextBridge = connector.bridges.values.last;
      expect(nextBridge.loadedSessionIds, ['stored-user-only']);
      expect(nextBridge.newSessionCount, 0);
    });

    test('preserves confirmed-history guard across setup retries on resume-only providers', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true
        ..sessionIdsToCreate.addAll(['sess-retry']);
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
      final key1 = (started as AcpSessionLaunchStarted).key;
      await manager.prompt(key1, const []);

      // First restart fails transiently during session/resume.
      connector.nextResumeSessionError = (
        code: -32603,
        message: 'Transient failure',
        data: null,
      );
      final failed = await manager.restartSession(key1);
      expect(failed, isA<AcpSessionLaunchFailed>());
      final failedKey = (failed as AcpSessionLaunchFailed).key!;
      expect(manager.setupFailure(failedKey), isNotNull);

      // Setup retry succeeds and restores sess-retry.
      final retried = await manager.retrySetup(failedKey);
      expect(retried, isA<AcpSessionLaunchStarted>());
      final key2 = (retried as AcpSessionLaunchStarted).key;
      expect(key2.acpSessionId, 'sess-retry');

      // A later restart whose session/resume reports -32002 must still refuse
      // to replace the conversation with session/new.
      connector.nextResumeSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final secondRestart = await manager.restartSession(key2);
      expect(secondRestart, isA<AcpSessionLaunchFailed>());
      final lastBridge = connector.bridges.values.last;
      expect(lastBridge.resumedSessionIds, ['sess-retry']);
      expect(lastBridge.newSessionCount, 0);
    });

    test('carries confirmed-history guard into forked sessions on resume-only providers', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true
        ..forkSession = true
        ..sessionIdsToCreate.addAll(['sess-parent']);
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
      final parentKey = (started as AcpSessionLaunchStarted).key;
      connector.bridges[parentKey.bridgeId]!.nextForkSessionId = 'sess-fork';
      await manager.prompt(parentKey, const []);

      final forked = await manager.forkSession(parentKey);
      expect(forked, isA<AcpSessionLaunchStarted>());
      final forkKey = (forked as AcpSessionLaunchStarted).key;
      expect(forkKey.acpSessionId, 'sess-fork');

      // Close parent so the fork can restart on its own bridge.
      await manager.closeSession(parentKey);

      connector.nextResumeSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final restarted = await manager.restartSession(forkKey);
      expect(restarted, isA<AcpSessionLaunchFailed>());
      final lastBridge = connector.bridges.values.last;
      expect(lastBridge.resumedSessionIds, ['sess-fork']);
      expect(lastBridge.newSessionCount, 0);
    });

    test('preserves confirmed-history guard when reclaiming a session held elsewhere', () async {
      final connector = _RestartTestConnector()
        ..loadSession = false
        ..resumeSession = true
        ..sessionIdsToCreate.addAll(['sess-reclaim']);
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
      await manager.prompt(key, const []);

      // Another device takes input ownership.
      connector.bridges[key.bridgeId]!.transportStates.add(
        MonkeyMuxAcpTransportState(
          status: MonkeyMuxAcpTransportStatus.heldElsewhere,
          bridgeId: key.bridgeId,
          lastDeliveredSequence: 1,
          writer: MonkeyMuxAcpRemoteWriter(
            label: 'iPad',
            lastActiveAt: DateTime.utc(2026, 12, 8),
            leaseLost: true,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Reclaim the same session via takeOver (replaces controller).
      final reclaimed = await manager.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/work',
        takeOver: true,
      );
      expect(reclaimed, isA<AcpSessionLaunchStarted>());

      connector.nextResumeSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final restarted = await manager.restartSession(key);
      expect(restarted, isA<AcpSessionLaunchFailed>());
      final lastBridge = connector.bridges.values.last;
      expect(lastBridge.resumedSessionIds, ['sess-reclaim']);
      expect(lastBridge.newSessionCount, 0);
    });

    test('tracks completed remote host turns as confirmed history', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['sess-host-turn']);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
        detachedTurnPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/work',
      );
      final key = (started as AcpSessionLaunchStarted).key;
      final bridge = connector.bridges[key.bridgeId]!;

      // A host-generated prompt arrives and its remote turn completes with
      // no assistant output (readStatus reports inFlightTurnCount == 0).
      await bridge.latestAgentConn!.notify(
        'monkeyssh/host/prompt',
        params: <String, Object?>{
          'sessionId': key.acpSessionId,
          'prompt': const <Map<String, Object?>>[
            <String, Object?>{'type': 'text', 'text': 'Host triggered turn'},
          ],
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        manager.state.byKeyValue(key.value)?.promptStatus,
        AcpPromptStatus.idle,
      );

      connector.nextLoadSessionError = (
        code: -32002,
        message: 'Session not found',
        data: null,
      );
      final restarted = await manager.restartSession(key);
      expect(restarted, isA<AcpSessionLaunchFailed>());
      final lastBridge = connector.bridges.values.last;
      expect(lastBridge.loadedSessionIds, ['sess-host-turn']);
      expect(lastBridge.newSessionCount, 0);
    });

    test('an in-place restart another device made first joins the agent '
        'that restart began', () async {
      final connector = _RestartTestConnector();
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
      // A chat with a turn in it is resumed; an empty one starts afresh.
      await manager.prompt(oldKey, const []);
      // An agent that cannot load a session: one this device started for the
      // chat would be no use, and the one already running it is.
      connector.loadSession = false;
      final theirs = connector._spawnBridge();
      connector.restartedElsewhere = theirs;

      final restarted = await manager.restartSession(oldKey);

      expect(restarted, isA<AcpSessionLaunchStarted>());
      final nextKey = (restarted as AcpSessionLaunchStarted).key;
      expect(nextKey.bridgeId, theirs.id);
      expect(nextKey.acpSessionId, oldKey.acpSessionId);
      expect(connector.replaceResumeSessionIds, [oldKey.acpSessionId]);
      // The other device's agent is the chat's only one, and stays up.
      expect(connector.bridges, hasLength(2));
      expect(connector.stoppedBridges, isEmpty);
      expect(manager.state.byKeyValue(oldKey.value), isNull);
      expect(manager.state.byKeyValue(nextKey.value)!.isLive, isTrue);
    });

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

    for (final phase in ['before', 'guard', 'stop', 'sign-in stop']) {
      test(
        'project workspace switch refuses a legacy restart ($phase)',
        () async {
          var name = 'api';
          final connector = _RestartTestConnector(inPlaceSupported: false);
          final manager = AcpSessionManager(
            connector: connector,
            windowOrigin: (id) => (
              connectionId: id,
              backend: RemoteMuxBackend.monkeyMux,
              workspace: name,
              projectIdentity: 'work-id',
            ),
            recentSessions: _MemoryRecentSessions(),
            isProUnlocked: () => true,
          );
          addTearDown(manager.dispose);
          final started = await manager.startNewSession(
            hostId: 1,
            connectionId: 22,
            providerId: AcpBuiltinProviderIds.copilotCli,
            cwd: '/work',
          );
          final key = (started as AcpSessionLaunchStarted).key;
          if (phase.endsWith('stop')) {
            connector.beforeStopDispatch = () => name = 'docs';
          } else if (phase == 'guard') {
            connector.onAcquireLegacyRestartWorkspaceGuard = (_, _) async {
              name = 'docs';
            };
          } else {
            name = 'docs';
          }
          expect(
            phase == 'sign-in stop'
                ? await manager.restartAfterSignIn(key)
                : await manager.restartSession(key),
            isA<AcpSessionLaunchFailed>(),
          );
          expect(connector.stoppedBridges, isEmpty);
          expect(connector.startConnections, [22]);
          if (phase == 'before') {
            expect(connector.events, isNot(contains('acquireLegacyGuard')));
          }
        },
      );
    }

    for (final inPlace in [false, true]) {
      for (final afterSignIn in [false, true]) {
        test(
          'project restart preserves its connection (afterSignIn=$afterSignIn, inPlace=$inPlace)',
          () async {
            final connector = _RestartTestConnector(inPlaceSupported: inPlace);
            final manager = AcpSessionManager(
              connector: connector,
              recentSessions: _MemoryRecentSessions(),
              isProUnlocked: () => true,
            );
            addTearDown(manager.dispose);
            final started = await manager.startNewSession(
              hostId: 1,
              connectionId: 22,
              providerId: AcpBuiltinProviderIds.copilotCli,
              cwd: '/work',
            );
            final key = (started as AcpSessionLaunchStarted).key;
            final restarted = afterSignIn
                ? await manager.restartAfterSignIn(key)
                : await manager.restartSession(key);
            expect(restarted, isA<AcpSessionLaunchStarted>());
            expect(connector.startConnections, inPlace ? [22] : [22, 22]);
            // Capability check, optional executable probe, then guard or replace.
            expect(connector.restartConnections, [
              22,
              if (!afterSignIn) 22,
              22,
            ]);
          },
        );
      }
    }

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
          'stopBridge:wait',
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
          'stopBridge:wait',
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
      expect(manager.isReplacingBridge(key), isTrue);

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

    test('legacy fallback passes waitForExit to stopBridge without polling listBridges', () async {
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

      final restarted = await manager.restartSession(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      expect(connector.stopWaitFlags, [true]);
      expect(connector.listBridgesCalls, 0);
      expect(connector.events, [
        'resolveRestartLaunchArgv',
        'acquireLegacyGuard',
        'stopBridge:wait',
        'startBridge',
        'releaseLegacyGuard:true',
      ]);
    });

    test('legacy fallback maps stopTimeout, keeps session tracked, and skips startBridge', () async {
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
      connector.onStopBridge = (hostId, bridgeId, waitForExit) async {
        expect(waitForExit, isTrue);
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          'Timed out waiting for bridge exit',
        );
      };

      final result = await manager.restartSession(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      final failed = result as AcpSessionLaunchFailed;
      expect(failed.error.kind, AcpSessionErrorKind.timeout);
      expect(failed.error.retryable, isTrue);
      // Session stays tracked because the old provider was not confirmed stopped.
      expect(manager.state.byKeyValue(oldKey.value), isNotNull);
      expect(connector.listBridgesCalls, 0);
      expect(connector.events, [
        'resolveRestartLaunchArgv',
        'acquireLegacyGuard',
        'stopBridge:wait',
        'releaseLegacyGuard:false',
      ]);
      expect(connector.startedArgvs, hasLength(1));
    });

    test('restartAfterSignIn legacy fallback passes waitForExit to stopBridge without polling listBridges', () async {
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

      final restarted = await manager.restartAfterSignIn(oldKey);
      expect(restarted, isA<AcpSessionLaunchStarted>());
      expect(connector.stopWaitFlags, [true]);
      expect(connector.listBridgesCalls, 0);
      expect(connector.events, [
        'acquireLegacyGuard',
        'stopBridge:wait',
        'startBridge',
        'releaseLegacyGuard:true',
      ]);
    });

    test('restartAfterSignIn legacy fallback maps stopTimeout, keeps session tracked, and skips startBridge', () async {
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
      connector.onStopBridge = (hostId, bridgeId, waitForExit) async {
        expect(waitForExit, isTrue);
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          'Timed out waiting for bridge exit',
        );
      };

      final result = await manager.restartAfterSignIn(oldKey);
      expect(result, isA<AcpSessionLaunchFailed>());
      final failed = result as AcpSessionLaunchFailed;
      expect(failed.error.kind, AcpSessionErrorKind.timeout);
      expect(failed.error.retryable, isTrue);
      expect(manager.state.byKeyValue(oldKey.value), isNotNull);
      expect(connector.listBridgesCalls, 0);
      expect(connector.events, [
        'acquireLegacyGuard',
        'stopBridge:wait',
        'releaseLegacyGuard:false',
      ]);
      expect(connector.startedArgvs, hasLength(1));
    });

    test('in-place restart restores original attachment when replaceBridge fails while old bridge remains live', () async {
      final connector = _RestartTestConnector();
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!;
      expect(oldBridge.connectCount, 1);

      connector.onReplaceBridge = (hostId, replaceBridgeId) async {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          'Timed out stopping old bridge',
        );
      };

      final failed = await manager.restartSession(oldKey);
      expect(failed, isA<AcpSessionLaunchFailed>());
      expect((failed as AcpSessionLaunchFailed).key, oldKey);
      expect(failed.error.kind, AcpSessionErrorKind.timeout);
      expect(connector.listBridgesCalls, 1);
      expect(oldBridge.connectCount, 2);

      final tracked = manager.state.byKeyValue(oldKey.value);
      expect(tracked, isNotNull);
      expect(tracked!.status, AcpConnectionStatus.ready);
      expect(tracked.attached, isTrue);

      // Restored attachment still accepts prompts on the original bridge.
      await manager.prompt(oldKey, const []);
      expect(oldBridge.promptCount, 1);

      // Retrying restart after the transient failure succeeds in place.
      connector.onReplaceBridge = null;
      final retried = await manager.restartSession(oldKey);
      expect(retried, isA<AcpSessionLaunchStarted>());
      final nextKey = (retried as AcpSessionLaunchStarted).key;
      expect(nextKey.bridgeId, isNot(oldKey.bridgeId));
      expect(manager.state.byKeyValue(oldKey.value), isNull);
      expect(
        manager.state.byKeyValue(nextKey.value)?.status,
        AcpConnectionStatus.ready,
      );
    });

    test('in-place restart retires local controller when replaceBridge fails after stopping old bridge', () async {
      final connector = _RestartTestConnector();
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!;

      connector.onReplaceBridge = (hostId, replaceBridgeId) async {
        // Simulate server stopping the old bridge before failing to start
        // its replacement.
        oldBridge.state = MonkeyMuxAcpProviderState.stopped;
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'Replacement bridge failed to start',
        );
      };

      final failed = await manager.restartSession(oldKey);
      expect(failed, isA<AcpSessionLaunchFailed>());
      expect((failed as AcpSessionLaunchFailed).key, isNull);
      expect(connector.listBridgesCalls, 1);
      expect(oldBridge.connectCount, 1);
      expect(manager.state.byKeyValue(oldKey.value), isNull);
    });

    test('in-place restart keeps session tracked as detached when replaceBridge and liveness probe both fail', () async {
      final connector = _RestartTestConnector();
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!;

      connector
        ..onReplaceBridge = (hostId, replaceBridgeId) async {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.sshChannel,
            'SSH dropped during replacement',
          );
        }
        ..onListBridges = (hostId) async {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.sshChannel,
            'SSH still down during probe',
          );
        };

      final failed = await manager.restartSession(oldKey);
      expect(failed, isA<AcpSessionLaunchFailed>());
      expect((failed as AcpSessionLaunchFailed).key, oldKey);
      expect(oldBridge.connectCount, 1);

      final tracked = manager.state.byKeyValue(oldKey.value);
      expect(tracked, isNotNull);
      expect(tracked!.status, AcpConnectionStatus.detached);
      expect(tracked.detachReason, AcpDetachReason.connectionLost);
      expect(tracked.attached, isFalse);

      // Once SSH recovers, reconnecting reattaches to the still-live bridge.
      connector.onListBridges = null;
      final reconnected = await manager.reconnectSession(
        hostId: oldKey.hostId,
        providerId: oldKey.providerId,
        bridgeId: oldKey.bridgeId,
        acpSessionId: oldKey.acpSessionId,
        cwd: '/work',
      );
      expect(reconnected, isA<AcpSessionLaunchStarted>());
      expect(
        manager.state.byKeyValue(oldKey.value)?.status,
        AcpConnectionStatus.ready,
      );
      expect(oldBridge.connectCount, 2);
    });

    test('restartAfterSignIn in-place failure while old bridge remains live restores attachment and preserves auth failure', () async {
      final connector = _RestartTestConnector()
        ..authMethods = const [
          {'id': 'login', 'name': 'Sign in', 'type': 'terminal'},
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!
        ..failPromptsWithAuthRequired = true;

      await expectLater(
        manager.prompt(oldKey, const []),
        throwsA(isA<AcpRemoteException>()),
      );
      expect(
        manager.state.byKeyValue(oldKey.value)?.status,
        AcpConnectionStatus.authenticationRequired,
      );

      connector.onReplaceBridge = (hostId, replaceBridgeId) async {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          'Timed out stopping old bridge',
        );
      };

      final failed = await manager.restartAfterSignIn(
        oldKey,
        requireRestart: true,
      );
      expect(failed, isA<AcpSessionLaunchFailed>());
      expect((failed as AcpSessionLaunchFailed).key, oldKey);
      expect(oldBridge.connectCount, 2);

      final tracked = manager.state.byKeyValue(oldKey.value);
      expect(tracked, isNotNull);
      expect(tracked!.status, AcpConnectionStatus.authenticationRequired);
      expect(tracked.attached, isTrue);
      expect(tracked.error?.kind, AcpSessionErrorKind.authenticationRequired);

      // Retrying after the failure resolves moves to the new bridge.
      connector.onReplaceBridge = null;
      final retried = await manager.restartAfterSignIn(
        oldKey,
        requireRestart: true,
      );
      expect(retried, isA<AcpSessionLaunchStarted>());
      final nextKey = (retried as AcpSessionLaunchStarted).key;
      expect(nextKey.bridgeId, isNot(oldKey.bridgeId));
      expect(manager.state.byKeyValue(oldKey.value), isNull);
      expect(
        manager.state.byKeyValue(nextKey.value)?.status,
        AcpConnectionStatus.ready,
      );
    });

    test('restartAfterSignIn in-place failure retires controller when old bridge is gone and keeps detached when probe fails', () async {
      final connector = _RestartTestConnector();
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
      final oldBridge = connector.bridges[oldKey.bridgeId]!;

      // 1) Transient probe failure keeps controller tracked as detached.
      connector
        ..onReplaceBridge = (hostId, replaceBridgeId) async {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.sshChannel,
            'SSH dropped',
          );
        }
        ..onListBridges = (hostId) async {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.sshChannel,
            'Probe failed',
          );
        };

      final detachedFailure = await manager.restartAfterSignIn(oldKey);
      expect(detachedFailure, isA<AcpSessionLaunchFailed>());
      expect((detachedFailure as AcpSessionLaunchFailed).key, oldKey);
      expect(
        manager.state.byKeyValue(oldKey.value)?.status,
        AcpConnectionStatus.detached,
      );

      // 2) Confirmed stopped old bridge retires controller cleanly.
      connector
        ..onListBridges = null
        ..onReplaceBridge = (hostId, replaceBridgeId) async {
          oldBridge.state = MonkeyMuxAcpProviderState.stopped;
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
            'Failed to launch replacement',
          );
        };

      final retiredFailure = await manager.restartAfterSignIn(oldKey);
      expect(retiredFailure, isA<AcpSessionLaunchFailed>());
      expect((retiredFailure as AcpSessionLaunchFailed).key, isNull);
      expect(manager.state.byKeyValue(oldKey.value), isNull);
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

      final resolved = <int>[];
      final connector = MonkeyMuxAcpBridgeConnector(
        bridgeService: bridgeService,
        monkeyMux: monkeyMux,
        sessionResolver: (_) async => session,
        connectionSessionResolver: (id) async {
          resolved.add(id);
          return session;
        },
      );

      // 1) Success path creates and cleans up on the same project connection.
      final releaseOnSuccess = await connector
          .acquireLegacyRestartWorkspaceGuard(
            7,
            origin: acpWindowOrigin(session),
            cwd: '/srv/app',
          );
      expect(releaseOnSuccess, isNotNull);
      await releaseOnSuccess!(replacementStarted: true);
      expect(resolved, [42, 42]);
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

      // Switching while the guard is created must not leak the temporary
      // shell or issue a close against the newly attached workspace.
      when(
        () => monkeyMux.createTemporaryWindow(
          session,
          'work',
          workingDirectory: '/srv/app',
        ),
      ).thenAnswer((_) async {
        session.remoteMuxSessionName = 'other';
        return tempWindow;
      });
      final releaseSwitched = await connector
          .acquireLegacyRestartWorkspaceGuard(
            7,
            origin: acpWindowOrigin(session),
            cwd: '/srv/app',
          );
      await releaseSwitched!(replacementStarted: false);
      verify(() => monkeyMux.killWindow(session, 'work', 1, windowId: 'w-temp'))
          .called(1);
      verifyNever(
        () => monkeyMux.killWindow(session, 'other', 1, windowId: 'w-temp'),
      );
      session.remoteMuxSessionName = 'work';
      when(
        () => monkeyMux.createTemporaryWindow(
          session,
          'work',
          workingDirectory: '/srv/app',
        ),
      ).thenAnswer((_) async => tempWindow);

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
    });
  });

  group('TmuxService.restartAgentWindow', () {
    int idleEpochSeconds([int secondsAgo = 60]) =>
        DateTime.now().millisecondsSinceEpoch ~/ 1000 - secondsAgo;

    String tmuxWindowLine({
      required int index,
      required String name,
      required String id,
      required String currentCommand,
      String currentPath = '/srv/app',
      String flags = '*',
      String paneTitle = '',
      int? lastActivityEpochSeconds,
      String paneStartCommand = '',
      String agentTool = '',
      int? panePid,
      String agentSessionId = '',
      String agentSessionTitle = '',
      String agentSessionConfidence = '',
    }) {
      const sep = tmuxWindowFieldSeparator;
      final activity = lastActivityEpochSeconds ?? idleEpochSeconds();
      return '$index$sep$name${sep}1$sep$currentCommand$sep$currentPath'
          '$sep$flags$sep$paneTitle$sep$activity$sep$paneStartCommand'
          '$sep$agentTool$sep$id$sep${panePid ?? ''}$sep$agentSessionId'
          '$sep$agentSessionTitle$sep$agentSessionConfidence\n';
    }

    test('respawns a fresh login shell and sends the agent resume script', () async {
      final idleEpoch = idleEpochSeconds();
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 2, id: '@2', name: 'claude', currentCommand: 'claude', lastActivityEpochSeconds: idleEpoch, agentTool: 'claude', agentSessionId: '11111111-1111-4111-8111-111111111111')}__flutty_tmux_exec_done__:0\n',
          );
        }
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
        window: TmuxWindow(
          id: '@2',
          index: 2,
          name: 'claude',
          isActive: true,
          currentCommand: 'claude',
          currentPath: '/srv/app',
          agentTool: AgentLaunchTool.claudeCode,
          activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
          lastActivityEpochSeconds: idleEpoch,
        ),
        startInYoloMode: false,
      );

      expect(executedCommands, hasLength(4));
      expect(executedCommands[0], contains('command -v'));
      expect(executedCommands[1], contains("display-message -p -t '@2'"));
      expect(
        executedCommands[2],
        contains("respawn-pane -k -t '@2' -c '/srv/app' /bin/sh -c "),
      );
      expect(executedCommands[2], contains(r'exec "$s" -l'));
      expect(executedCommands[2], isNot(contains('claude')));
      expect(executedCommands[3], contains("send-keys -t '@2'"));
      expect(executedCommands[3], contains('claude --resume'));
      expect(
        executedCommands[3],
        contains('11111111-1111-4111-8111-111111111111'),
      );
      expect(executedCommands[3], contains('|| claude'));
      expect(executedCommands[3], contains('Enter'));
    });

    test('refreshes executable detection before respawn-pane for probeable tools', () async {
      final idleEpoch = idleEpochSeconds();
      final executedCommands = <String>[];
      var detectedBinaries = '/usr/local/bin/opencode\n';
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('command -v')) {
          return _execOutput(
            '$detectedBinaries\n__flutty_tmux_exec_done__:0\n',
          );
        }
        if (cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 3, id: '@3', name: 'opencode', currentCommand: 'opencode', lastActivityEpochSeconds: idleEpoch, agentTool: 'opencode', agentSessionId: 'ses_abc123')}__flutty_tmux_exec_done__:0\n',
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
        window: TmuxWindow(
          id: '@3',
          index: 3,
          name: 'opencode',
          isActive: true,
          currentCommand: 'opencode',
          currentPath: '/srv/app',
          agentTool: AgentLaunchTool.openCode,
          activeAgentSessionId: 'ses_abc123',
          lastActivityEpochSeconds: idleEpoch,
        ),
        startInYoloMode: false,
      );

      expect(executedCommands, hasLength(4));
      // Fresh executable detection and live revalidation run BEFORE respawn-pane.
      expect(executedCommands[0], contains('command -v'));
      expect(executedCommands[1], contains("display-message -p -t '@3'"));
      expect(
        executedCommands[2],
        contains("respawn-pane -k -t '@3' -c '/srv/app'"),
      );
      expect(executedCommands[3], contains("send-keys -t '@3'"));
      expect(executedCommands[3], contains('opencode2'));
      expect(executedCommands[3], contains('ses_abc123'));
    });

    test('refuses to respawn a shell pane retaining fixed agent window name and metadata', () async {
      final idleEpoch = idleEpochSeconds();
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
          window: TmuxWindow(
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
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);
    });

    test('preserves explicit Hermes profile across respawn via verified live process metadata', () async {
      const sep = tmuxWindowFieldSeparator;
      final idleEpoch = idleEpochSeconds();
      final executedCommands = <String>[];
      var liveProbeResponse =
          'hermes${sep}20250305_091523_a1b2${sep}7001${sep}605${sep}medium$sep'
          '${sep}hermes/work\n';
      var liveWindowLine = tmuxWindowLine(
        index: 5,
        id: '@5',
        name: 'Hermes · work',
        currentCommand: 'hermes',
        lastActivityEpochSeconds: idleEpoch,
        paneStartCommand: 'hermes --profile work --resume 20250305_091523_a1b2',
      );
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('ps -eo pid=,ppid=,comm=,args=')) {
          return _execOutput(
            '${liveProbeResponse}__flutty_tmux_exec_done__:0\n',
          );
        }
        if (cmd.contains('display-message')) {
          return _execOutput('${liveWindowLine}__flutty_tmux_exec_done__:0\n');
        }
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
        window: TmuxWindow(
          id: '@5',
          index: 5,
          name: 'Hermes · work',
          isActive: true,
          currentCommand: 'hermes',
          currentPath: '/srv/app',
          paneStartCommand:
              'hermes --profile work --resume 20250305_091523_a1b2',
          lastActivityEpochSeconds: idleEpoch,
        ),
        startInYoloMode: true,
      );

      expect(executedCommands, hasLength(5));
      expect(executedCommands[0], contains('command -v'));
      expect(executedCommands[1], contains("display-message -p -t '@5'"));
      expect(
        executedCommands[2],
        contains("respawn-pane -k -t '@5' -c '/srv/app' /bin/sh -c "),
      );
      expect(executedCommands[3], contains("@flutty_agent_tool 'hermes'"));
      expect(
        executedCommands[3],
        isNot(contains('@flutty_agent_launch_profile')),
      );
      expect(
        executedCommands[4],
        contains(
          r"hermes --profile '\''work'\'' --yolo --resume '\''20250305_091523_a1b2'\'' || hermes --profile '\''work'\'' --yolo",
        ),
      );

      // Subsequent snapshot reports tmux's login-shell bootstrap in
      // pane_start_command; live process metadata recovers both the PID and
      // the live profile without storing a long-lived tmux window option.
      liveWindowLine =
          '5${sep}Hermes · work${sep}1${sep}hermes$sep/srv/app$sep*$sep$sep'
          '$idleEpoch$sep'
          r'/bin/sh -c "s=\"\${SHELL:-/bin/sh}\"; [ -x \"\$s\" ] || s=/bin/sh; exec \"\$s\" -l"'
          '${sep}hermes$sep@5${sep}605$sep$sep$sep\n';
      final postRespawnRaw = TmuxWindow.fromTmuxFormat(liveWindowLine.trim());
      expect(isTerminalWindowResumableForRestart(postRespawnRaw), isFalse);

      final postRespawnLive = tmux
          .applyAgentSessionMetadataForTesting(
            [postRespawnRaw],
            liveProbeResponse,
            refreshedPanePids: const {605},
          )
          .single;
      expect(postRespawnLive.activeAgentProcessPid, 7001);
      expect(
        postRespawnLive.activeAgentLaunchProfile,
        const TmuxAgentLaunchProfile(
          tool: AgentLaunchTool.hermes,
          profile: 'work',
        ),
      );
      expect(isTerminalWindowResumableForRestart(postRespawnLive), isTrue);

      executedCommands.clear();
      await tmux.restartAgentWindow(
        session,
        'work',
        window: postRespawnLive,
        startInYoloMode: true,
      );
      expect(executedCommands, hasLength(6));
      expect(executedCommands[0], contains('command -v'));
      expect(executedCommands[1], contains('ps -eo pid=,ppid=,comm=,args='));
      expect(executedCommands[2], contains("display-message -p -t '@5'"));
      expect(
        executedCommands[3],
        contains("respawn-pane -k -t '@5' -c '/srv/app' /bin/sh -c "),
      );
      expect(
        executedCommands[4],
        contains('set-option -q -u -w -t \'@5\' @flutty_agent_session_id'),
      );
      expect(
        executedCommands[5],
        contains(
          r"hermes --profile '\''work'\'' --yolo --resume '\''20250305_091523_a1b2'\'' || hermes --profile '\''work'\'' --yolo",
        ),
      );

      // If the user exited Hermes (`work`) and launched Hermes with profile
      // `personal` in the resulting shell before the client snapshot refreshed,
      // pre-respawn live verification refuses to kill the new process.
      for (final driftedProbe in [
        'hermes${sep}20250305_091523_other${sep}7055${sep}605${sep}medium$sep${sep}hermes/personal\n',
        'hermes${sep}20250305_091523_a1b2${sep}7055${sep}605${sep}medium$sep${sep}hermes/personal\n',
        'hermes${sep}20250305_091523_a1b2${sep}7055${sep}605${sep}medium$sep$sep\n',
        '',
      ]) {
        liveProbeResponse = driftedProbe;
        executedCommands.clear();
        await expectLater(
          tmux.restartAgentWindow(
            session,
            'work',
            window: postRespawnLive,
            startInYoloMode: true,
          ),
          throwsStateError,
        );
        expect(executedCommands, hasLength(2));
        expect(executedCommands[0], contains('command -v'));
        expect(executedCommands[1], contains('ps -eo pid=,ppid=,comm=,args='));
      }
    });

    test('withholds implicit Hermes profile and preserves explicit default Hermes profile', () async {
      final idleEpoch = idleEpochSeconds();
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 8, id: '@8', name: 'Hermes', currentCommand: 'hermes', lastActivityEpochSeconds: idleEpoch, paneStartCommand: 'hermes --profile default --resume 20250305_091523_def0')}__flutty_tmux_exec_done__:0\n',
          );
        }
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 96,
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

      // Omitting --profile on Hermes follows mutable active_profile and must
      // be refused without touching tmux.
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: TmuxWindow(
            id: '@8',
            index: 8,
            name: 'Hermes',
            isActive: true,
            currentCommand: 'hermes',
            currentPath: '/srv/app',
            paneStartCommand: 'hermes --resume 20250305_091523_def0',
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);

      // Explicit `--profile default` pins Hermes to the default profile even
      // if active_profile later changes.
      await tmux.restartAgentWindow(
        session,
        'work',
        window: TmuxWindow(
          id: '@8',
          index: 8,
          name: 'Hermes',
          isActive: true,
          currentCommand: 'hermes',
          currentPath: '/srv/app',
          paneStartCommand:
              'hermes --profile default --resume 20250305_091523_def0',
          lastActivityEpochSeconds: idleEpoch,
        ),
        startInYoloMode: false,
      );
      expect(
        executedCommands.last,
        contains(
          r"hermes --profile '\''default'\'' --resume '\''20250305_091523_def0'\'' || hermes --profile '\''default'\''",
        ),
      );
    });

    test('aborts restart without respawning or writing options when a turn starts during a delayed probe', () async {
      final idleEpoch = idleEpochSeconds(90);
      var liveActivityEpoch = idleEpoch;
      var liveFlags = '*';
      var liveCommand = 'opencode';
      final probeStarted = Completer<void>();
      final probeGate = Completer<void>();
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('command -v')) {
          if (!probeStarted.isCompleted) probeStarted.complete();
          await probeGate.future;
          return _execOutput(
            '/usr/local/bin/opencode2\n__flutty_tmux_exec_done__:0\n',
          );
        }
        if (cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 3, id: '@3', name: 'opencode', currentCommand: liveCommand, flags: liveFlags, lastActivityEpochSeconds: liveActivityEpoch, panePid: 403, agentTool: 'opencode', agentSessionId: 'ses_abc123')}__flutty_tmux_exec_done__:0\n',
          );
        }
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 97,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() async {
        if (!probeGate.isCompleted) probeGate.complete();
        await tmux.clearCache(session.connectionId);
      });

      final targetWindow = TmuxWindow(
        id: '@3',
        index: 3,
        panePid: 403,
        name: 'opencode',
        isActive: true,
        currentCommand: 'opencode',
        currentPath: '/srv/app',
        agentTool: AgentLaunchTool.openCode,
        activeAgentSessionId: 'ses_abc123',
        lastActivityEpochSeconds: idleEpoch,
      );

      // 1) A new turn starts while the executable probe is in flight.
      final restartFuture = tmux.restartAgentWindow(
        session,
        'work',
        window: targetWindow,
        startInYoloMode: false,
      );
      await probeStarted.future;
      liveActivityEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      probeGate.complete();

      await expectLater(restartFuture, throwsStateError);
      expect(executedCommands, hasLength(2));
      expect(executedCommands[0], contains('command -v'));
      expect(executedCommands[1], contains("display-message -p -t '@3'"));
      expect(
        executedCommands.any(
          (cmd) =>
              cmd.contains('respawn-pane') ||
              cmd.contains('set-option') ||
              cmd.contains('send-keys'),
        ),
        isFalse,
      );

      // 2) Activity advancing even while still >15s behind local clock
      // (remote clock behind local clock) also aborts before respawn-pane.
      executedCommands.clear();
      liveActivityEpoch = idleEpoch + 20;
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: targetWindow,
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any(
          (cmd) => cmd.contains('respawn-pane') || cmd.contains('set-option'),
        ),
        isFalse,
      );

      // 3) Window alert (`#`) or exiting to a shell (`zsh`) also aborts.
      liveActivityEpoch = idleEpoch;
      liveFlags = '*#';
      executedCommands.clear();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: targetWindow,
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains('respawn-pane')),
        isFalse,
      );

      liveFlags = '*';
      liveCommand = 'zsh';
      executedCommands.clear();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: targetWindow,
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains('respawn-pane')),
        isFalse,
      );

      // 4) Non-idle caller snapshot fails immediately without running SSH commands.
      executedCommands.clear();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: targetWindow.copyWith(
            lastActivityEpochSeconds:
                DateTime.now().millisecondsSinceEpoch ~/ 1000,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);
    });

    test('preserves already-captured window-switch redraw suppression on restart while rejecting post-switch activity', () async {
      final baselineIdleEpoch = idleEpochSeconds(120);
      final redrawEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var currentLiveEpoch = baselineIdleEpoch;
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('list-windows') || cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 2, id: '@2', name: 'claude', currentCommand: 'claude', lastActivityEpochSeconds: currentLiveEpoch, panePid: 502, agentTool: 'claude', agentSessionId: '11111111-1111-4111-8111-111111111111')}__flutty_tmux_exec_done__:0\n',
          );
        }
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 98,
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

      // Populate initial idle snapshot, switch to `@2` (which causes a
      // synthetic redraw at `redrawEpoch`), and observe it via `listWindows`.
      await tmux.listWindows(session, 'work');
      await tmux.selectWindow(session, 'work', 2, windowId: '@2');
      currentLiveEpoch = redrawEpoch;
      final postSwitchWindows = await tmux.listWindows(session, 'work');
      final postSwitchWindow = postSwitchWindows.single;
      expect(postSwitchWindow.lastActivityEpochSeconds, baselineIdleEpoch);

      // Restarting immediately after switching succeeds because `redrawEpoch`
      // was already captured as the synthetic redraw.
      executedCommands.clear();
      await tmux.restartAgentWindow(
        session,
        'work',
        window: postSwitchWindow,
        startInYoloMode: false,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains("respawn-pane -k -t '@2'")),
        isTrue,
      );

      // If new real activity arrives after the switch redraw (`redrawEpoch + 1`),
      // pre-respawn revalidation refuses to kill the pane.
      currentLiveEpoch = redrawEpoch + 1;
      executedCommands.clear();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: postSwitchWindow,
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains('respawn-pane')),
        isFalse,
      );
    });

    test('revalidates live process PID and idleness for generic runtime panes before respawning', () async {
      const sep = tmuxWindowFieldSeparator;
      final idleEpoch = idleEpochSeconds();
      final probeStarted = Completer<void>();
      final probeGate = Completer<void>();
      var liveProbeResponse =
          'copilot${sep}sess-live${sep}8100${sep}610${sep}high$sep$sep\n';
      var liveActivityEpoch = idleEpoch;
      final executedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('ps -eo pid=,ppid=,comm=,args=')) {
          if (!probeStarted.isCompleted) probeStarted.complete();
          await probeGate.future;
          return _execOutput(
            '${liveProbeResponse}__flutty_tmux_exec_done__:0\n',
          );
        }
        if (cmd.contains('display-message')) {
          return _execOutput(
            '${tmuxWindowLine(index: 4, id: '@4', name: 'copilot', currentCommand: 'node', lastActivityEpochSeconds: liveActivityEpoch, panePid: 610, agentTool: 'copilot')}__flutty_tmux_exec_done__:0\n',
          );
        }
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 99,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'alice',
        ),
      );
      const tmux = TmuxService();
      addTearDown(() async {
        if (!probeGate.isCompleted) probeGate.complete();
        await tmux.clearCache(session.connectionId);
      });

      final nodeWindow = TmuxWindow(
        id: '@4',
        index: 4,
        panePid: 610,
        name: 'copilot',
        isActive: true,
        currentCommand: 'node',
        currentPath: '/srv/app',
        agentTool: AgentLaunchTool.copilotCli,
        activeAgentSessionId: 'sess-live',
        activeAgentProcessPid: 8100,
        lastActivityEpochSeconds: idleEpoch,
      );

      // A turn starts while the live-process probe is awaited.
      final blockedFuture = tmux.restartAgentWindow(
        session,
        'work',
        window: nodeWindow,
        startInYoloMode: false,
      );
      await probeStarted.future;
      liveActivityEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      probeGate.complete();

      await expectLater(blockedFuture, throwsStateError);
      expect(
        executedCommands.any((cmd) => cmd.contains('respawn-pane')),
        isFalse,
      );

      // If the PID stays idle and unchanged, restart succeeds.
      liveActivityEpoch = idleEpoch;
      executedCommands.clear();
      await tmux.restartAgentWindow(
        session,
        'work',
        window: nodeWindow,
        startInYoloMode: false,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains("respawn-pane -k -t '@4'")),
        isTrue,
      );

      // If the foreground process PID changed, restart aborts before respawn.
      liveProbeResponse =
          'copilot${sep}sess-live${sep}8200${sep}610${sep}high$sep$sep\n';
      executedCommands.clear();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: nodeWindow,
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any((cmd) => cmd.contains('respawn-pane')),
        isFalse,
      );
    });

    test('buildAgentActiveSessionMetadataCommand extracts verified live profiles for Hermes and OpenClaw', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'flutty_live_profile_probe_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final fakeBin = await Directory('${tempDir.path}/bin').create();

      // Use synthetic IDs above Linux's PID range. The probe prefers
      // /proc/<pid>/cmdline and environ to ps, so a matching real runner
      // process would override this fixture even with a fake ps on PATH.
      final psLines = [
        '5000100 1 zsh /bin/zsh -l',
        '5000101 5000100 python3 /home/demo/.hermes/venv/bin/python3 /home/demo/.local/bin/hermes --profile work --resume 20250305_091523_work',
        '5000102 5000101 node /home/demo/hermes/tui/dist/index.js --resume wrong-child',
        '5000200 1 zsh /bin/zsh -l',
        '5000201 5000200 python3.12 /opt/homebrew/bin/python3.12 -m hermes_cli.main -p default -r 20250305_091523_def0',
        '5000300 1 zsh /bin/zsh -l',
        '5000301 5000300 python3 /home/demo/.local/bin/hermes --resume 20250305_091523_implicit',
        '5000400 1 zsh /bin/zsh -l',
        '5000401 5000400 node /opt/homebrew/bin/openclaw --profile ops tui --session main-ops',
        '5000500 1 zsh /bin/zsh -l',
        '5000501 5000500 node /opt/homebrew/bin/openclaw tui --session main-default',
        '5000600 1 zsh /bin/zsh -l',
        '5000601 5000600 node /opt/homebrew/bin/openclaw --dev tui --session main-dev',
        '5000700 1 zsh /bin/zsh -l',
        '5000701 5000700 grep grep hermes --profile work --resume fake-grep',
      ].join('\n');

      final fakePs = File('${fakeBin.path}/ps');
      await fakePs.writeAsString(
        '#!/bin/sh\n'
        'if [ "\$1" = "-eo" ]; then\n'
        "cat <<'EOF'\n"
        '$psLines\n'
        'EOF\n'
        'fi\n',
      );
      await Process.run('chmod', ['+x', fakePs.path]);

      final fakeLsof = File('${fakeBin.path}/lsof');
      await fakeLsof.writeAsString('#!/bin/sh\nexit 0\n');
      await Process.run('chmod', ['+x', fakeLsof.path]);

      const panePids = {
        5000100,
        5000200,
        5000300,
        5000400,
        5000500,
        5000600,
        5000700,
      };
      final command = buildAgentActiveSessionMetadataCommand(panePids);
      final result = await Process.run(
        '/bin/sh',
        ['-c', command],
        environment: {
          'HOME': tempDir.path,
          'PATH': '${fakeBin.path}:/usr/bin:/bin',
          ...hostScriptShell,
        },
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');

      final metadata = parseAgentActiveSessionMetadataOutput(
        result.stdout as String,
        panePids,
      );

      expect(metadata[5000100]?.tool, AgentLaunchTool.hermes);
      expect(metadata[5000100]?.processPid, 5000101);
      expect(metadata[5000100]?.sessionId, '20250305_091523_work');
      expect(
        metadata[5000100]?.launchProfile,
        const TmuxAgentLaunchProfile(
          tool: AgentLaunchTool.hermes,
          profile: 'work',
        ),
      );

      expect(metadata[5000200]?.tool, AgentLaunchTool.hermes);
      expect(metadata[5000200]?.processPid, 5000201);
      expect(metadata[5000200]?.sessionId, '20250305_091523_def0');
      expect(
        metadata[5000200]?.launchProfile,
        const TmuxAgentLaunchProfile(
          tool: AgentLaunchTool.hermes,
          profile: 'default',
        ),
      );

      // Implicit Hermes profile (no --profile/-p) must yield null profile.
      expect(metadata[5000300]?.tool, AgentLaunchTool.hermes);
      expect(metadata[5000300]?.processPid, 5000301);
      expect(metadata[5000300]?.sessionId, '20250305_091523_implicit');
      expect(metadata[5000300]?.launchProfile, isNull);

      expect(metadata[5000400]?.tool, AgentLaunchTool.openclaw);
      expect(metadata[5000400]?.processPid, 5000401);
      expect(metadata[5000400]?.sessionId, 'main-ops');
      expect(
        metadata[5000400]?.launchProfile,
        const TmuxAgentLaunchProfile(
          tool: AgentLaunchTool.openclaw,
          profile: 'ops',
        ),
      );

      expect(metadata[5000500]?.tool, AgentLaunchTool.openclaw);
      expect(metadata[5000500]?.processPid, 5000501);
      expect(metadata[5000500]?.sessionId, 'main-default');
      expect(
        metadata[5000500]?.launchProfile,
        const TmuxAgentLaunchProfile(tool: AgentLaunchTool.openclaw),
      );

      // OpenClaw --dev must yield null profile.
      expect(metadata[5000600]?.tool, AgentLaunchTool.openclaw);
      expect(metadata[5000600]?.processPid, 5000601);
      expect(metadata[5000600]?.sessionId, 'main-dev');
      expect(metadata[5000600]?.launchProfile, isNull);

      // `grep hermes --resume ...` must not match Hermes.
      expect(metadata[5000700], isNull);
    }, skip: Platform.isWindows);

    test('buildAgentActiveSessionMetadataCommand detects live env overrides for Hermes and OpenClaw', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'flutty_live_profile_env_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final fakeBin = await Directory('${tempDir.path}/bin').create();

      final pythonPath = (await Process.run('/bin/sh', [
        '-c',
        'command -v python3',
      ])).stdout.toString().trim();
      final nodePath = (await Process.run('/bin/sh', [
        '-c',
        'command -v node',
      ])).stdout.toString().trim();

      // Create real stub scripts named `hermes` and `openclaw` launched via
      // python3/node so Linux (`/proc/$pid/cmdline` + `/proc/$pid/environ`)
      // and macOS (`ps ww` + `ps eww`) observe authentic argv and environments.
      final stubHermes = File('${tempDir.path}/hermes');
      await stubHermes.writeAsString('import time\ntime.sleep(30)\n');
      final stubOpenclaw = File('${tempDir.path}/openclaw');
      await stubOpenclaw.writeAsString('setTimeout(() => {}, 30000);\n');

      final baseEnv = Map<String, String>.of(Platform.environment)
        ..remove('HERMES_HOME')
        ..remove('OPENCLAW_PROFILE')
        ..remove('OPENCLAW_STATE_DIR');

      final parentShell = await Process.start('/bin/sh', [
        '-c',
        'sleep 30',
      ], environment: baseEnv);
      final startedProcesses = <Process>[parentShell];
      addTearDown(() {
        for (final process in startedProcesses) {
          process.kill();
        }
      });

      final fakeLsof = File('${fakeBin.path}/lsof');
      await fakeLsof.writeAsString('#!/bin/sh\nexit 0\n');
      await Process.run('chmod', ['+x', fakeLsof.path]);

      final fakePs = File('${fakeBin.path}/ps');
      final parentPid = parentShell.pid;

      Future<
        ({
          AgentLaunchTool tool,
          String sessionId,
          int? processPid,
          String? title,
          AgentSessionConfidence confidence,
          TmuxAgentLaunchProfile? launchProfile,
        })?
      >
      probeChild(int childPid, String comm, String args) async {
        await fakePs.writeAsString(
          '#!/bin/sh\n'
          'if [ "\$1" = "-eo" ]; then\n'
          "cat <<'EOF'\n"
          '$parentPid 1 zsh /bin/zsh -l\n'
          '$childPid $parentPid $comm $args\n'
          'EOF\n'
          'exit 0\n'
          'fi\n'
          'PATH=/usr/bin:/bin exec ps "\$@"\n',
        );
        await Process.run('chmod', ['+x', fakePs.path]);
        final result = await Process.run(
          '/bin/sh',
          [
            '-c',
            buildAgentActiveSessionMetadataCommand({parentPid}),
          ],
          environment: {
            'HOME': tempDir.path,
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            ...hostScriptShell,
          },
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return parseAgentActiveSessionMetadataOutput(result.stdout as String, {
          parentPid,
        })[parentPid];
      }

      if (pythonPath.isNotEmpty) {
        final cleanHermes = await Process.start(pythonPath, [
          stubHermes.path,
          '--profile',
          'work',
          '--resume',
          'sess-h-clean',
        ], environment: baseEnv);
        final overrideHermes = await Process.start(
          pythonPath,
          [stubHermes.path, '--profile', 'work', '--resume', 'sess-h-env'],
          environment: {...baseEnv, 'HERMES_HOME': '/tmp/custom-hermes-root'},
        );
        startedProcesses.addAll([cleanHermes, overrideHermes]);

        final cleanHermesMeta = await probeChild(
          cleanHermes.pid,
          'python3',
          '$pythonPath ${stubHermes.path} --profile work --resume sess-h-clean',
        );
        expect(cleanHermesMeta?.tool, AgentLaunchTool.hermes);
        expect(
          cleanHermesMeta?.launchProfile,
          const TmuxAgentLaunchProfile(
            tool: AgentLaunchTool.hermes,
            profile: 'work',
          ),
        );

        final overrideHermesMeta = await probeChild(
          overrideHermes.pid,
          'python3',
          '$pythonPath ${stubHermes.path} --profile work --resume sess-h-env',
        );
        expect(overrideHermesMeta?.tool, AgentLaunchTool.hermes);
        expect(overrideHermesMeta?.launchProfile, isNull);
      }

      if (nodePath.isNotEmpty) {
        final cleanOpenclaw = await Process.start(nodePath, [
          stubOpenclaw.path,
          'tui',
          '--session',
          'sess-o-clean',
        ], environment: baseEnv);
        final overrideOpenclaw = await Process.start(
          nodePath,
          [stubOpenclaw.path, 'tui', '--session', 'sess-o-env'],
          environment: {...baseEnv, 'OPENCLAW_PROFILE': 'ops-from-env'},
        );
        final overrideOpenclawState = await Process.start(
          nodePath,
          [
            stubOpenclaw.path,
            '--profile',
            'ops',
            'tui',
            '--session',
            'sess-o-state',
          ],
          environment: {
            ...baseEnv,
            'OPENCLAW_STATE_DIR': '/tmp/custom-oc-state',
          },
        );
        startedProcesses.addAll([
          cleanOpenclaw,
          overrideOpenclaw,
          overrideOpenclawState,
        ]);

        final cleanOpenclawMeta = await probeChild(
          cleanOpenclaw.pid,
          'node',
          '$nodePath ${stubOpenclaw.path} tui --session sess-o-clean',
        );
        expect(cleanOpenclawMeta?.tool, AgentLaunchTool.openclaw);
        expect(
          cleanOpenclawMeta?.launchProfile,
          const TmuxAgentLaunchProfile(tool: AgentLaunchTool.openclaw),
        );

        final overrideOpenclawMeta = await probeChild(
          overrideOpenclaw.pid,
          'node',
          '$nodePath ${stubOpenclaw.path} tui --session sess-o-env',
        );
        expect(overrideOpenclawMeta?.tool, AgentLaunchTool.openclaw);
        expect(overrideOpenclawMeta?.launchProfile, isNull);

        final overrideOpenclawStateMeta = await probeChild(
          overrideOpenclawState.pid,
          'node',
          '$nodePath ${stubOpenclaw.path} --profile ops tui --session sess-o-state',
        );
        expect(overrideOpenclawStateMeta?.tool, AgentLaunchTool.openclaw);
        expect(overrideOpenclawStateMeta?.launchProfile, isNull);
      }
    }, skip: Platform.isWindows);

    test('empty live metadata probe clears activeAgentProcessPid through watch snapshot merge', () async {
      for (final title in <String?>[null, 'Existing Session Title']) {
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        const sep = tmuxWindowFieldSeparator;
        final paneLine =
            '0${sep}claude${sep}1${sep}node$sep/srv/app$sep*$sep$sep'
            '1700000000$sep${sep}claude$sep@9${sep}420${sep}sess-node-1'
            '$sep${title ?? ''}${sep}high$sep';
        // The probes run on short timers. Each answer waits until the test is
        // ready for it, so a slow run cannot mix them up.
        var probeCall = 0;
        final windowsListed = Completer<void>();
        final agentExited = Completer<void>();

        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          final cmd = invocation.positionalArguments.first as String;
          if (cmd.contains('attach-session')) {
            // Leave control channel failing fast so metadata polling runs on
            // the cached window snapshot and emits directly to the watcher.
            return _execOutput('');
          }
          if (cmd.contains('list-windows')) {
            return _execOutput('$paneLine\n__flutty_tmux_exec_done__:0\n');
          }
          if (cmd.contains('ps ')) {
            probeCall++;
            if (probeCall == 1) {
              await windowsListed.future;
              return _execOutput(
                'claude${sep}sess-node-1${sep}9123${sep}420${sep}high$sep'
                '${title ?? ''}\n__flutty_tmux_exec_done__:0\n',
              );
            }
            await agentExited.future;
            return _execOutput('__flutty_tmux_exec_done__:0\n');
          }
          return _execOutput('__flutty_tmux_exec_done__:0\n');
        });

        final connectionId = title == null ? 97 : 98;
        final session = SshSession(
          connectionId: connectionId,
          hostId: 7,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'dev.example.com',
            port: 22,
            username: 'alice',
          ),
        );
        const tmux = TmuxService(
          agentSessionMetadataRefreshDebounce: Duration(milliseconds: 5),
          agentSessionMetadataPeriodicRefreshInterval: Duration(
            milliseconds: 30,
          ),
        );
        addTearDown(() => tmux.clearCache(connectionId));

        final emittedSnapshots = <TmuxWindowSnapshotEvent>[];
        var mergedWindows = const <TmuxWindow>[];
        final sub = tmux.watchWindowChanges(session, 'work').listen((event) {
          if (event is TmuxWindowSnapshotEvent) {
            emittedSnapshots.add(event);
          }
          if (mergedWindows.isNotEmpty) {
            mergedWindows = applyTmuxWindowChangeEvent(mergedWindows, event);
          }
        });
        addTearDown(sub.cancel);

        Future<void> waitForPid(int? pid) async {
          final waited = Stopwatch()..start();
          while (mergedWindows.single.activeAgentProcessPid != pid &&
              waited.elapsed < const Duration(seconds: 10)) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          expect(mergedWindows.single.activeAgentProcessPid, pid);
        }

        mergedWindows = await tmux.listWindows(session, 'work');
        windowsListed.complete();
        await waitForPid(9123);
        expect(
          confirmedLiveTerminalAgentTool(mergedWindows.single),
          AgentLaunchTool.claudeCode,
        );

        // Second probe returns empty: the agent exited while `node` stayed in
        // the foreground. The emitted snapshot carries authoritative metadata
        // invalidation so `applyTmuxWindowChangeEvent` keeps the PID cleared.
        agentExited.complete();
        await waitForPid(null);

        expect(
          emittedSnapshots.any((event) => event.authoritativeAgentMetadata),
          isTrue,
        );
        expect(mergedWindows.single.activeAgentSessionId, 'sess-node-1');
        expect(mergedWindows.single.agentSessionTitle, title);
        expect(confirmedLiveTerminalAgentTool(mergedWindows.single), isNull);
        expect(
          evaluateTerminalWindowOutdatedRestart(
            window: mergedWindows.single,
            installedVersion: '2.1.60',
            fallbackRunningVersion: '2.1.50',
          ),
          isNull,
        );
      }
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

      final idleEpoch = idleEpochSeconds();
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: TmuxWindow(
            id: '@6',
            index: 6,
            name: 'hermes',
            isActive: true,
            currentCommand: 'hermes',
            currentPath: '/srv/app',
            paneStartCommand: '/bin/zsh',
            agentTool: AgentLaunchTool.hermes,
            activeAgentSessionId: '20250305_091523_a1b2',
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: TmuxWindow(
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
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);
    });

    test('refuses to respawn plain-tmux windows with low-confidence session matches', () async {
      final executedCommands = <String>[];
      const sep = tmuxWindowFieldSeparator;
      final client = MockSshClient();
      when(() => client.isClosed).thenReturn(false);
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final cmd = invocation.positionalArguments.first as String;
        executedCommands.add(cmd);
        if (cmd.contains('flutty_codex_recent_session_match')) {
          return _execOutput(
            'codex${sep}22222222-2222-4222-8222-222222222222${sep}8101${sep}612${sep}low${sep}Guessed thread\n'
            '__flutty_tmux_exec_done__:0\n',
          );
        }
        return _execOutput('__flutty_tmux_exec_done__:0\n');
      });
      final session = SshSession(
        connectionId: 96,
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

      final idleEpoch = idleEpochSeconds();
      // 1) Reject low-confidence snapshots immediately before running any SSH
      // commands.
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: TmuxWindow(
            id: '@9',
            index: 9,
            panePid: 612,
            name: 'codex',
            isActive: true,
            currentCommand: 'codex',
            currentPath: '/srv/app',
            agentTool: AgentLaunchTool.codex,
            activeAgentSessionId: '22222222-2222-4222-8222-222222222222',
            activeAgentSessionConfidence: AgentSessionConfidence.low,
            activeAgentProcessPid: 8101,
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(executedCommands, isEmpty);

      // 2) Reject when the live metadata probe downgrades to low confidence
      // even if tool, PID, and session ID still match.
      await expectLater(
        tmux.restartAgentWindow(
          session,
          'work',
          window: TmuxWindow(
            id: '@9',
            index: 9,
            panePid: 612,
            name: 'codex',
            isActive: true,
            currentCommand: 'codex',
            currentPath: '/srv/app',
            agentTool: AgentLaunchTool.codex,
            activeAgentSessionId: '22222222-2222-4222-8222-222222222222',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            activeAgentProcessPid: 8101,
            lastActivityEpochSeconds: idleEpoch,
          ),
          startInYoloMode: false,
        ),
        throwsStateError,
      );
      expect(
        executedCommands.any(
          (cmd) => cmd.contains('flutty_codex_recent_session_match'),
        ),
        isTrue,
      );
      expect(
        executedCommands.any(
          (cmd) =>
              cmd.contains('display-message') || cmd.contains('respawn-pane'),
        ),
        isFalse,
      );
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

  group('AcpSessionManager.handOffSession', () {
    test(
      'hands an Antigravity conversation to Codex with the first skill prompt',
      () async {
        final connector = _RestartTestConnector()
          ..sessionIdsToCreate.addAll(['agy-chat', 'codex-chat']);
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _MemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.antigravity,
          cwd: '/work',
        );
        final oldKey = (started as AcpSessionLaunchStarted).key;
        await manager.prompt(oldKey, const [
          AcpTextContent('Investigate the parser'),
        ]);
        final source = manager.state.byKeyValue(oldKey.value)!;
        final context = buildAcpHandoffContext(
          timeline: source.timeline,
          sourceAgentLabel: source.providerLabel,
        )!;
        final result = await manager.handOffSession(
          oldKey,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: source.cwd,
          pendingHandoffContext: context,
        );
        final next = (result as AcpSessionLaunchStarted).key;
        expect(connector.replacedBridges, [oldKey.bridgeId]);
        expect(
          manager.state.byKeyValue(next.value)!.pendingHandoffContext,
          context,
        );

        const task = AcpTextContent('/doit implement the fix');
        await manager.prompt(next, const [task]);
        final codex = connector.bridges[next.bridgeId]!;
        expect(codex.lastPrompt, [
          AcpTextContent(context.note).toJson(),
          task.toJson(),
        ]);
        final delivered = manager.state.byKeyValue(next.value)!;
        expect(delivered.pendingHandoffContext, isNull);
        final carried = buildAcpHandoffContext(
          timeline: delivered.timeline,
          sourceAgentLabel: delivered.providerLabel,
        )!;
        expect(carried.note, contains('Investigate the parser'));
        expect(carried.note, contains(task.text));

        const followUp = AcpTextContent('Run the tests');
        await manager.prompt(next, const [followUp]);
        expect(codex.lastPrompt, [followUp.toJson()]);
      },
    );

    test('replaces the bridge in place for a fresh target session and emits rekey events', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['claude-sess-1', 'codex-sess-1']);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => false,
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      final rekeys = <AcpSessionRekey>[];
      final rekeySub = manager.sessionRekeys.listen(rekeys.add);
      addTearDown(rekeySub.cancel);

      const pendingContext = AcpPendingHandoffContext(
        sourceAgentLabel: 'Claude Code',
        note: 'carried context',
      );
      final published = <AcpSessionKey>[];
      final result = await manager.handOffSession(
        oldKey,
        providerId: AcpBuiltinProviderIds.codex,
        cwd: '/work',
        launchCommandOverride: AcpLaunchCommand(
          executable: '/usr/bin/codex-acp',
        ),
        pendingHandoffContext: pendingContext,
        onSessionPublished: published.add,
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      final nextKey = (result as AcpSessionLaunchStarted).key;
      expect(nextKey.providerId, AcpBuiltinProviderIds.codex);
      expect(nextKey.bridgeId, isNot(oldKey.bridgeId));
      expect(nextKey.acpSessionId, 'codex-sess-1');

      // Replaced in place inside the same window without a separate stopBridge
      // or resuming the outgoing provider's session id.
      expect(connector.replacedBridges, [oldKey.bridgeId]);
      expect(connector.replaceResumeSessionIds, [null]);
      expect(connector.replaceRefreshFlags, [false]);
      expect(connector.stoppedBridges, isEmpty);

      // Published provisional key immediately and emitted rekeys for drafts.
      expect(published, hasLength(1));
      expect(published.single.providerId, AcpBuiltinProviderIds.codex);
      expect(published.single.bridgeId, nextKey.bridgeId);
      expect(published.single.acpSessionId, isEmpty);
      await Future<void>.delayed(Duration.zero);
      expect(rekeys, [
        (from: oldKey, to: published.single),
        (from: published.single, to: nextKey),
      ]);

      final nextState = manager.state.byKeyValue(nextKey.value);
      expect(nextState?.pendingHandoffContext, pendingContext);
      expect(manager.state.byKeyValue(oldKey.value), isNull);
    });

    test('restores the outgoing session when in-place handoff fails while old bridge stays live', () async {
      final connector = _RestartTestConnector()
        ..sessionIdsToCreate.addAll(['claude-sess-1']);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: _MemoryRecentSessions(),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final started = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/work',
      );
      final oldKey = (started as AcpSessionLaunchStarted).key;
      connector.onReplaceBridge = (hostId, replaceBridgeId) async {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'Codex could not start right now.',
        );
      };

      final published = <AcpSessionKey>[];
      final result = await manager.handOffSession(
        oldKey,
        providerId: AcpBuiltinProviderIds.codex,
        cwd: '/work',
        onSessionPublished: published.add,
      );
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(published, isEmpty);
      expect(
        manager.state.byKeyValue(oldKey.value)?.status,
        AcpConnectionStatus.ready,
      );
      expect(manager.isReplacingBridge(oldKey), isFalse);
    });

    test(
      'does not replace a shared bridge when handing off a forked session',
      () async {
        final connector = _RestartTestConnector()
          ..forkSession = true
          ..sessionIdsToCreate.addAll(['claude-sess-1', 'codex-sess-1']);
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _MemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          connectionId: 22,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/work',
        );
        final originalKey = (started as AcpSessionLaunchStarted).key;
        connector.bridges[originalKey.bridgeId]!.nextForkSessionId =
            'claude-fork-1';
        final forked = await manager.forkSession(originalKey);
        final forkKey = (forked as AcpSessionLaunchStarted).key;
        expect(forkKey.bridgeId, originalKey.bridgeId);

        final result = await manager.handOffSession(
          forkKey,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: '/work',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        final nextKey = (result as AcpSessionLaunchStarted).key;
        expect(nextKey.providerId, AcpBuiltinProviderIds.codex);
        expect(connector.startConnections, [22, 22]);
        expect(connector.replacedBridges, isEmpty);
        expect(connector.stoppedBridges, isEmpty);
        // Original sibling session stays live on the shared bridge.
        expect(
          manager.state.byKeyValue(originalKey.value)?.status,
          AcpConnectionStatus.ready,
        );
        expect(manager.state.byKeyValue(forkKey.value), isNull);
      },
    );

    test(
      'clears replacement flag when stopping standalone outgoing bridge fails',
      () async {
        final connector = _RestartTestConnector(inPlaceSupported: false)
          ..returnLegacyGuard = false
          ..sessionIdsToCreate.addAll(['claude-sess-1', 'codex-sess-1']);
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: _MemoryRecentSessions(),
          isProUnlocked: () => true,
        );
        addTearDown(manager.dispose);

        final started = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/work',
        );
        final oldKey = (started as AcpSessionLaunchStarted).key;
        connector.onStopBridge = (hostId, bridgeId, waitForExit) async {
          if (bridgeId == oldKey.bridgeId) {
            throw const MonkeyMuxAcpBridgeException(
              MonkeyMuxAcpBridgeErrorKind.sshChannel,
              'SSH dropped while stopping old bridge',
            );
          }
        };

        final result = await manager.handOffSession(
          oldKey,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: '/work',
        );
        expect(result, isA<AcpSessionLaunchStarted>());
        expect(manager.isReplacingBridge(oldKey), isFalse);
      },
    );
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
