import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_terminal_display.dart';
import '../../domain/models/acp_timeline.dart'
    as domain
    show AcpActivityRecord, AcpToolCallEntry;
import '../../domain/models/acp_timeline.dart'
    show acpChildSessionId, acpScopedToolId;
import '../../domain/models/acp_updates.dart' show AcpToolTerminal;
import 'acp_background_activity.dart';
import 'acp_subagent_presentation.dart';
import 'acp_timeline.dart';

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

  /// Remaining checklist work, independent of execution.
  plan,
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

  /// A structured plan with unfinished steps.
  checklist,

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

  /// Whether this subagent can be stopped from its row.
  final AcpSubagentStop stop;

  /// Latest time the activity can still be running, when it reports no end.
  final DateTime? until;
}

/// Summarizes confirmed work, keeping plan progress outside execution counts.
String acpActivitySummary(
  List<AcpOngoingItem> items, {
  bool nameSingleAgent = true,
}) {
  final counts = <AcpActivityPhase, int>{};
  for (final item in items) {
    counts.update(item.phase, (n) => n + 1, ifAbsent: () => 1);
  }
  final live = items.where((item) => item.phase != AcpActivityPhase.plan);
  if (live.isEmpty) {
    return items.length == 1
        ? 'Plan · ${items.single.detail}'
        : '${items.length} unfinished plans';
  }
  if (nameSingleAgent &&
      live.length == 1 &&
      live.first.kind == AcpActivityKind.subagent) {
    final child = live.first;
    final verb = switch (child.phase) {
      _ when child.stop == AcpSubagentStop.stopping => 'is stopping',
      AcpActivityPhase.needsInput => 'needs input',
      AcpActivityPhase.queued => 'is queued',
      _ => 'is running',
    };
    return '${child.title} $verb';
  }
  if (nameSingleAgent &&
      live.length == 1 &&
      live.first.phase == AcpActivityPhase.waiting) {
    return live.first.title;
  }
  var swarm = 0;
  var watching = 0;
  var scheduled = 0;
  for (final item in live) {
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
  final plans = <AcpOngoingItem>[];
  final blockedOwners = <String?>{};
  final blockedTools = <String>{};
  // A row leads with the reason its tool call gave, when it gave one.
  late final toolCalls = acpToolCallsById(entries);
  String? reasonOf(String? toolCallId) {
    if (toolCallId == null) return null;
    final reason = toolCalls[toolCallId]?.reason?.trim();
    return reason == null || reason.isEmpty ? null : reason;
  }

  void decision(String key, String title, String detail, String? owner) {
    blockedOwners.add(owner);
    decisions.add(
      AcpOngoingItem(
        AcpActivityKind.decision,
        AcpActivityPhase.needsInput,
        title,
        detail,
        AcpActivityRequestTarget(key),
      ),
    );
  }

  for (final p in session.pendingPermissions) {
    decision(
      'session:${p.sessionId}:${p.requestKey}',
      reasonOf(p.toolCallId) ?? p.title ?? 'Review tool request',
      'Permission',
      p.sessionId,
    );
    blockedTools.add(p.toolCallId);
  }
  for (final w in session.pendingWrites) {
    decision(
      'write:${w.sessionId}:${w.requestKey}',
      w.path.split('/').last,
      'File write',
      w.sessionId,
    );
  }
  for (final e in session.pendingElicitations) {
    decision(
      'elicitation:${e.requestKey}',
      e.request.message,
      'Question',
      e.request.scope.sessionId,
    );
    if (e.request.scope.toolCallId case final id?) {
      final owner = e.request.scope.sessionId;
      if (owner != null) {
        blockedTools.add(
          acpScopedToolId(owner == session.key.acpSessionId ? null : owner, id),
        );
      }
    }
  }
  for (final e in session.awaitingElicitations) {
    decision(
      'elicitation-awaiting:${e.elicitationId}',
      e.host,
      'Continue in browser',
      e.sessionId,
    );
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
  final toolRows =
      <
        String,
        ({
          String title,
          String? owner,
          bool subagent,
          AcpActivityEntryTarget target,
        })
      >{};
  void collect(AcpTimelineEntry entry, int index, String? ownerLabel) {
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
        if (owner is AcpToolCallEntry) collect(owner, index, ownerLabel);
        for (final nested in entry.entries) {
          collect(nested, index, label);
        }
      case AcpToolCallEntry(:final toolCall):
        if (session.liveTools.containsKey(toolCall.id) ||
            acpIsBackgroundActivity(session, toolCall.id)) {
          toolRows[toolCall.id] = (
            title: reasonOf(toolCall.id) ?? toolCall.title,
            owner: ownerLabel,
            subagent: entry.isSubagent,
            target: target,
          );
        }
      case AcpPlanEntry(:final plan):
        if (plan.completedCount >= plan.totalCount) return;
        final step =
            plan.items
                .where((i) => i.status == AcpPlanItemStatus.inProgress)
                .firstOrNull ??
            plan.items
                .where((i) => i.status != AcpPlanItemStatus.completed)
                .first;
        plans.add(
          AcpOngoingItem(
            AcpActivityKind.checklist,
            AcpActivityPhase.plan,
            step.title,
            '${plan.completedCount} of ${plan.totalCount} complete',
            target,
          ),
        );
      default:
        break;
    }
  }

  for (var i = 0; i < entries.length; i++) {
    collect(entries[i], i, null);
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
    if (acpIsBackgroundActivity(session, entry.key) ||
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
    work.add(
      AcpOngoingItem(
        subagent ? AcpActivityKind.subagent : AcpActivityKind.tool,
        queued ? AcpActivityPhase.queued : AcpActivityPhase.running,
        title,
        detail,
        row?.target ?? AcpActivityDetailsTarget(title, detail),
      ),
    );
  }
  work.addAll(
    acpBackgroundActivity(session, {
      for (final MapEntry(:key, :value) in toolRows.entries) key: value.target,
    }),
  );
  for (final terminal in running) {
    final reason = reasonOf(
      terminalTools[(terminal.sessionId, terminal.terminalId)],
    );
    work.add(
      AcpOngoingItem(
        AcpActivityKind.terminal,
        AcpActivityPhase.running,
        reason ?? terminal.command,
        'Terminal · Running',
        AcpActivityTerminalTarget(terminal),
        titleIsCommand: reason == null,
      ),
    );
  }
  return [
    ...decisions,
    ...work.where((i) => i.phase == AcpActivityPhase.needsInput),
    ...work.where((i) => i.phase != AcpActivityPhase.needsInput),
    ...plans,
  ];
}
