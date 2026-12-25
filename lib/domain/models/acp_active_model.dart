import 'package:flutter/foundation.dart';

import 'acp_protocol.dart';
import 'agent_catalog.dart';

/// Model identifier used by GitHub Copilot CLI for its automatic router.
const String kAcpCopilotFusionModelId = 'auto';

/// Label for Copilot's automatic router in the picker and transcript.
const String kAcpCopilotFusionLabel = 'Copilot Fusion';

/// Resolved model identity and human-readable display label for an ACP session.
@immutable
final class AcpActiveModel {
  /// Creates a resolved active model.
  const AcpActiveModel({
    required this.id,
    required this.label,
    this.routedModel,
  });

  /// Canonical model identifier from `configOptions` or legacy `modelState`.
  final String id;

  /// Human-readable label shown in the usage indicator and model-change log.
  final String label;

  /// The model the router picked for this turn. The selected [id] stays
  /// unchanged so future turns can continue routing automatically.
  final ({String id, String label})? routedModel;

  /// Whether [other] refers to the same underlying model identifier.
  bool sameModelAs(AcpActiveModel other) =>
      id.trim().toLowerCase() == other.id.trim().toLowerCase();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpActiveModel &&
          id == other.id &&
          label == other.label &&
          routedModel == other.routedModel;

  @override
  int get hashCode => Object.hash(id, label, routedModel);

  @override
  String toString() => 'AcpActiveModel(id: $id)';
}

/// Applies provider-specific display normalization to a resolved model label.
String? normalizeAcpProviderModelLabel(
  String? providerId,
  String rawId,
  String? resolved,
) {
  if (providerId == AcpBuiltinProviderIds.copilotCli &&
      rawId.trim() == kAcpCopilotFusionModelId) {
    return kAcpCopilotFusionLabel;
  }
  return resolved;
}

AcpSelectConfigOption? _acpModelOption(
  List<AcpSessionConfigOption> configOptions,
) {
  final options = configOptions.whereType<AcpSelectConfigOption>();
  bool isModel(String? value) => value?.trim().toLowerCase() == 'model';
  return options.where((option) => isModel(option.category)).firstOrNull ??
      options.where((option) => isModel(option.id)).firstOrNull;
}

/// Display names of the models in [configOptions], then of those only in
/// legacy [modelState], by identifier and by lower-case identifier.
({Map<String, String> byId, Map<String, String> byLowerId})
acpSessionModelNames(
  List<AcpSessionConfigOption> configOptions,
  AcpModelState? modelState,
) {
  final byId = <String, String>{};
  final byLowerId = <String, String>{};
  void record(String id, String name) {
    final trimmedId = id.trim();
    if (trimmedId.isEmpty) return;
    final display = name.trim().isEmpty ? trimmedId : name.trim();
    byId.putIfAbsent(trimmedId, () => display);
    byLowerId.putIfAbsent(trimmedId.toLowerCase(), () => display);
  }

  if (_acpModelOption(configOptions) case final option?) {
    for (final item in option.options) {
      record(item.value, item.name);
    }
    for (final group in option.groups) {
      for (final item in group.options) {
        record(item.value, item.name);
      }
    }
  }
  for (final model in modelState?.availableModels ?? const <AcpModelInfo>[]) {
    record(model.id, model.name);
  }
  return (byId: byId, byLowerId: byLowerId);
}

/// Resolves the model represented by [configOptions] and legacy [modelState]
/// for a session owned by [providerId].
///
/// When [overrideOptionValues] contains a config option identifier (for example
/// the value an agent reported before a deferred mid-turn choice), that value
/// is resolved in place of the option's `currentValue`. [overrideModelId]
/// looks up a specific model in the same catalog, including legacy sessions.
AcpActiveModel? resolveAcpSessionModel({
  required String providerId,
  required List<AcpSessionConfigOption> configOptions,
  AcpModelState? modelState,
  String? overrideModelId,
  Map<String, String> overrideOptionValues = const <String, String>{},
}) {
  AcpActiveModel? resolve(String rawId, AcpModelState? legacyModels) {
    final id = rawId.trim();
    if (id.isEmpty) return null;
    final names = acpSessionModelNames(configOptions, legacyModels);
    final label = normalizeAcpProviderModelLabel(
      providerId,
      id,
      names.byId[id] ?? names.byLowerId[id.toLowerCase()] ?? id,
    );
    return label == null ? null : AcpActiveModel(id: id, label: label);
  }

  final option = _acpModelOption(configOptions);
  final selected = option == null
      ? null
      : resolve(
          overrideModelId ??
              overrideOptionValues[option.id] ??
              option.currentValue,
          null,
        );
  if (selected != null || modelState == null) return selected;
  return resolve(overrideModelId ?? modelState.currentModelId, modelState);
}
