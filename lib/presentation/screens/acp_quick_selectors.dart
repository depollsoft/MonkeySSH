// ignore_for_file: public_member_api_docs

import '../../domain/models/acp_handoff.dart';
import '../../domain/models/acp_permission_policy.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_state.dart';
import '../models/acp_provider_chat_adapter.dart';

export '../models/acp_provider_chat_adapter.dart'
    show
        AcpProviderChatState,
        AcpProviderPromptSender,
        AcpQuickChoice,
        AcpQuickSelectorData,
        copilotFusionModelId,
        copilotFusionTierCommand;

List<AcpQuickSelectorData> buildAcpQuickSelectors(
  AcpSessionState session, {
  required String providerId,
  required Future<void> Function(String configId, Object value) setConfigOption,
  required Future<void> Function(String value) setModel,
  required Future<void> Function(String value) setMode,
  Future<void> Function(AcpPermissionPolicy policy)? setPermissionPolicy,
  Future<void> Function({required bool enabled})? setAutoApprovePermissions,
  AcpProviderChatState? providerChatState,
  AcpProviderPromptSender? sendPrompt,
  List<AcpHandoffAgent> switchAgents = const <AcpHandoffAgent>[],
  Future<void> Function(AcpHandoffAgent agent)? switchAgent,
}) {
  final adapter = acpProviderChatAdapterFor(providerId);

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

  var rawModelChoices = const <AcpQuickChoice>[];
  String? currentModelId;

  void addGeneric(
    String label,
    AcpSelectConfigOption? option, {
    bool isModelOption = false,
  }) {
    if (option == null) {
      return;
    }
    final allChoices = _quickConfigChoices(option);
    if (allChoices.isEmpty) {
      return;
    }
    displayedOptionIds.add(option.id);
    final partition = isModelOption && adapter != null
        ? adapter.transformModelChoices(
            session,
            choices: allChoices,
            currentValue: option.currentValue,
            state: providerChatState,
          )
        : (visible: allChoices, hidden: const <AcpQuickChoice>[]);
    if (isModelOption) {
      rawModelChoices = allChoices;
      currentModelId = option.currentValue;
    }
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

  addGeneric('Model', modelOption, isModelOption: true);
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
      rawModelChoices = allChoices;
      currentModelId = state.currentModelId;
      final partition = adapter != null
          ? adapter.transformModelChoices(
              session,
              choices: allChoices,
              currentValue: state.currentModelId,
              state: providerChatState,
            )
          : (visible: allChoices, hidden: const <AcpQuickChoice>[]);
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

  if (adapter != null) {
    selectors.addAll(
      adapter.extraSelectorsAfterModel(
        session,
        rawModelChoices: rawModelChoices,
        currentModelId: currentModelId,
        state: providerChatState,
        sendPrompt: sendPrompt,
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
