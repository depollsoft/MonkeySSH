import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/services/acp_session_manager.dart';
import '../models/acp_provider_chat_adapter.dart';
import '../models/acp_select_choice_groups.dart';

/// Sets a generic session configuration option by id.
typedef AcpConfigOptionSetter = Future<void> Function(
  String configId,
  Object value,
);

/// Sets the legacy session mode by id.
typedef AcpLegacyModeSetter = Future<void> Function(String modeId);

/// Sets the legacy session model by id.
typedef AcpLegacyModelSetter = Future<void> Function(String modelId);

const _categoryOrder = <String>[
  'model',
  'model_config',
  'speed',
  'thought',
  'mode',
  'agent',
  'permissions',
];

/// Opens the ACP session configuration surface.
///
/// Uses a bottom sheet on narrow layouts (one-handed reach) and a centered
/// dialog on wide layouts, so the same generic controls adapt to phone and
/// desktop form factors.
Future<void> showAcpConfigOptions(
  BuildContext context, {
  required AcpSessionKey sessionKey,
}) {
  final content = Consumer(
    builder: (context, ref, child) {
      final session = ref.watch(
        acpSessionManagerStateProvider.select(
          (state) => state.asData?.value.byKeyValue(sessionKey.value),
        ),
      );
      final manager = ref.watch(acpSessionManagerProvider);
      return AcpConfigOptionControls(
        options: session?.configOptions ?? const [],
        onSetConfigOption: (configId, value) => manager.setConfigOption(
          sessionKey,
          configId: configId,
          value: value,
        ),
        modeState: session?.modeState,
        modelState: session?.modelState,
        onSetMode: (modeId) => manager.setMode(sessionKey, modeId),
        onSetModel: (modelId) => manager.setModel(sessionKey, modelId),
        enabled: session?.status == AcpConnectionStatus.ready,
        deferredOptionIds: session?.deferredConfigOptionIds ?? const {},
      );
    },
  );
  final wide = MediaQuery.sizeOf(context).width >= 600;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520, maxHeight: 640),
          child: content,
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => content,
  );
}

/// A generic list of ACP session configuration controls.
///
/// Renders [AcpSelectConfigOption] and [AcpBooleanConfigOption] values from the
/// agent's advertised metadata, grouped by category (model, model_config,
/// speed, thought_level/thought, mode, agent, permissions, then any others).
/// Unknown option types degrade to a
/// visible, disabled row rather than breaking the surface. Generic options are
/// always applied through [onSetConfigOption]; the legacy mode/model states are
/// only surfaced as a fallback when no generic option already covers them.
class AcpConfigOptionControls extends StatefulWidget {
  /// Creates configuration controls.
  const AcpConfigOptionControls({
    required this.options,
    required this.onSetConfigOption,
    super.key,
    this.modeState,
    this.modelState,
    this.onSetMode,
    this.onSetModel,
    this.enabled = true,
    this.embedded = false,
    this.deferredOptionIds = const <String>{},
  });

  /// The generic configuration options advertised by the session.
  final List<AcpSessionConfigOption> options;

  /// Applies a generic configuration change.
  final AcpConfigOptionSetter onSetConfigOption;

  /// Latest legacy mode state, when reported.
  final AcpSessionModeState? modeState;

  /// Latest legacy model state, when reported.
  final AcpModelState? modelState;

  /// Legacy mode setter used only when no generic mode option exists.
  final AcpLegacyModeSetter? onSetMode;

  /// Legacy model setter used only when no generic model option exists.
  final AcpLegacyModelSetter? onSetModel;

  /// Whether the controls accept input.
  final bool enabled;

  /// The options whose value was chosen while a turn ran, which the agent
  /// applies once that turn ends.
  final Set<String> deferredOptionIds;

  /// Lays the controls out inside a form that has its own heading, padding
  /// and scrolling: no "Session settings" title, safe area or scroll view,
  /// and rows aligned with the form's edges.
  final bool embedded;

  @override
  State<AcpConfigOptionControls> createState() =>
      _AcpConfigOptionControlsState();
}

class _AcpConfigOptionControlsState extends State<AcpConfigOptionControls> {
  final Set<String> _pending = <String>{};
  final Map<String, String> _errors = <String, String>{};

  bool get _hasGenericMode =>
      widget.options.any((option) => _categoryOf(option) == 'mode');

  bool get _hasGenericModel =>
      widget.options.any((option) => _categoryOf(option) == 'model');

  String _categoryOf(AcpSessionConfigOption option) {
    final normalized = (option.category ?? '').trim().toLowerCase();
    if (normalized.isEmpty) return 'other';
    return switch (normalized) {
      'thought_level' || 'thinking' => 'thought',
      'permission' => 'permissions',
      _ => normalized,
    };
  }

  Future<void> _run(String id, Future<void> Function() action) async {
    setState(() {
      _pending.add(id);
      _errors.remove(id);
    });
    try {
      await action();
    } on Object {
      if (mounted) {
        setState(() => _errors[id] = 'Could not apply this setting.');
      }
    } finally {
      if (mounted) {
        setState(() => _pending.remove(id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final grouped = <String, List<Widget>>{};

    void add(String category, Widget tile) =>
        grouped.putIfAbsent(category, () => <Widget>[]).add(tile);

    for (final option in widget.options) {
      add(_categoryOf(option), _buildOption(option));
    }

    final modeState = widget.modeState;
    if (modeState != null &&
        widget.onSetMode != null &&
        !_hasGenericMode &&
        modeState.availableModes.isNotEmpty) {
      add('mode', _buildLegacyMode(modeState));
    }
    final modelState = widget.modelState;
    if (modelState != null &&
        widget.onSetModel != null &&
        !_hasGenericModel &&
        modelState.availableModels.isNotEmpty) {
      add('model', _buildLegacyModel(modelState));
    }

    final categories = grouped.keys.toList()
      ..sort((a, b) {
        final ai = _categoryOrder.indexOf(a);
        final bi = _categoryOrder.indexOf(b);
        if (ai != -1 && bi != -1) return ai.compareTo(bi);
        if (ai != -1) return -1;
        if (bi != -1) return 1;
        return a.compareTo(b);
      });

    final embedded = widget.embedded;
    final edge = embedded ? 0.0 : FluttyTheme.spacingMd;
    final children = <Widget>[
      if (!embedded)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingMd,
            FluttyTheme.spacingSm,
          ),
          child: Text('Session settings', style: theme.textTheme.titleMedium),
        ),
    ];
    if (categories.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Text(
            'This agent exposes no adjustable settings.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    for (final category in categories) {
      final tiles = grouped[category]!;
      final label = _categoryLabel(category);
      // A compact form drops a heading that only repeats its one setting's
      // name, such as "Model" above "Model".
      final repeatsName =
          embedded &&
          tiles.length == 1 &&
          widget.options
              .where((option) => _categoryOf(option) == category)
              .any(
                (option) =>
                    option.name.trim().toLowerCase() == label.toLowerCase(),
              );
      if (!repeatsName) {
        children.add(
          Padding(
            padding: EdgeInsets.fromLTRB(edge, FluttyTheme.spacingSm, edge, 0),
            child: Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      }
      children.addAll(tiles);
    }

    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
    if (embedded) return column;
    return SafeArea(top: false, child: SingleChildScrollView(child: column));
  }

  EdgeInsetsGeometry? get _tilePadding =>
      widget.embedded ? EdgeInsets.zero : null;

  String _categoryLabel(String category) => switch (category) {
    'model' => 'Model',
    'model_config' => 'Model settings',
    'speed' => 'Speed',
    'thought' || 'thought_level' || 'thinking' => 'Thinking',
    'mode' => 'Mode',
    'agent' => 'Agent',
    'permissions' || 'permission' => 'Permissions',
    'other' => 'Other',
    _ => _formatCategoryLabel(category),
  };

  String _formatCategoryLabel(String category) {
    final stripped = category.replaceFirst(RegExp('^_+'), '').trim();
    if (stripped.isEmpty) return 'Other';
    final words = stripped
        .split(RegExp(r'[_\-\s]+'))
        .where((word) => word.isNotEmpty)
        .toList(growable: false);
    if (words.isEmpty) return 'Other';
    final first = words.first;
    final head = first[0].toUpperCase() + first.substring(1).toLowerCase();
    if (words.length == 1) return head;
    return [
      head,
      for (final word in words.skip(1)) word.toLowerCase(),
    ].join(' ');
  }

  Widget _buildOption(AcpSessionConfigOption option) {
    switch (option) {
      case AcpSelectConfigOption():
        return _buildSelect(
          id: option.id,
          name: option.name,
          currentValue: option.currentValue,
          choices: acpSelectConfigChoices(
            option,
            inferModelGroups: _categoryOf(option) == 'model',
          ),
          onSelected: (value) => widget.onSetConfigOption(option.id, value),
        );
      case AcpBooleanConfigOption():
        return _buildBoolean(option);
      case AcpUnknownConfigOption():
        return ListTile(
          enabled: false,
          contentPadding: _tilePadding,
          title: Text(option.name.isEmpty ? option.id : option.name),
          subtitle: const Text('Unsupported setting'),
          trailing: const Icon(Icons.help_outline),
        );
    }
  }

  Widget _buildSelect({
    required String id,
    required String name,
    required String currentValue,
    required List<AcpQuickChoice> choices,
    required Future<void> Function(String value) onSelected,
  }) {
    final theme = Theme.of(context);
    final pending = _pending.contains(id);
    final error = _errors[id];
    final current = choices
        .where((choice) => choice.value == currentValue)
        .firstOrNull;
    final showGroupLine = current?.group != null && current!.group!.isNotEmpty;
    return ListTile(
      enabled: widget.enabled && !pending,
      contentPadding: _tilePadding,
      title: Text(name.isEmpty ? id : name),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(current?.label ?? currentValue),
          if (showGroupLine)
            Text(
              current.group!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          if (widget.deferredOptionIds.contains(id))
            Text(
              'Applies after the current turn',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          if (error != null)
            Text(
              error,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
        ],
      ),
      trailing: pending
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.chevron_right),
      onTap: (widget.enabled && !pending)
          ? () async {
              final chosen = await _pickValue(
                title: name,
                currentValue: currentValue,
                choices: choices,
              );
              if (!mounted) {
                return;
              }
              if (chosen != null && chosen != currentValue) {
                await _run(id, () => onSelected(chosen));
              }
            }
          : null,
    );
  }

  Widget _buildBoolean(AcpBooleanConfigOption option) {
    final theme = Theme.of(context);
    final pending = _pending.contains(option.id);
    final error = _errors[option.id];
    return SwitchListTile(
      value: option.currentValue,
      contentPadding: _tilePadding,
      title: Text(option.name.isEmpty ? option.id : option.name),
      subtitle: (option.description != null || error != null)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (option.description != null) Text(option.description!),
                if (error != null)
                  Text(
                    error,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
              ],
            )
          : null,
      secondary: pending
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
      onChanged: (widget.enabled && !pending)
          ? (value) => _run(
              option.id,
              () => widget.onSetConfigOption(option.id, value),
            )
          : null,
    );
  }

  Widget _buildLegacyMode(AcpSessionModeState state) => _buildSelect(
    id: '__mode__',
    name: 'Mode',
    currentValue: state.currentModeId,
    choices: [
      for (final mode in state.availableModes)
        AcpQuickChoice(
          value: mode.id,
          label: mode.name.isEmpty ? mode.id : mode.name,
          description: mode.description,
        ),
    ],
    onSelected: (value) => widget.onSetMode!(value),
  );

  Widget _buildLegacyModel(AcpModelState state) => _buildSelect(
    id: '__model__',
    name: 'Model',
    currentValue: state.currentModelId,
    choices: acpLegacyModelChoices(state),
    onSelected: (value) => widget.onSetModel!(value),
  );

  Future<String?> _pickValue({
    required String title,
    required String currentValue,
    required List<AcpQuickChoice> choices,
  }) => showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => _AcpSelectOptionPickerSheet(
      title: title,
      currentValue: currentValue,
      choices: choices,
    ),
  );
}

class _AcpSelectOptionPickerSheet extends StatefulWidget {
  const _AcpSelectOptionPickerSheet({
    required this.title,
    required this.currentValue,
    required this.choices,
  });

  final String title;
  final String currentValue;
  final List<AcpQuickChoice> choices;

  @override
  State<_AcpSelectOptionPickerSheet> createState() =>
      _AcpSelectOptionPickerSheetState();
}

class _AcpSelectOptionPickerSheetState
    extends State<_AcpSelectOptionPickerSheet> {
  String? _openGroup;

  Widget _buildRadioTile(
    AcpQuickChoice choice, {
    bool inGroup = false,
    bool indented = false,
  }) {
    final description = choice.description?.trim();
    return RadioListTile<String>(
      value: choice.value,
      contentPadding: indented
          ? const EdgeInsetsDirectional.only(
              start: FluttyTheme.spacingLg,
              end: FluttyTheme.spacingMd,
            )
          : null,
      title: Text(inGroup ? choice.name ?? choice.label : choice.label),
      subtitle: description == null || description.isEmpty
          ? null
          : Text(description),
    );
  }

  Widget _buildGroupHeader(
    String name,
    ThemeData theme, {
    required bool firstSection,
  }) => Semantics(
    header: true,
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        firstSection ? FluttyTheme.spacingXs : FluttyTheme.spacingMd,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingXs,
      ),
      child: Text(
        name,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final sections = groupAcpChoices(widget.choices);
    final openGroup =
        _openGroup ??
        widget.choices
            .where((choice) => choice.value == widget.currentValue)
            .firstOrNull
            ?.group
            ?.trim();
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: RadioGroup<String>(
          groupValue: widget.currentValue,
          onChanged: (value) => Navigator.of(context).pop(value),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  FluttyTheme.spacingMd,
                  FluttyTheme.spacingSm,
                  FluttyTheme.spacingMd,
                  FluttyTheme.spacingSm,
                ),
                child: Text(widget.title, style: theme.textTheme.titleMedium),
              ),
              for (final choice in sections.ungrouped) _buildRadioTile(choice),
              if (sections.groups.isNotEmpty) ...[
                if (sections.ungrouped.isNotEmpty)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: scheme.outlineVariant,
                  ),
                if (sections.collapsible)
                  for (final group in sections.groups) ...[
                    Semantics(
                      expanded: group.name == openGroup,
                      child: ListTile(
                        key: ValueKey<String>('acp-config-group-${group.name}'),
                        leading: Icon(
                          group.name == openGroup
                              ? Icons.expand_more
                              : Icons.chevron_right,
                          size: 20,
                        ),
                        title: Text(
                          group.name,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        trailing: Text(
                          '${group.choices.length}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        onTap: () => setState(
                          () => _openGroup = group.name == openGroup
                              ? ''
                              : group.name,
                        ),
                      ),
                    ),
                    if (group.name == openGroup)
                      for (final choice in group.choices)
                        _buildRadioTile(choice, inGroup: true, indented: true),
                  ]
                else
                  for (final (index, group) in sections.groups.indexed) ...[
                    if (index > 0)
                      Divider(
                        height: 1,
                        thickness: 1,
                        color: scheme.outlineVariant,
                      ),
                    _buildGroupHeader(
                      group.name,
                      theme,
                      firstSection: index == 0 && sections.ungrouped.isEmpty,
                    ),
                    for (final choice in group.choices)
                      _buildRadioTile(choice, inGroup: true),
                  ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}
