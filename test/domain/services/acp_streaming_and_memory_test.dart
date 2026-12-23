import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

class _StreamingFakeTransport implements AcpTransport {
  final _incoming = StreamController<Uint8List>.broadcast();
  final _closed = Completer<void>();
  int _nextNewSession = 1;
  bool isClosed = false;
  Object? pendingPromptId;

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  void emitNotification(String method, Map<String, Object?> params) {
    if (isClosed) return;
    final line =
        '${jsonEncode({'jsonrpc': '2.0', 'method': method, 'params': params})}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  void emitAgentChunk(String sessionId, String text) {
    emitNotification('session/update', {
      'sessionId': sessionId,
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      },
    });
  }

  void completePendingPrompt({String stopReason = 'end_turn'}) {
    final id = pendingPromptId;
    if (id == null) return;
    pendingPromptId = null;
    _reply(id, {'stopReason': stopReason});
  }

  @override
  Future<void> write(List<int> bytes) async {
    final text = utf8.decode(bytes);
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final frame = jsonDecode(trimmed) as Map<String, Object?>;
      final id = frame['id'];
      final method = frame['method'] as String?;
      final params = frame['params'] as Map<String, Object?>?;
      if (id == null || method == null) continue;
      switch (method) {
        case 'initialize':
          _reply(id, {
            'protocolVersion': 1,
            'agentCapabilities': {'loadSession': true},
            'agentInfo': {'name': 'fake', 'version': '1.0.0'},
          });
        case 'session/new':
          _reply(id, {'sessionId': 'sess-${_nextNewSession++}'});
        case 'session/load':
          final sessionId = params?['sessionId'] as String? ?? '';
          _reply(id, {'sessionId': sessionId});
        case 'session/prompt':
          pendingPromptId = id;
        default:
          _reply(id, const <String, Object?>{});
      }
    }
  }

  void _reply(Object id, Map<String, Object?> result) {
    if (isClosed) return;
    final line =
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  @override
  Future<void> close() async {
    if (isClosed) return;
    isClosed = true;
    await _incoming.close();
    if (!_closed.isCompleted) _closed.complete();
  }
}

class _StreamingFakeConnector implements AcpBridgeConnector {
  final Map<String, _StreamingFakeTransport> transports = {};
  int _nextBridge = 1;

  String _allocBridgeId() => (_nextBridge++).toRadixString(16).padLeft(32, '0');

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    String? resumeSessionId,
    bool Function()? cancelled,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => MonkeyMuxAcpBridgeStartResult(bridgeId: _allocBridgeId());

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
      _StreamingFakeTransport.new,
    );
    final connection = AcpJsonRpcConnection(transport: transport);
    final client = AcpClient(connection);
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    final now = DateTime.utc(2026, 12, 10);
    return AcpBridgeSession(
      client: client,
      readStatus: () async => MonkeyMuxAcpBridgeMetadata(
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
      ),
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
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async {
    final now = DateTime.utc(2026, 12, 10);
    return MonkeyMuxAcpBridgeMetadata(
      id: bridgeId,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      provider: 'Claude Code',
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
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    await transports[bridgeId]?.close();
  }
}

void main() {
  late AppDatabase db;
  late SettingsService settings;
  late AcpRecentSessionsService recents;
  late _StreamingFakeConnector connector;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsService(db);
    recents = AcpRecentSessionsService(settings);
    connector = _StreamingFakeConnector();
  });

  tearDown(() async {
    await db.close();
  });

  test('coalesces rapid streaming content chunks into leading+trailing emissions and flushes immediately on turn end', () async {
    var now = DateTime.utc(2026, 12, 23, 10);
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: const Duration(milliseconds: 120),
    );
    addTearDown(manager.dispose);

    final launch = await manager.startNewSession(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      cwd: '/repo',
    );
    expect(launch, isA<AcpSessionLaunchStarted>());
    final key = (launch as AcpSessionLaunchStarted).key;
    final transport = connector.transports[key.bridgeId]!;
    final sessionId = key.acpSessionId;

    final promptFuture = manager.prompt(key, const [AcpTextContent('hello')]);
    await pumpEventQueue();
    expect(transport.pendingPromptId, isNotNull);

    var emissions = 0;
    final sub = manager.states.listen((_) => emissions++);
    addTearDown(sub.cancel);
    // Drain the initial snapshot yielded by `manager.states` on subscribe.
    await pumpEventQueue();
    emissions = 0;

    // Emit the first chunk and drain microtasks so the leading-edge emission
    // runs and arms the 120 ms coalescing window.
    transport.emitAgentChunk(sessionId, 't0 ');
    await pumpEventQueue();
    expect(emissions, 1);

    // Emit 14 more chunks within the 120 ms window across separate event turns.
    for (var i = 1; i < 15; i++) {
      transport.emitAgentChunk(sessionId, 't$i ');
      await pumpEventQueue();
    }

    // Chunks 1..14 must stay coalesced on the trailing timer (still 1 emission).
    expect(emissions, 1);

    // Advancing past the coalesce window flushes all remaining chunks once.
    now = now.add(const Duration(milliseconds: 150));
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(emissions, 2);

    final streamedText = manager.state
        .byKeyValue(key.value)!
        .timeline
        .entries
        .whereType<AcpMessageEntry>()
        .where((e) => e.role == AcpMessageRole.agent)
        .single
        .content
        .whereType<AcpTextContent>()
        .map((c) => c.text)
        .join();
    expect(streamedText, contains('t0 '));
    expect(streamedText, contains('t14 '));

    // Rapid trailing chunk followed immediately by turn completion flushes
    // without waiting for the coalesce timer.
    transport.emitAgentChunk(sessionId, 'first ');
    await Future<void>.delayed(Duration.zero);
    transport.emitAgentChunk(sessionId, 'final-token');
    await Future<void>.delayed(Duration.zero);
    transport.completePendingPrompt();
    await promptFuture;

    final finalText = manager.state
        .byKeyValue(key.value)!
        .timeline
        .entries
        .whereType<AcpMessageEntry>()
        .where((e) => e.role == AcpMessageRole.agent)
        .single
        .content
        .whereType<AcpTextContent>()
        .map((c) => c.text)
        .join();
    expect(finalText, endsWith('final-token'));
  });

  test('enforces global detached timeline memory budget by trimming oldest viewed detached sessions while preserving metadata', () async {
    var now = DateTime.utc(2026, 12, 23, 12);
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: Duration.zero,
      // Small deterministic budget (~3 KiB) to exercise multi-session eviction.
      maxDetachedTimelineBytes: 3000,
    );
    addTearDown(manager.dispose);

    Future<AcpSessionState> createWithPayload(String label) async {
      now = now.add(const Duration(minutes: 1));
      final launch = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/repo/$label',
      );
      final key = (launch as AcpSessionLaunchStarted).key;
      final transport = connector.transports[key.bridgeId]!;
      final prompt = manager.prompt(key, [AcpTextContent('prompt-$label')]);
      await pumpEventQueue();
      // ~2000 bytes of timeline content per session (so two detached sessions
      // exceed the 3000-byte global detached budget).
      transport.emitAgentChunk(key.acpSessionId, label * 2000);
      await pumpEventQueue();
      transport.completePendingPrompt();
      await prompt;
      return manager.state.byKeyValue(key.value)!;
    }

    final sessionA = await createWithPayload('a');
    final sessionB = await createWithPayload('b');
    final sessionC = await createWithPayload('c');

    // Refresh A's lastViewedAt so B is now the oldest viewed session.
    now = now.add(const Duration(minutes: 5));
    manager.markSessionViewed(sessionA.key);

    // Detach A and B while C remains selected and active.
    await manager.detachSession(sessionA.key);
    await manager.detachSession(sessionB.key);

    // Total detached bytes exceeded 3000 -> oldest viewed (B) must be trimmed
    // while more recently viewed A stays intact, and B keeps its metadata.
    final afterA = manager.state.byKeyValue(sessionA.key.value)!;
    final afterB = manager.state.byKeyValue(sessionB.key.value)!;
    final afterC = manager.state.byKeyValue(sessionC.key.value)!;

    expect(afterB.timeline.entries, isEmpty);
    expect(afterB.timeline.overflowed, isTrue);
    expect(afterB.key, sessionB.key);
    expect(afterB.cwd, '/repo/b');
    expect(afterB.status, AcpConnectionStatus.detached);
    expect(afterB.detachReason, AcpDetachReason.user);

    expect(afterA.timeline.entries, isNotEmpty);
    expect(afterC.timeline.entries, isNotEmpty);
    expect(manager.debugDetachedTimelineBytes, lessThanOrEqualTo(3000));
  });
}
