import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'acp_protocol.dart';

/// Maximum number of saved config options retained per host and agent.
const kAcpAgentConfigMaxOptions = 64;

bool _isValidIdentifier(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= acpMaxIdentifierCharacters;

bool _isValidConfigValue(Object? value) =>
    value is bool ||
    (value is String && value.length <= acpMaxIdentifierCharacters);

/// Remembered native-chat configuration choices for one ACP agent on one host.
///
/// Holds generic ACP `configOptions` (select and boolean values) plus legacy
/// `session/set_model` and `session/set_mode` ids for agents that do not use
/// generic config options for them.
@immutable
final class AcpAgentConfigPreferences {
  /// Creates remembered agent configuration preferences.
  AcpAgentConfigPreferences({
    Map<String, Object> configOptions = const <String, Object>{},
    String? legacyModelId,
    String? legacyModeId,
  }) : configOptions = Map<String, Object>.unmodifiable(
         _sanitizeConfigOptions(configOptions),
       ),
       legacyModelId = _isValidIdentifier(legacyModelId) ? legacyModelId : null,
       legacyModeId = _isValidIdentifier(legacyModeId) ? legacyModeId : null;

  /// Decodes [AcpAgentConfigPreferences] from a JSON value.
  ///
  /// Malformed entries are ignored so corrupted storage never breaks launches.
  factory AcpAgentConfigPreferences.fromJson(Object? json) {
    if (json is! Map) return empty;
    final rawOptions = json['configOptions'];
    final options = <String, Object>{};
    if (rawOptions is Map) {
      for (final entry in rawOptions.entries) {
        if (options.length >= kAcpAgentConfigMaxOptions) break;
        final key = entry.key;
        final value = entry.value;
        if (_isValidIdentifier(key) && _isValidConfigValue(value)) {
          options[key as String] = value!;
        }
      }
    }
    final rawModel = json['legacyModelId'];
    final rawMode = json['legacyModeId'];
    return AcpAgentConfigPreferences(
      configOptions: options,
      legacyModelId: _isValidIdentifier(rawModel) ? rawModel as String : null,
      legacyModeId: _isValidIdentifier(rawMode) ? rawMode as String : null,
    );
  }

  /// An empty preferences record with no saved choices.
  static final empty = AcpAgentConfigPreferences();

  /// Remembered generic config option values keyed by `configId`.
  final Map<String, Object> configOptions;

  /// Remembered legacy model id for `session/set_model`.
  final String? legacyModelId;

  /// Remembered legacy mode id for `session/set_mode`.
  final String? legacyModeId;

  /// Whether no configuration choices have been saved.
  bool get isEmpty =>
      configOptions.isEmpty && legacyModelId == null && legacyModeId == null;

  /// Returns a copy with [configId] set to [value].
  ///
  /// When [optionOrder] is provided, saved keys are ordered to match the
  /// agent's listed order first so dependent options stay after the model.
  AcpAgentConfigPreferences withConfigOption(
    String configId,
    Object value, {
    List<String>? optionOrder,
  }) => withConfigOptions(<String, Object>{
    configId: value,
  }, optionOrder: optionOrder);

  /// Returns a copy with all valid entries in [updates] merged in.
  AcpAgentConfigPreferences withConfigOptions(
    Map<String, Object> updates, {
    List<String>? optionOrder,
  }) {
    final merged = <String, Object>{...configOptions};
    for (final MapEntry(:key, :value) in updates.entries) {
      if (!_isValidIdentifier(key) || !_isValidConfigValue(value)) continue;
      merged[key] = value;
    }
    final ordered = _reorderConfigOptions(merged, optionOrder: optionOrder);
    return AcpAgentConfigPreferences(
      configOptions: ordered,
      legacyModelId: legacyModelId,
      legacyModeId: legacyModeId,
    );
  }

  /// Returns a copy with [modelId] saved as the legacy model choice.
  AcpAgentConfigPreferences withLegacyModel(String modelId) {
    if (!_isValidIdentifier(modelId)) return this;
    return AcpAgentConfigPreferences(
      configOptions: configOptions,
      legacyModelId: modelId,
      legacyModeId: legacyModeId,
    );
  }

  /// Returns a copy with [modeId] saved as the legacy mode choice.
  AcpAgentConfigPreferences withLegacyMode(String modeId) {
    if (!_isValidIdentifier(modeId)) return this;
    return AcpAgentConfigPreferences(
      configOptions: configOptions,
      legacyModelId: legacyModelId,
      legacyModeId: modeId,
    );
  }

  /// Encodes this record as JSON.
  Map<String, Object?> toJson() => <String, Object?>{
    if (configOptions.isNotEmpty)
      'configOptions': Map<String, Object>.of(configOptions),
    if (legacyModelId != null) 'legacyModelId': legacyModelId,
    if (legacyModeId != null) 'legacyModeId': legacyModeId,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpAgentConfigPreferences &&
          legacyModelId == other.legacyModelId &&
          legacyModeId == other.legacyModeId &&
          mapEquals(configOptions, other.configOptions);

  @override
  int get hashCode => Object.hash(
    legacyModelId,
    legacyModeId,
    Object.hashAllUnordered(
      configOptions.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  static Map<String, Object> _sanitizeConfigOptions(
    Map<String, Object> source,
  ) {
    final sanitized = <String, Object>{};
    for (final MapEntry(:key, :value) in source.entries) {
      if (sanitized.length >= kAcpAgentConfigMaxOptions) break;
      if (_isValidIdentifier(key) && _isValidConfigValue(value)) {
        sanitized[key] = value;
      }
    }
    return sanitized;
  }

  static Map<String, Object> _reorderConfigOptions(
    Map<String, Object> entries, {
    List<String>? optionOrder,
  }) {
    if (optionOrder == null || optionOrder.isEmpty) {
      return _prioritizeModelOption(entries);
    }
    final ordered = <String, Object>{};
    for (final id in optionOrder) {
      if (entries.containsKey(id)) {
        ordered[id] = entries[id]!;
      }
    }
    for (final MapEntry(:key, :value) in entries.entries) {
      ordered.putIfAbsent(key, () => value);
    }
    return _prioritizeModelOption(ordered);
  }
}

/// Whether [option] represents the session's model selector.
bool isAcpModelConfigOption(AcpSessionConfigOption option) {
  final category = option.category?.trim().toLowerCase();
  if (category == 'model') return true;
  final id = option.id.trim().toLowerCase();
  return id == 'model';
}

/// Returns [options] ordered so model options run before dependent options
/// (such as effort, speed, or model_config), preserving the agent's order
/// within each group.
List<AcpSessionConfigOption> orderAcpConfigOptionsForApply(
  List<AcpSessionConfigOption> options,
) {
  if (options.length <= 1) return options;
  final models = <AcpSessionConfigOption>[];
  final others = <AcpSessionConfigOption>[];
  for (final option in options) {
    if (isAcpModelConfigOption(option)) {
      models.add(option);
    } else {
      others.add(option);
    }
  }
  if (models.isEmpty || others.isEmpty) return options;
  return <AcpSessionConfigOption>[...models, ...others];
}

/// Merges [saved] config preferences with [explicit] picks from a new-session
/// launch, letting [explicit] win on colliding keys.
///
/// When [saved] is empty, [explicit] is returned in its original order. When
/// [saved] contributes entries, model-id options are placed first so agents
/// apply the model before reasoning/effort options that depend on it.
Map<String, Object> mergeAcpInitialConfigOptions({
  required Map<String, Object> saved,
  required Map<String, Object> explicit,
}) {
  if (saved.isEmpty) return explicit;
  if (explicit.isEmpty) return _prioritizeModelOption(saved);
  final merged = <String, Object>{...saved, ...explicit};
  return _prioritizeModelOption(merged);
}

Map<String, Object> _prioritizeModelOption(Map<String, Object> entries) {
  if (entries.length <= 1) return entries;
  final models = <String, Object>{};
  final others = <String, Object>{};
  for (final MapEntry(:key, :value) in entries.entries) {
    if (key.trim().toLowerCase() == 'model') {
      models[key] = value;
    } else {
      others[key] = value;
    }
  }
  if (models.isEmpty || others.isEmpty) return entries;
  return <String, Object>{...models, ...others};
}
