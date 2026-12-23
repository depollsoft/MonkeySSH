/// Settings a new native session starts with, picked in the new-session
/// sheet before the session exists (unstable ACP `session/options`).
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_agent_config_preferences.dart';
import '../../domain/models/acp_protocol.dart';
import '../models/acp_select_choice_groups.dart';
import 'acp_config_option_controls.dart';

/// Where reading one agent's new-session options stands.
enum AcpNewSessionOptionsStatus {
  /// The request is in flight.
  loading,

  /// No running agent can answer; nothing is shown.
  unavailable,

  /// The agent failed or did not answer in time.
  failed,

  /// The options are listed.
  loaded,
}

/// Reads one agent's new-session options once and holds the user's picks.
///
/// The sheet keeps one per host and provider, so each agent is asked at
/// most once per sheet opening: some agents start a runtime to answer.
class AcpNewSessionOptionsController extends ChangeNotifier {
  /// Creates a controller that reads the options through [load].
  ///
  /// [load] answers `null` when no running agent can be asked. When
  /// [loadSaved] is provided, remembered picks for the host and provider are
  /// pre-selected for options that still offer them.
  AcpNewSessionOptionsController(
    this._load, {
    Future<Map<String, Object>> Function()? loadSaved,
    Future<Set<String>> Function()? loadSavedPermissionOptionIds,
    Future<bool> Function()? skipSavedPermissions,
  }) : _loadSaved = loadSaved,
       _loadSavedPermissionOptionIds = loadSavedPermissionOptionIds,
       _skipSavedPermissions = skipSavedPermissions;

  final Future<AcpSessionOptions?> Function() _load;
  final Future<Map<String, Object>> Function()? _loadSaved;
  final Future<Set<String>> Function()? _loadSavedPermissionOptionIds;
  final Future<bool> Function()? _skipSavedPermissions;
  var _status = AcpNewSessionOptionsStatus.loading;
  var _listed = const <AcpSessionConfigOption>[];
  final _savedPicks = <String, Object>{};
  final _userPicks = <String, Object>{};
  var _started = false;
  var _disposed = false;

  /// Where the read stands.
  AcpNewSessionOptionsStatus get status => _status;

  /// The options as the agent listed them, with remembered and user picks
  /// applied.
  List<AcpSessionConfigOption> get options => [
    for (final option in _listed) _withPick(option),
  ];

  /// Whether the currently selected model differs from the default model whose
  /// options `session/options` listed.
  bool get _selectedModelDiffersFromListedDefault => _listed
      .whereType<AcpSelectConfigOption>()
      .where(isAcpModelConfigOption)
      .any((option) {
        final selected = _userPicks[option.id] ?? _savedPicks[option.id];
        return selected is String && selected != option.currentValue;
      });

  /// Model selector option ids from the agent's listed options (even when not
  /// literally named `model`), so launch merging orders them before dependent
  /// options such as effort.
  Set<String> get modelOptionIds => Set<String>.unmodifiable({
    for (final option in _listed)
      if (isAcpModelConfigOption(option)) option.id,
  });

  /// The explicit picks made in this sheet that either differ from the agent's
  /// defaults or override a remembered value, plus default resets for
  /// remembered options the default model does not offer once the user
  /// switches back to that model, in the agent's order.
  Map<String, Object> get initialConfigOptions {
    final modelDiffers = _selectedModelDiffersFromListedDefault;
    return <String, Object>{
      for (final option in _listed)
        if (_userPicks[option.id] case final value?)
          if (switch (option) {
            AcpSelectConfigOption(:final currentValue) =>
              value is String &&
                  (value != currentValue || _savedPicks.containsKey(option.id)),
            AcpBooleanConfigOption(:final currentValue) =>
              value is bool &&
                  (value != currentValue || _savedPicks.containsKey(option.id)),
            AcpUnknownConfigOption() => false,
          })
            option.id: value
          else
            ...const <String, Object>{}
        else if (!modelDiffers &&
            option is AcpSelectConfigOption &&
            _savedPicks[option.id] is String &&
            !option.offers(_savedPicks[option.id]! as String))
          option.id: option.currentValue,
    };
  }

  /// Every explicit pick made in this sheet (including values matching the
  /// agent's default, so reverting a remembered option updates storage).
  Map<String, Object> get userPicks =>
      Map<String, Object>.unmodifiable(_userPicks);

  /// Option ids in the order the agent listed them.
  List<String> get listedOptionOrder =>
      List<String>.unmodifiable([for (final option in _listed) option.id]);

  /// Asks the agent, the first time only.
  void start() {
    if (_started) return;
    _started = true;
    unawaited(_read());
  }

  Future<void> _read() async {
    AcpSessionOptions? options;
    var status = AcpNewSessionOptionsStatus.loaded;
    try {
      options = await _load();
      if (options == null) status = AcpNewSessionOptionsStatus.unavailable;
    } on Object {
      status = AcpNewSessionOptionsStatus.failed;
    }
    if (_disposed) return;
    _listed = options?.configOptions ?? const <AcpSessionConfigOption>[];
    if (status == AcpNewSessionOptionsStatus.loaded &&
        _listed.isNotEmpty &&
        _loadSaved != null) {
      var saved = const <String, Object>{};
      var savedPermissionIds = const <String>{};
      var skipPermissions = false;
      try {
        saved = await _loadSaved();
        if (_loadSavedPermissionOptionIds != null) {
          savedPermissionIds = await _loadSavedPermissionOptionIds();
        }
        if (_skipSavedPermissions != null) {
          skipPermissions = await _skipSavedPermissions();
        }
      } on Object {
        saved = const <String, Object>{};
      }
      if (_disposed) return;
      _savedPicks.clear();
      bool isPermission(AcpSessionConfigOption option) =>
          savedPermissionIds.contains(option.id) ||
          isAcpPermissionConfigOption(option);
      var savedModelChanged = false;
      for (final option in _listed) {
        if (skipPermissions && isPermission(option)) continue;
        if (!isAcpModelConfigOption(option)) continue;
        final value = saved[option.id];
        if (option is AcpSelectConfigOption &&
            value is String &&
            option.offers(value)) {
          _savedPicks[option.id] = value;
          if (value != option.currentValue) {
            savedModelChanged = true;
          }
        }
      }
      for (final option in _listed) {
        if (skipPermissions && isPermission(option)) continue;
        if (isAcpModelConfigOption(option)) continue;
        final value = saved[option.id];
        if (value == null) continue;
        final valid = switch (option) {
          // A saved choice such as a higher effort level may belong to the
          // remembered model rather than the default model whose options
          // `session/options` listed. Keep it visible so the sheet matches
          // what launch sends and lets the user override it explicitly.
          AcpSelectConfigOption() =>
            value is String && (option.offers(value) || savedModelChanged),
          AcpBooleanConfigOption() => value is bool,
          AcpUnknownConfigOption() => false,
        };
        if (valid) {
          _savedPicks[option.id] = value;
        }
      }
    }
    _status = status;
    notifyListeners();
  }

  /// Records [value] for option [configId].
  void pick(String configId, Object value) {
    _userPicks[configId] = value;
    notifyListeners();
  }

  AcpSessionConfigOption _withPick(AcpSessionConfigOption option) {
    final userPick = _userPicks[option.id];
    final savedPick = _savedPicks[option.id];
    final pick =
        userPick ??
        switch ((option, savedPick)) {
          (final AcpSelectConfigOption select, final String value)
              when !select.offers(value) &&
                  !_selectedModelDiffersFromListedDefault =>
            null,
          _ => savedPick,
        };
    return switch ((option, pick)) {
      (final AcpSelectConfigOption select, final String value) =>
        AcpSelectConfigOption(
          id: select.id,
          name: select.name,
          currentValue: value,
          options: select.options,
          groups: select.groups,
          description: select.description,
          category: select.category,
          meta: select.meta,
          extensions: select.extensions,
        ),
      (final AcpBooleanConfigOption toggle, final bool value) =>
        AcpBooleanConfigOption(
          id: toggle.id,
          name: toggle.name,
          currentValue: value,
          description: toggle.description,
          category: toggle.category,
          meta: toggle.meta,
          extensions: toggle.extensions,
        ),
      _ => option,
    };
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The new-session sheet's "Session settings" section: a one-line summary
/// that opens the agent's own settings controls.
class AcpNewSessionOptionsSection extends StatefulWidget {
  /// Creates the section for [controller].
  const AcpNewSessionOptionsSection({
    required this.controller,
    required this.enabled,
    super.key,
  });

  /// The selected agent's options.
  final AcpNewSessionOptionsController controller;

  /// Whether the controls accept input.
  final bool enabled;

  @override
  State<AcpNewSessionOptionsSection> createState() =>
      _AcpNewSessionOptionsSectionState();
}

class _AcpNewSessionOptionsSectionState
    extends State<AcpNewSessionOptionsSection> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      final theme = Theme.of(context);
      final muted = theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      );
      final options = controller.options;
      final Widget? body;
      String? detail;
      Widget? action;
      switch (controller.status) {
        case AcpNewSessionOptionsStatus.unavailable:
          return const SizedBox.shrink();
        case AcpNewSessionOptionsStatus.loaded when options.isEmpty:
          return const SizedBox.shrink();
        case AcpNewSessionOptionsStatus.loading:
          body = Text('Reading the agent’s settings…', style: muted);
        case AcpNewSessionOptionsStatus.failed:
          body = Text(
            'Couldn’t read the agent’s settings. It starts with its own.',
            style: muted,
          );
        case AcpNewSessionOptionsStatus.loaded:
          // Expanded, the controls show every value themselves.
          detail = _expanded ? null : _summary(options);
          action = TextButton.icon(
            key: const ValueKey('acp-new-session-options-toggle'),
            onPressed: () => setState(() => _expanded = !_expanded),
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.onSurfaceVariant,
              minimumSize: const Size(44, 44),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
            icon: Icon(_expanded ? Icons.expand_less : Icons.tune, size: 18),
            label: Text(_expanded ? 'Done' : 'Change'),
          );
          body = _expanded
              ? AcpConfigOptionControls(
                  key: const ValueKey('acp-new-session-options-controls'),
                  embedded: true,
                  options: options,
                  enabled: widget.enabled,
                  onSetConfigOption: (configId, value) async =>
                      controller.pick(configId, value),
                )
              : null;
      }
      return Column(
        key: const ValueKey('acp-new-session-options'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: FluttyTheme.spacingSm),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Row(
              children: [
                Text('Session settings', style: theme.textTheme.labelLarge),
                Expanded(
                  child: detail == null
                      ? const SizedBox.shrink()
                      : Text(
                          ' · $detail',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                ),
                ?action,
              ],
            ),
          ),
          ?body,
        ],
      );
    },
  );

  /// The chosen model's name, or the first setting's value, by its label.
  static String? _summary(List<AcpSessionConfigOption> options) {
    final summarized =
        options
            .whereType<AcpSelectConfigOption>()
            .where((option) => option.category?.toLowerCase() == 'model')
            .firstOrNull ??
        options.whereType<AcpSelectConfigOption>().firstOrNull;
    if (summarized == null) return null;
    final isModel = summarized.category?.toLowerCase() == 'model';
    final choices = acpSelectConfigChoices(
      summarized,
      inferModelGroups: isModel,
    );
    final label = choices
        .where((choice) => choice.value == summarized.currentValue)
        .map((choice) => choice.label.trim())
        .where((name) => name.isNotEmpty)
        .firstOrNull;
    return label ??
        (summarized.currentValue.isEmpty ? null : summarized.currentValue);
  }
}
