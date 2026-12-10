/// How the native chat names, stops and locates ACP subagents.
library;

import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart' show acpChildGroup;
import '../../domain/models/agent_catalog.dart';
import 'acp_ongoing_activity.dart';
import 'acp_timeline.dart';

/// A subagent's display name and the role text shown after it.
///
/// [name] is the parent's title, else its description, else `Subagent`.
/// [role] is the description when it differs from the title. [named] is
/// false when neither label exists, so callers do not print `Subagent`
/// twice.
typedef AcpSubagentLabel = ({String name, String? role, bool named});

/// Labels a subagent from the parent's `title` and `description`.
AcpSubagentLabel acpSubagentLabel(Object? title, Object? description) {
  String? text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;
  final heading = text(title);
  final role = text(description);
  if (heading != null) {
    return (name: heading, role: role == heading ? null : role, named: true);
  }
  if (role != null) return (name: role, role: null, named: true);
  return (name: 'Subagent', role: null, named: false);
}

/// Formats a subagent's agent and model into a concise runtime line such as
/// `Codex · GPT-5.4` or `Claude Code`, or null when neither is known.
String? acpSubagentRuntimeText({String? agentLabel, String? modelLabel}) {
  final agent = agentLabel?.trim();
  final model = modelLabel?.trim();
  final parts = <String>[
    if (agent != null && agent.isNotEmpty) agent,
    if (model != null && model.isNotEmpty) model,
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

/// Removes a redundant leading `<agentLabel> · ` prefix from [title] when
/// [agentLabel] is already displayed alongside the subagent, leaving at least
/// the task summary visible.
String acpSubagentDisplayTitle(String title, {String? agentLabel}) {
  final trimmedTitle = title.trim();
  final trimmedAgent = agentLabel?.trim();
  if (trimmedAgent == null ||
      trimmedAgent.isEmpty ||
      trimmedTitle.length <= trimmedAgent.length) {
    return title;
  }
  final prefix = trimmedTitle.substring(0, trimmedAgent.length);
  if (prefix.toLowerCase() != trimmedAgent.toLowerCase()) {
    return title;
  }
  final rest = trimmedTitle.substring(trimmedAgent.length).trimLeft();
  if (!rest.startsWith('·')) return title;
  final after = rest.substring(1).trim();
  return after.isEmpty ? title : after;
}

/// Resolves the canonical [AgentDescriptor] for a subagent from an ACP
/// provider ID, handoff ID, display label, or remote metadata token.
AgentDescriptor? acpSubagentAgentDescriptor(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return agentDescriptorForAcpProviderId(trimmed) ??
      agentDescriptorForHandoffId(trimmed) ??
      agentDescriptorForLabel(trimmed) ??
      agentDescriptorForMetadata(trimmed);
}

/// Resolves the branded [AgentLaunchTool] for a subagent from its provider ID
/// or display label, when it matches a built-in coding agent.
AgentLaunchTool? acpSubagentAgentTool({
  String? providerId,
  String? agentLabel,
}) =>
    acpSubagentAgentDescriptor(providerId)?.tool ??
    acpSubagentAgentDescriptor(agentLabel)?.tool;

/// The kind, role and [status] after a subagent's name, joined with ` · `:
/// `Subagent · general-purpose · Running`. Omits the kind when the name is
/// already the bare word.
String acpSubagentDetail(AcpSubagentLabel label, String? status) =>
    [if (label.named) 'Subagent', ?label.role, ?status].join(' · ');

/// Whether [activity] lets the user stop the child now.
AcpSubagentStop acpSubagentStop(AcpChildActivity? activity) {
  if (activity == null ||
      !activity.canCancel ||
      (activity.status != 'running' && activity.status != 'requires_action')) {
    return AcpSubagentStop.unavailable;
  }
  return activity.stopping
      ? AcpSubagentStop.stopping
      : AcpSubagentStop.available;
}

/// Short user-facing text for a live child state, or null when unconfirmed.
/// A pending stop is shown by the Stop control, not here.
String? acpSubagentStateLabel(String? state) => switch (state) {
  'running' => 'Working',
  'idle' => 'Idle',
  'requires_action' => 'Needs input',
  'unknown' => 'Activity unknown',
  _ => null,
};

/// Where the transcript shows child [sessionId]'s announcement, searching
/// nested transcripts, or null when its entry is no longer loaded.
AcpActivityEntryTarget? acpSubagentEntryTarget(
  List<AcpTimelineEntry> entries,
  String sessionId,
) {
  final group = acpChildGroup(sessionId);
  AcpTimelineEntry? find(AcpTimelineEntry entry, int depth) {
    if (entry is! AcpSubagentTranscriptEntry || depth > 8) return null;
    if (entry.launchToolCallId == group) return entry.owner ?? entry;
    for (final nested in entry.entries) {
      final found = find(nested, depth + 1);
      if (found != null) return found;
    }
    return null;
  }

  for (var index = 0; index < entries.length; index++) {
    final found = find(entries[index], 0);
    if (found != null) return AcpActivityEntryTarget(index, found.id);
  }
  return null;
}
