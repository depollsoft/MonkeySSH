import 'acp_timeline.dart';
import 'acp_updates.dart';

/// Finds the root-session entries that session cursors are anchored to.
///
/// Entries nested under a subagent are not anchors of the root session. An
/// anchor whose type, side or entity is unknown here has no place: a cursor
/// the client cannot place is never guessed.
final class AcpCursorPlacement {
  /// Indexes [entries]. [userMessageAliases] maps the id the agent gave a
  /// prompt sent from here to the local id its entry still has.
  AcpCursorPlacement(
    this._entries, {
    Map<String, String> userMessageAliases = const {},
  }) : _aliases = userMessageAliases {
    for (var i = 0; i < _entries.length; i++) {
      final (String type, String? id) = switch (_entries[i]) {
        AcpMessageEntry(
          parentToolCallId: null,
          :final role,
          :final messageId,
        ) =>
          (
            switch (role) {
              AcpMessageRole.user => 'user_message',
              AcpMessageRole.agent => 'agent_message',
              AcpMessageRole.thought => 'agent_thought',
            },
            messageId,
          ),
        AcpToolCallEntry(parentToolCallId: null, :final toolCallId) => (
          'tool_call',
          toolCallId,
        ),
        AcpActivityRecord(scope: null, kind: 'compaction', :final id) => (
          'compaction',
          id,
        ),
        AcpActivityRecord(scope: null, kind: 'message', :final id) => (
          'session_message',
          id,
        ),
        _ => ('', null),
      };
      if (id == null || id.isEmpty) continue;
      _anchors.add(i);
      _first.putIfAbsent((type, id), () => i);
      _last[(type, id)] = i;
    }
  }

  final List<AcpTimelineEntry> _entries;
  final Map<String, String> _aliases;
  // A message id can recur: `before` is the first entry with it, `after` the
  // last.
  final _first = <(String, String), int>{};
  final _last = <(String, String), int>{};
  final _anchors = <int>{};

  /// Index of the entry [anchor] names, or null when it has no place here.
  int? indexOf(AcpCursorAnchor anchor) {
    var key = (anchor.type, anchor.entityId);
    if (anchor.type == 'user_message' && !_first.containsKey(key)) {
      final local = _aliases[anchor.entityId];
      if (local != null) key = (anchor.type, local);
    }
    return switch (anchor.position) {
      'before' => _first[key],
      'after' => _last[key],
      _ => null,
    };
  }

  /// Whether another message of the user follows the one at [index] with
  /// nothing between them that a cursor can be anchored to. A cursor before
  /// either is then anchored after the same entry. When the entries are only a
  /// part of the conversation and [goesOn] after the last, one can follow there.
  bool sharesAnchor(int index, {bool goesOn = false}) {
    for (var i = nextRootIndex(index); i != null; i = nextRootIndex(i)) {
      final entry = _entries[i];
      if (entry is AcpMessageEntry && entry.role == AcpMessageRole.user) {
        return true;
      }
      if (_anchors.contains(i)) return false;
    }
    return goesOn;
  }

  /// Index of the root-session entry right after [index], skipping a
  /// subagent's nested output, which is not on the root timeline.
  int? nextRootIndex(int index) {
    for (var i = index + 1; i < _entries.length; i++) {
      final nested = switch (_entries[i]) {
        AcpMessageEntry(:final parentToolCallId) ||
        AcpToolCallEntry(:final parentToolCallId) => parentToolCallId != null,
        AcpActivityRecord(:final scope) => scope != null,
        AcpModelChangeEntry() || AcpQuestionResponseEntry() => true,
      };
      if (!nested) return i;
    }
    return null;
  }

  /// Index of the first entry after the position [anchor] marks, or null
  /// when it has no place here. A subagent announced right after the anchor
  /// was started by what comes before the cut and stays with it, and so does
  /// a plan, which is no part of the conversation.
  int? cutFor(AcpCursorAnchor anchor) {
    final index = indexOf(anchor);
    if (index == null || !anchor.isAfter) return index;
    var next = nextRootIndex(index);
    while (next != null) {
      final entry = _entries[next];
      if (entry is! AcpActivityRecord ||
          (entry.kind != 'child' && entry.kind != 'plan')) {
        return next;
      }
      next = nextRootIndex(next);
    }
    return _entries.length;
  }
}
