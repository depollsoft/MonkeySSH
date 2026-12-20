import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/presentation/models/acp_provider_chat_adapter.dart';
import 'package:monkeyssh/presentation/models/acp_select_choice_groups.dart';

void main() {
  group('acpSelectConfigChoices', () {
    test('keeps item name as label and preserves explicit group metadata', () {
      const option = AcpSelectConfigOption(
        id: 'model',
        name: 'Model',
        category: 'model',
        currentValue: 'codex:gpt-6.2',
        groups: [
          AcpConfigValueGroup(
            id: 'codex',
            name: 'ChatGPT or Codex Subscription',
            options: [
              AcpConfigValue(value: 'codex:gpt-6.2', name: 'gpt-6.2'),
              AcpConfigValue(value: 'codex:gpt-6.2-mini', name: 'gpt-6.2-mini'),
            ],
          ),
        ],
      );

      final choices = acpSelectConfigChoices(option, inferModelGroups: true);
      expect(choices, hasLength(2));
      expect(choices.first.label, 'gpt-6.2');
      expect(choices.first.name, 'gpt-6.2');
      expect(choices.first.group, 'ChatGPT or Codex Subscription');
    });

    test('infers provider groups for repeated Provider · Model flat lists', () {
      const state = AcpModelState(
        currentModelId: 'openai-codex:gpt-6.2-codex',
        availableModels: [
          AcpModelInfo(
            id: 'openai-codex:gpt-6.2-codex',
            name: 'ChatGPT or Codex Subscription · gpt-6.2-codex',
            description: 'Provider: ChatGPT or Codex Subscription • current',
          ),
          AcpModelInfo(
            id: 'openai-codex:gpt-6.2-codex-mini',
            name: 'ChatGPT or Codex Subscription · gpt-6.2-codex-mini',
            description: 'Provider: ChatGPT or Codex Subscription',
          ),
          AcpModelInfo(
            id: 'custom:local-llama',
            name: 'local-llama',
            description: 'Local Ollama endpoint',
          ),
        ],
      );

      final choices = acpLegacyModelChoices(state);
      expect(choices[0].group, 'ChatGPT or Codex Subscription');
      expect(choices[0].label, 'gpt-6.2-codex');
      expect(choices[0].name, 'gpt-6.2-codex');
      expect(choices[0].description, isNull);
      expect(choices[1].group, 'ChatGPT or Codex Subscription');
      expect(choices[1].label, 'gpt-6.2-codex-mini');
      expect(choices[1].description, isNull);
      expect(choices[2].group, isNull);
      expect(choices[2].label, 'local-llama');
      expect(choices[2].description, 'Local Ollama endpoint');
    });

    test('does not split standalone labels that happen to contain a dot', () {
      const state = AcpModelState(
        currentModelId: 'fast',
        availableModels: [
          AcpModelInfo(id: 'fast', name: 'Claude 4 · Fast'),
          AcpModelInfo(id: 'opus', name: 'Claude Opus 4.6'),
        ],
      );

      final choices = acpLegacyModelChoices(state);
      expect(choices[0].group, isNull);
      expect(choices[0].label, 'Claude 4 · Fast');
      expect(choices[1].group, isNull);
      expect(choices[1].label, 'Claude Opus 4.6');
    });

    test(
      'promotes singleton groups when every flat item uses prefix · name',
      () {
        const state = AcpModelState(
          currentModelId: 'a',
          availableModels: [
            AcpModelInfo(id: 'a', name: 'OpenAI · gpt-6.2'),
            AcpModelInfo(id: 'b', name: 'Anthropic · claude-opus-4-6'),
          ],
        );

        final choices = acpLegacyModelChoices(state);
        expect(choices[0].group, 'OpenAI');
        expect(choices[0].label, 'gpt-6.2');
        expect(choices[1].group, 'Anthropic');
        expect(choices[1].label, 'claude-opus-4-6');
      },
    );

    test('keeps non-redundant descriptions on inferred grouped choices', () {
      const state = AcpModelState(
        currentModelId: 'a',
        availableModels: [
          AcpModelInfo(
            id: 'a',
            name: 'OpenAI · gpt-6.2',
            description: 'High reasoning',
          ),
          AcpModelInfo(
            id: 'b',
            name: 'OpenAI · gpt-6.2-mini',
            description: 'Fast everyday coding',
          ),
        ],
      );

      final choices = acpLegacyModelChoices(state);
      expect(choices[0].description, 'High reasoning');
      expect(choices[1].description, 'Fast everyday coding');
    });
  });

  group('groupAcpChoices', () {
    AcpQuickChoice grouped(String group, int i) => AcpQuickChoice(
      value: '$group/$i',
      label: 'model-$i',
      group: group,
      name: 'model-$i',
    );

    test('keeps a single large group non-collapsible', () {
      final sections = groupAcpChoices([
        for (var i = 1; i <= 20; i++)
          grouped('ChatGPT or Codex Subscription', i),
      ]);
      expect(sections.ungrouped, isEmpty);
      expect(sections.groups, hasLength(1));
      expect(sections.collapsible, isFalse);
    });

    test(
      'keeps multiple small groups non-collapsible at or below threshold',
      () {
        final sections = groupAcpChoices([
          for (var i = 1; i <= 6; i++) grouped('OpenAI', i),
          for (var i = 1; i <= 6; i++) grouped('Anthropic', i),
        ]);
        expect(sections.groups, hasLength(2));
        expect(sections.collapsible, isFalse);
      },
    );

    test('collapses multiple groups above threshold', () {
      final sections = groupAcpChoices([
        for (var i = 1; i <= 7; i++) grouped('OpenAI', i),
        for (var i = 1; i <= 6; i++) grouped('Anthropic', i),
      ]);
      expect(sections.groups, hasLength(2));
      expect(sections.collapsible, isTrue);
    });
  });
}
