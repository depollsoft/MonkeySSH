// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_copilot_fusion.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';

// Entries as Copilot CLI 1.0.129 lists them over ACP.
const _fusion = (id: 'auto', description: 'Let Copilot pick the best model');
const _hosted = (
  id: 'claude-sonnet-5.5',
  description: 'Versatile · Medium cost',
);
const _saved = (
  id: 'cliproxyapi/codex/gpt-6.2-sol',
  description: 'Codex · GPT 6.2 Sol',
);
const _fromEnvironment = (id: 'llama3', description: 'llama3');

typedef _Model = ({String id, String description});

/// Registers tests for listing Copilot Fusion only where Copilot can run it.
void registerAcpCopilotFusionTests() {
  group('unavailable Copilot Fusion', () {
    List<AcpConfigValue> values(List<_Model> models) => [
      for (final model in models)
        AcpConfigValue(
          value: model.id,
          name: model.id,
          description: model.description,
        ),
    ];

    /// The ids left in the config option, after checking that the legacy
    /// model list comes out the same.
    List<String> offered(
      List<_Model> models, {
      String? current,
      String providerId = AcpBuiltinProviderIds.copilotCli,
    }) {
      final currentId = current ?? models.last.id;
      final option =
          withoutUnavailableCopilotFusion(providerId, [
                AcpSelectConfigOption(
                  id: 'model',
                  name: 'Model',
                  category: 'model',
                  currentValue: currentId,
                  options: values(models),
                ),
              ]).single
              as AcpSelectConfigOption;
      final legacy = withoutUnavailableCopilotFusionModel(
        providerId,
        AcpModelState(
          currentModelId: currentId,
          availableModels: [
            for (final model in models)
              AcpModelInfo(
                id: model.id,
                name: model.id,
                description: model.description,
              ),
          ],
        ),
      )!;
      final ids = [for (final value in option.options) value.value];
      expect([for (final model in legacy.availableModels) model.id], ids);
      expect(option.currentValue, currentId);
      expect(legacy.currentModelId, currentId);
      return ids;
    }

    test('is dropped when every other model is the user\'s own', () {
      expect(offered([_fusion, _saved]), [_saved.id]);
      expect(offered([_fusion, _fromEnvironment]), [_fromEnvironment.id]);
      expect(offered([_fusion, _saved, _fusion], current: _saved.id), [
        _saved.id,
      ]);
    });

    test('stays beside a model GitHub hosts', () {
      expect(offered([_fusion, _hosted]), [_fusion.id, _hosted.id]);
      expect(offered([_fusion, _hosted, _saved]), [
        _fusion.id,
        _hosted.id,
        _saved.id,
      ]);
    });

    test('stays when it is the only model or the one in use', () {
      expect(offered([_fusion]), [_fusion.id]);
      expect(offered([_fusion, _saved], current: _fusion.id), [
        _fusion.id,
        _saved.id,
      ]);
    });

    test("leaves another agent's auto model alone", () {
      expect(
        offered([_fusion, _saved], providerId: AcpBuiltinProviderIds.codex),
        [_fusion.id, _saved.id],
      );
    });

    test('is dropped from a grouped list, and only from the model option', () {
      final result = withoutUnavailableCopilotFusion(
        AcpBuiltinProviderIds.copilotCli,
        [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: _saved.id,
            groups: [
              AcpConfigValueGroup(
                id: 'copilot',
                name: 'Copilot',
                options: values([_fusion]),
              ),
              AcpConfigValueGroup(
                id: 'own',
                name: 'Own',
                options: values([_saved]),
              ),
            ],
          ),
          AcpSelectConfigOption(
            id: 'mode',
            name: 'Mode',
            category: 'mode',
            currentValue: 'a/b',
            options: values([_fusion, (id: 'a/b', description: '')]),
          ),
        ],
      ).cast<AcpSelectConfigOption>();
      expect(result.first.offers(_fusion.id), isFalse);
      expect(result.first.offers(_saved.id), isTrue);
      expect(result.last.offers(_fusion.id), isTrue);
    });
  });
}
