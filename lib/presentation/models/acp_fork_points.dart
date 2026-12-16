import 'package:flutter/foundation.dart';

import '../../domain/models/acp_timeline.dart' as d;
import 'acp_timeline_mapper.dart';

/// Which side of its transcript entry a fork point sits on.
enum AcpForkSide {
  /// The fork keeps the history up to the entry, without it.
  before,

  /// The fork keeps the history up to and including the entry.
  after,
}

/// A session cursor the user can fork at, placed on a transcript entry.
@immutable
final class AcpForkPoint {
  /// Creates a fork point.
  const AcpForkPoint({
    required this.cursorId,
    required this.side,
    required this.noun,
  });

  /// Agent-owned cursor id passed back to `session/fork` unchanged.
  final String cursorId;

  /// Which side of the entry the cursor is on.
  final AcpForkSide side;

  /// What the entry is called in the action label, such as `message`.
  final String noun;

  /// Action label for an entry shown on its own.
  String get label => 'Fork ${side.name} this $noun';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpForkPoint &&
          cursorId == other.cursorId &&
          side == other.side &&
          noun == other.noun;

  @override
  int get hashCode => Object.hash(cursorId, side, noun);
}

/// Fork points of [timeline], keyed by the presentation entry id
/// ([acpPresentationEntryId]) of the entry each cursor is anchored to.
///
/// Only cursors that currently grant `fork` and whose anchor names a known
/// entity type, a known side and an entry this timeline still holds are
/// placed: a cursor the client cannot place is never guessed. Entries nested
/// under a subagent are not anchors of the root session. Each entry keeps at
/// most one point per side, the one announced last; `before` comes first.
Map<String, List<AcpForkPoint>> acpForkPoints(d.AcpTimeline timeline) {
  final cursors = timeline.cursors;
  if (cursors.isEmpty) return const {};
  // Index each root entity by anchor type and id. A message id can recur;
  // `before` uses the first entry with it, `after` the last.
  final first = <(String, String), d.AcpTimelineEntry>{};
  final last = <(String, String), d.AcpTimelineEntry>{};
  void index(String type, String? id, d.AcpTimelineEntry entry) {
    if (id == null || id.isEmpty) return;
    first.putIfAbsent((type, id), () => entry);
    last[(type, id)] = entry;
  }

  for (final entry in timeline.entries) {
    switch (entry) {
      case d.AcpMessageEntry(parentToolCallId: null, :final messageId):
        index(
          switch (entry.role) {
            d.AcpMessageRole.user => 'user_message',
            d.AcpMessageRole.agent => 'agent_message',
            d.AcpMessageRole.thought => 'agent_thought',
          },
          messageId,
          entry,
        );
      case d.AcpToolCallEntry(parentToolCallId: null, :final toolCallId):
        index('tool_call', toolCallId, entry);
      case d.AcpActivityRecord(scope: null, kind: 'compaction', :final id):
        index('compaction', id, entry);
      case d.AcpActivityRecord(scope: null, kind: 'message', :final id):
        index('session_message', id, entry);
      default:
        break;
    }
  }

  final bySide = <String, Map<AcpForkSide, AcpForkPoint>>{};
  for (final cursor in cursors.values) {
    final anchor = cursor.anchor;
    if (!cursor.canFork || anchor == null) continue;
    final side = switch (anchor.position) {
      'before' => AcpForkSide.before,
      'after' => AcpForkSide.after,
      _ => null,
    };
    final noun = switch (anchor.type) {
      'user_message' || 'agent_message' || 'session_message' => 'message',
      'agent_thought' => 'thought',
      'tool_call' => 'tool call',
      'compaction' => 'compaction',
      _ => null,
    };
    if (side == null || noun == null) continue;
    final key = (anchor.type, anchor.entityId);
    final entry = side == AcpForkSide.before ? first[key] : last[key];
    if (entry == null) continue;
    (bySide[acpPresentationEntryId(entry)] ??= {})[side] = AcpForkPoint(
      cursorId: cursor.cursorId,
      side: side,
      noun: noun,
    );
    // The transcript offers forks only on messages and thoughts. A point
    // after a tool call or compaction is the same position as before the
    // user's message that directly follows it, so it is offered there too.
    if (side == AcpForkSide.after &&
        (anchor.type == 'tool_call' || anchor.type == 'compaction')) {
      final next = _nextRootEntry(timeline.entries, entry);
      if (next case d.AcpMessageEntry(role: d.AcpMessageRole.user)) {
        (bySide[acpPresentationEntryId(next)] ??= {}).putIfAbsent(
          AcpForkSide.before,
          () => AcpForkPoint(
            cursorId: cursor.cursorId,
            side: AcpForkSide.before,
            noun: 'message',
          ),
        );
      }
    }
  }
  return {
    for (final MapEntry(:key, :value) in bySide.entries)
      key: List<AcpForkPoint>.unmodifiable([
        ?value[AcpForkSide.before],
        ?value[AcpForkSide.after],
      ]),
  };
}

/// The root-session entry right after [entry], skipping a subagent's nested
/// output, which is not on the root timeline.
d.AcpTimelineEntry? _nextRootEntry(
  List<d.AcpTimelineEntry> entries,
  d.AcpTimelineEntry entry,
) {
  final index = entries.indexOf(entry);
  if (index < 0) return null;
  for (final next in entries.skip(index + 1)) {
    final nested = switch (next) {
      d.AcpMessageEntry(:final parentToolCallId) ||
      d.AcpToolCallEntry(:final parentToolCallId) => parentToolCallId != null,
      d.AcpActivityRecord(:final scope) => scope != null,
      d.AcpModelChangeEntry() || d.AcpQuestionResponseEntry() => true,
    };
    if (!nested) return next;
  }
  return null;
}
