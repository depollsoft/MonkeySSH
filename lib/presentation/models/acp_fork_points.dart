import 'package:flutter/foundation.dart';

import '../../domain/models/acp_cursor_placement.dart';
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
  final entries = timeline.entries;
  final placement = AcpCursorPlacement(
    entries,
    userMessageAliases: timeline.userMessageAliases,
  );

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
    final index = placement.indexOf(anchor);
    if (index == null) continue;
    (bySide[acpPresentationEntryId(entries[index])] ??= {})[side] =
        AcpForkPoint(cursorId: cursor.cursorId, side: side, noun: noun);
    // The transcript offers forks only on messages and thoughts. A point
    // after a tool call or compaction is the same position as before the
    // user's message that directly follows it, so it is offered there too.
    if (side == AcpForkSide.after &&
        (anchor.type == 'tool_call' || anchor.type == 'compaction')) {
      final next = placement.nextRootIndex(index);
      if (next != null && _isUserMessage(entries[next])) {
        (bySide[acpPresentationEntryId(entries[next])] ??= {}).putIfAbsent(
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

/// The cursor to rewind to for editing each of the user's messages in
/// [timeline], keyed by the message's presentation entry id
/// ([acpPresentationEntryId]).
///
/// That is a cursor that currently grants `rewind` and sits right before the
/// message: anchored to it, or on ACP v1, where the agent may not have
/// reported the message, after the entry it follows. When a prompt got no
/// output, the next one follows the same entry, and nothing tells whose cursor
/// it is, so none is offered. That can be a single one: agents announce none
/// for a slash command. One that only forks says nothing about prompts: agents
/// put one after every reply. A message too large to be held in full is left
/// out too: editing it would send it cut short.
///
/// [goesOn] says that [timeline] is a part of the conversation, which has more
/// after it.
Map<String, String> acpRewindCursors(
  d.AcpTimeline timeline, {
  bool goesOn = false,
}) {
  final cursors = timeline.cursors;
  if (cursors.isEmpty) return const {};
  final entries = timeline.entries;
  final placement = AcpCursorPlacement(
    entries,
    userMessageAliases: timeline.userMessageAliases,
  );
  final own = <String, String>{};
  final following = <String, Set<String>>{};
  for (final cursor in cursors.values) {
    final anchor = cursor.anchor;
    if (!cursor.canRewind || anchor == null) continue;
    final cut = placement.cutFor(anchor);
    if (cut == null || cut >= entries.length) continue;
    final entry = entries[cut];
    if (!_isUserMessage(entry)) continue;
    if (!(entry as d.AcpMessageEntry).isInFull) continue;
    final id = acpPresentationEntryId(entry);
    if (anchor.isAfter) {
      if (placement.sharesAnchor(cut, goesOn: goesOn)) continue;
      (following[id] ??= {}).add(cursor.cursorId);
    } else {
      own[id] = cursor.cursorId;
    }
  }
  return Map.unmodifiable({
    for (final MapEntry(:key, :value) in following.entries)
      if (value.length == 1) key: value.single,
    ...own,
  });
}

bool _isUserMessage(d.AcpTimelineEntry entry) =>
    entry is d.AcpMessageEntry &&
    entry.role == d.AcpMessageRole.user &&
    entry.parentToolCallId == null;
