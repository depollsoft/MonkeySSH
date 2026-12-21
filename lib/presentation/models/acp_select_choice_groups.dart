import 'package:flutter/foundation.dart';

import '../../domain/models/acp_protocol.dart';
import 'acp_provider_chat_adapter.dart';

/// Above this many grouped choices across two or more groups, a picker
/// collapses groups into expandable rows so a long catalog (such as Any-agent)
/// stays short.
const int kAcpCollapsibleChoiceThreshold = 12;

const String _kGroupSeparator = ' · ';

/// Partitioned ungrouped and grouped choices for an ACP select picker.
@immutable
final class AcpChoiceSections {
  /// Creates choice sections.
  const AcpChoiceSections({
    required this.ungrouped,
    required this.groups,
    required this.collapsible,
  });

  /// Choices without a group, shown before any grouped sections.
  final List<AcpQuickChoice> ungrouped;

  /// Named groups in declaration order, each containing at least one choice.
  final List<({String name, List<AcpQuickChoice> choices})> groups;

  /// Whether [groups] should render as collapsible rows (one open at a time)
  /// rather than always-open section headers.
  final bool collapsible;
}

/// Converts an [AcpSelectConfigOption] into flat [AcpQuickChoice] entries that
/// preserve each grouped item's [AcpQuickChoice.group] and
/// [AcpQuickChoice.name].
///
/// [AcpQuickChoice.label] stays the item name so compact pills and summaries
/// show the model rather than a long provider prefix, while pickers and
/// settings rows display [AcpQuickChoice.group] as a section header or
/// secondary line.
///
/// When [inferModelGroups] is true (for model options), flat choices that
/// share a `<Provider> · <Model>` label prefix are promoted into groups so
/// providers like Hermes render under section headers instead of repeating the
/// provider name on every row.
List<AcpQuickChoice> acpSelectConfigChoices(
  AcpSelectConfigOption option, {
  bool inferModelGroups = false,
}) {
  final raw = <AcpQuickChoice>[
    for (final value in option.options)
      AcpQuickChoice(
        value: value.value,
        label: value.name.isEmpty ? value.value : value.name,
        description: value.description,
      ),
    for (final group in option.groups)
      for (final value in group.options)
        _groupedChoice(
          value: value.value,
          rawName: value.name,
          rawGroup: group.name,
          description: value.description,
        ),
  ];
  return inferModelGroups ? inferAcpModelChoiceGroups(raw) : raw;
}

/// Converts legacy [AcpModelState] models into [AcpQuickChoice] entries,
/// inferring provider groups from repeated `<Provider> · <Model>` labels.
List<AcpQuickChoice> acpLegacyModelChoices(AcpModelState state) =>
    inferAcpModelChoiceGroups([
      for (final model in state.availableModels)
        AcpQuickChoice(
          value: model.id,
          label: model.name.isEmpty ? model.id : model.name,
          description: model.description,
        ),
    ]);

/// Infers group sections for flat model choices whose labels repeat a
/// `<Provider> · <Model>` prefix (for example Hermes's `availableModels`
/// entries like `ChatGPT or Codex Subscription · gpt-6.2`).
///
/// Choices that already carry an explicit [AcpQuickChoice.group] are left as
/// is. An ungrouped prefix is promoted to a group only when at least two
/// ungrouped choices share it, or when every choice in a multi-item ungrouped
/// list uses the `prefix · name` form.
List<AcpQuickChoice> inferAcpModelChoiceGroups(List<AcpQuickChoice> choices) {
  final parsed = <int, ({String group, String name})>{};
  final counts = <String, int>{};
  var ungroupedCount = 0;

  for (var i = 0; i < choices.length; i++) {
    final choice = choices[i];
    if (choice.group != null && choice.group!.trim().isNotEmpty) {
      continue;
    }
    ungroupedCount++;
    final split = _splitPrefixedLabel(choice.label);
    if (split != null) {
      parsed[i] = split;
      counts[split.group] = (counts[split.group] ?? 0) + 1;
    }
  }

  if (parsed.isEmpty) {
    return choices;
  }

  final allUngroupedPrefixed =
      ungroupedCount > 1 && parsed.length == ungroupedCount;
  final promotedGroups = <String>{
    for (final MapEntry(key: group, value: count) in counts.entries)
      if (count >= 2 || allUngroupedPrefixed) group,
  };
  if (promotedGroups.isEmpty) {
    return choices;
  }

  return [
    for (var i = 0; i < choices.length; i++)
      if (parsed[i] case final split? when promotedGroups.contains(split.group))
        AcpQuickChoice(
          value: choices[i].value,
          label: split.name,
          description: _stripRedundantProviderDescription(
            choices[i].description,
            split.group,
          ),
          group: split.group,
          name: split.name,
        )
      else
        choices[i],
  ];
}

/// Organizes [choices] into ungrouped items and named sections, computing
/// whether grouped items should collapse behind expandable group headers.
AcpChoiceSections groupAcpChoices(List<AcpQuickChoice> choices) {
  final ungrouped = <AcpQuickChoice>[];
  final grouped = <String, List<AcpQuickChoice>>{};
  var groupedCount = 0;
  for (final choice in choices) {
    final group = choice.group?.trim();
    if (group == null || group.isEmpty) {
      ungrouped.add(choice);
    } else {
      (grouped[group] ??= <AcpQuickChoice>[]).add(choice);
      groupedCount++;
    }
  }
  return AcpChoiceSections(
    ungrouped: ungrouped,
    groups: [
      for (final MapEntry(key: name, value: items) in grouped.entries)
        (name: name, choices: items),
    ],
    collapsible:
        grouped.length > 1 && groupedCount > kAcpCollapsibleChoiceThreshold,
  );
}

AcpQuickChoice _groupedChoice({
  required String value,
  required String rawName,
  required String rawGroup,
  required String? description,
}) {
  final groupName = rawGroup.trim();
  final itemName = rawName.isEmpty ? value : rawName;
  return AcpQuickChoice(
    value: value,
    label: itemName,
    description: description,
    group: groupName.isEmpty ? null : groupName,
    name: itemName,
  );
}

({String group, String name})? _splitPrefixedLabel(String label) {
  final index = label.indexOf(_kGroupSeparator);
  if (index <= 0) return null;
  final group = label.substring(0, index).trim();
  final name = label.substring(index + _kGroupSeparator.length).trim();
  if (group.isEmpty || name.isEmpty) return null;
  return (group: group, name: name);
}

String? _stripRedundantProviderDescription(String? description, String group) {
  final trimmed = description?.trim();
  if (trimmed == null || trimmed.isEmpty) return description;
  final normalized = trimmed.toLowerCase();
  final providerPrefix = 'provider: ${group.toLowerCase()}';
  if (normalized == providerPrefix ||
      normalized == '$providerPrefix • current') {
    return null;
  }
  return description;
}
