import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/terminal_chat_bridge.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';

AcpSessionState _makeSession({
  required String providerId,
  required String acpSessionId,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  List<AcpSessionConfigOption> configOptions = const <AcpSessionConfigOption>[],
}) {
  final now = DateTime.utc(2026, 12, 10);
  return AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: providerId,
      bridgeId: '0123456789abcdef0123456789abcdef',
      acpSessionId: acpSessionId,
    ),
    providerLabel: 'Agent',
    cwd: '/repo',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    configOptions: configOptions,
  );
}

void main() {
  group('evaluateTerminalPromoteEligibility', () {
    const exactClaudeWindow = TmuxWindow(
      index: 0,
      id: '@1',
      name: 'claude',
      isActive: true,
      currentCommand: 'claude',
      currentPath: '/repo',
      agentTool: AgentLaunchTool.claudeCode,
      activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
      activeAgentSessionConfidence: AgentSessionConfidence.high,
    );

    test('allows live agent with verified exact session on MonkeyMux', () {
      final result = evaluateTerminalPromoteEligibility(
        window: exactClaudeWindow,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canPromote, isTrue);
      expect(result.showAction, isTrue);
      expect(result.tool, AgentLaunchTool.claudeCode);
      expect(result.sessionId, '11111111-1111-4111-8111-111111111111');
      expect(result.builtinProviderId, AcpBuiltinProviderIds.claudeAgent);
    });

    test('hides action for non-MonkeyMux or native ACP windows', () {
      expect(
        evaluateTerminalPromoteEligibility(
          window: exactClaudeWindow,
          isMonkeyMux: false,
          serverSupportsPromoteDemote: true,
        ).showAction,
        isFalse,
      );
      const nativeWindow = TmuxWindow(
        index: 0,
        id: '@1',
        name: 'Claude Code',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
      );
      expect(
        evaluateTerminalPromoteEligibility(
          window: nativeWindow,
          isMonkeyMux: true,
          serverSupportsPromoteDemote: true,
        ).showAction,
        isFalse,
      );
    });

    test('allows live Windows agent window with verified exact session', () {
      const windowsClaudeWindow = TmuxWindow(
        index: 0,
        id: '@1',
        name: 'claude',
        isActive: true,
        currentCommand: 'claude.exe',
        currentPath: r'C:\Users\dev\repo',
        agentTool: AgentLaunchTool.claudeCode,
        activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
        activeAgentSessionConfidence: AgentSessionConfidence.high,
      );
      final result = evaluateTerminalPromoteEligibility(
        window: windowsClaudeWindow,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canPromote, isTrue);
      expect(result.showAction, isTrue);
      expect(result.tool, AgentLaunchTool.claudeCode);
      expect(result.sessionId, '11111111-1111-4111-8111-111111111111');
      expect(result.builtinProviderId, AcpBuiltinProviderIds.claudeAgent);
    });

    test('disables with honest message when helper lacks capability', () {
      final result = evaluateTerminalPromoteEligibility(
        window: exactClaudeWindow,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: false,
      );
      expect(result.canPromote, isFalse);
      expect(result.showAction, isTrue);
      expect(result.disabledReason, contains('Update the MonkeyMux helper'));
    });

    test('disables when session identity is not verified exact', () {
      const unverifiedWindow = TmuxWindow(
        index: 0,
        id: '@1',
        name: 'claude',
        isActive: true,
        currentCommand: 'claude',
        agentTool: AgentLaunchTool.claudeCode,
        activeAgentSessionId: '11111111-1111-4111-8111-111111111111',
        activeAgentSessionConfidence: AgentSessionConfidence.medium,
      );
      final result = evaluateTerminalPromoteEligibility(
        window: unverifiedWindow,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canPromote, isFalse);
      expect(result.showAction, isTrue);
      expect(result.disabledReason, contains('exact'));
    });

    test('hides action on plain shell panes with no agent', () {
      const shellWindow = TmuxWindow(
        index: 0,
        id: '@1',
        name: 'zsh',
        isActive: true,
        currentCommand: 'zsh',
      );
      final result = evaluateTerminalPromoteEligibility(
        window: shellWindow,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.showAction, isFalse);
    });
  });

  group('evaluateTerminalDemoteEligibility', () {
    const claudeNativeWindow = TmuxWindow(
      index: 0,
      id: '@2',
      name: 'Claude Code',
      isActive: true,
      nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
      nativeAcpProviderId: AcpBuiltinProviderIds.claudeAgent,
      nativeAcpSessionId: '22222222-2222-4222-8222-222222222222',
    );

    test('allows resumable built-in provider when idle', () {
      final result = evaluateTerminalDemoteEligibility(
        window: claudeNativeWindow,
        session: _makeSession(
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: '22222222-2222-4222-8222-222222222222',
        ),
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isTrue);
      expect(result.tool, AgentLaunchTool.claudeCode);
      expect(result.wireToolId, 'claude');
      expect(result.sessionId, '22222222-2222-4222-8222-222222222222');
    });

    test('resolves any-agent adopted AGENT_ID~SESSION_ID including cursor', () {
      const anyWindow = TmuxWindow(
        index: 0,
        id: '@2',
        name: 'Any agent',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: kAcpAnyAgentProviderId,
        nativeAcpSessionId: 'cursor~33333333-3333-4333-8333-333333333333',
      );
      final result = evaluateTerminalDemoteEligibility(
        window: anyWindow,
        session: _makeSession(
          providerId: kAcpAnyAgentProviderId,
          acpSessionId: 'cursor~33333333-3333-4333-8333-333333333333',
        ),
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isTrue);
      expect(result.tool, AgentLaunchTool.cursorAgent);
      expect(result.wireToolId, 'cursor-agent');
      expect(result.sessionId, '33333333-3333-4333-8333-333333333333');
      expect(
        result.acpSessionId,
        'cursor~33333333-3333-4333-8333-333333333333',
      );
    });

    test('resolves any-agent current model option when not adopted', () {
      const anyWindow = TmuxWindow(
        index: 0,
        id: '@2',
        name: 'Any agent',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: kAcpAnyAgentProviderId,
        nativeAcpSessionId: 'any-session-uuid',
      );
      final result = evaluateTerminalDemoteEligibility(
        window: anyWindow,
        session: _makeSession(
          providerId: kAcpAnyAgentProviderId,
          acpSessionId: 'any-session-uuid',
          configOptions: const [
            AcpSelectConfigOption(
              id: kAcpAnyAgentModelOptionId,
              name: 'Model',
              currentValue: 'codex/o3',
            ),
          ],
        ),
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isTrue);
      expect(result.tool, AgentLaunchTool.codex);
      expect(result.wireToolId, 'codex');
    });

    test('prefers current any-agent model option over adopted prefix after handoff', () {
      const anyAgentWindow = TmuxWindow(
        index: 0,
        id: '@3',
        name: 'Any Agent',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: kAcpAnyAgentProviderId,
        nativeAcpSessionId: 'hermes~11111111-1111-4111-8111-111111111111',
      );
      final result = evaluateTerminalDemoteEligibility(
        window: anyAgentWindow,
        session: _makeSession(
          providerId: kAcpAnyAgentProviderId,
          acpSessionId: 'hermes~11111111-1111-4111-8111-111111111111',
          configOptions: const [
            AcpSelectConfigOption(
              id: kAcpAnyAgentModelOptionId,
              name: 'Model',
              currentValue: 'codex/o3',
            ),
          ],
        ),
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isTrue);
      expect(result.tool, AgentLaunchTool.codex);
      expect(result.wireToolId, 'codex');
      expect(
        result.acpSessionId,
        'hermes~11111111-1111-4111-8111-111111111111',
      );
    });

    test('disables while a response turn is streaming', () {
      final result = evaluateTerminalDemoteEligibility(
        window: claudeNativeWindow,
        session: _makeSession(
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: '22222222-2222-4222-8222-222222222222',
          promptStatus: AcpPromptStatus.streaming,
        ),
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isFalse);
      expect(result.disabledReason, contains('finish its current turn'));
    });

    test('disables for non-resumable built-in agents like Hermes', () {
      const hermesWindow = TmuxWindow(
        index: 0,
        id: '@2',
        name: 'Hermes',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: AcpBuiltinProviderIds.hermes,
        nativeAcpSessionId: 'hermes-1',
      );
      final result = evaluateTerminalDemoteEligibility(
        window: hermesWindow,
        session: null,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isFalse);
      expect(result.disabledReason, contains('does not support resuming'));
    });

    test('disables for custom providers', () {
      const customWindow = TmuxWindow(
        index: 0,
        id: '@2',
        name: 'My Custom Agent',
        isActive: true,
        nativeAcpBridgeId: '0123456789abcdef0123456789abcdef',
        nativeAcpProviderId: 'custom:my-agent',
        nativeAcpSessionId: 'sess-1',
      );
      final result = evaluateTerminalDemoteEligibility(
        window: customWindow,
        session: null,
        isMonkeyMux: true,
        serverSupportsPromoteDemote: true,
      );
      expect(result.canDemote, isFalse);
      expect(result.disabledReason, contains('Custom providers'));
    });
  });
}
