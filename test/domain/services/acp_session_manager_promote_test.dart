import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_chat_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

class _MinimalAcpTransport implements AcpTransport {
  final _incoming = StreamController<Uint8List>.broadcast();
  final _closed = Completer<void>();
  final List<String> loadedSessionIds = <String>[];
  var _nextNewSession = 1;
  bool _isClosed = false;

  @override
  Stream<Uint8List> get incoming => _incoming.stream;

  Future<void> get done => _closed.future;

  bool get isClosed => _isClosed;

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
          _reply(id, {'sessionId': 'new-session-${_nextNewSession++}'});
        case 'session/load':
          final sessionId = params?['sessionId'] as String? ?? '';
          loadedSessionIds.add(sessionId);
          _reply(id, {'sessionId': sessionId});
        default:
          _reply(id, const <String, Object?>{});
      }
    }
  }

  void _reply(Object id, Map<String, Object?> result) {
    if (_isClosed) return;
    final line =
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})}\n';
    _incoming.add(Uint8List.fromList(utf8.encode(line)));
  }

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    await _incoming.close();
    if (!_closed.isCompleted) _closed.complete();
  }
}

class _FakePromoteConnector
    implements AcpBridgeConnector, AcpTerminalWindowPromoteConnector {
  final _transports = <String, _MinimalAcpTransport>{};
  int promoteCalls = 0;
  int? lastPromoteConnectionId;
  int _nextBridge = 1;

  String nextPromotedAgentTool = 'claude';
  String nextPromotedSessionId = '11111111-1111-4111-8111-111111111111';

  _MinimalAcpTransport? transportFor(String bridgeId) => _transports[bridgeId];

  String _allocBridgeId() => (_nextBridge++).toRadixString(16).padLeft(32, '0');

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
  }) async => MonkeyMuxAcpBridgeStartResult(bridgeId: _allocBridgeId());

  @override
  Future<MonkeyMuxWindowPromoteResult> promoteTerminalWindow({
    required int hostId,
    required String windowId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    promoteCalls++;
    lastPromoteConnectionId = origin?.connectionId;
    return MonkeyMuxWindowPromoteResult(
      bridgeId: _allocBridgeId(),
      windowId: windowId,
      agentTool: nextPromotedAgentTool,
      agentSessionId: nextPromotedSessionId,
    );
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final transport = _transports.putIfAbsent(
      bridgeId,
      _MinimalAcpTransport.new,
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
    await _transports[bridgeId]?.close();
  }
}

void main() {
  AcpSessionManager createManager({
    required _FakePromoteConnector connector,
    required bool isPro,
    AcpWindowOrigin? Function(int)? windowOrigin,
  }) {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final recentSessions = AcpRecentSessionsService(SettingsService(db));
    final manager = AcpSessionManager(
      connector: connector,
      windowOrigin: windowOrigin,
      recentSessions: recentSessions,
      isProUnlocked: () => isPro,
    );
    addTearDown(manager.dispose);
    return manager;
  }

  group('AcpSessionManager.promoteTerminalWindowToSession', () {
    test(
      'switching projects cancels terminal promotion before stopping the TUI',
      () async {
        final connector = _FakePromoteConnector();
        var workspace = 'work';
        final manager = createManager(
          connector: connector,
          isPro: true,
          windowOrigin: (id) => (
            connectionId: id,
            backend: null,
            workspace: workspace,
            projectIdentity: 'work-id',
          ),
        );
        final pending = manager.promoteTerminalWindowToSession(
          hostId: 1,
          connectionId: 42,
          windowId: '@2',
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );
        workspace = 'other';
        expect(await pending, isA<AcpSessionLaunchFailed>());
        expect(connector.promoteCalls, 0);
      },
    );

    test(
      'allows Free user to promote when no other native chat is open',
      () async {
        final connector = _FakePromoteConnector();
        final manager = createManager(connector: connector, isPro: false);

        final result = await manager.promoteTerminalWindowToSession(
          hostId: 1,
          connectionId: 42,
          windowId: '@2',
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );

        expect(result, isA<AcpSessionLaunchStarted>());
        final started = result as AcpSessionLaunchStarted;
        expect(connector.promoteCalls, 1);
        expect(connector.lastPromoteConnectionId, 42);
        expect(
          started.key.acpSessionId,
          '11111111-1111-4111-8111-111111111111',
        );
        expect(connector.transportFor(started.key.bridgeId)?.loadedSessionIds, [
          '11111111-1111-4111-8111-111111111111',
        ]);
      },
    );

    test(
      'blocks Free user before stopping TUI when another native chat is active',
      () async {
        final connector = _FakePromoteConnector();
        final manager = createManager(connector: connector, isPro: false);

        final existing = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );
        expect(existing, isA<AcpSessionLaunchStarted>());

        final promoted = await manager.promoteTerminalWindowToSession(
          hostId: 1,
          windowId: '@2',
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );

        expect(promoted, isA<AcpSessionLaunchBlocked>());
        final blocked = promoted as AcpSessionLaunchBlocked;
        expect(
          blocked.decision.requiredFeature,
          MonetizationFeature.concurrentAcpSessions,
        );
        // Must NEVER stop the remote TUI when concurrency blocks launch.
        expect(connector.promoteCalls, 0);
      },
    );

    test(
      'allows Pro user to promote alongside an active native chat',
      () async {
        final connector = _FakePromoteConnector();
        final manager = createManager(connector: connector, isPro: true);

        final existing = await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );
        expect(existing, isA<AcpSessionLaunchStarted>());

        final promoted = await manager.promoteTerminalWindowToSession(
          hostId: 1,
          windowId: '@2',
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );

        expect(promoted, isA<AcpSessionLaunchStarted>());
        expect(connector.promoteCalls, 1);
        expect(
          manager.state.sessions.where(
            (s) => s.status == AcpConnectionStatus.ready,
          ),
          hasLength(2),
        );
      },
    );
  });
}
