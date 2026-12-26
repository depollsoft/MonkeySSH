// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as d;
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

void _apply(
  d.AcpTimelineBuilder builder,
  Map<String, Object?> update, {
  String? child,
}) => builder.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);

Map<String, Object?> _chunk(String kind, String id, String text) => {
  'sessionUpdate': kind,
  'messageId': id,
  'content': {'type': 'text', 'text': text},
};

Map<String, Object?> _cursor(
  String id,
  String type,
  String entityId,
  String position, {
  bool fork = true,
  bool rewind = false,
}) => {
  'sessionUpdate': 'cursor_update',
  'cursorId': id,
  'anchor': {
    'type': type,
    switch (type) {
      'tool_call' => 'toolCallId',
      'compaction' => 'compactionId',
      _ => 'messageId',
    }: entityId,
    'position': position,
  },
  'capabilities': {
    if (fork) 'fork': <String, Object?>{},
    if (rewind) 'rewind': <String, Object?>{},
  },
};

/// Registers fork point mapping tests.
void registerPresentationModelsAcpForkPointsTests() {
  group('acpForkPoints', () {
    late d.AcpTimelineBuilder builder;

    String idOf(bool Function(d.AcpTimelineEntry entry) test) =>
        acpPresentationEntryId(builder.snapshot().entries.firstWhere(test));

    setUp(() {
      builder = d.AcpTimelineBuilder();
      _apply(builder, _chunk('user_message_chunk', 'u1', 'Hello'));
      _apply(builder, _chunk('agent_message_chunk', 'a1', 'Hi'));
      _apply(builder, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 't1',
        'title': 'Read file',
      });
      _apply(builder, {
        'sessionUpdate': 'compaction_update',
        'compactionId': 'k1',
        'status': 'completed',
      });
      _apply(builder, _chunk('agent_thought_chunk', 'th1', 'Thinking'));
    });

    test('places fork cursors on the entries they are anchored to', () {
      _apply(builder, _cursor('c-user', 'user_message', 'u1', 'before'));
      _apply(builder, _cursor('c-agent', 'agent_message', 'a1', 'after'));
      _apply(builder, _cursor('c-tool', 'tool_call', 't1', 'after'));
      _apply(builder, _cursor('c-compact', 'compaction', 'k1', 'after'));
      _apply(builder, _cursor('c-thought', 'agent_thought', 'th1', 'before'));
      final points = acpForkPoints(builder.snapshot());

      final user =
          points[idOf((e) => e is d.AcpMessageEntry && e.messageId == 'u1')]!;
      expect(user.single.cursorId, 'c-user');
      expect(user.single.label, 'Fork before this message');

      final agent =
          points[idOf((e) => e is d.AcpMessageEntry && e.messageId == 'a1')]!;
      expect(agent.single.label, 'Fork after this message');

      expect(
        points[idOf((e) => e is d.AcpToolCallEntry)]!.single.label,
        'Fork after this tool call',
      );
      expect(
        points[idOf((e) => e is d.AcpActivityRecord)]!.single.label,
        'Fork after this compaction',
      );
      expect(
        points[idOf((e) => e is d.AcpMessageEntry && e.messageId == 'th1')]!
            .single
            .label,
        'Fork before this thought',
      );
    });

    test('leaves out cursors it cannot place or fork at', () {
      _apply(
        builder,
        _cursor('c-noFork', 'user_message', 'u1', 'before', fork: false),
      );
      _apply(builder, _cursor('c-missing', 'agent_message', 'gone', 'after'));
      _apply(builder, _cursor('c-side', 'agent_message', 'a1', 'middle'));
      _apply(builder, _cursor('c-kind', 'terminal', 'a1', 'after'));
      // The wrong type for an existing id does not match it either.
      _apply(builder, _cursor('c-type', 'user_message', 'a1', 'after'));
      expect(acpForkPoints(builder.snapshot()), isEmpty);
    });

    test('ignores entries nested under a subagent', () {
      _apply(
        builder,
        _chunk('agent_message_chunk', 'nested', 'From a child'),
        child: 'child-1',
      );
      _apply(builder, _cursor('c-nested', 'agent_message', 'nested', 'after'));
      expect(acpForkPoints(builder.snapshot()), isEmpty);
    });

    test('keeps one point per side, before first', () {
      _apply(builder, _cursor('c-old', 'agent_message', 'a1', 'after'));
      _apply(builder, _cursor('c-new', 'agent_message', 'a1', 'after'));
      _apply(builder, _cursor('c-before', 'agent_message', 'a1', 'before'));
      final points = acpForkPoints(builder.snapshot()).values.single;
      expect(
        [for (final point in points) point.cursorId],
        ['c-before', 'c-new'],
      );
    });

    test('offers a point after a tool call on the prompt that follows', () {
      final turn = d.AcpTimelineBuilder();
      _apply(turn, _chunk('agent_message_chunk', 'a1', 'Running it'));
      _apply(turn, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 't9',
        'title': 'Run tests',
      });
      _apply(turn, _chunk('user_message_chunk', 'u9', 'Next'));
      _apply(turn, _cursor('c-tool', 'tool_call', 't9', 'after'));
      final points = acpForkPoints(turn.snapshot());
      final prompt = acpPresentationEntryId(
        turn.snapshot().entries.firstWhere(
          (e) => e is d.AcpMessageEntry && e.messageId == 'u9',
        ),
      );
      expect(points[prompt]!.single.cursorId, 'c-tool');
      expect(points[prompt]!.single.label, 'Fork before this message');

      // Not when something else comes between them.
      final other = d.AcpTimelineBuilder();
      _apply(other, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 't9',
        'title': 'Run tests',
      });
      _apply(other, _chunk('agent_message_chunk', 'a2', 'Done'));
      _apply(other, _chunk('user_message_chunk', 'u9', 'Next'));
      _apply(other, _cursor('c-tool', 'tool_call', 't9', 'after'));
      expect(acpForkPoints(other.snapshot()).keys, [
        acpPresentationEntryId(
          other.snapshot().entries.whereType<d.AcpToolCallEntry>().single,
        ),
      ]);
    });

    test('drops a point once the agent clears its fork capability', () {
      _apply(builder, _cursor('c1', 'agent_message', 'a1', 'after'));
      expect(acpForkPoints(builder.snapshot()), hasLength(1));
      _apply(builder, {
        'sessionUpdate': 'cursor_update',
        'cursorId': 'c1',
        'capabilities': null,
      });
      expect(acpForkPoints(builder.snapshot()), isEmpty);
    });
  });

  group('acpRewindCursors', () {
    late d.AcpTimelineBuilder builder;

    String prompt(String id) => acpPresentationEntryId(
      builder.snapshot().entries.firstWhere(
        (entry) => entry is d.AcpMessageEntry && entry.messageId == id,
      ),
    );

    setUp(() {
      builder = d.AcpTimelineBuilder();
      _apply(builder, _chunk('user_message_chunk', 'u1', 'Hello'));
      _apply(builder, _chunk('agent_message_chunk', 'a1', 'Hi'));
      _apply(builder, _chunk('user_message_chunk', 'u2', 'Next'));
      _apply(builder, _chunk('agent_message_chunk', 'a2', 'Done'));
    });

    test('offers a cursor on the message it sits before', () {
      _apply(
        builder,
        _cursor('own', 'user_message', 'u2', 'before', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), {prompt('u2'): 'own'});
    });

    test('offers a cursor after the reply before the message', () {
      _apply(
        builder,
        _cursor('v1', 'agent_message', 'a1', 'after', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), {prompt('u2'): 'v1'});
    });

    test('offers none when several could be the message', () {
      for (final id in ['cancelled', 'next']) {
        _apply(
          builder,
          _cursor(id, 'agent_message', 'a1', 'after', rewind: true),
        );
      }
      expect(acpRewindCursors(builder.snapshot()), isEmpty);
      // One anchored to the message itself settles it.
      _apply(
        builder,
        _cursor('own', 'user_message', 'u2', 'before', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), {prompt('u2'): 'own'});
    });

    test('offers it beside the cursor agents put after every reply', () {
      _apply(builder, _cursor('after:a1', 'agent_message', 'a1', 'after'));
      _apply(
        builder,
        _cursor('before:u2', 'agent_message', 'a1', 'after', rewind: true),
      );
      _apply(builder, _cursor('after:a2', 'agent_message', 'a2', 'after'));
      expect(acpRewindCursors(builder.snapshot()), {prompt('u2'): 'before:u2'});
    });

    test('offers none when the reply is followed by several messages', () {
      // A slash command that said nothing gets no cursor, so the one after
      // the last reply is that of the message below it.
      _apply(builder, _chunk('user_message_chunk', 'u3', '/clear-cache'));
      _apply(builder, {
        'sessionUpdate': 'plan',
        'entries': [
          {'content': 'Step', 'priority': 'high', 'status': 'pending'},
        ],
      });
      _apply(builder, _chunk('user_message_chunk', 'u4', 'Go on'));
      _apply(builder, _chunk('agent_message_chunk', 'a4', 'Sure'));
      _apply(
        builder,
        _cursor('before:u4', 'agent_message', 'a2', 'after', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), isEmpty);
    });

    test('offers none for the last message of a part', () {
      _apply(builder, _chunk('user_message_chunk', 'u3', '/clear-cache'));
      _apply(
        builder,
        _cursor('v1', 'agent_message', 'a1', 'after', rewind: true),
      );
      _apply(
        builder,
        _cursor('v2', 'agent_message', 'a2', 'after', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), {
        prompt('u2'): 'v1',
        prompt('u3'): 'v2',
      });
      // Another message can follow it in the rest of the conversation.
      expect(acpRewindCursors(builder.snapshot(), goesOn: true), {
        prompt('u2'): 'v1',
      });
      // One anchored to the message itself settles it.
      _apply(
        builder,
        _cursor('own', 'user_message', 'u3', 'before', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot(), goesOn: true), {
        prompt('u2'): 'v1',
        prompt('u3'): 'own',
      });
    });

    test('offers none for a message that the host left a part out of', () {
      // The note that remote/monkeymux/acp_transcript_pages.go puts there.
      _apply(
        builder,
        _chunk(
          'user_message_chunk',
          'u3',
          'Start\n\n[Part of this is too large to show here.]\n\nend',
        ),
      );
      _apply(
        builder,
        _cursor('own', 'user_message', 'u3', 'before', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), isEmpty);
    });

    test('leaves out cursors that only fork or end the chat', () {
      _apply(builder, _cursor('fork', 'user_message', 'u2', 'before'));
      _apply(
        builder,
        _cursor('end', 'agent_message', 'a2', 'after', rewind: true),
      );
      _apply(
        builder,
        _cursor('reply', 'agent_message', 'a2', 'before', rewind: true),
      );
      expect(acpRewindCursors(builder.snapshot()), isEmpty);
    });
  });
}
