import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/agent_usage_rings.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_usage_parser.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/push/push_notification_text.dart';
import 'package:monkeyssh/domain/services/shell_quoting.dart';
import 'package:monkeyssh/domain/services/telemetry_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/powershell_test_helpers.dart';
import '../../helpers/telemetry_test_fakes.dart';

/// Registers tests for [agentCatalog] and cross-boundary contract parity.
void registerDomainModelsAgentCatalogTests() {
  group('agent_catalog', () {
    test('matches docs/agent-contract.json across all 11 built-in agents', () {
      final contract = jsonDecode(
        File('docs/agent-contract.json').readAsStringSync(),
      ) as Map<String, Object?>;
      expect(contract['schemaVersion'], 1);
      expect(contract['anyAgentProviderId'], kAgentAnyProviderId);
      expect(contract['anyAgentProviderId'], kAcpAnyAgentProviderId);
      expect(contract['steeringMinVersions'], kAgentAcpSteeringMinVersions);
      expect(contract['piUsageProviders'], kPiUsageProviders);

      final agents = (contract['agents']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(agents, hasLength(AgentLaunchTool.values.length));
      expect(agentCatalog, hasLength(AgentLaunchTool.values.length));
      expect(pushAgentLabels, hasLength(agents.length));

      final builtinProvidersById = {
        for (final provider in acpBuiltinProviders) provider.id: provider,
      };
      expect(builtinProvidersById, hasLength(agents.length));

      // Built-in provider ID constants stay identical to the catalog entries.
      const canonicalProviderIds = <AgentLaunchTool, String>{
        AgentLaunchTool.claudeCode: AcpBuiltinProviderIds.claudeAgent,
        AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
        AgentLaunchTool.codex: AcpBuiltinProviderIds.codex,
        AgentLaunchTool.openCode: AcpBuiltinProviderIds.openCode,
        AgentLaunchTool.antigravity: AcpBuiltinProviderIds.antigravity,
        AgentLaunchTool.cursorAgent: AcpBuiltinProviderIds.cursorAgent,
        AgentLaunchTool.pi: AcpBuiltinProviderIds.pi,
        AgentLaunchTool.hermes: AcpBuiltinProviderIds.hermes,
        AgentLaunchTool.openclaw: AcpBuiltinProviderIds.openClaw,
        AgentLaunchTool.grokBuild: AcpBuiltinProviderIds.grokBuild,
        AgentLaunchTool.museCode: AcpBuiltinProviderIds.museCode,
      };
      expect(canonicalProviderIds, hasLength(AgentLaunchTool.values.length));
      for (final MapEntry(:key, :value) in canonicalProviderIds.entries) {
        expect(
          identical(agentDescriptorFor(key).identity.acpProviderId, value),
          isTrue,
        );
      }

      final checkedAt = DateTime.utc(2026, 12);
      for (var index = 0; index < agents.length; index++) {
        final entry = agents[index];
        final descriptor = agentCatalog[index];
        final identity = descriptor.identity;
        final wireId = entry['wireId']! as String;
        final usageId = entry['usageId']! as String;
        final acpProviderId = entry['acpProviderId']! as String;
        final pushLabel = entry['pushLabel']! as String;

        expect(identity.tool.name, entry['dartToolName']);
        expect(identity.wireId, wireId);
        expect(identity.usageId, usageId);
        expect(identity.handoffId, entry['handoffId']);
        expect(identity.acpProviderId, acpProviderId);
        expect(identity.label, entry['label']);
        expect(identity.pushLabel, pushLabel);
        expect(identity.candidateCommandNames, entry['commandNames']);
        expect(identity.titleAliases, entry['titleAliases']);
        expect(identity.stateDirectorySubpaths, isNotEmpty);

        // Push labels & lookup parity.
        expect(pushAgentLabels[wireId], pushLabel);
        expect(agentDescriptorForWireId(wireId), same(descriptor));
        expect(agentDescriptorForUsageId(usageId), same(descriptor));
        expect(
          agentDescriptorForHandoffId(identity.handoffId),
          same(descriptor),
        );
        expect(
          agentDescriptorForAcpProviderId(acpProviderId),
          same(descriptor),
        );
        expect(
          agentDescriptorForStorageName(identity.tool.name),
          same(descriptor),
        );
        expect(agentDescriptorForLabel(identity.label), same(descriptor));

        // Usage parser accepts every canonical usage ID.
        final parsed = parseAgentUsageOutput(
          '__monkeyssh_usage__=${jsonEncode({
            'id': usageId,
            'status': 'available',
            'windows': [
              {'label': '5 hours', 'usedPercent': 25},
            ],
          })}',
          checkedAt: checkedAt,
        );
        expect(parsed[usageId]?.status, AgentUsageStatus.available);

        // Built-in ACP provider parity.
        final provider = builtinProvidersById[acpProviderId];
        expect(provider, isNotNull, reason: 'missing provider $acpProviderId');
        expect(provider!.tool, identity.tool);
        expect(provider.label, identity.effectiveAcpLabel);
        final arguments = (entry['acpArguments']! as List<Object?>)
            .cast<String>();
        expect(provider.launchCommand.arguments, arguments, reason: wireId);
        expect(
          applyAcpAgentLaunchSettings(
            provider: provider,
            command: provider.launchCommand,
            startInYoloMode: true,
          ).arguments,
          [if (entry['acpYoloFlag'] case final String flag) flag, ...arguments],
          reason: wireId,
        );
        expect(provider.telemetryCategory, identity.acpTelemetryCategory);
        expect(
          provider.executableProbe.candidateExecutableNames,
          identity.acpCandidateExecutableNames,
        );
      }

      // Unknown usage ID is still rejected.
      expect(
        parseAgentUsageOutput(
          '__monkeyssh_usage__=${jsonEncode({
            'id': 'gemini',
            'status': 'available',
            'windows': [
              {'label': '5 hours', 'usedPercent': 25},
            ],
          })}',
          checkedAt: checkedAt,
        ),
        isEmpty,
      );
    });

    test('docs/push-notification-vectors.json covers all 11 agents', () {
      final vectors = jsonDecode(
        File('docs/push-notification-vectors.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final text = vectors['text']! as Map<String, Object?>;
      final cases = (text['cases']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final coveredAgents = cases
          .map((vector) => vector['agent'])
          .whereType<String>()
          .toSet();
      for (final descriptor in agentCatalog) {
        expect(
          coveredAgents,
          contains(descriptor.identity.wireId),
          reason: 'missing push vector for ${descriptor.identity.wireId}',
        );
      }
    });

    test('keeps Cursor bare agent alias ACP-only and rejects Gemini', () {
      expect(agentLaunchToolForCommandName('agent'), isNull);
      expect(agentLaunchToolForCommandText('agent --force'), isNull);
      expect(
        agentLaunchToolForCommandName('cursor-agent'),
        AgentLaunchTool.cursorAgent,
      );
      expect(
        agentDescriptorFor(AgentLaunchTool.cursorAgent)
            .identity
            .acpCandidateExecutableNames,
        containsAll(['cursor-agent', 'agent']),
      );
      expect(agentLaunchToolForCommandName('gemini'), isNull);
      expect(agentDescriptorForMetadata('gemini'), isNull);
    });

    test('derives remote POSIX and Windows PATH fragments from catalog', () {
      expect(remoteFastPathPrefix, contains(r'$HOME/.opencode/bin'));
      expect(remoteFastPathPrefix, contains(r'$HOME/.grok/bin'));
      expect(remoteProfileSourcingPrefix, contains(r'$HOME/.grok/bin'));
      expect(powerShellProfilePathPreamble, contains(r'Programs\muse'));
    });

    test('AgentRuntimeDefinition.usageId resolves from catalog', () {
      const cursorRuntime = AgentRuntimeDefinition(
        id: 'cli:cursor',
        label: 'Cursor Agent',
        kind: AgentRuntimeKind.cli,
        tool: AgentLaunchTool.cursorAgent,
        executableNames: ['cursor-agent'],
      );
      const customRuntime = AgentRuntimeDefinition(
        id: 'cli:custom',
        label: 'Custom',
        kind: AgentRuntimeKind.cli,
        executableNames: ['custom'],
      );
      expect(cursorRuntime.usageId, 'cursor');
      expect(customRuntime.usageId, isNull);
    });

    test(
      'TmuxWindow.displayAgentTool unifies native ACP and terminal panes',
      () {
        const nativeBuiltin = TmuxWindow(
          index: 0,
          name: 'Refactor plan',
          isActive: true,
          nativeAcpBridgeId: 'bridge-1',
          nativeAcpProviderId: 'builtin:cursor-agent-acp',
        );
        const nativeAnyAgent = TmuxWindow(
          index: 1,
          name: 'Claude refactor',
          isActive: false,
          nativeAcpBridgeId: 'bridge-2',
          nativeAcpProviderId: kAgentAnyProviderId,
        );
        const nativeCustom = TmuxWindow(
          index: 2,
          name: 'Codex review',
          isActive: false,
          nativeAcpBridgeId: 'bridge-3',
          nativeAcpProviderId: 'custom:my-agent',
        );
        const terminalPane = TmuxWindow(
          index: 3,
          name: 'dev',
          isActive: false,
          currentCommand: 'grok',
        );
        const unsupportedPane = TmuxWindow(
          index: 4,
          name: 'Claude notes',
          isActive: false,
          hasUnsupportedAgentTool: true,
        );

        expect(nativeBuiltin.displayAgentTool, AgentLaunchTool.cursorAgent);
        expect(nativeAnyAgent.displayAgentTool, isNull);
        expect(nativeCustom.displayAgentTool, isNull);
        expect(terminalPane.displayAgentTool, AgentLaunchTool.grokBuild);
        expect(unsupportedPane.displayAgentTool, isNull);
      },
    );

    test(
      'ToolSessionInfo.tool resolves typed tools while keeping toolName',
      () {
        for (final descriptor in agentCatalog) {
          final info = ToolSessionInfo(
            toolName: descriptor.identity.label,
            sessionId: 'sess-1',
          );
          expect(info.tool, descriptor.tool);
          expect(info.toolName, descriptor.identity.label);
        }
        expect(
          const ToolSessionInfo(toolName: 'Claude Agent', sessionId: 's').tool,
          AgentLaunchTool.claudeCode,
        );
        expect(
          const ToolSessionInfo(toolName: 'cursor-agent', sessionId: 's').tool,
          AgentLaunchTool.cursorAgent,
        );
        expect(
          const ToolSessionInfo(toolName: 'Gemini CLI', sessionId: 's').tool,
          isNull,
        );
      },
    );

    test('usageModelProviderForSession gates on AgentUsageSpec', () {
      final now = DateTime.utc(2026, 12);
      AcpSessionState session({
        required String providerId,
        String? model,
        String? selection,
      }) => AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: providerId,
          bridgeId: 'b',
          acpSessionId: 's',
        ),
        providerLabel: 'Agent',
        cwd: '/work',
        status: AcpConnectionStatus.ready,
        createdAt: now,
        lastActivityAt: now,
        modelState: model == null ? null : AcpModelState(currentModelId: model),
        configOptions: [
          if (selection != null)
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: selection,
            ),
        ],
      );

      expect(
        usageModelProviderForSession(
          session(
            providerId: AcpBuiltinProviderIds.pi,
            model: 'anthropic/claude',
            selection: 'openai-codex/gpt',
          ),
        ),
        'openai-codex',
      );
      expect(
        usageModelProviderForSession(
          session(
            providerId: AcpBuiltinProviderIds.claudeAgent,
            model: 'anthropic/claude',
          ),
        ),
        isNull,
      );
      expect(
        usageModelProviderForSession(
          session(providerId: kAgentAnyProviderId, model: 'anthropic/claude'),
        ),
        isNull,
      );
      expect(usageModelProviderForSession(null), isNull);
    });

    test(
      'buildAgentResumeCommand supports Windows PowerShell env wrapping',
      () {
        final openCodeYolo = buildAgentResumeCommand(
          AgentLaunchTool.openCode,
          'ses_saved',
          startInYoloMode: true,
          windows: true,
        );
        expect(
          decodeEncodedPowerShell(openCodeYolo),
          r"""$env:OPENCODE_PERMISSION='{"*":"allow"}'; & 'opencode' --auto --session 'ses_saved'""",
        );

        final openCodePlain = buildAgentResumeCommand(
          AgentLaunchTool.openCode,
          'ses_saved',
          windows: true,
        );
        expect(
          decodeEncodedPowerShell(openCodePlain),
          "& 'opencode' --session 'ses_saved'",
        );

        final openCodeContinue = buildAgentResumeCommand(
          AgentLaunchTool.openCode,
          '_continue',
          startInYoloMode: true,
          windows: true,
        );
        expect(
          decodeEncodedPowerShell(openCodeContinue),
          r'''$env:OPENCODE_PERMISSION='{"*":"allow"}'; & 'opencode' --auto --continue''',
        );

        expect(
          buildAgentResumeCommand(
            AgentLaunchTool.claudeCode,
            'sess-123',
            startInYoloMode: true,
            windows: true,
          ),
          'claude --dangerously-skip-permissions --resume "sess-123"',
        );
        expect(
          buildAgentResumeCommand(
            AgentLaunchTool.museCode,
            '_continue',
            startInYoloMode: true,
            windows: true,
          ),
          'muse --yolo resume --last',
        );

        final openCode2Windows = buildAgentResumeCommand(
          AgentLaunchTool.openCode,
          'ses_saved',
          startInYoloMode: true,
          windows: true,
          executable: 'opencode2',
        );
        expect(
          decodeEncodedPowerShell(openCode2Windows),
          r"""$env:OPENCODE_PERMISSION='{"*":"allow"}'; & 'opencode2' --auto --session 'ses_saved'""",
        );
        expect(
          buildAgentToolCommand(
            AgentLaunchTool.copilotCli,
            executable: 'github-copilot',
          ),
          "'github-copilot'",
        );
        expect(
          buildAgentToolCommand(
            AgentLaunchTool.copilotCli,
            windows: true,
            executable: 'github-copilot',
          ),
          'github-copilot',
        );
        expect(
          buildAgentResumeCommand(
            AgentLaunchTool.copilotCli,
            'sess-123',
            executable: 'github-copilot',
          ),
          "'github-copilot' --resume 'sess-123'",
        );
        expect(
          buildAgentResumeCommand(
            AgentLaunchTool.copilotCli,
            'sess-123',
            windows: true,
            executable: 'github-copilot',
          ),
          'github-copilot --resume "sess-123"',
        );
      },
    );

    test('needsExecutableProbe is true for multi-candidate and shadowed-path tools', () {
      for (final descriptor in agentCatalog) {
        final expected =
            descriptor.identity.preserveResolvedExecutablePath ||
            descriptor.identity.candidateCommandNames.length > 1 ||
            descriptor.identity.candidateCommandNames.first !=
                descriptor.identity.commandName;
        expect(
          descriptor.tool.needsExecutableProbe,
          expected,
          reason: 'mismatch for ${descriptor.tool.name}',
        );
      }
      expect(AgentLaunchTool.copilotCli.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.openCode.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.claudeCode.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.codex.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.antigravity.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.hermes.needsExecutableProbe, isTrue);
      expect(AgentLaunchTool.cursorAgent.needsExecutableProbe, isTrue);
    });

    test('preserves absolute Cursor executable paths across POSIX and Windows launch and resume', () {
      expect(
        buildAgentToolCommand(
          AgentLaunchTool.cursorAgent,
          startInYoloMode: true,
          executable: '/Users/my user/.local/bin/cursor-agent',
        ),
        "'/Users/my user/.local/bin/cursor-agent' --force",
      );
      expect(
        buildAgentResumeCommand(
          AgentLaunchTool.cursorAgent,
          'chat-42',
          startInYoloMode: true,
          executable: '/Users/dev/.local/bin/cursor-agent',
        ),
        "'/Users/dev/.local/bin/cursor-agent' --force --resume 'chat-42'",
      );
      final winLaunch = buildAgentToolCommand(
        AgentLaunchTool.cursorAgent,
        startInYoloMode: true,
        windows: true,
        executable: 'C:/Users/dev/.local/bin/cursor-agent.cmd',
      );
      expect(
        decodeEncodedPowerShell(winLaunch),
        r"& 'C:\Users\dev\.local\bin\cursor-agent.cmd' --force",
      );
      final winResume = buildAgentResumeCommand(
        AgentLaunchTool.cursorAgent,
        'chat-42',
        windows: true,
        executable: 'C:/Users/dev/.local/bin/cursor-agent.cmd',
      );
      expect(
        decodeEncodedPowerShell(winResume),
        r"& 'C:\Users\dev\.local\bin\cursor-agent.cmd' --resume 'chat-42'",
      );
    });

    test(
      'deprecates Cursor Agent in favor of Grok Build and maps agent-host',
      () {
        expect(AgentLaunchTool.cursorAgent.isDeprecated, isTrue);
        expect(
          AgentLaunchTool.cursorAgent.deprecatedReplacement,
          AgentLaunchTool.grokBuild,
        );
        expect(
          AgentLaunchTool.cursorAgent.deprecationNotice,
          contains('Grok Build'),
        );
        expect(
          AgentLaunchTool.activeDisplayOrder,
          isNot(contains(AgentLaunchTool.cursorAgent)),
        );
        expect(
          AgentLaunchTool.uiDisplayOrder,
          contains(AgentLaunchTool.cursorAgent),
        );
        expect(acpCursorAgentProvider.isDeprecated, isTrue);
        expect(acpGrokBuildProvider.isDeprecated, isFalse);
        final grokBinaryPattern = agentDescriptorFor(AgentLaunchTool.grokBuild)
            .identity
            .binaryNamePattern!;
        expect(grokBinaryPattern.hasMatch('agent-host'), isTrue);
        expect(
          grokBinaryPattern.hasMatch('agent-host-2.0.13-linux-x86_64'),
          isTrue,
        );
        expect(
          agentLaunchToolForCommandName('/home/dev/.grok/bin/cursor-agent'),
          AgentLaunchTool.grokBuild,
        );
        expect(
          agentLaunchToolForCommandText(
            '/home/dev/.grok/bin/cursor-agent --force',
          ),
          AgentLaunchTool.grokBuild,
        );
        expect(
          agentLaunchToolForCommandName('/home/dev/.grok/bin/agent'),
          AgentLaunchTool.grokBuild,
        );
        expect(
          agentLaunchToolForCommandName(
            r'C:\Users\My Name\.grok\bin\cursor-agent.exe',
          ),
          AgentLaunchTool.grokBuild,
        );
        expect(
          agentLaunchToolForCommandName('/usr/local/bin/cursor-agent'),
          AgentLaunchTool.cursorAgent,
        );
        expect(
          agentLaunchToolForCommandName(
            '/bin/echo /home/dev/.grok/bin/cursor-agent',
          ),
          isNull,
        );
      },
    );

    test(
      'TelemetryService allowlists all 11 agent labels and any_agent',
      () async {
        final analytics = FakeTelemetryAnalyticsClient();
        final service = TelemetryService(
          status: TelemetryServiceStatus.ready,
          collectionEnabled: true,
          diagnosticsLogger: const NoopDiagnosticsLogger(),
          analyticsClient: analytics,
          crashReporter: FakeTelemetryCrashReporter(),
        );

        for (final descriptor in agentCatalog) {
          await service.logAgentSessionsDetected(
            tool: descriptor.identity.label,
            sessionCount: 1,
            failed: false,
          );
        }
        await service.logAcpSessionOpened(
          providerCategory: kAgentAnyTelemetryCategory,
          isReconnect: false,
        );

        final toolEvents = analytics.events
            .where((event) => event.name == 'agent_sessions_detected')
            .map((event) => event.parameters['tool'])
            .toList();
        expect(toolEvents, hasLength(agentCatalog.length));
        expect(toolEvents, isNot(contains('unknown')));
        expect(
          analytics.events.last.parameters['provider_category'],
          'any_agent',
        );
      },
    );
  });
}
