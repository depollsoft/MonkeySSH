import 'package:flutter/foundation.dart' show immutable;

import '../../domain/models/acp_session_activity.dart'
    show acpChildActivityIsActive;
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_terminal_display.dart';
import '../../domain/models/acp_timeline.dart'
    as domain
    show AcpActivityRecord, AcpToolCallEntry;
import '../../domain/models/acp_timeline.dart'
    show acpChildGroup, acpChildSessionId, acpScopedToolId;
import '../../domain/models/acp_updates.dart' show AcpToolTerminal;
import '../widgets/acp_tool_call_summary.dart' show acpToolCallCompactTarget;
import 'acp_background_activity.dart';
import 'acp_request_focus.dart';
import 'acp_subagent_presentation.dart';
import 'acp_timeline.dart';
import 'acp_timeline_mapper.dart' show acpSessionSubagents;

/// Where the user can inspect or act on an activity.
sealed class AcpActivityTarget {
  const AcpActivityTarget();
}

/// A row inside the possibly folded transcript.
final class AcpActivityEntryTarget extends AcpActivityTarget {
  /// Locates a row by stable ID within the top-level entry.
  const AcpActivityEntryTarget(this.index, this.id);

  /// Top-level transcript index containing this row.
  final int index;

  /// Stable row identifier, including any child scope.
  final String id;
}

/// Last reported activity details when its transcript row was trimmed.
final class AcpActivityDetailsTarget extends AcpActivityTarget {
  /// Creates an inspection target for a retained activity.
  const AcpActivityDetailsTarget(this.title, this.detail);

  /// Activity name.
  final String title;

  /// Owner and last reported status.
  final String detail;
}

/// An existing decision form above the composer.
final class AcpActivityRequestTarget extends AcpActivityTarget {
  /// Locates one pending decision.
  const AcpActivityRequestTarget(this.key);

  /// Stable key used by its permission or elicitation card.
  final String key;
}

/// Output of a session-owned client terminal.
final class AcpActivityTerminalTarget extends AcpActivityTarget {
  /// Opens the output of the given process.
  const AcpActivityTerminalTarget(this.terminal);

  /// Session and terminal ID used by the display resolver.
  final AcpRunningTerminal terminal;
}

/// Statuses displayed by the activity bar.
enum AcpActivityPhase {
  /// An agent or request is awaiting user input.
  needsInput,

  /// The agent or client reports that work is executing.
  running,

  /// A tool has been announced and is waiting to run.
  queued,

  /// A monitor, watch, or scheduled wakeup is waiting passively in the
  /// background.
  waiting,
}

/// The kind of work to identify in the disclosure.
enum AcpActivityKind {
  /// A child agent or legacy delegation tool.
  subagent,

  /// A provider-reported tool invocation.
  tool,

  /// A command running via the client's terminal capability.
  terminal,

  /// A permission, file write, or elicitation.
  decision,

  /// A command the agent moved to the background.
  background,

  /// A watch the agent left running, whose end is approximate.
  watch,

  /// A scheduled wakeup or session-scoped cron job waiting to fire.
  schedule,

  /// A live swarm worker spawned by an orchestrator such as Antigravity.
  swarm,
}

/// A line in the live activity disclosure.
class AcpOngoingItem {
  /// Creates one activity with its destination.
  const AcpOngoingItem(
    this.kind,
    this.phase,
    this.title,
    this.detail,
    this.target, {
    this.sessionId,
    this.ownerGroupId,
    this.toolKind,
    this.subtitle,
    this.subtitleIsMono = false,
    this.startedAt,
    this.stop = AcpSubagentStop.unavailable,
    this.titleIsCommand = false,
    this.until,
  });

  /// Entity represented by the row.
  final AcpActivityKind kind;

  /// State used to group and summarize this row.
  final AcpActivityPhase phase;

  /// User-facing task, command or plan step.
  final String title;

  /// Whether [title] is a raw command, because the tool that started it gave
  /// no reason, and so is set as code.
  final bool titleIsCommand;

  /// Context and status displayed below the title.
  final String detail;

  /// Destination selected by tapping the item.
  final AcpActivityTarget target;

  /// The child session a subagent row stands for.
  final String? sessionId;

  /// Launch group identifier of the subagent owning this task, or `null` when
  /// owned by the root agent.
  final String? ownerGroupId;

  /// Semantic tool category when this item represents a tool invocation.
  final AcpToolKind? toolKind;

  /// Concise context shown beneath [title] when nested under an owning
  /// subagent, omitting redundant parent-name prefixes.
  final String? subtitle;

  /// Whether [subtitle] is literal machine text (command, path, pattern, or
  /// cron expression) and should be set in monospace.
  final bool subtitleIsMono;

  /// When this live foreground tool or terminal started, used to dwell quick
  /// bursts before revealing nested rows.
  final DateTime? startedAt;

  /// Whether this subagent can be stopped from its row.
  final AcpSubagentStop stop;

  /// Latest time the activity can still be running, when it reports no end.
  final DateTime? until;
}

/// A subagent node in the ongoing activity panel with its nested child
/// subagents and subtasks.
@immutable
final class AcpOngoingAgentNode {
  /// Creates a nested subagent node.
  AcpOngoingAgentNode({
    required this.agent,
    List<AcpOngoingAgentNode> subagents = const [],
    List<AcpOngoingItem> items = const [],
  }) : subagents = List.unmodifiable(subagents),
       items = List.unmodifiable(items);

  /// The subagent represented by this node.
  final AcpSubagentTranscriptEntry agent;

  /// Child subagents launched inside [agent].
  final List<AcpOngoingAgentNode> subagents;

  /// Ongoing tasks owned directly by [agent], ordered by urgency.
  final List<AcpOngoingItem> items;

  /// Whether [agent] or any nested descendant requires user input.
  bool get needsInput =>
      agent.statusLabel.trim().toLowerCase() == 'needs input' ||
      items.any((item) => item.phase == AcpActivityPhase.needsInput) ||
      subagents.any((child) => child.needsInput);

  /// Whether this node has any nested child subagents or subtasks.
  bool get hasChildren => subagents.isNotEmpty || items.isNotEmpty;
}

/// Partition of the ongoing activity panel into root decisions, nested
/// subagent trees, and root work items.
@immutable
final class AcpOngoingActivityTree {
  /// Creates a partitioned ongoing activity tree.
  AcpOngoingActivityTree({
    List<AcpOngoingItem> rootDecisions = const [],
    List<AcpOngoingAgentNode> agents = const [],
    List<AcpOngoingItem> rootWork = const [],
  }) : rootDecisions = List.unmodifiable(rootDecisions),
       agents = List.unmodifiable(agents),
       rootWork = List.unmodifiable(rootWork);

  /// Decisions owned by the root agent or an unlisted session.
  final List<AcpOngoingItem> rootDecisions;

  /// Top-level subagent trees, promoting blocked agents first while preserving
  /// launch order within each tier.
  final List<AcpOngoingAgentNode> agents;

  /// Ongoing root work items (tools, terminals, background commands, watches,
  /// schedules) that do not belong to a listed subagent.
  final List<AcpOngoingItem> rootWork;

  /// Whether there is nothing to render.
  bool get isEmpty =>
      rootDecisions.isEmpty && agents.isEmpty && rootWork.isEmpty;
}

int _phasePriority(AcpActivityPhase phase) => switch (phase) {
  AcpActivityPhase.needsInput => 0,
  AcpActivityPhase.running => 1,
  AcpActivityPhase.queued => 2,
  AcpActivityPhase.waiting => 3,
};

/// Organizes flat ongoing [items] and [agents] into a nested tree where each
/// subagent carries the child subagents and subtasks it is running.
AcpOngoingActivityTree buildAcpOngoingActivityTree({
  required List<AcpOngoingItem> items,
  required List<AcpSubagentTranscriptEntry> agents,
}) {
  final byGroup = <String, AcpSubagentTranscriptEntry>{};
  final agentOrder = <String>[];
  for (final agent in agents) {
    final group = agent.launchToolCallId;
    if (byGroup.containsKey(group)) continue;
    byGroup[group] = agent;
    agentOrder.add(group);
  }

  final parentOfAgent = <String, String>{};
  bool createsCycle(String child, String candidateParent) {
    var cursor = candidateParent;
    final seen = <String>{child};
    while (true) {
      if (!seen.add(cursor)) return true;
      final next = parentOfAgent[cursor];
      if (next == null) return false;
      cursor = next;
    }
  }

  // Pass 1: direct child subagents nested inside an agent's transcript entries.
  for (final agent in byGroup.values) {
    final parentGroup = agent.launchToolCallId;
    for (final entry in agent.entries) {
      if (entry is! AcpSubagentTranscriptEntry) continue;
      final childGroup = entry.launchToolCallId;
      if (childGroup == parentGroup || !byGroup.containsKey(childGroup)) {
        continue;
      }
      if (!parentOfAgent.containsKey(childGroup) &&
          !createsCycle(childGroup, parentGroup)) {
        parentOfAgent[childGroup] = parentGroup;
      }
    }
  }
  // Pass 2: fallback to explicit parentToolCallId on the entry or its owner.
  for (final agent in byGroup.values) {
    final childGroup = agent.launchToolCallId;
    if (parentOfAgent.containsKey(childGroup)) continue;
    final parentGroup = agent.parentToolCallId ?? agent.owner?.parentToolCallId;
    if (parentGroup == null ||
        parentGroup == childGroup ||
        !byGroup.containsKey(parentGroup)) {
      continue;
    }
    if (!createsCycle(childGroup, parentGroup)) {
      parentOfAgent[childGroup] = parentGroup;
    }
  }

  final childAgentsByParent = <String, List<String>>{};
  final topAgentGroups = <String>[];
  for (final group in agentOrder) {
    final parent = parentOfAgent[group];
    if (parent == null) {
      topAgentGroups.add(group);
    } else {
      childAgentsByParent.putIfAbsent(parent, () => []).add(group);
    }
  }

  final itemsByAgent = <String, List<AcpOngoingItem>>{};
  final rootDecisions = <AcpOngoingItem>[];
  final rootWork = <AcpOngoingItem>[];

  for (final item in items) {
    // Each listed agent already opens its window; skip synthetic subagent rows
    // that duplicate the agent list.
    if (item.kind == AcpActivityKind.subagent) continue;
    final ownerGroup = item.ownerGroupId;
    if (ownerGroup != null && byGroup.containsKey(ownerGroup)) {
      itemsByAgent.putIfAbsent(ownerGroup, () => []).add(item);
      continue;
    }
    if (item.phase == AcpActivityPhase.needsInput) {
      rootDecisions.add(item);
    } else {
      rootWork.add(item);
    }
  }

  List<AcpOngoingItem> sortAgentItems(List<AcpOngoingItem> source) {
    if (source.length <= 1) return source;
    final indexed =
        [for (var i = 0; i < source.length; i++) (index: i, item: source[i])]
          ..sort((a, b) {
            final phaseCmp = _phasePriority(a.item.phase)
                .compareTo(_phasePriority(b.item.phase));
            return phaseCmp != 0 ? phaseCmp : a.index.compareTo(b.index);
          });
    return [for (final entry in indexed) entry.item];
  }

  List<AcpOngoingAgentNode> sortAgentNodes(List<AcpOngoingAgentNode> nodes) {
    if (nodes.length <= 1) return nodes;
    final urgent = <AcpOngoingAgentNode>[];
    final regular = <AcpOngoingAgentNode>[];
    for (final node in nodes) {
      if (node.needsInput) {
        urgent.add(node);
      } else {
        regular.add(node);
      }
    }
    return [...urgent, ...regular];
  }

  AcpOngoingAgentNode buildNode(String group) {
    final childGroups = childAgentsByParent[group] ?? const <String>[];
    return AcpOngoingAgentNode(
      agent: byGroup[group]!,
      subagents: sortAgentNodes([
        for (final child in childGroups) buildNode(child),
      ]),
      items: sortAgentItems(itemsByAgent[group] ?? const <AcpOngoingItem>[]),
    );
  }

  return AcpOngoingActivityTree(
    rootDecisions: rootDecisions,
    agents: sortAgentNodes([
      for (final group in topAgentGroups) buildNode(group),
    ]),
    rootWork: rootWork,
  );
}

/// Summarizes confirmed live work (decisions, subagents, tools, background
/// tasks, watches, schedules, swarm workers).
String acpActivitySummary(
  List<AcpOngoingItem> items, {
  bool nameSingleAgent = true,
}) {
  if (items.isEmpty) return '';
  final counts = <AcpActivityPhase, int>{};
  for (final item in items) {
    counts.update(item.phase, (n) => n + 1, ifAbsent: () => 1);
  }
  if (nameSingleAgent &&
      items.length == 1 &&
      items.first.kind == AcpActivityKind.subagent) {
    final child = items.first;
    final verb = switch (child.phase) {
      _ when child.stop == AcpSubagentStop.stopping => 'is stopping',
      AcpActivityPhase.needsInput => 'needs input',
      AcpActivityPhase.queued => 'is queued',
      _ => 'is running',
    };
    return '${child.title} $verb';
  }
  if (nameSingleAgent &&
      items.length == 1 &&
      items.first.phase == AcpActivityPhase.waiting) {
    return items.first.title;
  }
  var swarm = 0;
  var watching = 0;
  var scheduled = 0;
  for (final item in items) {
    if (item.phase != AcpActivityPhase.waiting) continue;
    switch (item.kind) {
      case AcpActivityKind.swarm:
        swarm++;
      case AcpActivityKind.schedule:
        scheduled++;
      default:
        watching++;
    }
  }
  return [
    if (counts[AcpActivityPhase.needsInput] case final n?)
      '$n ${n == 1 ? 'needs' : 'need'} input',
    if (counts[AcpActivityPhase.running] case final n?) '$n running',
    if (counts[AcpActivityPhase.queued] case final n?) '$n queued',
    if (swarm > 0) '$swarm swarm ${swarm == 1 ? 'worker' : 'workers'}',
    if (watching > 0) '$watching watching',
    if (scheduled > 0) '$scheduled scheduled',
  ].join(' · ');
}

/// Collects activity from the current conversation. A recorded tool status in
/// the transcript alone cannot establish liveness after history replay.
List<AcpOngoingItem> acpOngoingActivity(
  AcpSessionState session,
  List<AcpTimelineEntry> entries,
  Iterable<AcpRunningTerminal> terminals,
) {
  if (!session.attached || session.status != AcpConnectionStatus.ready) {
    return const [];
  }
  final decisions = <AcpOngoingItem>[];
  final work = <AcpOngoingItem>[];
  final blockedOwners = <String?>{};
  final blockedTools = <String>{};
  // A row leads with the reason its tool call gave, when it gave one.
  late final toolCalls = acpToolCallsById(entries);
  String? reasonOf(String? toolCallId) {
    if (toolCallId == null) return null;
    final reason = toolCalls[toolCallId]?.reason?.trim();
    return reason == null || reason.isEmpty ? null : reason;
  }

  final running = terminals.toList(growable: false);
  final terminalIds = {for (final t in running) (t.sessionId, t.terminalId)};
  // The live tool call each running terminal belongs to.
  final terminalTools = <(String, String), String>{
    if (terminalIds.isNotEmpty)
      for (final entry
          in session.timeline.entries.whereType<domain.AcpToolCallEntry>())
        if (session.liveTools[entry.toolCallId] case final tool?)
          for (final reference in entry.content.whereType<AcpToolTerminal>())
            if (terminalIds.contains((tool.sessionId, reference.terminalId)))
              (tool.sessionId, reference.terminalId): entry.toolCallId,
  };
  final announced = {
    if (session.childStates.isNotEmpty || session.liveTools.isNotEmpty)
      for (final record
          in session.timeline.entries.whereType<domain.AcpActivityRecord>())
        if (record.kind == 'child') record.id: record.fields,
  };
  AcpSubagentLabel labelFor(String child) {
    final live = session.childStates[child];
    final fields = announced[child];
    final remembered = session.timeline.childLabels[child];
    return acpSubagentLabel(
      live?.title ?? fields?['title'] ?? remembered?.title,
      live?.description ?? fields?['description'] ?? remembered?.description,
    );
  }

  final attachedTools = terminalTools.values.toSet();
  final childRows = <String, ({String title, AcpActivityEntryTarget target})>{};
  final toolOwnerGroups = <String, String>{};
  final toolRows =
      <
        String,
        ({
          String title,
          String? owner,
          String? ownerGroupId,
          bool subagent,
          AcpActivityEntryTarget target,
        })
      >{};
  void collect(
    AcpTimelineEntry entry,
    int index,
    String? ownerLabel,
    String? ownerGroupId, {
    bool isSubagentOwner = false,
  }) {
    final target = AcpActivityEntryTarget(index, entry.id);
    switch (entry) {
      case AcpSubagentTranscriptEntry():
        final child = acpChildSessionId(entry.launchToolCallId);
        final owner = entry.owner;
        final label = switch (owner) {
          AcpStatusEntry(:final message) => message,
          AcpToolCallEntry(:final toolCall) => toolCall.title,
          _ => child == null ? 'Subagent' : labelFor(child).name,
        };
        if (child != null) {
          childRows[child] = (
            title: label,
            target: AcpActivityEntryTarget(index, owner?.id ?? entry.id),
          );
        }
        if (owner is AcpToolCallEntry) {
          collect(
            owner,
            index,
            ownerLabel,
            ownerGroupId,
            isSubagentOwner: true,
          );
        }
        for (final nested in entry.entries) {
          collect(nested, index, label, entry.launchToolCallId);
        }
      case AcpToolCallEntry(:final toolCall):
        if (ownerGroupId != null) {
          toolOwnerGroups[toolCall.id] = ownerGroupId;
        }
        if (session.liveTools.containsKey(toolCall.id) ||
            acpIsBackgroundActivity(session, toolCall.id)) {
          toolRows[toolCall.id] = (
            title: reasonOf(toolCall.id) ?? toolCall.title,
            owner: ownerLabel,
            ownerGroupId: ownerGroupId,
            subagent: entry.isSubagent || isSubagentOwner,
            target: target,
          );
        }
      default:
        break;
    }
  }

  for (var i = 0; i < entries.length; i++) {
    collect(entries[i], i, null, null);
  }

  String? ownerGroupFor(String? ownerSessionId, {String? toolCallId}) {
    if (toolCallId != null) {
      if (toolOwnerGroups[toolCallId] case final group?) return group;
    }
    if (ownerSessionId != null &&
        ownerSessionId.isNotEmpty &&
        ownerSessionId != session.key.acpSessionId) {
      return acpChildGroup(ownerSessionId);
    }
    return null;
  }

  void decision(
    String key,
    String title,
    String detail,
    String? owner, {
    String? toolCallId,
  }) {
    blockedOwners.add(owner);
    decisions.add(
      AcpOngoingItem(
        AcpActivityKind.decision,
        AcpActivityPhase.needsInput,
        title,
        detail,
        AcpActivityRequestTarget(key),
        ownerGroupId: ownerGroupFor(owner, toolCallId: toolCallId),
        subtitle: detail,
      ),
    );
  }

  for (final p in session.pendingPermissions) {
    decision(
      AcpRequestFocus.permission(p).anchor,
      reasonOf(p.toolCallId) ?? p.title ?? 'Review tool request',
      'Permission',
      p.sessionId,
      toolCallId: p.toolCallId,
    );
    blockedTools.add(p.toolCallId);
  }
  for (final w in session.pendingWrites) {
    decision(
      AcpRequestFocus.write(w).anchor,
      w.path.split('/').last,
      'File write',
      w.sessionId,
    );
  }
  for (final e in session.pendingElicitations) {
    String? scopedId;
    if (e.request.scope.toolCallId case final id?) {
      final owner = e.request.scope.sessionId;
      if (owner != null) {
        scopedId = acpScopedToolId(
          owner == session.key.acpSessionId ? null : owner,
          id,
        );
        blockedTools.add(scopedId);
      }
    }
    decision(
      AcpRequestFocus.question(e).anchor,
      e.request.message,
      'Question',
      e.request.scope.sessionId,
      toolCallId: scopedId,
    );
  }
  for (final e in session.awaitingElicitations) {
    decision(
      AcpRequestFocus.browser(e).anchor,
      e.host,
      'Continue in browser',
      e.sessionId,
    );
  }

  for (final child in session.childStates.entries) {
    final status = child.value.status;
    if ((status != 'running' && status != 'requires_action') ||
        blockedOwners.contains(child.key)) {
      continue;
    }
    final row = childRows[child.key];
    final label = labelFor(child.key);
    final title = label.named ? label.name : row?.title ?? label.name;
    final waiting = status == 'requires_action';
    final detail = acpSubagentDetail(
      label,
      waiting ? 'Needs input' : 'Running',
    );
    work.add(
      AcpOngoingItem(
        AcpActivityKind.subagent,
        waiting ? AcpActivityPhase.needsInput : AcpActivityPhase.running,
        title,
        detail,
        row?.target ?? AcpActivityDetailsTarget(title, detail),
        sessionId: child.key,
        stop: acpSubagentStop(child.value),
      ),
    );
  }
  for (final entry in session.liveTools.entries) {
    final tool = entry.value;
    if (session.childStates[tool.sessionId]?.status == 'idle' ||
        acpIsBackgroundActivity(session, entry.key) ||
        blockedTools.contains(entry.key) ||
        attachedTools.contains(entry.key) ||
        tool.terminalIds.any(
          (id) => terminalIds.contains((tool.sessionId, id)),
        )) {
      continue;
    }
    final row = toolRows[entry.key];
    final title = row == null || row.title == entry.key
        ? tool.title
        : row.title;
    final queued = tool.status == 'pending';
    final subagent = row?.subagent ?? false;
    final owner =
        row?.owner ??
        (tool.sessionId == session.key.acpSessionId
            ? null
            : labelFor(tool.sessionId).name) ??
        (subagent ? 'Subagent' : 'Tool');
    final detail = '$owner · ${queued ? "Queued" : "Running"}';
    final toolCall = toolCalls[entry.key];
    String? compactSubtitle;
    if (toolCall != null) {
      final target = acpToolCallCompactTarget(toolCall)?.trim();
      final rawTitle = toolCall.title.trim();
      if (target != null && target.isNotEmpty && target != title) {
        compactSubtitle = target;
      } else if (rawTitle.isNotEmpty && rawTitle != title) {
        compactSubtitle = rawTitle;
      }
    }
    work.add(
      AcpOngoingItem(
        subagent ? AcpActivityKind.subagent : AcpActivityKind.tool,
        queued ? AcpActivityPhase.queued : AcpActivityPhase.running,
        title,
        detail,
        row?.target ?? AcpActivityDetailsTarget(title, detail),
        ownerGroupId:
            row?.ownerGroupId ??
            ownerGroupFor(tool.sessionId, toolCallId: entry.key),
        toolKind: toolCall?.kind,
        subtitle: compactSubtitle,
        subtitleIsMono: compactSubtitle != null,
        startedAt: tool.startedAt ?? toolCall?.startedAt,
      ),
    );
  }
  work.addAll(
    acpBackgroundActivity(session, {
      for (final MapEntry(:key, :value) in toolRows.entries) key: value.target,
    }, ownerGroupIds: toolOwnerGroups),
  );
  for (final terminal in running) {
    final toolId = terminalTools[(terminal.sessionId, terminal.terminalId)];
    final reason = reasonOf(toolId);
    work.add(
      AcpOngoingItem(
        AcpActivityKind.terminal,
        AcpActivityPhase.running,
        reason ?? terminal.command,
        'Terminal · Running',
        AcpActivityTerminalTarget(terminal),
        ownerGroupId: ownerGroupFor(terminal.sessionId, toolCallId: toolId),
        toolKind: AcpToolKind.execute,
        subtitle: reason == null ? null : terminal.command,
        subtitleIsMono: reason != null,
        startedAt: toolId == null ? null : session.liveTools[toolId]?.startedAt,
        titleIsCommand: reason == null,
      ),
    );
  }
  return [
    ...decisions,
    ...work.where((i) => i.phase == AcpActivityPhase.needsInput),
    ...work.where((i) => i.phase != AcpActivityPhase.needsInput),
  ];
}

/// Active child conversations to show in the ongoing activity bar and sheet.
///
/// Finished, historical, and unconfirmed subagents remain openable from their
/// inline transcript rows and session links via [acpSessionSubagents], while
/// dropping out of the live subagent list once they stop working and own no
/// remaining ongoing items.
List<AcpSubagentTranscriptEntry> acpOngoingSubagents(
  AcpSessionState session,
  List<AcpTimelineEntry> entries, {
  List<AcpOngoingItem> items = const [],
}) {
  if (!session.attached || session.status != AcpConnectionStatus.ready) {
    return const [];
  }
  final ownedGroups = <String>{
    for (final item in items)
      if (item.kind != AcpActivityKind.subagent && item.ownerGroupId != null)
        item.ownerGroupId!,
  };
  bool isOngoing(AcpSubagentTranscriptEntry agent) {
    if (ownedGroups.contains(agent.launchToolCallId)) return true;
    final childId = acpChildSessionId(agent.launchToolCallId);
    if (childId != null) {
      final live = session.childStates[childId];
      return live != null && acpChildActivityIsActive(live);
    }
    if (agent.toolActivity != null) return true;
    final liveTool = session.liveTools[agent.launchToolCallId];
    return liveTool != null &&
        session.childStates[liveTool.sessionId]?.status != 'idle';
  }

  return [
    for (final agent in acpSessionSubagents(session, entries))
      if (isOngoing(agent)) agent,
  ];
}
