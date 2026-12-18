import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

/// Tracks which Codex threads currently have an active writer across live
/// fake bridges, matching `@agentclientprotocol/codex-acp` rejecting
/// `session/load` with `-32600` ("thread already has an active writer") when
/// another process still holds the thread open.
final class _ExclusiveThreadLock {
  final Map<String, String> _ownerByThread = <String, String>{};

  bool isHeldByOther(String threadId, String bridgeId) {
    final owner = _ownerByThread[threadId];
    return owner != null && owner != bridgeId;
  }

  void acquire(String threadId, String bridgeId) {
    _ownerByThread[threadId] = bridgeId;
  }

  void releaseThread(String threadId, String bridgeId) {
    if (_ownerByThread[threadId] == bridgeId) {
      _ownerByThread.remove(threadId);
    }
  }

  void releaseBridge(String bridgeId) {
    _ownerByThread.removeWhere((_, owner) => owner == bridgeId);
  }
}

final class _FakeHandoffTransport implements AcpTransport {
  _FakeHandoffTransport({
    required this.bridgeId,
    required this.providerId,
    required this.locks,
    this.supportsSessionFork = false,
    this.failModelSelection = false,
  });

  final String bridgeId;
  final String providerId;
  final _ExclusiveThreadLock locks;
  final bool supportsSessionFork;
  final bool failModelSelection;
  final String initialSessionId = 'codex-thread-1';
  final String forkSessionId = 'codex-thread-fork';

  final _incoming = StreamController<Uint8List>.broadcast();
  final List<String> closedSessions = <String>[];
  final List<String> loadedSessions = <String>[];
  final List<Map<String, Object?>> configChanges = <Map<String, Object?>>[];
  String _selectedModel = 'codex/gpt-5';
  bool _closed = false;

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  bool get isClosed => _closed;

  @override
  Future<void> write(List<int> bytes) async {
    final text = utf8.decode(bytes);
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final frame = jsonDecode(trimmed) as Map<String, Object?>;
      final id = frame['id'];
      final method = frame['method'] as String?;
      final params = frame['params'] as Map<String, Object?>? ?? const {};
      if (id == null || method == null) continue;
      _handle(id, method, params);
    }
  }

  void _handle(Object id, String method, Map<String, Object?> params) {
    switch (method) {
      case 'initialize':
        _reply(id, {
          'protocolVersion': 1,
          'agentCapabilities': {
            'loadSession': true,
            'sessionCapabilities': {
              'close': const <String, Object?>{},
              if (supportsSessionFork) 'fork': const <String, Object?>{},
            },
          },
          'agentInfo': {'name': providerId, 'version': '1.0.0'},
        });
      case 'session/new':
        final sessionId = providerId == kAcpAnyAgentProviderId
            ? 'any-fresh-1'
            : initialSessionId;
        if (providerId != kAcpAnyAgentProviderId) {
          locks.acquire(sessionId, bridgeId);
        }
        _reply(id, {
          'sessionId': sessionId,
          if (providerId == kAcpAnyAgentProviderId)
            'configOptions': _anyAgentConfigOptions(),
        });
      case 'session/fork':
        locks.acquire(forkSessionId, bridgeId);
        _reply(id, {'sessionId': forkSessionId});
      case 'session/load':
        final sessionId = params['sessionId'] as String? ?? '';
        loadedSessions.add(sessionId);
        final nativeId = providerId == kAcpAnyAgentProviderId
            ? (sessionId.contains('~')
                  ? sessionId.split('~').skip(1).join('~')
                  : sessionId)
            : sessionId;
        if (locks.isHeldByOther(nativeId, bridgeId)) {
          _replyError(
            id,
            -32600,
            'This Codex session is in use by another Codex client.',
            data: const {'reason': 'thread_active_writer'},
          );
          return;
        }
        locks.acquire(nativeId, bridgeId);
        if (providerId == kAcpAnyAgentProviderId) {
          _selectedModel = 'codex/gpt-5';
        }
        _notify('session/update', {
          'sessionId': sessionId,
          'update': {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'Hello from Codex'},
          },
        });
        _reply(id, {
          'sessionId': sessionId,
          if (providerId == kAcpAnyAgentProviderId)
            'configOptions': _anyAgentConfigOptions(),
        });
      case 'session/prompt':
        final sessionId = params['sessionId'] as String? ?? initialSessionId;
        _notify('session/update', {
          'sessionId': sessionId,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Reply from Codex'},
          },
        });
        _reply(id, const {'stopReason': 'end_turn'});
      case 'session/close':
        final sessionId = params['sessionId'] as String? ?? '';
        closedSessions.add(sessionId);
        locks.releaseThread(sessionId, bridgeId);
        _reply(id, const <String, Object?>{});
      case 'session/set_config_option':
        configChanges.add(Map<String, Object?>.from(params));
        if (failModelSelection) {
          _replyError(id, -32603, 'Target agent unavailable');
          return;
        }
        final value = params['value'] as String? ?? '';
        _selectedModel = value.endsWith('/') ? '${value}default' : value;
        _reply(id, {'configOptions': _anyAgentConfigOptions()});
      default:
        _reply(id, const <String, Object?>{});
    }
  }

  List<Map<String, Object?>> _anyAgentConfigOptions() => [
    {
      'id': kAcpAnyAgentModelOptionId,
      'name': 'Model',
      'type': 'select',
      'currentValue': _selectedModel,
      'options': const [
        {'value': 'codex/gpt-5', 'name': 'Codex GPT-5'},
        {'value': 'claude/default', 'name': 'Claude Default'},
      ],
    },
  ];

  void _reply(Object id, Map<String, Object?> result) {
    if (_closed) return;
    final line =
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  void _replyError(
    Object id,
    int code,
    String message, {
    Map<String, Object?>? data,
  }) {
    if (_closed) return;
    final line =
        '${jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': code, 'message': message, 'data': ?data},
        })}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  void _notify(String method, Map<String, Object?> params) {
    if (_closed) return;
    final line =
        '${jsonEncode({'jsonrpc': '2.0', 'method': method, 'params': params})}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _incoming.close();
  }
}

final class _HandoffConnector
    implements AcpBridgeConnector, AcpInPlaceBridgeReplacementConnector {
  _HandoffConnector({
    this.inPlaceSupported = true,
    this.supportsSessionFork = false,
    this.failModelSelection = false,
  });

  final bool inPlaceSupported;
  final bool supportsSessionFork;
  final bool failModelSelection;

  final _ExclusiveThreadLock locks = _ExclusiveThreadLock();
  final Map<String, _FakeHandoffTransport> transports =
      <String, _FakeHandoffTransport>{};
  final Map<String, String> _providerByBridge = <String, String>{};
  final List<String> events = <String>[];
  final List<({String bridgeId, bool waitForExit})> stopCalls =
      <({String bridgeId, bool waitForExit})>[];
  final List<
    ({
      String replaceBridgeId,
      String providerId,
      String? resumeSessionId,
      bool refreshExecutable,
    })
  >
  replaceCalls =
      <
        ({
          String replaceBridgeId,
          String providerId,
          String? resumeSessionId,
          bool refreshExecutable,
        })
      >[];
  bool legacyGuardAcquired = false;
  bool? legacyGuardReleasedWithReplacement;
  int _nextBridge = 1;

  String _allocBridgeId() => (_nextBridge++).toRadixString(16).padLeft(32, '0');

  @override
  Future<bool> supportsInPlaceBridgeReplacement(int hostId) async =>
      inPlaceSupported;

  @override
  Future<AcpLegacyRestartWorkspaceRelease?> acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    String? cwd,
  }) async {
    legacyGuardAcquired = true;
    return ({required bool replacementStarted}) async {
      legacyGuardReleasedWithReplacement = replacementStarted;
    };
  }

  @override
  Future<List<String>> resolveRestartLaunchArgv({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
  }) async => launchArgv;

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
  }) async {
    final id = _allocBridgeId();
    _providerByBridge[id] = providerId;
    events.add('start:$providerId:$id:${resumeSessionId ?? ''}');
    return MonkeyMuxAcpBridgeStartResult(bridgeId: id);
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
    String? resumeSessionId,
  }) async {
    replaceCalls.add((
      replaceBridgeId: replaceBridgeId,
      providerId: providerId,
      resumeSessionId: resumeSessionId,
      refreshExecutable: refreshExecutable,
    ));
    // Matches MonkeyMux replaceAcpBridgeWindow: stop the old bridge and wait
    // for process exit before launching the replacement bridge.
    events.add('replace-stop:$replaceBridgeId');
    locks.releaseBridge(replaceBridgeId);
    await transports[replaceBridgeId]?.close();
    final id = _allocBridgeId();
    _providerByBridge[id] = providerId;
    events.add('replace-start:$providerId:$id:${resumeSessionId ?? ''}');
    return MonkeyMuxAcpBridgeStartResult(bridgeId: id);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final transport = transports.putIfAbsent(
      bridgeId,
      () => _FakeHandoffTransport(
        bridgeId: bridgeId,
        providerId: providerId,
        locks: locks,
        supportsSessionFork: supportsSessionFork,
        failModelSelection: failModelSelection,
      ),
    );
    final connection = AcpJsonRpcConnection(transport: transport);
    final client = AcpClient(connection);
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    return AcpBridgeSession(
      client: client,
      readStatus: () => bridgeStatus(hostId, bridgeId),
      transportStates: states.stream,
      transportErrors: errors.stream,
      onClose: () async {
        await client.close();
        await states.close();
        await errors.close();
      },
      isTransportConnected: () => !transport.isClosed,
    );
  }

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
  }) async {
    stopCalls.add((bridgeId: bridgeId, waitForExit: waitForExit));
    events.add('stop:$bridgeId:wait=$waitForExit');
    locks.releaseBridge(bridgeId);
    await transports[bridgeId]?.close();
  }

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async {
    final now = DateTime.utc(2026, 12, 18);
    final providerId = _providerByBridge[bridgeId] ?? 'builtin:codex-acp';
    return MonkeyMuxAcpBridgeMetadata(
      id: bridgeId,
      providerId: providerId,
      provider: providerId,
      commandHash: '0' * 64,
      cwd: '/repo',
      state: MonkeyMuxAcpProviderState.running,
      clientCount: 1,
      pendingRequestCount: 0,
      inFlightTurnCount: 0,
      lastActivity: now,
      startedAt: now,
      nextSequence: 1,
    );
  }

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => const <MonkeyMuxAcpBridgeMetadata>[];

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;
}

void main() {
  Future<(AcpSessionManager, AcpSessionKey)> startCodexChat(
    _HandoffConnector connector, {
    bool withTurn = true,
  }) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: AcpRecentSessionsService(SettingsService(db)),
      isProUnlocked: () => true,
    );
    addTearDown(manager.dispose);

    final started = await manager.startNewSession(
      hostId: 17,
      providerId: AcpBuiltinProviderIds.codex,
      cwd: '/repo',
    );
    expect(started, isA<AcpSessionLaunchStarted>());
    final key = (started as AcpSessionLaunchStarted).key;
    if (withTurn) {
      await manager.prompt(key, const [AcpTextContent('Hello from Codex')]);
    }
    return (manager, key);
  }

  group('AcpSessionManager.handOffSession', () {
    test(
      'replaces an unshared Codex bridge in place before adopting in any-agent',
      () async {
        final connector = _HandoffConnector();
        final (manager, codexKey) = await startCodexChat(connector);
        final published = <AcpSessionKey>[];

        final result = await manager.handOffSession(
          codexKey,
          ownAgentId: 'codex',
          targetAgentId: 'claude',
          onSessionPublished: published.add,
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final nextKey = (result as AcpSessionLaunchStarted).key;
        expect(nextKey.providerId, kAcpAnyAgentProviderId);
        expect(nextKey.acpSessionId, 'codex~codex-thread-1');
        expect(nextKey.bridgeId, isNot(codexKey.bridgeId));
        expect(published, isNotEmpty);
        expect(connector.replaceCalls, hasLength(1));
        expect(
          connector.replaceCalls.single.replaceBridgeId,
          codexKey.bridgeId,
        );
        expect(
          connector.replaceCalls.single.providerId,
          kAcpAnyAgentProviderId,
        );
        expect(
          connector.replaceCalls.single.resumeSessionId,
          'codex~codex-thread-1',
        );
        expect(connector.replaceCalls.single.refreshExecutable, isFalse);

        final anyTransport = connector.transports[nextKey.bridgeId]!;
        expect(anyTransport.loadedSessions, ['codex~codex-thread-1']);
        expect(
          anyTransport.configChanges.map((c) => (c['configId'], c['value'])),
          [(kAcpAnyAgentModelOptionId, 'claude/')],
        );
        final state = manager.state.byKeyValue(nextKey.value);
        expect(state, isNotNull);
        final modelOption = state!.configOptions
            .whereType<AcpSelectConfigOption>()
            .singleWhere((o) => o.id == kAcpAnyAgentModelOptionId);
        expect(modelOption.currentValue, 'claude/default');
        expect(manager.state.byKeyValue(codexKey.value), isNull);
      },
    );

    test(
      'waits for old bridge exit before starting any-agent on legacy hosts',
      () async {
        final connector = _HandoffConnector(inPlaceSupported: false);
        final (manager, codexKey) = await startCodexChat(connector);

        final result = await manager.handOffSession(
          codexKey,
          ownAgentId: 'codex',
          targetAgentId: 'claude',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final nextKey = (result as AcpSessionLaunchStarted).key;
        expect(nextKey.providerId, kAcpAnyAgentProviderId);
        expect(connector.legacyGuardAcquired, isTrue);
        expect(connector.legacyGuardReleasedWithReplacement, isTrue);
        expect(connector.stopCalls, [
          (bridgeId: codexKey.bridgeId, waitForExit: true),
        ]);
        final stopIndex = connector.events.indexWhere(
          (e) => e.startsWith('stop:${codexKey.bridgeId}:wait=true'),
        );
        final startIndex = connector.events.indexWhere(
          (e) => e.startsWith('start:$kAcpAnyAgentProviderId:'),
        );
        expect(stopIndex, greaterThanOrEqualTo(0));
        expect(startIndex, greaterThan(stopIndex));
      },
    );

    test('closes only the handed-off session via session/close when bridge is shared', () async {
      final connector = _HandoffConnector(supportsSessionFork: true);
      final (manager, codexKey) = await startCodexChat(connector);

      final forked = await manager.forkSession(codexKey);
      expect(forked, isA<AcpSessionLaunchStarted>());
      final forkKey = (forked as AcpSessionLaunchStarted).key;
      expect(forkKey.bridgeId, codexKey.bridgeId);

      final result = await manager.handOffSession(
        codexKey,
        ownAgentId: 'codex',
        targetAgentId: 'claude',
      );

      expect(result, isA<AcpSessionLaunchStarted>());
      final nextKey = (result as AcpSessionLaunchStarted).key;
      expect(nextKey.providerId, kAcpAnyAgentProviderId);
      expect(nextKey.acpSessionId, 'codex~codex-thread-1');
      // Sibling fork stays live on the original Codex bridge.
      expect(manager.state.byKeyValue(forkKey.value), isNotNull);
      expect(manager.state.byKeyValue(codexKey.value), isNull);
      expect(connector.replaceCalls, isEmpty);
      expect(connector.stopCalls, isEmpty);
      expect(connector.transports[codexKey.bridgeId]!.closedSessions, [
        'codex-thread-1',
      ]);
    });

    test(
      'starts a fresh any-agent session when handing off an empty chat',
      () async {
        final connector = _HandoffConnector();
        final (manager, codexKey) = await startCodexChat(
          connector,
          withTurn: false,
        );

        final result = await manager.handOffSession(
          codexKey,
          ownAgentId: 'codex',
          targetAgentId: 'claude',
          startFresh: true,
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final nextKey = (result as AcpSessionLaunchStarted).key;
        expect(nextKey.providerId, kAcpAnyAgentProviderId);
        expect(nextKey.acpSessionId, 'any-fresh-1');
        expect(connector.replaceCalls.single.resumeSessionId, isNull);
        expect(connector.transports[nextKey.bridgeId]!.loadedSessions, isEmpty);
      },
    );

    test('keeps the handed-off chat open when selecting the target agent model fails', () async {
      final connector = _HandoffConnector(failModelSelection: true);
      final (manager, codexKey) = await startCodexChat(connector);

      final result = await manager.handOffSession(
        codexKey,
        ownAgentId: 'codex',
        targetAgentId: 'claude',
      );

      expect(result, isA<AcpSessionLaunchStarted>());
      final nextKey = (result as AcpSessionLaunchStarted).key;
      final state = manager.state.byKeyValue(nextKey.value);
      expect(state, isNotNull);
      final modelOption = state!.configOptions
          .whereType<AcpSelectConfigOption>()
          .singleWhere((o) => o.id == kAcpAnyAgentModelOptionId);
      expect(modelOption.currentValue, 'codex/gpt-5');
    });
  });
}
