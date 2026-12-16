import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../../domain/models/acp_active_model.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/services/pi_model_scope_metadata_service.dart';

/// A selectable choice inside an ACP quick selector menu.
@immutable
class AcpQuickChoice {
  /// Creates a quick-selector choice.
  const AcpQuickChoice({
    required this.value,
    required this.label,
    this.description,
    this.group,
    this.name,
  });

  /// Stable option value sent back to the agent or handler.
  final String value;

  /// Human-readable label shown for this choice.
  final String label;

  /// Optional secondary description shown in the picker.
  final String? description;

  /// Name of the group the agent lists this choice under, if it has one.
  final String? group;

  /// The choice's name within [group]; [label] names both.
  final String? name;
}

/// View model for one horizontal quick selector chip above the ACP composer.
@immutable
class AcpQuickSelectorData {
  /// Creates a quick selector descriptor.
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
    this.appliesNextTurn = false,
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
    appliesNextTurn: appliesNextTurn,
  );

  /// Chip label (for example `Model`, `Effort`, `Permission`).
  final String label;

  /// Currently selected choice value.
  final String currentValue;

  /// Whether [currentValue] was chosen while a turn ran and the agent
  /// applies it once that turn ends.
  final bool appliesNextTurn;

  /// Primary visible choices.
  final List<AcpQuickChoice> choices;

  /// Secondary choices collapsed behind an expandable section (for example
  /// models outside Pi's `enabledModels` scope).
  final List<AcpQuickChoice> hiddenChoices;

  /// Invoked when the user selects one of [choices] or [hiddenChoices].
  final Future<void> Function(String value) onSelected;

  /// What the menu offers besides a value of its own, listed below the
  /// choices under [actionsLabel]: the other agents a chat can go on with.
  final List<AcpQuickChoice> actions;

  /// Section heading for [actions].
  final String? actionsLabel;

  /// Invoked when the user picks one of [actions].
  final Future<void> Function(String value)? onAction;

  /// Whether a choice can be made now.
  final bool enabled;
}

/// Visible/hidden split produced by a provider's model-choice transform.
typedef AcpModelChoicePartition = ({
  List<AcpQuickChoice> visible,
  List<AcpQuickChoice> hidden,
});

/// Sends a single text prompt (for example a slash command) to the live ACP
/// session and returns the resulting stop reason.
typedef AcpProviderPromptSender = Future<AcpStopReason> Function(String text);

/// Per-chat mutable state owned by an [AcpProviderChatAdapter].
abstract class AcpProviderChatState {
  /// Synchronizes optional host metadata for [session] (no-op by default).
  void syncSession(
    AcpSessionState session, {
    required int? connectionId,
    required Future<SftpClient?> Function() ensureSftpClient,
  }) {}

  /// Releases resources and suppresses late async callbacks.
  void dispose() {}
}

/// Provider-specific quick-selector and session-metadata extension registered
/// by ACP provider ID.
///
/// Centralizes provider quirks (Pi model scoping, Copilot Fusion tier control)
/// so `AgentChatScreen` and `buildAcpQuickSelectors` stay provider-agnostic.
abstract class AcpProviderChatAdapter {
  /// Creates an adapter.
  const AcpProviderChatAdapter();

  /// Creates per-chat mutable state that calls [onChanged] when updated.
  AcpProviderChatState createState({required VoidCallback onChanged});

  /// Transforms and optionally partitions model choices for both
  /// `configOptions` and legacy `modelState`.
  AcpModelChoicePartition transformModelChoices(
    AcpSessionState session, {
    required List<AcpQuickChoice> choices,
    required String currentValue,
    required AcpProviderChatState? state,
  }) => (visible: choices, hidden: const <AcpQuickChoice>[]);

  /// Returns synthetic quick selectors inserted immediately after the Model
  /// selector.
  List<AcpQuickSelectorData> extraSelectorsAfterModel(
    AcpSessionState session, {
    required List<AcpQuickChoice> rawModelChoices,
    required String? currentModelId,
    required AcpProviderChatState? state,
    required AcpProviderPromptSender? sendPrompt,
  }) => const <AcpQuickSelectorData>[];
}

/// The model id Copilot CLI gives Copilot Fusion.
const copilotFusionModelId = kAcpCopilotFusionModelId;

/// The Copilot CLI command that sets the Copilot Fusion [tier].
String copilotFusionTierCommand(String tier) => '/model fusion $tier';

/// Per-chat state for [PiAcpProviderChatAdapter]: caches host `enabledModels`
/// scope patterns loaded over SFTP for the active SSH connection and `cwd`.
final class PiAcpProviderChatState extends AcpProviderChatState {
  /// Creates Pi chat state.
  PiAcpProviderChatState({
    VoidCallback? onChanged,
    List<String>? enabledModelPatterns,
    PiModelScopeMetadataService metadataService =
        const PiModelScopeMetadataService(),
  }) : _onChanged = onChanged,
       _enabledModelPatterns = enabledModelPatterns,
       _metadataService = metadataService;

  final VoidCallback? _onChanged;
  final PiModelScopeMetadataService _metadataService;
  String? _identity;
  List<String>? _enabledModelPatterns;
  var _loading = false;
  var _disposed = false;

  /// Effective `enabledModels` patterns loaded for this session, if any.
  List<String>? get enabledModelPatterns => _enabledModelPatterns;

  @override
  void syncSession(
    AcpSessionState session, {
    required int? connectionId,
    required Future<SftpClient?> Function() ensureSftpClient,
  }) {
    if (_disposed || connectionId == null) return;
    final identity = '$connectionId:${session.cwd}';
    if (_loading || _identity == identity) return;
    _loading = true;
    unawaited(_load(identity, session.cwd, ensureSftpClient));
  }

  Future<void> _load(
    String identity,
    String? cwd,
    Future<SftpClient?> Function() ensureSftpClient,
  ) async {
    List<String>? patterns;
    try {
      final sftp = await ensureSftpClient();
      if (sftp != null) {
        patterns = await _metadataService.load(sftp, cwd: cwd);
      }
    } on Object {
      patterns = null;
    }
    if (_disposed) return;
    _identity = identity;
    _enabledModelPatterns = patterns;
    _loading = false;
    _onChanged?.call();
  }

  @override
  void dispose() {
    _disposed = true;
  }
}

/// Chat adapter for Pi: loads `enabledModels` scope patterns and partitions
/// Pi's model selector into visible (scoped) and hidden choices.
final class PiAcpProviderChatAdapter extends AcpProviderChatAdapter {
  /// Creates the Pi chat adapter.
  const PiAcpProviderChatAdapter();

  @override
  AcpProviderChatState createState({required VoidCallback onChanged}) =>
      PiAcpProviderChatState(onChanged: onChanged);

  @override
  AcpModelChoicePartition transformModelChoices(
    AcpSessionState session, {
    required List<AcpQuickChoice> choices,
    required String currentValue,
    required AcpProviderChatState? state,
  }) {
    final patterns = state is PiAcpProviderChatState
        ? state.enabledModelPatterns
        : null;
    if (patterns == null || patterns.isEmpty) {
      return (visible: choices, hidden: const <AcpQuickChoice>[]);
    }
    final byValue = <String, AcpQuickChoice>{
      for (final choice in choices) choice.value: choice,
    };
    final scopedIds = resolvePiScopedModelIds(
      patterns: patterns,
      availableModelIds: byValue.keys.toList(growable: false),
      modelNames: <String, String>{
        for (final choice in choices) choice.value: choice.label,
      },
    );
    final visible = <AcpQuickChoice>[for (final id in scopedIds) ?byValue[id]];
    final current = byValue[currentValue];
    if (current != null &&
        !visible.any((choice) => choice.value == currentValue)) {
      visible.insert(0, current);
    }
    final visibleValues = visible.map((choice) => choice.value).toSet();
    final hidden = choices
        .where((choice) => !visibleValues.contains(choice.value))
        .toList(growable: false);
    return (
      visible: List<AcpQuickChoice>.unmodifiable(visible),
      hidden: List<AcpQuickChoice>.unmodifiable(hidden),
    );
  }
}

/// Per-chat state for [CopilotAcpProviderChatAdapter]: remembers the Copilot
/// Fusion tier last selected from this chat.
final class CopilotAcpProviderChatState extends AcpProviderChatState {
  /// Creates Copilot chat state.
  CopilotAcpProviderChatState({VoidCallback? onChanged, String? fusionTier})
    : _onChanged = onChanged,
      _fusionTier = fusionTier;

  final VoidCallback? _onChanged;
  String? _fusionTier;
  var _disposed = false;

  /// The Copilot Fusion tier last chosen in this chat, or `null` if unknown.
  String? get fusionTier => _fusionTier;

  /// Records a chosen [tier] and notifies listeners.
  void setFusionTier(String tier) {
    if (_disposed) return;
    _fusionTier = tier;
    _onChanged?.call();
  }

  @override
  void dispose() {
    _disposed = true;
  }
}

/// Chat adapter for Copilot CLI: labels the `auto` model as Copilot Fusion
/// and exposes a synthetic `Fusion tier` selector backed by `/model fusion`.
final class CopilotAcpProviderChatAdapter extends AcpProviderChatAdapter {
  /// Creates the Copilot CLI chat adapter.
  const CopilotAcpProviderChatAdapter();

  @override
  AcpProviderChatState createState({required VoidCallback onChanged}) =>
      CopilotAcpProviderChatState(onChanged: onChanged);

  @override
  AcpModelChoicePartition transformModelChoices(
    AcpSessionState session, {
    required List<AcpQuickChoice> choices,
    required String currentValue,
    required AcpProviderChatState? state,
  }) {
    // Copilot can list Auto more than once. Keep its first position and
    // leave every concrete model (including identically named ones) alone.
    final first = choices.indexWhere(
      (choice) => choice.value == copilotFusionModelId,
    );
    if (first < 0) {
      return (visible: choices, hidden: const <AcpQuickChoice>[]);
    }
    final relabeled = List<AcpQuickChoice>.unmodifiable([
      ...choices.take(first),
      const AcpQuickChoice(
        value: copilotFusionModelId,
        label: kAcpCopilotFusionLabel,
        description: 'Copilot picks the models and workflow for each task.',
      ),
      for (final choice in choices.skip(first + 1))
        if (choice.value != copilotFusionModelId) choice,
    ]);
    return (visible: relabeled, hidden: const <AcpQuickChoice>[]);
  }

  @override
  List<AcpQuickSelectorData> extraSelectorsAfterModel(
    AcpSessionState session, {
    required List<AcpQuickChoice> rawModelChoices,
    required String? currentModelId,
    required AcpProviderChatState? state,
    required AcpProviderPromptSender? sendPrompt,
  }) {
    final offered =
        sendPrompt != null &&
        currentModelId == copilotFusionModelId &&
        rawModelChoices.any((choice) => choice.value == copilotFusionModelId) &&
        session.availableCommands.any((command) => command.name == 'model');
    if (!offered) return const <AcpQuickSelectorData>[];
    final copilotState = state is CopilotAcpProviderChatState ? state : null;
    // ACP carries no option for the Fusion tier, so it is set with Copilot's
    // own /model command, and only a tier chosen here is known.
    return <AcpQuickSelectorData>[
      AcpQuickSelectorData(
        label: 'Fusion tier',
        currentValue: copilotState?.fusionTier ?? '',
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
        onSelected: (tier) async {
          final stopReason = await sendPrompt(copilotFusionTierCommand(tier));
          if (stopReason != AcpStopReason.endTurn) {
            throw StateError('Copilot did not set the Fusion tier');
          }
          copilotState?.setFusionTier(tier);
        },
      ),
    ];
  }
}

final Map<String, AcpProviderChatAdapter> _adaptersByProviderId =
    Map<String, AcpProviderChatAdapter>.unmodifiable({
      AcpBuiltinProviderIds.pi: const PiAcpProviderChatAdapter(),
      AcpBuiltinProviderIds.copilotCli: const CopilotAcpProviderChatAdapter(),
    });

/// Returns the chat/quick-selector extension registered for [providerId], or
/// `null` when the provider needs no custom chat-screen adaptation.
AcpProviderChatAdapter? acpProviderChatAdapterFor(String providerId) =>
    _adaptersByProviderId[providerId];
