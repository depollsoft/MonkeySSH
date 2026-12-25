import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/terminal_chat_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

class _FakePromoteConnector extends FakeAcpBridgeConnector
    implements AcpTerminalWindowPromoteConnector {
  int promoteCalls = 0;
  int? lastPromoteConnectionId;

  @override
  Future<MonkeyMuxWindowPromoteResult> promoteTerminalWindow({
    required int hostId,
    required String windowId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    promoteCalls++;
    lastPromoteConnectionId = connectionId;
    return MonkeyMuxWindowPromoteResult(
      bridgeId: 'promoted-bridge',
      windowId: windowId,
      agentTool: 'claude',
      agentSessionId: '11111111-1111-4111-8111-111111111111',
    );
  }
}

void main() {
  AcpSessionManager createManager({
    required _FakePromoteConnector connector,
    required bool isPro,
  }) {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final recentSessions = AcpRecentSessionsService(SettingsService(db));
    final manager = AcpSessionManager(
      connector: connector,
      recentSessions: recentSessions,
      isProUnlocked: () => isPro,
    );
    addTearDown(manager.dispose);
    return manager;
  }

  group('AcpSessionManager.promoteTerminalWindowToSession', () {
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
        final transport = connector.transports[started.key.bridgeId]!;
        expect(
          transport.paramsFor('session/load').single['sessionId'],
          '11111111-1111-4111-8111-111111111111',
        );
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
