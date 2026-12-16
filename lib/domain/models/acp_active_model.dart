import 'package:flutter/foundation.dart';

import 'acp_handoff.dart';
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

  /// Canonical model identifier from `configOptions` or legacy `modelState`
  /// (for Any-agent sessions this is `<agent>/<model>`).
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

String? _nonBlank(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String? _joinAgentAndModel(String? agentLabel, String? modelLabel) {
  final agent = _nonBlank(agentLabel);
  final model = _nonBlank(modelLabel);
  final parts = <String>[?agent, ?model];
  return parts.isEmpty ? null : parts.join(' · ');
}

AgentDescriptor? _agentDescriptorForToken(String? value) {
  final trimmed = _nonBlank(value);
  if (trimmed == null) return null;
  return agentDescriptorForAcpProviderId(trimmed) ??
      agentDescriptorForHandoffId(trimmed) ??
      agentDescriptorForLabel(trimmed) ??
      agentDescriptorForMetadata(trimmed);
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
  if (providerId == kAgentAnyProviderId) {
    for (final option in configOptions) {
      if (option is! AcpSelectConfigOption ||
          option.id != kAcpAnyAgentModelOptionId) {
        continue;
      }
      final current =
          (overrideModelId ??
                  overrideOptionValues[option.id] ??
                  option.currentValue)
              .trim();
      if (current.isEmpty) return null;
      final slash = current.indexOf('/');
      final agentPrefix = slash > 0 ? current.substring(0, slash) : '';
      final rawModelPart = slash >= 0 ? current.substring(slash + 1) : '';
      String? activeAgentLabel;
      String? activeProviderId;
      String? activeModelLabel;
      for (final group in option.groups) {
        for (final item in group.options) {
          if (item.value.trim() == current) {
            activeAgentLabel = _nonBlank(group.name);
            activeModelLabel = _nonBlank(item.name);
          }
        }
      }
      for (final item in option.options) {
        if (item.value.trim() == current) {
          activeModelLabel ??= _nonBlank(item.name);
        }
      }
      if (agentPrefix.isNotEmpty) {
        final descriptor = _agentDescriptorForToken(agentPrefix);
        activeProviderId = descriptor?.identity.acpProviderId ?? agentPrefix;
        activeAgentLabel ??= descriptor?.identity.label;
      }
      if (activeModelLabel == null && rawModelPart.isNotEmpty) {
        activeModelLabel = rawModelPart;
      }
      activeModelLabel = normalizeAcpProviderModelLabel(
        activeProviderId,
        rawModelPart,
        activeModelLabel,
      );
      final label = _joinAgentAndModel(activeAgentLabel, activeModelLabel);
      if (label == null) return null;
      return AcpActiveModel(id: current, label: label);
    }
    return null;
  }

  final byId = <String, String>{};
  final byLowerId = <String, String>{};
  void recordModel(String id, String name) {
    final trimmedId = id.trim();
    if (trimmedId.isEmpty) return;
    final display = name.trim().isEmpty ? trimmedId : name.trim();
    byId.putIfAbsent(trimmedId, () => display);
    byLowerId.putIfAbsent(trimmedId.toLowerCase(), () => display);
  }

  AcpSelectConfigOption? modelOption;
  for (final option in configOptions) {
    if (option is! AcpSelectConfigOption) continue;
    final category = (option.category ?? '').trim().toLowerCase();
    if (category == 'model') {
      modelOption = option;
      break;
    }
    if (modelOption == null && option.id.trim().toLowerCase() == 'model') {
      modelOption = option;
    }
  }
  if (modelOption != null) {
    for (final item in modelOption.options) {
      recordModel(item.value, item.name);
    }
    for (final group in modelOption.groups) {
      for (final item in group.options) {
        recordModel(item.value, item.name);
      }
    }
    final current =
        (overrideModelId ??
                overrideOptionValues[modelOption.id] ??
                modelOption.currentValue)
            .trim();
    if (current.isNotEmpty) {
      final label = normalizeAcpProviderModelLabel(
        providerId,
        current,
        byId[current] ?? byLowerId[current.toLowerCase()] ?? current,
      );
      if (label != null && label.isNotEmpty) {
        return AcpActiveModel(id: current, label: label);
      }
    }
  }

  if (modelState != null) {
    for (final model in modelState.availableModels) {
      recordModel(model.id, model.name);
    }
    final current = (overrideModelId ?? modelState.currentModelId).trim();
    if (current.isNotEmpty) {
      final label = normalizeAcpProviderModelLabel(
        providerId,
        current,
        byId[current] ?? byLowerId[current.toLowerCase()] ?? current,
      );
      if (label != null && label.isNotEmpty) {
        return AcpActiveModel(id: current, label: label);
      }
    }
  }

  return null;
}
