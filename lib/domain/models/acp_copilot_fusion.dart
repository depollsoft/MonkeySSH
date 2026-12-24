import 'acp_active_model.dart';
import 'acp_agent_config_preferences.dart';
import 'acp_protocol.dart';
import 'agent_catalog.dart';

/// [options] without Copilot Fusion when Copilot CLI lists it but cannot run
/// it.
///
/// Fusion picks among the models GitHub hosts. Offline (`COPILOT_OFFLINE`), or
/// on a `COPILOT_PROVIDER_BASE_URL` provider, Copilot has none of those and
/// refuses the choice ("Auto is unavailable for this account"), yet it still
/// lists Fusion over ACP. ACP reports neither state, so this goes by the other
/// models listed: Fusion is dropped when all of them are the user's own.
List<AcpSessionConfigOption> withoutUnavailableCopilotFusion(
  String providerId,
  List<AcpSessionConfigOption> options,
) {
  if (providerId != AcpBuiltinProviderIds.copilotCli) return options;
  return [
    for (final option in options)
      if (option is AcpSelectConfigOption && isAcpModelConfigOption(option))
        _withoutUnavailableFusionValue(option)
      else
        option,
  ];
}

/// [models] without Copilot Fusion under the same rule as
/// [withoutUnavailableCopilotFusion], for the legacy ACP model list.
AcpModelState? withoutUnavailableCopilotFusionModel(
  String providerId,
  AcpModelState? models,
) {
  if (models == null ||
      providerId != AcpBuiltinProviderIds.copilotCli ||
      !_isFusionUnavailable(models.currentModelId, [
        for (final model in models.availableModels)
          (id: model.id, description: model.description),
      ])) {
    return models;
  }
  return AcpModelState(
    currentModelId: models.currentModelId,
    availableModels: List<AcpModelInfo>.unmodifiable(
      models.availableModels.where(
        (model) => model.id != kAcpCopilotFusionModelId,
      ),
    ),
    meta: models.meta,
    extensions: models.extensions,
  );
}

AcpSelectConfigOption _withoutUnavailableFusionValue(
  AcpSelectConfigOption option,
) {
  final unavailable = _isFusionUnavailable(option.currentValue, [
    for (final value in [
      ...option.options,
      for (final group in option.groups) ...group.options,
    ])
      (id: value.value, description: value.description),
  ]);
  if (!unavailable) return option;
  List<AcpConfigValue> withoutFusion(List<AcpConfigValue> values) =>
      List<AcpConfigValue>.unmodifiable(
        values.where((value) => value.value != kAcpCopilotFusionModelId),
      );
  return AcpSelectConfigOption(
    id: option.id,
    name: option.name,
    currentValue: option.currentValue,
    options: withoutFusion(option.options),
    groups: List<AcpConfigValueGroup>.unmodifiable([
      for (final group in option.groups)
        AcpConfigValueGroup(
          id: group.id,
          name: group.name,
          options: withoutFusion(group.options),
          meta: group.meta,
          extensions: group.extensions,
        ),
    ]),
    description: option.description,
    category: option.category,
    meta: option.meta,
    extensions: option.extensions,
  );
}

typedef _ListedModel = ({String id, String? description});

/// Whether every model in [models] besides Fusion is the user's own.
///
/// A list with nothing but Fusion says nothing either way, since some Copilot
/// plans offer only that, and neither does one where Fusion is in use.
bool _isFusionUnavailable(String current, List<_ListedModel> models) {
  if (current == kAcpCopilotFusionModelId) return false;
  final others = models.where((model) => model.id != kAcpCopilotFusionModelId);
  return others.isNotEmpty && others.every(_isOwnModel);
}

/// Copilot names a model from `providers.json` `<provider>/<model>`, and
/// describes the one from `COPILOT_MODEL` with its bare id. A model GitHub
/// hosts has a plain id and a description such as "Versatile · Medium cost".
bool _isOwnModel(_ListedModel model) =>
    model.id.contains('/') || model.description == model.id;
