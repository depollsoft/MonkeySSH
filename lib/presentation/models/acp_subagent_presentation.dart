/// How the native chat names, stops and locates ACP subagents.
library;

import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart' show acpChildGroup;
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
