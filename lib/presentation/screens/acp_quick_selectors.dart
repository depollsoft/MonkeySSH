// ignore_for_file: public_member_api_docs

import 'package:flutter/foundation.dart';

import '../../domain/models/acp_handoff.dart';
import '../../domain/models/acp_permission_policy.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/services/pi_model_scope_metadata_service.dart';

List<AcpQuickSelectorData> buildAcpQuickSelectors(
  AcpSessionState session, {
  required String providerId,
  required List<String>? piEnabledModelPatterns,
  required Future<void> Function(String configId, Object value) setConfigOption,
  required Future<void> Function(String value) setModel,
  required Future<void> Function(String value) setMode,
  Future<void> Function(AcpPermissionPolicy policy)? setPermissionPolicy,
  Future<void> Function({required bool enabled})? setAutoApprovePermissions,
  String? copilotFusionTier,
  Future<void> Function(String tier)? setCopilotFusionTier,
  List<AcpHandoffAgent> switchAgents = const <AcpHandoffAgent>[],
  Future<void> Function(AcpHandoffAgent agent)? switchAgent,
}) {
  ({List<AcpQuickChoice> visible, List<AcpQuickChoice> hidden})
  partitionPiModelChoices(
    List<AcpQuickChoice> allChoices,
    String currentValue,
  ) {
    final patterns = piEnabledModelPatterns;
    if (providerId != AcpBuiltinProviderIds.pi ||
        patterns == null ||
        patterns.isEmpty) {
      return (visible: allChoices, hidden: const <AcpQuickChoice>[]);
    }
    final byValue = <String, AcpQuickChoice>{
      for (final choice in allChoices) choice.value: choice,
    };
    final scopedIds = resolvePiScopedModelIds(
      patterns: patterns,
      availableModelIds: byValue.keys.toList(growable: false),
      modelNames: <String, String>{
        for (final choice in allChoices) choice.value: choice.label,
      },
    );
    final visible = <AcpQuickChoice>[for (final id in scopedIds) ?byValue[id]];
    final current = byValue[currentValue];
    if (current != null &&
        !visible.any((choice) => choice.value == currentValue)) {
      visible.insert(0, current);
    }
    final visibleValues = visible.map((choice) => choice.value).toSet();
    final hidden = allChoices
        .where((choice) => !visibleValues.contains(choice.value))
        .toList(growable: false);
    return (
      visible: List<AcpQuickChoice>.unmodifiable(visible),
      hidden: List<AcpQuickChoice>.unmodifiable(hidden),
    );
  }

  final generic = session.configOptions.whereType<AcpSelectConfigOption>();
  AcpSelectConfigOption? firstMatching(
    bool Function(AcpSelectConfigOption option) matches,
  ) => generic.where(matches).firstOrNull;

  final modelOption = firstMatching(
    (option) => (option.category ?? '').toLowerCase() == 'model',
  );
  final effortOption = firstMatching(_quickConfigOptionIsEffort);
  final permissionOption = firstMatching(_quickConfigOptionIsPermissionMode);
  final permissionToggle = session.configOptions
      .whereType<AcpBooleanConfigOption>()
      .where(_quickConfigOptionIsPermissionMode)
      .firstOrNull;
  final modeOption = firstMatching(
    (option) =>
        (option.category ?? '').toLowerCase() == 'mode' &&
        !_quickConfigOptionIsEffort(option) &&
        !_quickConfigOptionIsPermissionMode(option),
  );
  final selectors = <AcpQuickSelectorData>[];
  final displayedOptionIds = <String>{};

  // Copilot CLI offers Copilot Fusion over ACP as a model named "Auto".
  final copilotFusionOffered =
      providerId == AcpBuiltinProviderIds.copilotCli &&
      modelOption != null &&
      _quickConfigChoices(modelOption)
          .any((choice) => choice.value == copilotFusionModelId);

  void addGeneric(
    String label,
    AcpSelectConfigOption? option, {
    bool scopePiModels = false,
  }) {
    if (option == null) {
      return;
    }
    final allChoices = [
      for (final choice in _quickConfigChoices(option))
        if (copilotFusionOffered &&
            identical(option, modelOption) &&
            choice.value == copilotFusionModelId)
          const AcpQuickChoice(
            value: copilotFusionModelId,
            label: 'Copilot Fusion',
            description: 'Copilot picks the models and workflow for each task.',
          )
        else
          choice,
    ];
    if (allChoices.isEmpty) {
      return;
    }
    displayedOptionIds.add(option.id);
    final partition = scopePiModels
        ? partitionPiModelChoices(allChoices, option.currentValue)
        : (visible: allChoices, hidden: const <AcpQuickChoice>[]);
    selectors.add(
      AcpQuickSelectorData(
        label: label,
        currentValue: option.currentValue,
        choices: partition.visible,
        hiddenChoices: partition.hidden,
        onSelected: (value) => setConfigOption(option.id, value),
      ),
    );
  }

  addGeneric('Model', modelOption, scopePiModels: true);
  if (modelOption == null) {
    final state = session.modelState;
    if (state != null && state.availableModels.isNotEmpty) {
      final allChoices = [
        for (final model in state.availableModels)
          AcpQuickChoice(
            value: model.id,
            label: model.name.isEmpty ? model.id : model.name,
            description: model.description,
          ),
      ];
      final partition = partitionPiModelChoices(
        allChoices,
        state.currentModelId,
      );
      selectors.add(
        AcpQuickSelectorData(
          label: 'Model',
          currentValue: state.currentModelId,
          choices: partition.visible,
          hiddenChoices: partition.hidden,
          onSelected: (value) => setModel(value),
        ),
      );
    }
  }

  // ACP carries no option for the Fusion tier, so it is set with Copilot's
  // own /model command, and only a tier chosen here is known.
  if (copilotFusionOffered &&
      setCopilotFusionTier != null &&
      modelOption.currentValue == copilotFusionModelId &&
      session.availableCommands.any((command) => command.name == 'model')) {
    selectors.add(
      AcpQuickSelectorData(
        label: 'Fusion tier',
        currentValue: copilotFusionTier ?? '',
        // The command is a prompt, and one sent during a turn waits for it.
        // A model picked meanwhile would then lose to the older tier choice.
        enabled: session.promptStatus == AcpPromptStatus.idle,
        choices: const [
          AcpQuickChoice(
            value: 'standard',
            label: 'Standard',
            description: 'Versatile models for everyday coding.',
          ),
          AcpQuickChoice(
            value: 'high',
            label: 'High',
            description: 'Capable models for harder tasks.',
          ),
          AcpQuickChoice(
            value: 'max',
            label: 'Max',
            description: 'The most capable models for the hardest tasks.',
          ),
        ],
        onSelected: setCopilotFusionTier,
      ),
    );
  }

  addGeneric('Effort', effortOption);
  final legacyModeState = session.modeState;
  final legacyModeIsEffort =
      legacyModeState != null && _legacyModeStateIsEffort(legacyModeState);
  if (legacyModeState != null &&
      legacyModeState.availableModes.isNotEmpty &&
      (legacyModeIsEffort ? effortOption == null : modeOption == null)) {
    selectors.add(
      AcpQuickSelectorData(
        label: legacyModeIsEffort ? 'Effort' : 'Mode',
        currentValue: legacyModeState.currentModeId,
        choices: [
          for (final mode in legacyModeState.availableModes)
            AcpQuickChoice(
              value: mode.id,
              label: mode.name.isEmpty ? mode.id : mode.name,
              description: mode.description,
            ),
        ],
        onSelected: (value) => setMode(value),
      ),
    );
  }
  addGeneric('Mode', modeOption);

  addGeneric('Permission', permissionOption);
  if (permissionOption == null) {
    if (permissionToggle != null) {
      displayedOptionIds.add(permissionToggle.id);
      selectors.add(
        AcpQuickSelectorData(
          label: 'Permission',
          currentValue: permissionToggle.currentValue ? 'true' : 'false',
          choices: const [
            AcpQuickChoice(
              value: 'false',
              label: 'Ask',
              description: 'Ask before protected actions.',
            ),
            AcpQuickChoice(
              value: 'true',
              label: 'YOLO',
              description: 'Auto-approve supported actions for this session.',
            ),
          ],
          onSelected: (value) =>
              setConfigOption(permissionToggle.id, value == 'true'),
        ),
      );
    } else {
      selectors.add(
        AcpQuickSelectorData(
          label: 'Permission',
          currentValue: session.permissionPolicy.name,
          choices: [
            AcpQuickChoice(
              value: AcpPermissionPolicy.ask.name,
              label: 'Ask',
              description: 'Ask before edits and commands.',
            ),
            AcpQuickChoice(
              value: AcpPermissionPolicy.autoAcceptEdits.name,
              label: 'Auto-accept edits',
              description:
                  'Auto-approve file edits strictly inside the workspace; '
                  'still ask for commands and outside paths.',
            ),
            AcpQuickChoice(
              value: AcpPermissionPolicy.yolo.name,
              label: 'YOLO',
              description: 'Auto-approve supported actions for this session.',
            ),
          ],
          onSelected: (value) {
            final policy = AcpPermissionPolicy.values.firstWhere(
              (candidate) => candidate.name == value,
              orElse: () => value == 'true'
                  ? AcpPermissionPolicy.yolo
                  : AcpPermissionPolicy.ask,
            );
            if (setPermissionPolicy != null) {
              return setPermissionPolicy(policy);
            }
            if (setAutoApprovePermissions != null) {
              return setAutoApprovePermissions(
                enabled: policy == AcpPermissionPolicy.yolo,
              );
            }
            return Future<void>.value();
          },
        ),
      );
    }
  }

  // ACP providers may use extension categories such as Codex's
  // model_config (Fast mode) or collaboration_mode. Preserve the canonical
  // Model / Effort / Mode ordering above, then surface every remaining
  // advertised select option instead of silently hiding it.
  for (final option in generic) {
    if (!displayedOptionIds.contains(option.id)) {
      addGeneric(option.name.isEmpty ? option.id : option.name, option);
    }
  }
  // The other agents this chat can go on with are offered where the model
  // is picked, since picking one is picking whose models answer next.
  if (switchAgent != null && switchAgents.isNotEmpty) {
    final index = selectors.indexWhere((selector) => selector.label == 'Model');
    final model = index >= 0
        ? selectors.removeAt(index)
        : AcpQuickSelectorData(
            label: 'Agent',
            currentValue: providerId,
            choices: [
              AcpQuickChoice(value: providerId, label: session.providerLabel),
            ],
            onSelected: (_) async {},
          );
    selectors.insert(
      index >= 0 ? index : 0,
      model.withActions(
        [
          for (final agent in switchAgents)
            AcpQuickChoice(value: agent.id, label: agent.label),
        ],
        label: 'Hand off to',
        onAction: (id) =>
            switchAgent(switchAgents.firstWhere((agent) => agent.id == id)),
      ),
    );
  }
  // A selector whose only choice is the current value has nothing to offer.
  return [
    for (final selector in selectors)
      if (selector.actions.isNotEmpty ||
          [
            ...selector.choices,
            ...selector.hiddenChoices,
          ].any((choice) => choice.value != selector.currentValue))
        selector,
  ];
}

/// The model id Copilot CLI gives Copilot Fusion.
const copilotFusionModelId = 'auto';

/// The Copilot CLI command that sets the Copilot Fusion [tier].
String copilotFusionTierCommand(String tier) => '/model fusion $tier';

bool _quickConfigOptionIsPermissionMode(AcpSessionConfigOption option) {
  final category = (option.category ?? '').toLowerCase();
  final identity = '${option.id} ${option.name}'.toLowerCase();
  return category == 'permission' ||
      category == 'permissions' ||
      identity.contains('permission') ||
      identity.contains('approval') ||
      identity.contains('auto-approve') ||
      identity.contains('yolo');
}

bool _quickConfigOptionIsEffort(AcpSelectConfigOption option) {
  final category = (option.category ?? '').toLowerCase();
  if (category == 'thought_level' ||
      category == 'thought' ||
      category == 'thinking') {
    return true;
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

bool _legacyModeStateIsEffort(AcpSessionModeState state) =>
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
}.contains(_normalizedConfigValue(value));

bool _isEffortLevel(String value) {
  final normalized = _normalizedConfigValue(value);
  return const {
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
  }.contains(normalized);
}

String _normalizedConfigValue(String value) =>
    value.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');

List<AcpQuickChoice> _quickConfigChoices(AcpSelectConfigOption option) => [
  for (final value in option.options)
    AcpQuickChoice(
      value: value.value,
      label: value.name.isEmpty ? value.value : value.name,
      description: value.description,
    ),
  for (final group in option.groups)
    for (final value in group.options)
      AcpQuickChoice(
        value: value.value,
        label: group.name.isEmpty
            ? (value.name.isEmpty ? value.value : value.name)
            : '${group.name} · ${value.name.isEmpty ? value.value : value.name}',
        description: value.description,
        group: group.name.isEmpty ? null : group.name,
        name: value.name.isEmpty ? value.value : value.name,
      ),
];

@immutable
class AcpQuickChoice {
  const AcpQuickChoice({
    required this.value,
    required this.label,
    this.description,
    this.group,
    this.name,
  });

  final String value;
  final String label;
  final String? description;

  /// Name of the group the agent lists this choice under, if it has one.
  final String? group;

  /// The choice's name within [group]; [label] names both.
  final String? name;
}

@immutable
class AcpQuickSelectorData {
  const AcpQuickSelectorData({
    required this.label,
    required this.currentValue,
    required this.choices,
    required this.onSelected,
    this.hiddenChoices = const <AcpQuickChoice>[],
    this.enabled = true,
    this.actions = const <AcpQuickChoice>[],
    this.actionsLabel,
    this.onAction,
  });

  /// This selector, also offering [actions] under [label].
  AcpQuickSelectorData withActions(
    List<AcpQuickChoice> actions, {
    required String label,
    required Future<void> Function(String value) onAction,
  }) => AcpQuickSelectorData(
    label: this.label,
    currentValue: currentValue,
    choices: choices,
    hiddenChoices: hiddenChoices,
    onSelected: onSelected,
    enabled: enabled,
    actions: actions,
    actionsLabel: label,
    onAction: onAction,
  );

  final String label;
  final String currentValue;
  final List<AcpQuickChoice> choices;
  final List<AcpQuickChoice> hiddenChoices;
  final Future<void> Function(String value) onSelected;

  /// What the menu offers besides a value of its own, listed below the
  /// choices under [actionsLabel]: the other agents a chat can go on with.
  final List<AcpQuickChoice> actions;
  final String? actionsLabel;
  final Future<void> Function(String value)? onAction;

  /// Whether a choice can be made now.
  final bool enabled;
}
