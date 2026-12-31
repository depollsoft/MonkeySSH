import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'acp_permission_policy.dart';
import 'acp_protocol.dart';
import 'agent_catalog.dart';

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
/// Holds generic ACP `configOptions` (select and boolean values), legacy
/// `session/set_model` and `session/set_mode` ids, and MonkeySSH's local
/// [permissionPolicy] for agents that rely on client-side permission handling.
@immutable
final class AcpAgentConfigPreferences {
  /// Creates remembered agent configuration preferences.
  AcpAgentConfigPreferences({
    Map<String, Object> configOptions = const <String, Object>{},
    List<String>? configOptionOrder,
    Set<String> permissionOptionIds = const <String>{},
    String? legacyModelId,
    String? legacyModeId,
    this.permissionPolicy,
  }) : _orderedOptions = _buildOrderedOptions(
         configOptions,
         explicitOrder: configOptionOrder,
       ),
       permissionOptionIds = Set<String>.unmodifiable(
         _sanitizePermissionOptionIds(permissionOptionIds, configOptions),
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
    List<String>? optionOrder;
    final rawOrder = json['configOptionOrder'];
    if (rawOrder is List) {
      optionOrder = <String>[
        for (final item in rawOrder)
          if (_isValidIdentifier(item)) item as String,
      ];
    }
    final permissionIds = <String>{};
    final rawPermissionIds = json['permissionOptionIds'];
    if (rawPermissionIds is List) {
      for (final item in rawPermissionIds) {
        if (_isValidIdentifier(item)) {
          permissionIds.add(item as String);
        }
      }
    }
    final rawModel = json['legacyModelId'];
    final rawMode = json['legacyModeId'];
    final rawPolicy = json['permissionPolicy'];
    AcpPermissionPolicy? policy;
    if (rawPolicy is String) {
      for (final candidate in AcpPermissionPolicy.values) {
        if (candidate.name == rawPolicy) {
          policy = candidate;
          break;
        }
      }
    }
    return AcpAgentConfigPreferences(
      configOptions: options,
      configOptionOrder: optionOrder,
      permissionOptionIds: permissionIds,
      legacyModelId: _isValidIdentifier(rawModel) ? rawModel as String : null,
      legacyModeId: _isValidIdentifier(rawMode) ? rawMode as String : null,
      permissionPolicy: policy,
    );
  }

  /// An empty preferences record with no saved choices.
  static final empty = AcpAgentConfigPreferences();

  final Map<String, Object> _orderedOptions;

  /// Remembered generic config option values keyed by `configId`, in saved
  /// application order.
  Map<String, Object> get configOptions => _orderedOptions;

  /// Explicit order of keys in [configOptions], serialized as a JSON array so
  /// key-sorting transforms (such as migration export/import) preserve order
  /// even for model selectors whose id is not literally `model`.
  List<String> get configOptionOrder =>
      List<String>.unmodifiable(_orderedOptions.keys);

  /// Subset of [configOptions] ids known from agent metadata to represent
  /// permission/approval settings (such as `category: "permissions"`).
  final Set<String> permissionOptionIds;

  /// Remembered legacy model id for `session/set_model`.
  final String? legacyModelId;

  /// Remembered legacy mode id for `session/set_mode`.
  final String? legacyModeId;

  /// Remembered local permission policy (`ask`, `autoAcceptEdits`, or `yolo`).
  final AcpPermissionPolicy? permissionPolicy;

  /// Whether no configuration choices have been saved.
  bool get isEmpty =>
      configOptions.isEmpty &&
      legacyModelId == null &&
      legacyModeId == null &&
      permissionPolicy == null;

  /// Returns a copy with [configId] set to [value].
  ///
  /// When [optionOrder] is provided, saved keys are ordered to match the
  /// agent's listed order first so dependent options stay after the model.
  AcpAgentConfigPreferences withConfigOption(
    String configId,
    Object value, {
    List<String>? optionOrder,
    bool? isPermissionOption,
  }) => withConfigOptions(
    <String, Object>{configId: value},
    optionOrder: optionOrder,
    permissionOptionIds: isPermissionOption == true ? {configId} : null,
    nonPermissionOptionIds: isPermissionOption == false ? {configId} : null,
  );

  /// Returns a copy with all valid entries in [updates] merged in.
  AcpAgentConfigPreferences withConfigOptions(
    Map<String, Object> updates, {
    List<String>? optionOrder,
    Set<String>? permissionOptionIds,
    Set<String>? nonPermissionOptionIds,
  }) {
    final merged = <String, Object>{...configOptions};
    for (final MapEntry(:key, :value) in updates.entries) {
      if (!_isValidIdentifier(key) || !_isValidConfigValue(value)) continue;
      merged[key] = value;
    }
    final ordered = _reorderConfigOptions(
      merged,
      optionOrder: optionOrder,
      previousOrder: configOptionOrder,
    );
    final nextPermissionIds = <String>{
      ...this.permissionOptionIds,
      ...?permissionOptionIds,
    }..removeAll(nonPermissionOptionIds ?? const <String>{});
    return AcpAgentConfigPreferences(
      configOptions: ordered,
      configOptionOrder: ordered.keys.toList(growable: false),
      permissionOptionIds: nextPermissionIds,
      legacyModelId: legacyModelId,
      legacyModeId: legacyModeId,
      permissionPolicy: permissionPolicy,
    );
  }

  /// Returns a copy with [modelId] saved as the legacy model choice.
  AcpAgentConfigPreferences withLegacyModel(String modelId) {
    if (!_isValidIdentifier(modelId)) return this;
    return AcpAgentConfigPreferences(
      configOptions: configOptions,
      configOptionOrder: configOptionOrder,
      permissionOptionIds: permissionOptionIds,
      legacyModelId: modelId,
      legacyModeId: legacyModeId,
      permissionPolicy: permissionPolicy,
    );
  }

  /// Returns a copy with [modeId] saved as the legacy mode choice.
  AcpAgentConfigPreferences withLegacyMode(String modeId) {
    if (!_isValidIdentifier(modeId)) return this;
    return AcpAgentConfigPreferences(
      configOptions: configOptions,
      configOptionOrder: configOptionOrder,
      permissionOptionIds: permissionOptionIds,
      legacyModelId: legacyModelId,
      legacyModeId: modeId,
      permissionPolicy: permissionPolicy,
    );
  }

  /// Returns a copy with [policy] saved as the local permission policy.
  AcpAgentConfigPreferences withPermissionPolicy(AcpPermissionPolicy policy) =>
      AcpAgentConfigPreferences(
        configOptions: configOptions,
        configOptionOrder: configOptionOrder,
        permissionOptionIds: permissionOptionIds,
        legacyModelId: legacyModelId,
        legacyModeId: legacyModeId,
        permissionPolicy: policy,
      );

  /// Encodes this record as JSON.
  Map<String, Object?> toJson() => <String, Object?>{
    if (configOptions.isNotEmpty) ...<String, Object?>{
      'configOptions': Map<String, Object>.of(configOptions),
      'configOptionOrder': List<String>.of(configOptionOrder),
    },
    if (permissionOptionIds.isNotEmpty)
      'permissionOptionIds': permissionOptionIds.toList(growable: false)
        ..sort(),
    if (legacyModelId != null) 'legacyModelId': legacyModelId,
    if (legacyModeId != null) 'legacyModeId': legacyModeId,
    if (permissionPolicy != null) 'permissionPolicy': permissionPolicy!.name,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpAgentConfigPreferences &&
          legacyModelId == other.legacyModelId &&
          legacyModeId == other.legacyModeId &&
          permissionPolicy == other.permissionPolicy &&
          setEquals(permissionOptionIds, other.permissionOptionIds) &&
          listEquals(configOptionOrder, other.configOptionOrder) &&
          mapEquals(configOptions, other.configOptions);

  @override
  int get hashCode => Object.hash(
    legacyModelId,
    legacyModeId,
    permissionPolicy,
    Object.hashAll(configOptionOrder),
    Object.hashAllUnordered(permissionOptionIds),
    Object.hashAllUnordered(
      configOptions.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  static Map<String, Object> _buildOrderedOptions(
    Map<String, Object> source, {
    List<String>? explicitOrder,
  }) {
    final sanitized = <String, Object>{};
    for (final MapEntry(:key, :value) in source.entries) {
      if (sanitized.length >= kAcpAgentConfigMaxOptions) break;
      if (_isValidIdentifier(key) && _isValidConfigValue(value)) {
        sanitized[key] = value;
      }
    }
    if (explicitOrder == null || explicitOrder.isEmpty) {
      return Map<String, Object>.unmodifiable(sanitized);
    }
    final ordered = <String, Object>{};
    for (final id in explicitOrder) {
      if (sanitized.containsKey(id)) {
        ordered[id] = sanitized[id]!;
      }
    }
    for (final MapEntry(:key, :value) in sanitized.entries) {
      ordered.putIfAbsent(key, () => value);
    }
    return Map<String, Object>.unmodifiable(ordered);
  }

  static Set<String> _sanitizePermissionOptionIds(
    Set<String> ids,
    Map<String, Object> options,
  ) => <String>{
    for (final id in ids)
      if (_isValidIdentifier(id) && options.containsKey(id)) id,
  };

  static Map<String, Object> _reorderConfigOptions(
    Map<String, Object> entries, {
    List<String>? optionOrder,
    List<String> previousOrder = const <String>[],
  }) {
    final order = (optionOrder != null && optionOrder.isNotEmpty)
        ? optionOrder
        : previousOrder;
    if (order.isEmpty) {
      return _prioritizeModelOption(entries);
    }
    final ordered = <String, Object>{};
    for (final id in order) {
      if (entries.containsKey(id)) {
        ordered[id] = entries[id]!;
      }
    }
    for (final MapEntry(:key, :value) in entries.entries) {
      ordered.putIfAbsent(key, () => value);
    }
    return (optionOrder != null && optionOrder.isNotEmpty)
        ? ordered
        : _prioritizeModelOption(ordered);
  }
}

/// Whether [option] represents the session's model selector.
bool isAcpModelConfigOption(AcpSessionConfigOption option) {
  final category = option.category?.trim().toLowerCase();
  if (category == 'model') return true;
  final id = option.id.trim().toLowerCase();
  return id == 'model';
}

/// Whether a config identifier or label names an agent-side permission/approval
/// option (matching the quick selector permission matcher).
bool isAcpPermissionConfigId(String identity) {
  final lower = identity.trim().toLowerCase();
  return lower.contains('permission') ||
      lower.contains('approval') ||
      lower.contains('auto-approve') ||
      lower.contains('yolo');
}

/// Whether [option] represents an agent-side permission or approval setting.
bool isAcpPermissionConfigOption(AcpSessionConfigOption option) {
  final category = (option.category ?? '').trim().toLowerCase();
  if (category == 'permission' || category == 'permissions') return true;
  return isAcpPermissionConfigId('${option.id} ${option.name}');
}

List<AcpConfigValue> _selectConfigValues(AcpSelectConfigOption option) => [
  ...option.options,
  for (final group in option.groups) ...group.options,
];

String _normalizedPermissionToken(String value) =>
    value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');

const _kPrimaryYoloPermissionTokens = <String>{
  'yolo',
  'bypass',
  'bypasspermission',
  'bypasspermissions',
  'dangerouslyskippermissions',
  'skippermissions',
  'fullaccess',
  'dangerfullaccess',
  'fullauto',
  'unrestricted',
  'autonomous',
  'never',
  'neverask',
  'allowall',
  'alwaysallow',
  'always',
  'autoapprove',
  'autoapproveall',
  'approveall',
  'allow',
  'all',
};

const _kSecondaryYoloPermissionTokens = <String>{'noask'};

// Claude Code's `dontAsk` mode denies tools that would otherwise need approval
// rather than bypassing permissions, so classify it conservatively as `ask`
// without making it an interactive ask target in `_pickPermissionChoice`.
const _kConservativeDenyPermissionTokens = <String>{'dontask'};

const _kAutoAcceptEditsPermissionTokens = <String>{
  'acceptedits',
  'autoacceptedits',
  'autoedit',
  'autoedits',
  'editonly',
  'edits',
  'workspacewrite',
  'safewrite',
};

const _kInteractiveAskPermissionTokens = <String>{
  'ask',
  'default',
  'onrequest',
  'prompt',
  'manual',
  'confirm',
  'untrusted',
  'onfailure',
  'normal',
  'standard',
  'safe',
  'review',
  'strict',
  'none',
  'false',
  'off',
  'disabled',
};

const _kWorkflowReadOnlyPermissionTokens = <String>{'plan', 'readonly'};

AcpPermissionPolicy? _classifyPermissionToken(
  String token, {
  required bool dedicatedPermissionOption,
  required bool hasExplicitYoloChoice,
}) {
  if (token.isEmpty) return null;
  if (_kPrimaryYoloPermissionTokens.contains(token) ||
      _kSecondaryYoloPermissionTokens.contains(token)) {
    return AcpPermissionPolicy.yolo;
  }
  if (_kAutoAcceptEditsPermissionTokens.contains(token)) {
    return AcpPermissionPolicy.autoAcceptEdits;
  }
  if (token == 'auto') {
    if (hasExplicitYoloChoice) return AcpPermissionPolicy.autoAcceptEdits;
    if (dedicatedPermissionOption) return AcpPermissionPolicy.yolo;
    return null;
  }
  if (_kInteractiveAskPermissionTokens.contains(token) ||
      _kConservativeDenyPermissionTokens.contains(token) ||
      _kWorkflowReadOnlyPermissionTokens.contains(token)) {
    return AcpPermissionPolicy.ask;
  }
  return null;
}

bool _choiceHasExplicitYoloToken(
  String value,
  String? name, {
  required bool dedicatedPermissionOption,
}) {
  final valueToken = _normalizedPermissionToken(value);
  if (_kPrimaryYoloPermissionTokens.contains(valueToken) ||
      _kSecondaryYoloPermissionTokens.contains(valueToken)) {
    return true;
  }
  if (dedicatedPermissionOption && name != null && name.trim().isNotEmpty) {
    final nameToken = _normalizedPermissionToken(name);
    if (_kPrimaryYoloPermissionTokens.contains(nameToken) ||
        _kSecondaryYoloPermissionTokens.contains(nameToken)) {
      return true;
    }
  }
  return false;
}

AcpPermissionPolicy? _classifyPermissionChoice(
  String value,
  String? name, {
  required bool dedicatedPermissionOption,
  required bool hasExplicitYoloChoice,
}) {
  final fromValue = _classifyPermissionToken(
    _normalizedPermissionToken(value),
    dedicatedPermissionOption: dedicatedPermissionOption,
    hasExplicitYoloChoice: hasExplicitYoloChoice,
  );
  if (fromValue != null) return fromValue;
  if (dedicatedPermissionOption && name != null && name.trim().isNotEmpty) {
    return _classifyPermissionToken(
      _normalizedPermissionToken(name),
      dedicatedPermissionOption: true,
      hasExplicitYoloChoice: hasExplicitYoloChoice,
    );
  }
  return null;
}

bool _isModeSelectOption(AcpSelectConfigOption option) {
  final category = (option.category ?? '').trim().toLowerCase();
  if (category == 'mode') return !isAcpEffortConfigOption(option);
  return option.id.trim().toLowerCase() == 'mode' &&
      !isAcpEffortConfigOption(option);
}

/// Whether [option] is a mode selector whose choices carry permission tiers
/// (such as Claude Code's `bypassPermissions`/`acceptEdits` or Codex's
/// `full-access`/`auto`/`read-only`).
bool isAcpPermissionModeOption(AcpSelectConfigOption option) {
  if (isAcpPermissionConfigOption(option)) return false;
  if (!_isModeSelectOption(option)) return false;
  final values = _selectConfigValues(option);
  if (values.isEmpty) return false;
  final hasExplicitYolo = values.any(
    (entry) => _choiceHasExplicitYoloToken(
      entry.value,
      entry.name,
      dedicatedPermissionOption: false,
    ),
  );
  return values.any((entry) {
    final policy = _classifyPermissionChoice(
      entry.value,
      entry.name,
      dedicatedPermissionOption: false,
      hasExplicitYoloChoice: hasExplicitYolo,
    );
    return policy == AcpPermissionPolicy.yolo ||
        policy == AcpPermissionPolicy.autoAcceptEdits;
  });
}

/// Whether legacy [modeState] carries permission tiers (such as Claude Code's
/// `bypassPermissions`/`acceptEdits` or Codex's `full-access`/`auto`).
bool isAcpPermissionModeState(AcpSessionModeState modeState) {
  if (modeState.availableModes.isEmpty || isAcpLegacyModeEffort(modeState)) {
    return false;
  }
  final hasExplicitYolo = modeState.availableModes.any(
    (mode) => _choiceHasExplicitYoloToken(
      mode.id,
      mode.name,
      dedicatedPermissionOption: false,
    ),
  );
  return modeState.availableModes.any((mode) {
    final policy = _classifyPermissionChoice(
      mode.id,
      mode.name,
      dedicatedPermissionOption: false,
      hasExplicitYoloChoice: hasExplicitYolo,
    );
    return policy == AcpPermissionPolicy.yolo ||
        policy == AcpPermissionPolicy.autoAcceptEdits;
  });
}

enum _AcpBooleanPermissionPolarity { yolo, autoAcceptEdits, invertedAsk }

_AcpBooleanPermissionPolarity? _booleanPermissionPolarity(
  AcpBooleanConfigOption option,
) {
  if (!isAcpPermissionConfigOption(option)) return null;
  final identity = '${option.id} ${option.name}'.trim().toLowerCase();
  final normalized = _normalizedPermissionToken(identity);
  final words = RegExp('[a-z0-9]+')
      .allMatches(identity)
      .map((match) => match.group(0)!)
      .toSet();
  final hasPermissiveCue =
      words.contains('yolo') ||
      words.contains('auto') ||
      words.contains('bypass') ||
      words.contains('skip') ||
      words.contains('unrestricted') ||
      normalized.contains('autoapprove') ||
      normalized.contains('allowall') ||
      normalized.contains('alwaysallow') ||
      normalized.contains('bypasspermission') ||
      normalized.contains('skippermission');
  final hasInvertedCue =
      !hasPermissiveCue &&
      (words.contains('require') ||
          words.contains('confirm') ||
          words.contains('prompt') ||
          words.contains('manual') ||
          words.contains('ask'));
  if (hasInvertedCue) return _AcpBooleanPermissionPolarity.invertedAsk;
  if (!hasPermissiveCue) return null;
  final targetsEditsOnly =
      (words.contains('edit') || words.contains('edits')) &&
      !words.contains('yolo') &&
      !words.contains('all') &&
      !words.contains('bypass') &&
      !words.contains('skip');
  return targetsEditsOnly
      ? _AcpBooleanPermissionPolarity.autoAcceptEdits
      : _AcpBooleanPermissionPolarity.yolo;
}

/// Infers MonkeySSH's [AcpPermissionPolicy] from a single [option] when it
/// represents a provider permission selector or permission-bearing mode.
AcpPermissionPolicy? inferAcpPermissionPolicyFromOption(
  AcpSessionConfigOption option, {
  String? providerId,
}) {
  switch (option) {
    case AcpBooleanConfigOption(:final currentValue):
      return switch (_booleanPermissionPolarity(option)) {
        _AcpBooleanPermissionPolarity.yolo =>
          currentValue ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask,
        _AcpBooleanPermissionPolarity.autoAcceptEdits =>
          currentValue
              ? AcpPermissionPolicy.autoAcceptEdits
              : AcpPermissionPolicy.ask,
        _AcpBooleanPermissionPolarity.invertedAsk =>
          currentValue ? AcpPermissionPolicy.ask : AcpPermissionPolicy.yolo,
        null => null,
      };
    case AcpSelectConfigOption(:final currentValue):
      final dedicated = isAcpPermissionConfigOption(option);
      if (!dedicated && !isAcpPermissionModeOption(option)) return null;
      // Antigravity's Auto mode includes workspace edits. Leave command
      // safety decisions to the provider, even though it offers no YOLO mode.
      if (providerId == AcpBuiltinProviderIds.antigravity &&
          !dedicated &&
          currentValue == 'auto' &&
          option.offers('accept-edits')) {
        return AcpPermissionPolicy.autoAcceptEdits;
      }
      final values = _selectConfigValues(option);
      final hasExplicitYolo = values.any(
        (entry) => _choiceHasExplicitYoloToken(
          entry.value,
          entry.name,
          dedicatedPermissionOption: dedicated,
        ),
      );
      String? currentName;
      for (final entry in values) {
        if (entry.value == currentValue) {
          currentName = entry.name;
          break;
        }
      }
      return _classifyPermissionChoice(
        currentValue,
        currentName,
        dedicatedPermissionOption: dedicated,
        hasExplicitYoloChoice: hasExplicitYolo,
      );
    case AcpUnknownConfigOption():
      return null;
  }
}

/// Infers MonkeySSH's [AcpPermissionPolicy] from a legacy permission-bearing
/// [modeState], or returns `null` when [modeState] does not carry permissions.
AcpPermissionPolicy? inferAcpPermissionPolicyFromModeState(
  AcpSessionModeState? modeState, {
  String? providerId,
}) {
  if (modeState == null || !isAcpPermissionModeState(modeState)) return null;
  if (providerId == AcpBuiltinProviderIds.antigravity &&
      modeState.currentModeId == 'auto' &&
      modeState.availableModes.any((mode) => mode.id == 'accept-edits')) {
    return AcpPermissionPolicy.autoAcceptEdits;
  }
  final hasExplicitYolo = modeState.availableModes.any(
    (mode) => _choiceHasExplicitYoloToken(
      mode.id,
      mode.name,
      dedicatedPermissionOption: false,
    ),
  );
  String? currentName;
  for (final mode in modeState.availableModes) {
    if (mode.id == modeState.currentModeId) {
      currentName = mode.name;
      break;
    }
  }
  return _classifyPermissionChoice(
    modeState.currentModeId,
    currentName,
    dedicatedPermissionOption: false,
    hasExplicitYoloChoice: hasExplicitYolo,
  );
}

/// Infers the active permission policy from the dedicated provider permission
/// selector or toggle (the option rendered in place of MonkeySSH's local
/// Permission pill), or `null` when the provider exposes none.
AcpPermissionPolicy? inferAcpDedicatedPermissionPolicy(
  List<AcpSessionConfigOption> configOptions,
) {
  AcpPermissionPolicy? highest;
  for (final option in configOptions) {
    if (option is! AcpSelectConfigOption && option is! AcpBooleanConfigOption) {
      continue;
    }
    if (!isAcpPermissionConfigOption(option)) continue;
    final inferred = inferAcpPermissionPolicyFromOption(option);
    if (inferred != null &&
        (highest == null || inferred.index > highest.index)) {
      highest = inferred;
    }
  }
  return highest;
}

/// Infers the active permission policy from a permission-bearing mode option
/// or legacy [modeState], or `null` when none exists.
AcpPermissionPolicy? inferAcpModePermissionPolicy(
  List<AcpSessionConfigOption> configOptions,
  AcpSessionModeState? modeState, {
  String? providerId,
}) {
  AcpPermissionPolicy? highest;
  for (final option in configOptions.whereType<AcpSelectConfigOption>()) {
    if (isAcpPermissionModeOption(option)) {
      final inferred = inferAcpPermissionPolicyFromOption(
        option,
        providerId: providerId,
      );
      if (inferred != null &&
          (highest == null || inferred.index > highest.index)) {
        highest = inferred;
      }
    }
  }
  return highest ??
      inferAcpPermissionPolicyFromModeState(modeState, providerId: providerId);
}

/// Whether [option] is a sandbox selector offering a read-only choice.
bool isAcpSandboxSelectConfigOption(AcpSelectConfigOption option) {
  final identity = '${option.id} ${option.name}'.toLowerCase();
  if (!identity.contains('sandbox')) return false;
  return _selectConfigValues(option).any(
    (entry) =>
        _normalizedPermissionToken(entry.value) == 'readonly' ||
        _normalizedPermissionToken(entry.name) == 'readonly',
  );
}

bool _choicesHaveReadOnlyMode(Iterable<({String id, String? name})> choices) =>
    choices.any(
      (choice) => _kWorkflowReadOnlyPermissionTokens.contains(
        _normalizedPermissionToken(choice.id),
      ),
    );

/// Whether [value] names a workflow read-only or plan mode choice
/// (such as `plan` or `read-only`).
bool isAcpReadOnlyModeToken(String value) => _kWorkflowReadOnlyPermissionTokens
    .contains(_normalizedPermissionToken(value));

/// Whether a provider permission control currently at [currentPolicy] must not
/// remain unchanged when enforcing [targetPolicy] and no restrictive selectable
/// fallback exists.
///
/// Always fails closed when [currentPolicy] is [AcpPermissionPolicy.yolo] under
/// any stricter [targetPolicy], or when [currentPolicy] is
/// [AcpPermissionPolicy.autoAcceptEdits] under [AcpPermissionPolicy.readOnly].
bool acpPermissionPolicyCannotRemainUnchanged({
  required AcpPermissionPolicy? currentPolicy,
  required AcpPermissionPolicy targetPolicy,
  bool dedicated = false,
}) {
  if (currentPolicy == null) return false;
  if (currentPolicy == AcpPermissionPolicy.yolo &&
      targetPolicy.index < AcpPermissionPolicy.yolo.index) {
    return true;
  }
  if (currentPolicy == AcpPermissionPolicy.autoAcceptEdits) {
    if (targetPolicy == AcpPermissionPolicy.readOnly) {
      return true;
    }
    if (dedicated &&
        targetPolicy.index < AcpPermissionPolicy.autoAcceptEdits.index) {
      return true;
    }
  }
  return false;
}

/// Whether [option] is a mode selector whose choices include a read-only or
/// plan choice (such as OpenCode's `[build, plan]` or Codex's `[read-only,
/// auto, full-access]`).
bool isAcpReadOnlyCapableModeOption(AcpSelectConfigOption option) {
  if (!_isModeSelectOption(option)) return false;
  return _choicesHaveReadOnlyMode(
    _selectConfigValues(option).map((e) => (id: e.value, name: e.name)),
  );
}

/// Whether legacy [modeState] includes a read-only or plan mode choice.
bool isAcpReadOnlyCapableModeState(AcpSessionModeState modeState) {
  if (modeState.availableModes.isEmpty || isAcpLegacyModeEffort(modeState)) {
    return false;
  }
  return _choicesHaveReadOnlyMode(
    modeState.availableModes.map((m) => (id: m.id, name: m.name)),
  );
}

/// Returns the effective permission policy for a session combining its
/// [localPolicy] with any provider-side permission selector or mode.
AcpPermissionPolicy effectiveAcpPermissionPolicy({
  required AcpPermissionPolicy localPolicy,
  required List<AcpSessionConfigOption> configOptions,
  String? providerId,
  AcpSessionModeState? modeState,
}) {
  if (localPolicy == AcpPermissionPolicy.readOnly) {
    return AcpPermissionPolicy.readOnly;
  }
  final dedicated = inferAcpDedicatedPermissionPolicy(configOptions);
  final modePolicy = inferAcpModePermissionPolicy(
    configOptions,
    modeState,
    providerId: providerId,
  );
  if (dedicated != null) {
    if (modePolicy != null && modePolicy.index > dedicated.index) {
      return modePolicy;
    }
    return dedicated;
  }
  if (modePolicy != null && modePolicy.index > localPolicy.index) {
    return modePolicy;
  }
  return localPolicy;
}

String? _pickPermissionChoice(
  Iterable<({String id, String? name})> choices, {
  required String currentId,
  required bool dedicatedPermissionOption,
  required AcpPermissionPolicy targetPolicy,
}) {
  final list = choices.toList(growable: false);
  if (list.isEmpty) return null;
  final hasExplicitYolo = list.any(
    (choice) => _choiceHasExplicitYoloToken(
      choice.id,
      choice.name,
      dedicatedPermissionOption: dedicatedPermissionOption,
    ),
  );

  String? findInteractiveAsk() {
    const preferredOrder = <String>[
      'ask',
      'default',
      'onrequest',
      'prompt',
      'manual',
      'confirm',
      'untrusted',
      'onfailure',
      'normal',
      'standard',
      'safe',
      'review',
      'strict',
      'none',
      'false',
      'off',
      'disabled',
    ];
    for (final wanted in preferredOrder) {
      for (final choice in list) {
        if (_normalizedPermissionToken(choice.id) == wanted) return choice.id;
      }
      if (dedicatedPermissionOption) {
        for (final choice in list) {
          final name = choice.name;
          if (name != null && _normalizedPermissionToken(name) == wanted) {
            return choice.id;
          }
        }
      }
    }
    return null;
  }

  String? findAutoAcceptEdits() {
    for (final choice in list) {
      final token = _normalizedPermissionToken(choice.id);
      if (_kAutoAcceptEditsPermissionTokens.contains(token)) return choice.id;
    }
    for (final choice in list) {
      if (_classifyPermissionChoice(
            choice.id,
            choice.name,
            dedicatedPermissionOption: dedicatedPermissionOption,
            hasExplicitYoloChoice: hasExplicitYolo,
          ) ==
          AcpPermissionPolicy.autoAcceptEdits) {
        return choice.id;
      }
    }
    return null;
  }

  String? findYolo() {
    for (final choice in list) {
      final token = _normalizedPermissionToken(choice.id);
      if (_kPrimaryYoloPermissionTokens.contains(token)) return choice.id;
    }
    for (final choice in list) {
      final token = _normalizedPermissionToken(choice.id);
      if (_kSecondaryYoloPermissionTokens.contains(token)) return choice.id;
    }
    for (final choice in list) {
      if (_classifyPermissionChoice(
            choice.id,
            choice.name,
            dedicatedPermissionOption: dedicatedPermissionOption,
            hasExplicitYoloChoice: hasExplicitYolo,
          ) ==
          AcpPermissionPolicy.yolo) {
        return choice.id;
      }
    }
    return null;
  }

  String? findWorkflowReadOnly() {
    for (final wanted in const ['readonly', 'plan']) {
      for (final choice in list) {
        if (_normalizedPermissionToken(choice.id) == wanted) return choice.id;
      }
      if (dedicatedPermissionOption) {
        for (final choice in list) {
          final name = choice.name;
          if (name != null && _normalizedPermissionToken(name) == wanted) {
            return choice.id;
          }
        }
      }
    }
    return null;
  }

  String? currentName;
  for (final choice in list) {
    if (choice.id == currentId) {
      currentName = choice.name;
      break;
    }
  }
  final currentPolicy = _classifyPermissionChoice(
    currentId,
    currentName,
    dedicatedPermissionOption: dedicatedPermissionOption,
    hasExplicitYoloChoice: hasExplicitYolo,
  );

  switch (targetPolicy) {
    case AcpPermissionPolicy.yolo:
      return findYolo() ?? findAutoAcceptEdits();
    case AcpPermissionPolicy.autoAcceptEdits:
      if (findAutoAcceptEdits() case final editChoice?) return editChoice;
      // Never escalate autoAcceptEdits to YOLO; downgrade from YOLO if needed.
      if (currentPolicy == AcpPermissionPolicy.yolo) {
        return findInteractiveAsk() ?? findWorkflowReadOnly();
      }
      return null;
    case AcpPermissionPolicy.ask:
      if (findInteractiveAsk() case final askChoice?) return askChoice;
      // For non-dedicated modes like Codex's [read-only, auto, full-access],
      // step down from full-access to interactive auto instead of trapping in
      // read-only. Dedicated permission controls must not downgrade YOLO to
      // automatic edits; fall back to read-only/plan or fail closed instead.
      if (currentPolicy == AcpPermissionPolicy.yolo) {
        if (!dedicatedPermissionOption) {
          if (findAutoAcceptEdits() case final editChoice?) return editChoice;
        }
        return findWorkflowReadOnly();
      }
      return null;
    case AcpPermissionPolicy.readOnly:
      if (findWorkflowReadOnly() case final roChoice?) return roChoice;
      final carriesPermissions =
          dedicatedPermissionOption ||
          list.any((choice) {
            final policy = _classifyPermissionChoice(
              choice.id,
              choice.name,
              dedicatedPermissionOption: false,
              hasExplicitYoloChoice: hasExplicitYolo,
            );
            return policy == AcpPermissionPolicy.yolo ||
                policy == AcpPermissionPolicy.autoAcceptEdits;
          });
      if (carriesPermissions) {
        return findInteractiveAsk();
      }
      return null;
  }
}

/// Selects the target value for [option] matching [targetPolicy], or returns
/// `null` when [option] does not control permissions or has no matching choice.
Object? selectAcpPermissionOptionValue(
  AcpSessionConfigOption option,
  AcpPermissionPolicy targetPolicy,
) {
  switch (option) {
    case AcpBooleanConfigOption():
      return switch (_booleanPermissionPolarity(option)) {
        _AcpBooleanPermissionPolarity.yolo =>
          targetPolicy == AcpPermissionPolicy.yolo,
        _AcpBooleanPermissionPolarity.autoAcceptEdits =>
          targetPolicy == AcpPermissionPolicy.yolo ||
              targetPolicy == AcpPermissionPolicy.autoAcceptEdits,
        _AcpBooleanPermissionPolarity.invertedAsk =>
          targetPolicy != AcpPermissionPolicy.yolo,
        null => null,
      };
    case AcpSelectConfigOption(:final currentValue):
      final dedicated = isAcpPermissionConfigOption(option);
      if (dedicated) {
        return _pickPermissionChoice(
          _selectConfigValues(option)
              .map((entry) => (id: entry.value, name: entry.name)),
          currentId: currentValue,
          dedicatedPermissionOption: true,
          targetPolicy: targetPolicy,
        );
      }
      if (targetPolicy == AcpPermissionPolicy.readOnly) {
        if (isAcpSandboxSelectConfigOption(option)) {
          return _pickPermissionChoice(
            _selectConfigValues(option)
                .map((entry) => (id: entry.value, name: entry.name)),
            currentId: currentValue,
            dedicatedPermissionOption: true,
            targetPolicy: targetPolicy,
          );
        }
        if (_isModeSelectOption(option) &&
            (isAcpPermissionModeOption(option) ||
                isAcpReadOnlyCapableModeOption(option))) {
          return _pickPermissionChoice(
            _selectConfigValues(option)
                .map((entry) => (id: entry.value, name: entry.name)),
            currentId: currentValue,
            dedicatedPermissionOption: false,
            targetPolicy: targetPolicy,
          );
        }
        return null;
      }
      if (!isAcpPermissionModeOption(option)) return null;
      return _pickPermissionChoice(
        _selectConfigValues(option)
            .map((entry) => (id: entry.value, name: entry.name)),
        currentId: currentValue,
        dedicatedPermissionOption: false,
        targetPolicy: targetPolicy,
      );
    case AcpUnknownConfigOption():
      return null;
  }
}

/// Selects the target mode id for legacy [modeState] matching [targetPolicy],
/// or returns `null` when [modeState] does not carry permissions or has no
/// matching choice.
String? selectAcpPermissionModeId(
  AcpSessionModeState modeState,
  AcpPermissionPolicy targetPolicy,
) {
  if (targetPolicy == AcpPermissionPolicy.readOnly) {
    if (!isAcpPermissionModeState(modeState) &&
        !isAcpReadOnlyCapableModeState(modeState)) {
      return null;
    }
    return _pickPermissionChoice(
      modeState.availableModes.map((mode) => (id: mode.id, name: mode.name)),
      currentId: modeState.currentModeId,
      dedicatedPermissionOption: false,
      targetPolicy: targetPolicy,
    );
  }
  if (!isAcpPermissionModeState(modeState)) return null;
  return _pickPermissionChoice(
    modeState.availableModes.map((mode) => (id: mode.id, name: mode.name)),
    currentId: modeState.currentModeId,
    dedicatedPermissionOption: false,
    targetPolicy: targetPolicy,
  );
}

/// Whether [option] represents a reasoning/thinking effort selector, matching
/// the quick selector classification.
bool isAcpEffortConfigOption(AcpSelectConfigOption option) {
  final category = (option.category ?? '').trim().toLowerCase();
  if (category == 'thought_level' ||
      category == 'thought' ||
      category == 'thinking') {
    return true;
  }
  if (category == 'speed' || category == 'model_config') {
    return false;
  }
  final identity = '${option.id} ${option.name}'.toLowerCase();
  if (identity.contains('effort') ||
      identity.contains('reasoning') ||
      identity.contains('thinking')) {
    return true;
  }
  final values = [
    for (final value in option.options) value.value,
    for (final group in option.groups)
      for (final value in group.options) value.value,
  ];
  return values.any(_isEffortStrengthLevel) && values.every(_isEffortLevel);
}

/// Whether [option] represents a generic non-effort, non-permission mode
/// selector (such as Plan/Build), matching the quick selector classification.
bool isAcpGenericModeConfigOption(AcpSelectConfigOption option) {
  final category = (option.category ?? '').trim().toLowerCase();
  return category == 'mode' &&
      !isAcpEffortConfigOption(option) &&
      !isAcpPermissionConfigOption(option);
}

/// Whether a legacy [AcpSessionModeState] actually represents reasoning effort
/// levels rather than workflow modes.
bool isAcpLegacyModeEffort(AcpSessionModeState state) =>
    state.availableModes.any(
      (mode) =>
          _isEffortStrengthLevel(mode.id) || _isEffortStrengthLevel(mode.name),
    ) &&
    state.availableModes.every(
      (mode) => _isEffortLevel(mode.id) || _isEffortLevel(mode.name),
    );

bool _isEffortStrengthLevel(String value) => const {
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
}.contains(_normalizedEffortValue(value));

bool _isEffortLevel(String value) => const {
  'off',
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
  'auto',
  'default',
}.contains(_normalizedEffortValue(value));

String _normalizedEffortValue(String value) =>
    value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');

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
/// When [skipSavedPermissions] is true (for example when host YOLO mode is
/// enabled), saved entries flagged in [savedPermissionOptionIds] or matching
/// [isAcpPermissionConfigId] are omitted so they do not override host YOLO
/// defaults; explicit picks are still honored.
///
/// When [saved] contributes no entries, [explicit] is returned in its original
/// order. Otherwise [saved]'s persisted order is preserved with literal `model`
/// keys and any ids in [explicitModelOptionIds] promoted first so the model
/// applies before dependent options such as effort.
Map<String, Object> mergeAcpInitialConfigOptions({
  required Map<String, Object> saved,
  required Map<String, Object> explicit,
  Set<String> savedPermissionOptionIds = const <String>{},
  Set<String> explicitModelOptionIds = const <String>{},
  bool skipSavedPermissions = false,
}) {
  final filteredSaved = skipSavedPermissions
      ? <String, Object>{
          for (final MapEntry(:key, :value) in saved.entries)
            if (!savedPermissionOptionIds.contains(key) &&
                !isAcpPermissionConfigId(key))
              key: value,
        }
      : saved;
  if (filteredSaved.isEmpty) return explicit;
  if (explicit.isEmpty) {
    return _prioritizeModelOption(
      filteredSaved,
      extraModelIds: explicitModelOptionIds,
    );
  }
  final merged = <String, Object>{...filteredSaved, ...explicit};
  return _prioritizeModelOption(merged, extraModelIds: explicitModelOptionIds);
}

Map<String, Object> _prioritizeModelOption(
  Map<String, Object> entries, {
  Set<String> extraModelIds = const <String>{},
}) {
  if (entries.length <= 1) return entries;
  final models = <String, Object>{};
  final others = <String, Object>{};
  for (final MapEntry(:key, :value) in entries.entries) {
    if (key.trim().toLowerCase() == 'model' || extraModelIds.contains(key)) {
      models[key] = value;
    } else {
      others[key] = value;
    }
  }
  if (models.isEmpty || others.isEmpty) return entries;
  return <String, Object>{...models, ...others};
}
