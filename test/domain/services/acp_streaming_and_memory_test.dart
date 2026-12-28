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
  _StreamingFakeTransport({
    this.supportsLoadSession = true,
    this.supportsResumeSession = false,
    this.supportsForkSession = false,
    this.recordedMethods,
    this.onLoadSession,
  });

  final bool supportsLoadSession;
  final bool supportsResumeSession;
  final bool supportsForkSession;
  final List<String>? recordedMethods;
  final void Function(_StreamingFakeTransport transport, String sessionId)?
  onLoadSession;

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

  void emitUserChunk(String sessionId, String text) {
    emitNotification('session/update', {
      'sessionId': sessionId,
      'update': {
        'sessionUpdate': 'user_message_chunk',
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
      recordedMethods?.add(method);
      switch (method) {
        case 'initialize':
          final sessionCaps = <String, Object?>{
            if (supportsResumeSession) 'resume': const <String, Object?>{},
            if (supportsForkSession) 'fork': const <String, Object?>{},
          };
          _reply(id, {
            'protocolVersion': 1,
            'agentCapabilities': {
              'loadSession': supportsLoadSession,
              if (sessionCaps.isNotEmpty) 'sessionCapabilities': sessionCaps,
            },
            'agentInfo': {'name': 'fake', 'version': '1.0.0'},
          });
        case 'session/new':
          _reply(id, {'sessionId': 'sess-${_nextNewSession++}'});
        case 'session/fork':
          _reply(id, {'sessionId': 'fork-${_nextNewSession++}'});
        case 'session/load':
          final sessionId = params?['sessionId'] as String? ?? '';
          onLoadSession?.call(this, sessionId);
          _reply(id, {'sessionId': sessionId});
        case 'session/resume':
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
  final Map<String, String> startedBridgeProviders = {};
  final Map<String, List<int>> connectSequences = {};
  final Map<String, List<String>> bridgeMethods = {};
  final Map<String, int> deliveredSequences = {};
  final Map<String, int> inFlightTurnCounts = {};
  final Map<String, bool> loadSessionByBridge = {};
  final Map<String, bool> resumeSessionByBridge = {};
  final Map<String, bool> forkSessionByBridge = {};
  final Map<
    String,
    void Function(_StreamingFakeTransport transport, String sessionId)
  >
  onLoadByBridge = {};

  bool defaultLoadSession = true;
  bool defaultResumeSession = false;
  bool defaultForkSession = false;
  int _nextBridge = 1;

  String _allocBridgeId() => (_nextBridge++).toRadixString(16).padLeft(32, '0');

  MonkeyMuxAcpBridgeMetadata _metadata(String bridgeId, String providerId) {
    final now = DateTime.utc(2026, 12, 10);
    return MonkeyMuxAcpBridgeMetadata(
      id: bridgeId,
      providerId: providerId,
      provider: providerId,
      commandHash: '0' * 64,
      cwd: '/repo',
      state: MonkeyMuxAcpProviderState.running,
      clientCount: 1,
      pendingRequestCount: 0,
      inFlightTurnCount: inFlightTurnCounts[bridgeId] ?? 0,
      lastActivity: now,
      startedAt: now,
      nextSequence: (deliveredSequences[bridgeId] ?? 1) + 1,
    );
  }

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    String? resumeSessionId,
    bool Function()? cancelled,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    final bridgeId = _allocBridgeId();
    startedBridgeProviders[bridgeId] = providerId;
    return MonkeyMuxAcpBridgeStartResult(bridgeId: bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    connectSequences
        .putIfAbsent(bridgeId, () => <int>[])
        .add(lastAcknowledgedSequence);
    final methods = bridgeMethods.putIfAbsent(bridgeId, () => <String>[]);
    final existing = transports[bridgeId];
    final transport = existing != null && !existing.isClosed
        ? existing
        : transports[bridgeId] = _StreamingFakeTransport(
            supportsLoadSession:
                loadSessionByBridge[bridgeId] ?? defaultLoadSession,
            supportsResumeSession:
                resumeSessionByBridge[bridgeId] ?? defaultResumeSession,
            supportsForkSession:
                forkSessionByBridge[bridgeId] ?? defaultForkSession,
            recordedMethods: methods,
            onLoadSession: onLoadByBridge[bridgeId],
          );
    final connection = AcpJsonRpcConnection(transport: transport);
    final client = AcpClient(connection);
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    return AcpBridgeSession(
      client: client,
      readStatus: () async => _metadata(bridgeId, providerId),
      transportStates: states.stream,
      transportErrors: errors.stream,
      onClose: () async {
        await client.close();
        await states.close();
        await errors.close();
      },
      isTransportConnected: () => !transport.isClosed,
      lastDeliveredSequence: () => deliveredSequences[bridgeId] ?? 0,
    );
  }

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => _metadata(bridgeId, AcpBuiltinProviderIds.claudeAgent);

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => [
    for (final entry in startedBridgeProviders.entries)
      _metadata(entry.key, entry.value),
  ];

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

/// A timer that goes off only when the test says so.
class _HeldTimer implements Timer {
  _HeldTimer(this._callback);

  final void Function() _callback;

  @override
  bool isActive = true;

  @override
  int get tick => isActive ? 0 : 1;

  @override
  void cancel() => isActive = false;

  void fire() {
    isActive = false;
    _callback();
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
    // The test ends the coalescing window itself. A real one can run out
    // between two chunks on a busy machine.
    const window = Duration(hours: 1);
    final windows = <_HeldTimer>[];
    await runZoned(
      () async {
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: recents,
          isProUnlocked: () => true,
          streamCoalesceInterval: window,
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

        final promptFuture = manager.prompt(key, const [
          AcpTextContent('hello'),
        ]);
        await pumpEventQueue();
        expect(transport.pendingPromptId, isNotNull);

        var emissions = 0;
        final sub = manager.states.listen((_) => emissions++);
        addTearDown(sub.cancel);
        // Drain the initial snapshot yielded by `manager.states` on subscribe.
        await pumpEventQueue();
        emissions = 0;

        // Emit the first chunk and drain microtasks so the leading-edge emission
        // runs and arms the coalescing window.
        transport.emitAgentChunk(sessionId, 't0 ');
        await pumpEventQueue();
        expect(emissions, 1);

        // Emit 14 more chunks within the window across separate event turns.
        for (var i = 1; i < 15; i++) {
          transport.emitAgentChunk(sessionId, 't$i ');
          await pumpEventQueue();
        }

        // Chunks 1..14 must stay coalesced on the trailing timer (still 1 emission).
        expect(emissions, 1);

        // The end of the window flushes all remaining chunks once.
        windows.singleWhere((timer) => timer.isActive).fire();
        await pumpEventQueue();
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
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration < window ~/ 2) {
            return parent.createTimer(zone, duration, callback);
          }
          final timer = _HeldTimer(callback);
          windows.add(timer);
          return timer;
        },
      ),
    );
  });

  test(
    'disposing with a pending coalesced chunk completes without looping',
    () async {
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recents,
        isProUnlocked: () => true,
        streamCoalesceInterval: const Duration(milliseconds: 500),
      );
      var disposed = false;
      addTearDown(() async {
        if (!disposed) {
          await manager.dispose();
        }
      });

      final launch = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/repo',
      );
      expect(launch, isA<AcpSessionLaunchStarted>());
      final key = (launch as AcpSessionLaunchStarted).key;
      final transport = connector.transports[key.bridgeId]!;
      final sessionId = key.acpSessionId;

      manager.prompt(key, const [AcpTextContent('hello')]).ignore();
      await pumpEventQueue();
      expect(transport.pendingPromptId, isNotNull);

      // Emit a leading chunk to arm the coalescing window, then a second chunk
      // that stays queued behind the trailing timer when disposal begins.
      transport.emitAgentChunk(sessionId, 'leading ');
      await pumpEventQueue();
      transport.emitAgentChunk(sessionId, 'coalesced-pending');
      await pumpEventQueue();

      await expectLater(
        manager.dispose().timeout(const Duration(seconds: 2)),
        completes,
      );
      disposed = true;
    },
  );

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

  test('reopening an evicted detached session resets replay cursor and triggers full session/load recovery instead of session/resume', () async {
    var now = DateTime.utc(2026, 12, 23, 13);
    connector
      ..defaultLoadSession = true
      ..defaultResumeSession = true;
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: Duration.zero,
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
      connector.deliveredSequences[key.bridgeId] = 42;
      final transport = connector.transports[key.bridgeId]!;
      final prompt = manager.prompt(key, [AcpTextContent('prompt-$label')]);
      await pumpEventQueue();
      transport.emitAgentChunk(key.acpSessionId, label * 2000);
      await pumpEventQueue();
      transport.completePendingPrompt();
      await prompt;
      return manager.state.byKeyValue(key.value)!;
    }

    final sessionA = await createWithPayload('a');
    final sessionB = await createWithPayload('b');
    await createWithPayload('c');

    // Keep A newer than B so B is evicted.
    now = now.add(const Duration(minutes: 5));
    manager.markSessionViewed(sessionA.key);

    await manager.detachSession(sessionA.key);
    await manager.detachSession(sessionB.key);

    final evictedB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(evictedB.timeline.entries, isEmpty);
    expect(evictedB.timeline.overflowed, isTrue);

    // Prepare session/load on B's bridge to replay its full conversation.
    connector.bridgeMethods[sessionB.key.bridgeId]!.clear();
    connector.connectSequences[sessionB.key.bridgeId]!.clear();
    connector.onLoadByBridge[sessionB.key.bridgeId] = (transport, sessionId) {
      transport
        ..emitUserChunk(sessionId, 'prompt-b')
        ..emitAgentChunk(sessionId, 'restored-history-b');
    };

    final reopened = await manager.reconnectSession(
      hostId: sessionB.key.hostId,
      providerId: sessionB.key.providerId,
      bridgeId: sessionB.key.bridgeId,
      acpSessionId: sessionB.key.acpSessionId,
      cwd: sessionB.cwd,
    );
    expect(reopened, isA<AcpSessionLaunchStarted>());

    // Must reconnect from sequence 0 (not stale 42) and call session/load
    // rather than session/resume.
    expect(connector.connectSequences[sessionB.key.bridgeId], [0]);
    expect(
      connector.bridgeMethods[sessionB.key.bridgeId],
      contains('session/load'),
    );
    expect(
      connector.bridgeMethods[sessionB.key.bridgeId],
      isNot(contains('session/resume')),
    );

    final restoredB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(restoredB.timeline.overflowed, isFalse);
    final texts = restoredB.timeline.entries
        .whereType<AcpMessageEntry>()
        .expand((e) => e.content.whereType<AcpTextContent>())
        .map((c) => c.text)
        .toList();
    expect(texts, containsAll(['prompt-b', 'restored-history-b']));
  });

  test('reopening an evicted session during an active remote turn defers session/load until the turn finishes', () async {
    var now = DateTime.utc(2026, 12, 23, 14);
    connector
      ..defaultLoadSession = true
      ..defaultResumeSession = true;
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: Duration.zero,
      detachedTurnPollInterval: const Duration(milliseconds: 20),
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
      connector.deliveredSequences[key.bridgeId] = 17;
      final transport = connector.transports[key.bridgeId]!;
      final prompt = manager.prompt(key, [AcpTextContent('prompt-$label')]);
      await pumpEventQueue();
      transport.emitAgentChunk(key.acpSessionId, label * 2000);
      await pumpEventQueue();
      transport.completePendingPrompt();
      await prompt;
      return manager.state.byKeyValue(key.value)!;
    }

    final sessionA = await createWithPayload('a');
    final sessionB = await createWithPayload('b');
    await createWithPayload('c');

    now = now.add(const Duration(minutes: 5));
    manager.markSessionViewed(sessionA.key);

    await manager.detachSession(sessionA.key);
    await manager.detachSession(sessionB.key);
    expect(
      manager.state.byKeyValue(sessionB.key.value)!.timeline.entries,
      isEmpty,
    );

    // Reopen B while a remote turn is running on B's bridge.
    connector.inFlightTurnCounts[sessionB.key.bridgeId] = 1;
    connector.bridgeMethods[sessionB.key.bridgeId]!.clear();
    connector.connectSequences[sessionB.key.bridgeId]!.clear();
    connector.onLoadByBridge[sessionB.key.bridgeId] = (transport, sessionId) {
      transport
        ..emitUserChunk(sessionId, 'prompt-b')
        ..emitAgentChunk(sessionId, 'deferred-restored-b');
    };

    final reopened = await manager.reconnectSession(
      hostId: sessionB.key.hostId,
      providerId: sessionB.key.providerId,
      bridgeId: sessionB.key.bridgeId,
      acpSessionId: sessionB.key.acpSessionId,
      cwd: sessionB.cwd,
    );
    expect(reopened, isA<AcpSessionLaunchStarted>());
    expect(connector.connectSequences[sessionB.key.bridgeId], [0]);
    expect(
      connector.bridgeMethods[sessionB.key.bridgeId],
      isNot(contains('session/load')),
    );

    // Complete the remote turn and allow the detached turn monitor to poll.
    connector.inFlightTurnCounts[sessionB.key.bridgeId] = 0;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await pumpEventQueue();

    expect(
      connector.bridgeMethods[sessionB.key.bridgeId],
      contains('session/load'),
    );
    final restoredB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(restoredB.timeline.overflowed, isFalse);
    final texts = restoredB.timeline.entries
        .whereType<AcpMessageEntry>()
        .expand((e) => e.content.whereType<AcpTextContent>())
        .map((c) => c.text)
        .toList();
    expect(texts, containsAll(['prompt-b', 'deferred-restored-b']));
  });

  test('excludes unrecoverable, active-turn, and shared-bridge detached sessions from eviction', () async {
    var now = DateTime.utc(2026, 12, 23, 15);
    connector
      ..defaultLoadSession = true
      ..defaultResumeSession = true
      ..defaultForkSession = true;
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: Duration.zero,
      maxDetachedTimelineBytes: 1000,
    );
    addTearDown(manager.dispose);

    // 1. Session without session/load capability cannot recover history ->
    // must never be evicted.
    connector.defaultLoadSession = false;
    now = now.add(const Duration(minutes: 1));
    final noLoadLaunch = await manager.startNewSession(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      cwd: '/repo/no-load',
    );
    final noLoadKey = (noLoadLaunch as AcpSessionLaunchStarted).key;
    final noLoadTransport = connector.transports[noLoadKey.bridgeId]!;
    final noLoadPrompt = manager.prompt(noLoadKey, const [
      AcpTextContent('no-load'),
    ]);
    await pumpEventQueue();
    noLoadTransport.emitAgentChunk(noLoadKey.acpSessionId, 'x' * 2000);
    await pumpEventQueue();
    noLoadTransport.completePendingPrompt();
    await noLoadPrompt;

    // 2. Session detached while a turn is still in flight -> must not be evicted.
    connector.defaultLoadSession = true;
    now = now.add(const Duration(minutes: 1));
    final activeTurnLaunch = await manager.startNewSession(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      cwd: '/repo/active-turn',
    );
    final activeTurnKey = (activeTurnLaunch as AcpSessionLaunchStarted).key;
    final activeTurnTransport = connector.transports[activeTurnKey.bridgeId]!;
    final inFlightPrompt = manager.prompt(activeTurnKey, const [
      AcpTextContent('in-flight'),
    ]);
    unawaited(inFlightPrompt.then<void>((_) {}, onError: (Object _) {}));
    await pumpEventQueue();
    activeTurnTransport.emitAgentChunk(activeTurnKey.acpSessionId, 'y' * 2000);
    await pumpEventQueue();

    // 3. Session sharing an active bridge attachment with a live fork ->
    // must not be evicted while the fork remains attached.
    now = now.add(const Duration(minutes: 1));
    final parentLaunch = await manager.startNewSession(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      cwd: '/repo/shared',
    );
    final parentKey = (parentLaunch as AcpSessionLaunchStarted).key;
    final sharedTransport = connector.transports[parentKey.bridgeId]!;
    final parentPrompt = manager.prompt(parentKey, const [
      AcpTextContent('parent'),
    ]);
    await pumpEventQueue();
    sharedTransport.emitAgentChunk(parentKey.acpSessionId, 'z' * 2000);
    await pumpEventQueue();
    sharedTransport.completePendingPrompt();
    await parentPrompt;
    final forkLaunch = await manager.forkSession(parentKey);
    expect(forkLaunch, isA<AcpSessionLaunchStarted>());
    final forkKey = (forkLaunch as AcpSessionLaunchStarted).key;
    expect(forkKey.bridgeId, parentKey.bridgeId);

    // Keep fork selected while detaching all three non-selected sessions.
    await manager.detachSession(noLoadKey);
    await manager.detachSession(activeTurnKey);
    await manager.detachSession(parentKey);

    expect(
      manager.state.byKeyValue(noLoadKey.value)!.timeline.entries,
      isNotEmpty,
    );
    expect(
      manager.state.byKeyValue(activeTurnKey.value)!.timeline.entries,
      isNotEmpty,
    );
    expect(
      manager.state.byKeyValue(parentKey.value)!.timeline.entries,
      isNotEmpty,
    );
  });

  test('retains queued prompts, overflow state, and local message ID counter across detached eviction and subsequent timeline publications', () async {
    var now = DateTime.utc(2026, 12, 23, 16);
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recents,
      isProUnlocked: () => true,
      clock: () => now,
      streamCoalesceInterval: Duration.zero,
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
      transport.emitAgentChunk(key.acpSessionId, label * 2000);
      await pumpEventQueue();
      transport.completePendingPrompt();
      await prompt;
      return manager.state.byKeyValue(key.value)!;
    }

    final sessionA = await createWithPayload('a');
    final sessionB = await createWithPayload('b');
    await createWithPayload('c');

    // Keep A newer than B so B is the evicted session.
    now = now.add(const Duration(minutes: 5));
    manager.markSessionViewed(sessionA.key);

    // Detach B first and queue a prompt while detached (below budget alone).
    await manager.detachSession(sessionB.key);
    final queued1Future = manager.prompt(sessionB.key, const [
      AcpTextContent('queued-1'),
    ]);
    unawaited(queued1Future.then<void>((_) {}, onError: (Object _) {}));
    await pumpEventQueue();

    final beforeEvictionB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(beforeEvictionB.timeline.queuedPrompts, hasLength(1));
    final queued1Id = beforeEvictionB.timeline.queuedPrompts.single.messageId!;

    // Detaching A pushes total detached bytes over budget and evicts B.
    await manager.detachSession(sessionA.key);

    final afterEvictionB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(afterEvictionB.timeline.entries, isEmpty);
    expect(afterEvictionB.timeline.overflowed, isTrue);
    expect(afterEvictionB.timeline.queuedPrompts.map((p) => p.messageId), [
      queued1Id,
    ]);

    // Trigger another timeline publication from B's replacement builder by
    // queueing a second prompt: queued-1 must survive, overflowed must stay
    // true, and queued-2 must receive a fresh, non-colliding local message ID.
    final queued2Future = manager.prompt(sessionB.key, const [
      AcpTextContent('queued-2'),
    ]);
    unawaited(queued2Future.then<void>((_) {}, onError: (Object _) {}));
    await pumpEventQueue();

    final afterSecondQueueB = manager.state.byKeyValue(sessionB.key.value)!;
    expect(afterSecondQueueB.timeline.overflowed, isTrue);
    expect(afterSecondQueueB.timeline.queuedPrompts, hasLength(2));
    final ids = afterSecondQueueB.timeline.queuedPrompts
        .map((p) => p.messageId)
        .toList();
    expect(ids.first, queued1Id);
    expect(ids.last, isNot(queued1Id));
    expect(ids.last, isNot('monkeyssh-user-0'));
    expect(ids.toSet(), hasLength(2));
  });
}
