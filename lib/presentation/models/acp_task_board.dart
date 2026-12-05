import 'package:flutter/foundation.dart';

import '../../domain/models/acp_session_state.dart';
import '../../domain/models/acp_timeline.dart' show acpChildSessionId;
import 'acp_ongoing_activity.dart';
import 'acp_subagent_presentation.dart';
import 'acp_timeline.dart';

/// A single inspectable plan or task list discovered in a native chat session.
@immutable
final class AcpTaskList {
  /// Creates a task list projection.
  const AcpTaskList({
    required this.id,
    required this.plan,
    required this.target,
    required this.updateSequence,
    this.childSessionId,
    this.ownerLabel,
  });

  /// Stable presentation timeline entry ID for this plan.
  final String id;

  /// Mapped plan items or document metadata.
  final AcpPlan plan;

  /// Transcript destination that reveals this plan in chat.
  final AcpActivityEntryTarget target;

  /// Monotonic update sequence used to order multiple plans by freshness.
  final int updateSequence;

  /// Owning child session ID when this plan belongs to a subagent, or `null`
  /// for the root conversation.
  final String? childSessionId;

  /// Human-readable owner label when [childSessionId] is set.
  final String? ownerLabel;

  /// Whether this plan contains structured checklist steps.
  bool get isChecklist => plan.hasItems;

  /// Whether this plan is a standalone Markdown or file/URI document.
  bool get isDocument => plan.isDocument;

  /// Whether this checklist still has unfinished steps.
  bool get hasUnfinished => isChecklist && !plan.isAllFinished;

  /// Whether this checklist has at least one item and all items are finished.
  bool get isAllDone => plan.isAllFinished;

  /// Progress pair `(done, total)` when this is a checklist, else `null`.
  ({int done, int total})? get counter =>
      isChecklist ? (done: plan.finishedCount, total: plan.totalCount) : null;

  /// Active task to highlight in compact summaries: the first in-progress item,
  /// otherwise the first pending item, or `null` when all items are finished or
  /// this is a document plan.
  AcpPlanItem? get activeItem {
    if (!isChecklist) return null;
    for (final item in plan.items) {
      if (item.status == AcpPlanItemStatus.inProgress) return item;
    }
    for (final item in plan.items) {
      if (item.status == AcpPlanItemStatus.pending) return item;
    }
    return null;
  }

  /// Display name for a standalone plan document (basename of path/URI or
  /// `'Plan'`).
  String get documentLabel {
    final targetPath = plan.path ?? plan.uri;
    if (targetPath != null && targetPath.trim().isNotEmpty) {
      final normalized = targetPath.endsWith('/')
          ? targetPath.substring(0, targetPath.length - 1)
          : targetPath;
      final slash = normalized.lastIndexOf('/');
      if (slash >= 0 && slash + 1 < normalized.length) {
        return normalized.substring(slash + 1);
      }
      return normalized;
    }
    return 'Plan';
  }
}

/// Immutable projection of all agent task lists and plan documents in a
/// conversation, derived from the cached presentation timeline.
///
/// Unlike [acpOngoingActivity], this projection intentionally includes
/// completed plans, Markdown/file plan documents, and plans retained after
/// disconnect or history replay so the user can always inspect them from the
/// Tasks surface.
@immutable
final class AcpTaskBoard {
  /// Creates a task board.
  const AcpTaskBoard({
    this.current,
    this.others = const <AcpTaskList>[],
    this.childPlans = const <String, AcpTaskList>{},
  });

  /// An empty board with no root or child plans.
  static const empty = AcpTaskBoard();

  /// The most recently updated root plan, shown expanded by default.
  final AcpTaskList? current;

  /// Additional live root plans (e.g. multiple ACP v2 plans), ordered most
  /// recently updated first.
  final List<AcpTaskList> others;

  /// Latest plan per child session ID, used to annotate subagent rows with
  /// mono progress counts and inspect child tasks when no root plan exists.
  final Map<String, AcpTaskList> childPlans;

  /// Whether no root or child plans exist in the conversation.
  bool get isEmpty => current == null && others.isEmpty && childPlans.isEmpty;

  /// Whether at least one root or child plan exists.
  bool get isNotEmpty => !isEmpty;

  /// Whether at least one root plan exists.
  bool get hasRootPlans => current != null || others.isNotEmpty;

  /// All root plans, [current] first followed by [others].
  List<AcpTaskList> get rootPlans => <AcpTaskList>[?current, ...others];

  /// Whether any root checklist has unfinished items.
  bool get hasUnfinished => rootPlans.any((plan) => plan.hasUnfinished);

  /// Count of root checklists that still have unfinished items.
  int get unfinishedRootChecklistCount =>
      rootPlans.where((plan) => plan.hasUnfinished).length;

  /// Whether the primary root plan is a finished checklist and no other root
  /// checklist remains unfinished.
  bool get isCurrentAllDone => (current?.isAllDone ?? false) && !hasUnfinished;

  /// The checklist to summarize in compact triggers: [current] if it is an
  /// unfinished checklist, else the newest unfinished root checklist, else
  /// [current] if it is a completed checklist.
  AcpTaskList? get summaryChecklist {
    if (current case final primary? when primary.hasUnfinished) {
      return primary;
    }
    for (final other in others) {
      if (other.hasUnfinished) return other;
    }
    if (current case final primary? when primary.isChecklist) {
      return primary;
    }
    return null;
  }

  /// Mono progress counter for the summary checklist, when one exists.
  ({int done, int total})? get counter => summaryChecklist?.counter;

  /// Compact counter string such as `'3/7'`, or `null` when no checklist
  /// exists.
  String? get counterLabel {
    final value = counter;
    return value == null ? null : '${value.done}/${value.total}';
  }

  /// Whether the session's primary plan is a standalone Markdown/file document.
  bool get hasCurrentDocument => current?.isDocument ?? false;

  /// Per-child checklist progress map for annotating subagent rows.
  Map<String, ({int done, int total})> get childProgressBySessionId => {
    for (final MapEntry(:key, :value) in childPlans.entries)
      key: ?value.counter,
  };
}

/// Projects [entries] and [session] into an [AcpTaskBoard].
AcpTaskBoard acpTaskBoard(
  AcpSessionState session,
  List<AcpTimelineEntry> entries,
) {
  final rootLists = <AcpTaskList>[];
  final childLists = <String, AcpTaskList>{};

  String childLabelFor(String childId, AcpTimelineEntry? owner) {
    final ownerLabel = switch (owner) {
      AcpStatusEntry(:final message) when message.trim().isNotEmpty => message,
      AcpToolCallEntry(:final toolCall) when toolCall.title.trim().isNotEmpty =>
        toolCall.title,
      _ => null,
    };
    if (ownerLabel != null) return ownerLabel;
    final live = session.childStates[childId];
    final remembered = session.timeline.childLabels[childId];
    return acpSubagentLabel(
      live?.title ?? remembered?.title,
      live?.description ?? remembered?.description,
    ).name;
  }

  void collect(
    AcpTimelineEntry entry,
    int topLevelIndex, {
    String? childSessionId,
    String? ownerLabel,
  }) {
    switch (entry) {
      case AcpSubagentTranscriptEntry():
        final childId = acpChildSessionId(entry.launchToolCallId);
        final label = childId == null
            ? 'Subagent'
            : childLabelFor(childId, entry.owner);
        for (final nested in entry.entries) {
          collect(
            nested,
            topLevelIndex,
            childSessionId: childId ?? childSessionId,
            ownerLabel: label,
          );
        }
      case AcpPlanEntry(:final id, :final plan, :final updateSequence):
        if (!plan.hasItems && !plan.isDocument) return;
        final taskList = AcpTaskList(
          id: id,
          plan: plan,
          target: AcpActivityEntryTarget(topLevelIndex, id),
          updateSequence: updateSequence,
          childSessionId: childSessionId,
          ownerLabel: ownerLabel,
        );
        if (childSessionId == null) {
          rootLists.add(taskList);
        } else {
          final existing = childLists[childSessionId];
          if (existing == null ||
              taskList.updateSequence >= existing.updateSequence) {
            childLists[childSessionId] = taskList;
          }
        }
      default:
        break;
    }
  }

  for (var i = 0; i < entries.length; i++) {
    collect(entries[i], i);
  }

  if (rootLists.isEmpty && childLists.isEmpty) {
    return AcpTaskBoard.empty;
  }

  // Sort root plans most-recently-updated first; break ties by preferring the
  // later timeline position (e.g. trailing v1 plan).
  rootLists.sort((a, b) {
    final bySeq = b.updateSequence.compareTo(a.updateSequence);
    if (bySeq != 0) return bySeq;
    return b.target.index.compareTo(a.target.index);
  });

  return AcpTaskBoard(
    current: rootLists.isEmpty ? null : rootLists.first,
    others: rootLists.length <= 1
        ? const <AcpTaskList>[]
        : List<AcpTaskList>.unmodifiable(rootLists.sublist(1)),
    childPlans: childLists.isEmpty
        ? const <String, AcpTaskList>{}
        : Map<String, AcpTaskList>.unmodifiable(childLists),
  );
}
