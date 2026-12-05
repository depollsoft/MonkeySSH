import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_provider_chat_adapter.dart';
import 'package:monkeyssh/presentation/screens/acp_quick_selectors.dart';

import '../../support/fake_acp_session_manager.dart';

/// Registers tests from agent_chat_screen_test.dart.
void registerPresentationScreensAgentChatScreenTests() {
  group('agent_chat_screen', () {
    late List<(String, Object)> selected;
    setUp(() => selected = []);
    List<AcpQuickSelectorData> selectors(
      AcpSessionState session, {
      List<String>? scope,
      String? fusionTier,
      AcpProviderChatState? providerChatState,
      AcpStopReason promptStopReason = AcpStopReason.endTurn,
    }) {
      final state =
          providerChatState ??
          switch (session.key.providerId) {
            AcpBuiltinProviderIds.pi => PiAcpProviderChatState(
              enabledModelPatterns: scope,
            ),
            AcpBuiltinProviderIds.copilotCli => CopilotAcpProviderChatState(
              fusionTier: fusionTier,
            ),
            _ => null,
          };
      return buildAcpQuickSelectors(
        session,
        providerId: session.key.providerId,
        providerChatState: state,
        setConfigOption: (id, value) async => selected.add((id, value)),
        setModel: (value) async => selected.add(('model', value)),
        setMode: (value) async => selected.add(('mode', value)),
        setAutoApprovePermissions: ({required enabled}) async =>
            selected.add(('autoApprove', enabled)),
        sendPrompt: (command) async {
          selected.add(('prompt', command));
          return promptStopReason;
        },
      );
    }

    group('Copilot Fusion', () {
      // Copilot CLI 1.0.117 offers Fusion as "Auto" and drops its effort
      // option while that model is selected.
      AcpSessionState copilot({
        String model = 'auto',
        String providerId = AcpBuiltinProviderIds.copilotCli,
        List<AcpAvailableCommand> commands = const [
          AcpAvailableCommand(name: 'model', description: ''),
        ],
      }) => fakeAcpSession(
        key: fakeAcpKey(providerId: providerId),
        availableCommands: commands,
        configOptions: [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: model,
            options: const [
              AcpConfigValue(
                value: 'auto',
                name: 'Auto',
                description: 'Let Copilot pick the best model',
              ),
              AcpConfigValue(value: 'claude-sonnet-5.5', name: 'Sonnet'),
            ],
          ),
        ],
      );

      test('names the Auto model and offers its tiers', () async {
        final copilotState = CopilotAcpProviderChatState();
        final result = selectors(copilot(), providerChatState: copilotState);
        expect(result.map((item) => item.label), [
          'Model',
          'Fusion tier',
          'Permission',
        ]);
        expect(result.first.currentValue, 'auto');
        expect(result.first.choices.map((choice) => choice.label), [
          'Copilot Fusion',
          'Sonnet',
        ]);
        final tier = result[1];
        expect(tier.currentValue, isEmpty);
        expect(tier.choices.map((choice) => (choice.value, choice.label)), [
          ('standard', 'Standard'),
          ('high', 'High'),
          ('max', 'Max'),
        ]);
        await tier.onSelected('max');
        await result.first.onSelected('claude-sonnet-5.5');
        expect(selected, [
          ('prompt', '/model fusion max'),
          ('model', 'claude-sonnet-5.5'),
        ]);
        expect(copilotState.fusionTier, 'max');
        expect(copilotFusionTierCommand('max'), '/model fusion max');
      });

      test('names Auto and offers tiers with legacy modelState too', () async {
        final copilotState = CopilotAcpProviderChatState();
        final session = fakeAcpSession(
          key: fakeAcpKey(),
          availableCommands: const [
            AcpAvailableCommand(name: 'model', description: ''),
          ],
          modelState: const AcpModelState(
            currentModelId: 'auto',
            availableModels: [
              AcpModelInfo(
                id: 'auto',
                name: 'Auto',
                description: 'Let Copilot pick the best model',
              ),
              AcpModelInfo(id: 'claude-sonnet-5.5', name: 'Sonnet'),
            ],
          ),
        );
        final result = selectors(session, providerChatState: copilotState);
        expect(result.map((item) => item.label), [
          'Model',
          'Fusion tier',
          'Permission',
        ]);
        expect(result.first.choices.map((choice) => choice.label), [
          'Copilot Fusion',
          'Sonnet',
        ]);
        await result[1].onSelected('high');
        expect(selected, [('prompt', '/model fusion high')]);
        expect(copilotState.fusionTier, 'high');
      });

      test(
        'does not record fusion tier when the slash command is cancelled',
        () async {
          final copilotState = CopilotAcpProviderChatState(
            fusionTier: 'standard',
          );
          final result = selectors(
            copilot(),
            providerChatState: copilotState,
            promptStopReason: AcpStopReason.cancelled,
          );
          await expectLater(result[1].onSelected('max'), throwsStateError);
          expect(copilotState.fusionTier, 'standard');
        },
      );

      test('shows the tier chosen in this chat', () {
        final result = selectors(copilot(), fusionTier: 'high');
        expect(result[1].currentValue, 'high');
      });

      test('holds tier changes during a turn', () {
        expect(selectors(copilot())[1].enabled, isTrue);
        final busy = copilot().copyWith(
          promptStatus: AcpPromptStatus.streaming,
        );
        final result = selectors(busy);
        expect(result[1].enabled, isFalse);
        expect(result.first.enabled, isTrue);
      });

      test('offers no tier for another model', () {
        final result = selectors(copilot(model: 'claude-sonnet-5.5'));
        expect(result.map((item) => item.label), ['Model', 'Permission']);
        expect(result.first.choices.first.label, 'Copilot Fusion');
      });

      test('offers no tier when Copilot has no model command', () {
        final result = selectors(copilot(commands: const []));
        expect(result.map((item) => item.label), ['Model', 'Permission']);
      });

      test("leaves another agent's Auto model alone", () {
        final result = selectors(
          copilot(providerId: AcpBuiltinProviderIds.codex),
        );
        expect(result.map((item) => item.label), ['Model', 'Permission']);
        expect(result.first.choices.first.label, 'Auto');
      });
    });

    test('empty sessions expose the fallback permission choices', () async {
      final result = selectors(fakeAcpSession());
      expect(result.map((item) => item.label), ['Permission']);
      expect(result.single.currentValue, 'ask');
      expect(
        result.single.choices.map((choice) => (choice.value, choice.label)),
        [
          ('ask', 'Ask'),
          ('autoAcceptEdits', 'Auto-accept edits'),
          ('yolo', 'YOLO'),
        ],
      );
      await result.single.onSelected('yolo');
      expect(selected, [('autoApprove', true)]);
    });

    test(
      'legacy effort retains the mode callback and exact identifiers',
      () async {
        final result = selectors(
          fakeAcpSession(
            modeState: const AcpSessionModeState(
              currentModeId: 'medium',
              availableModes: [
                AcpSessionMode(id: 'low', name: 'Low'),
                AcpSessionMode(id: 'medium', name: 'Medium'),
                AcpSessionMode(id: 'high', name: 'High'),
              ],
            ),
          ),
        );
        expect(result.map((item) => item.label), ['Effort', 'Permission']);
        expect(result.first.currentValue, 'medium');
        expect(result.first.choices.map((choice) => choice.label), [
          'Low',
          'Medium',
          'High',
        ]);
        await result.first.onSelected('high');
        expect(selected, [('mode', 'high')]);
      },
    );

    test(
      'generic effort and provider permission options keep their callbacks',
      () async {
        final result = selectors(
          fakeAcpSession(
            configOptions: const [
              AcpSelectConfigOption(
                id: 'session-mode',
                name: 'Mode',
                category: 'mode',
                currentValue: 'medium',
                options: [
                  AcpConfigValue(value: 'low', name: 'Low'),
                  AcpConfigValue(value: 'medium', name: 'Medium'),
                  AcpConfigValue(value: 'high', name: 'High'),
                ],
              ),
              AcpSelectConfigOption(
                id: 'approval-mode',
                name: 'Permission',
                currentValue: 'yolo',
                options: [
                  AcpConfigValue(value: 'yolo', name: 'YOLO'),
                  AcpConfigValue(value: 'plan', name: 'Plan only'),
                ],
              ),
              AcpSelectConfigOption(
                id: 'fast',
                name: 'Fast mode',
                category: 'model_config',
                currentValue: 'off',
                options: [
                  AcpConfigValue(value: 'off', name: 'Off'),
                  AcpConfigValue(value: 'on', name: 'On'),
                ],
              ),
            ],
          ),
        );
        expect(result.map((item) => item.label), [
          'Effort',
          'Permission',
          'Fast mode',
        ]);
        expect(result[1].choices.map((choice) => choice.label), [
          'YOLO',
          'Plan only',
        ]);
        await result[0].onSelected('high');
        await result[1].onSelected('plan');
        await result[2].onSelected('on');
        expect(selected, [
          ('session-mode', 'high'),
          ('approval-mode', 'plan'),
          ('fast', 'on'),
        ]);
      },
    );

    test('Pi scope retains the current model and partitions other choices in order', () {
      final session = fakeAcpSession(
        key: fakeAcpKey(providerId: AcpBuiltinProviderIds.pi),
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'openai/gpt-5',
            options: [
              AcpConfigValue(
                value: 'anthropic/claude-sonnet',
                name: 'anthropic/Claude Sonnet',
              ),
              AcpConfigValue(value: 'openai/gpt-5', name: 'openai/GPT-5'),
              AcpConfigValue(
                value: 'google/gemini-pro',
                name: 'google/Gemini Pro',
              ),
            ],
          ),
        ],
      );
      final model = selectors(session, scope: ['anthropic/*:high']).first;
      expect(model.choices.map((choice) => choice.value), [
        'openai/gpt-5',
        'anthropic/claude-sonnet',
      ]);
      expect(model.hiddenChoices.map((choice) => choice.value), [
        'google/gemini-pro',
      ]);
      expect(selectors(session).first.choices, hasLength(3));
    });

    test('drops selectors that offer no other choice', () {
      final session = fakeAcpSession(
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'gpt',
            options: [AcpConfigValue(value: 'gpt', name: 'GPT')],
          ),
          AcpSelectConfigOption(
            id: 'effort',
            name: 'Reasoning effort',
            category: 'thought',
            currentValue: 'high',
            options: [
              AcpConfigValue(value: 'low', name: 'Low'),
              AcpConfigValue(value: 'high', name: 'High'),
            ],
          ),
          // One choice that is not the current value is still a choice.
          AcpSelectConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: 'unknown',
            options: [AcpConfigValue(value: 'agent', name: 'Agent')],
          ),
        ],
      );
      expect(selectors(session).map((item) => item.label), [
        'Effort',
        'Mode',
        'Permission',
      ]);
    });

    test('keeps a scoped Pi model selector with only hidden alternatives', () {
      final session = fakeAcpSession(
        key: fakeAcpKey(providerId: AcpBuiltinProviderIds.pi),
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'anthropic/claude-sonnet',
            options: [
              AcpConfigValue(value: 'anthropic/claude-sonnet', name: 'Sonnet'),
              AcpConfigValue(value: 'openai/gpt-5', name: 'GPT-5'),
            ],
          ),
        ],
      );
      final model = selectors(session, scope: ['anthropic/*']).first;
      expect(model.label, 'Model');
      expect(model.choices, hasLength(1));
      expect(model.hiddenChoices, hasLength(1));
    });
  });
}
