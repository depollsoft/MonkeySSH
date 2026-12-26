// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_cursors.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

AcpCursorUpdate _update(
  String id, {
  String? anchorType,
  String? anchorId,
  String? position,
  Object? capabilities = const _Omitted(),
}) => AcpSessionUpdate.fromJson({
  'sessionUpdate': 'cursor_update',
  'cursorId': id,
  if (anchorType != null)
    'anchor': {
      'type': anchorType,
      if (anchorType == 'tool_call')
        'toolCallId': anchorId
      else
        'messageId': anchorId,
      'position': ?position,
    },
  if (capabilities is! _Omitted) 'capabilities': capabilities,
}) as AcpCursorUpdate;

final class _Omitted {
  const _Omitted();
}

const _fork = <String, Object?>{'fork': <String, Object?>{}};

const _rewind = <String, Object?>{'rewind': <String, Object?>{}};

void _wire(
  AcpTimelineBuilder builder,
  Map<String, Object?> update, {
  String? child,
}) => builder.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);

Map<String, Object?> _text(String kind, String id, String text) => {
  'sessionUpdate': kind,
  'messageId': id,
  'content': {'type': 'text', 'text': text},
};

/// A part of a message that the agent gave no ID.
Map<String, Object?> _unnamed(String text) => {
  'sessionUpdate': 'agent_message_chunk',
  'content': {'type': 'text', 'text': text},
};

Map<String, Object?> _tool(String id) => {
  'sessionUpdate': 'tool_call',
  'toolCallId': id,
  'title': id,
};

const _rewound = {'sessionUpdate': 'session_rewound', 'cursorId': 'c'};

/// The entries left, by message text, tool id or activity kind and id.
List<String> _left(AcpTimelineBuilder builder) => [
  for (final entry in builder.snapshot().entries)
    switch (entry) {
      AcpMessageEntry(:final content) =>
        content.map((block) => (block as AcpTextContent).text).join(),
      AcpToolCallEntry(:final title) => title ?? '',
      AcpActivityRecord(:final kind, :final id) => '$kind:$id',
      AcpModelChangeEntry() => 'model',
      AcpQuestionResponseEntry() => 'answer',
    },
];

/// Registers session cursor and suggestion model tests.
void registerDomainModelsAcpSessionCursorsTests() {
  group('AcpSessionCursorTracker', () {
    test('starts a cursor with no capabilities, then patches them', () {
      final tracker = AcpSessionCursorTracker();
      expect(
        tracker.apply(
          _update(
            'c1',
            anchorType: 'user_message',
            anchorId: 'm1',
            position: 'before',
          ),
        ),
        isTrue,
      );
      expect(tracker.snapshot().canFork('c1'), isFalse);

      tracker.apply(_update('c1', capabilities: _fork));
      expect(tracker.snapshot().canFork('c1'), isTrue);

      // Omitted keeps the stored value.
      expect(tracker.apply(_update('c1')), isFalse);
      expect(tracker.snapshot().canFork('c1'), isTrue);

      // `null` clears, and an object without `fork` replaces it.
      tracker.apply(_update('c1', capabilities: null));
      expect(tracker.snapshot().canFork('c1'), isFalse);
      tracker
        ..apply(_update('c1', capabilities: _fork))
        ..apply(_update('c1', capabilities: const {'rewind': {}}));
      expect(tracker.snapshot().canFork('c1'), isFalse);
    });

    test('keeps the first anchor it receives', () {
      final tracker = AcpSessionCursorTracker()
        // An update without an anchor does not place the cursor.
        ..apply(_update('c1', capabilities: _fork))
        ..apply(
          _update(
            'c1',
            anchorType: 'agent_message',
            anchorId: 'a1',
            position: 'after',
          ),
        )
        ..apply(
          _update(
            'c1',
            anchorType: 'user_message',
            anchorId: 'm2',
            position: 'before',
          ),
        );
      final anchor = tracker.snapshot()['c1']!.anchor!;
      expect(
        (anchor.type, anchor.entityId, anchor.position),
        ('agent_message', 'a1', 'after'),
      );
      expect(tracker.snapshot().canFork('c1'), isTrue);
    });

    test('drops the cursor announced first past its bound', () {
      final tracker = AcpSessionCursorTracker(maxCursors: 2)
        ..apply(_update('c1', capabilities: _fork))
        ..apply(_update('c2', capabilities: _fork))
        // Updating a known cursor neither grows nor reorders the set.
        ..apply(_update('c1', capabilities: null))
        ..apply(_update('c3', capabilities: _fork));
      final cursors = tracker.snapshot();
      expect(cursors.length, 2);
      expect(
        [for (final cursor in cursors.values) cursor.cursorId],
        ['c2', 'c3'],
      );
      expect(cursors['c1'], isNull);
    });

    test('ignores an update without a cursor id', () {
      final tracker = AcpSessionCursorTracker();
      expect(tracker.apply(_update('', capabilities: _fork)), isFalse);
      expect(tracker.snapshot().isEmpty, isTrue);
    });

    test('reuses its snapshot until a cursor changes', () {
      final tracker = AcpSessionCursorTracker()
        ..apply(_update('c1', capabilities: _fork));
      final first = tracker.snapshot();
      tracker.apply(_update('c1'));
      expect(identical(tracker.snapshot(), first), isTrue);
      tracker.apply(_update('c1', capabilities: null));
      expect(identical(tracker.snapshot(), first), isFalse);
    });
  });

  group('joinAcpSessionCursors', () {
    AcpSessionCursors cursors(List<AcpCursorUpdate> updates) {
      final tracker = AcpSessionCursorTracker();
      updates.forEach(tracker.apply);
      return tracker.snapshot();
    }

    AcpCursorUpdate placed(String id, {Object? capabilities = _fork}) =>
        _update(
          id,
          anchorType: 'user_message',
          anchorId: id,
          position: 'before',
          capabilities: capabilities,
        );

    test('has those of every part, in order', () {
      final joined = joinAcpSessionCursors([
        cursors([placed('c1'), placed('c2')]),
        const AcpSessionCursors.empty(),
        cursors([placed('c3')]),
      ]);
      expect(
        [for (final cursor in joined.values) cursor.cursorId],
        ['c1', 'c2', 'c3'],
      );
      expect(joinAcpSessionCursors(const []).isEmpty, isTrue);
    });

    test('takes the latest capabilities and the first anchor', () {
      final joined = joinAcpSessionCursors([
        cursors([placed('c1'), _update('c2', capabilities: _fork)]),
        // An update without an anchor, for a message that is further up.
        cursors([
          _update('c1', capabilities: _rewind),
          placed('c2', capabilities: _rewind),
        ]),
      ]);
      for (final id in ['c1', 'c2']) {
        final cursor = joined[id]!;
        expect(cursor.anchor?.entityId, id);
        expect((cursor.canFork, cursor.canRewind), (false, true));
      }
    });

    test('keeps what a cursor grants until an update says so', () {
      for (final (said, grants) in [
        (_update('c1'), true),
        (placed('c1', capabilities: const _Omitted()), true),
        (_update('c1', capabilities: null), false),
        (_update('c1', capabilities: const <String, Object?>{}), false),
      ]) {
        final joined = joinAcpSessionCursors([
          cursors([placed('c1')]),
          cursors([said]),
          cursors([placed('c2')]),
        ]);
        expect(joined.canFork('c1'), grants);
        expect(joined['c1']!.hasCapabilities, isTrue);
      }
      // An update can know nothing, and one before it either.
      final unsaid = joinAcpSessionCursors([
        cursors([_update('c1')]),
        cursors([placed('c1', capabilities: const _Omitted())]),
      ])['c1']!;
      expect(unsaid.hasCapabilities, isFalse);
      expect(unsaid.canFork, isFalse);
      expect(unsaid.anchor?.entityId, 'c1');
    });

    test('replace those of a tracker, up to its bound', () {
      final tracker = AcpSessionCursorTracker(maxCursors: 2)
        ..apply(placed('old'));
      expect(tracker.snapshot().canFork('old'), isTrue);
      tracker.replaceWith(cursors([placed('c1'), placed('c2'), placed('c3')]));
      expect(
        [for (final cursor in tracker.snapshot().values) cursor.cursorId],
        ['c2', 'c3'],
      );
      tracker.replaceWith(const AcpSessionCursors.empty());
      expect(tracker.snapshot().isEmpty, isTrue);
    });
  });

  group('AcpTimelineBuilder cursors', () {
    test('tracks root cursors and ignores a child session', () {
      final builder = AcpTimelineBuilder();
      final before = builder.snapshot();
      final changed = builder.apply(
        _update(
          'c1',
          anchorType: 'user_message',
          anchorId: 'm1',
          position: 'before',
          capabilities: _fork,
        ),
      );
      expect(changed, isNotNull);
      expect(changed!.cursors.canFork('c1'), isTrue);
      expect(changed, isNot(before));

      expect(
        builder.apply(
          _update('c2', capabilities: _fork),
          childSessionId: 'child',
        ),
        isNull,
      );
      expect(builder.snapshot().cursors['c2'], isNull);
    });

    test('a rebuilt timeline starts without the old cursors', () {
      final live = AcpTimelineBuilder()
        ..apply(_update('c1', capabilities: _fork));
      expect(live.snapshot().cursors.canFork('c1'), isTrue);
      expect(AcpTimelineBuilder().snapshot().cursors.isEmpty, isTrue);
    });
  });

  group('AcpTimelineBuilder rewind', () {
    late AcpTimelineBuilder builder;

    void cursor(
      String type,
      String id,
      String position, {
      String cursorId = 'c',
    }) => builder.apply(
      _update(
        cursorId,
        anchorType: type,
        anchorId: id,
        position: position,
        capabilities: _rewind,
      ),
    );

    setUp(() {
      builder = AcpTimelineBuilder();
      _wire(builder, _text('user_message_chunk', 'u1', 'first'));
      _wire(builder, _text('agent_message_chunk', 'a1', 'one'));
      _wire(builder, _text('user_message_chunk', 'u2', 'second'));
      _wire(builder, _tool('t2'));
      _wire(builder, _text('agent_message_chunk', 'a2', 'two'));
    });

    test('removes the message and everything after it', () {
      cursor('user_message', 'u2', 'before');
      _wire(builder, _rewound);
      expect(_left(builder), ['first', 'one']);
      expect(builder.snapshot().cursors.isEmpty, isTrue);

      // The agent's next reply does not run on from the one that is left.
      _wire(builder, _text('user_message_chunk', 'u3', 'second, edited'));
      _wire(builder, _text('agent_message_chunk', 'a3', 'three'));
      expect(_left(builder), ['first', 'one', 'second, edited', 'three']);
    });

    test('keeps the entry a cursor sits after', () {
      cursor('agent_message', 'a1', 'after');
      _wire(builder, _rewound);
      expect(_left(builder), ['first', 'one']);
    });

    test('keeps a subagent that the entry a cursor sits after started', () {
      cursor('agent_message', 'a2', 'after');
      for (final id in ['early', 'late']) {
        _wire(builder, {
          'sessionUpdate': 'subagent_update',
          'sessionId': id,
          'title': id,
        });
        if (id == 'early') {
          _wire(builder, _text('user_message_chunk', 'u3', 'third'));
        }
      }
      _wire(builder, _rewound);
      expect(_left(builder).sublist(4), ['two', 'child:early']);
    });

    test('drops only the cursors anchored to what it removed', () {
      cursor('user_message', 'u2', 'before');
      cursor('agent_message', 'a1', 'after', cursorId: 'kept');
      cursor('agent_message', 'a2', 'after', cursorId: 'gone');
      cursor('user_message', 'elsewhere', 'before', cursorId: 'unplaced');
      _wire(builder, _rewound);
      expect(
        [for (final c in builder.snapshot().cursors.values) c.cursorId],
        ['kept', 'unplaced'],
      );
    });

    test('changes nothing for a cursor it cannot place', () {
      cursor('user_message', 'elsewhere', 'before');
      expect(builder.canPlaceCursor('c'), isFalse);
      expect(builder.canPlaceCursor('unknown'), isFalse);
      final before = _left(builder);
      expect(builder.apply(AcpSessionUpdate.fromJson(_rewound)), isNull);
      expect(_left(builder), before);
      expect(
        builder.apply(
          AcpSessionUpdate.fromJson(_rewound),
          childSessionId: 'child',
        ),
        isNull,
      );
    });

    test('keeps the plan and the output of a subagent that stays', () {
      builder = AcpTimelineBuilder();
      _wire(builder, _text('user_message_chunk', 'u1', 'first'));
      _wire(builder, {
        'sessionUpdate': 'subagent_update',
        'sessionId': 'early',
        'title': 'Explore',
      });
      _wire(builder, _text('user_message_chunk', 'u2', 'second'));
      _wire(builder, {
        'sessionUpdate': 'plan_update',
        'plan': {'type': 'markdown', 'planId': 'p', 'content': 'Plan'},
      });
      _wire(
        builder,
        _text('agent_message_chunk', 'e1', 'early output'),
        child: 'early',
      );
      _wire(builder, {
        'sessionUpdate': 'subagent_update',
        'sessionId': 'late',
        'title': 'Fix',
      });
      _wire(
        builder,
        _text('agent_message_chunk', 'l1', 'late output'),
        child: 'late',
      );
      cursor('user_message', 'u2', 'before');
      _wire(builder, _rewound);
      expect(_left(builder), [
        'first',
        'child:early',
        'plan:p',
        'early output',
      ]);
    });

    test('keeps prompts that wait in the queue', () {
      builder.appendLocalUserPrompt([
        const AcpTextContent('later'),
      ], queued: true);
      cursor('user_message', 'u2', 'before');
      _wire(builder, _rewound);
      expect(builder.snapshot().queuedPrompts, hasLength(1));
    });

    test('knows whether anything is left before a cursor', () {
      cursor('user_message', 'u1', 'before', cursorId: 'start');
      cursor('user_message', 'u2', 'before', cursorId: 'middle');
      cursor('user_message', 'elsewhere', 'before', cursorId: 'unplaced');
      expect(builder.keepsSomeBefore('start'), isFalse);
      expect(builder.keepsSomeBefore('middle'), isTrue);
      expect(builder.keepsSomeBefore('unplaced'), isFalse);
      expect(builder.keepsSomeBefore('unknown'), isFalse);
    });

    group('to before what is here', () {
      /// What the host says is left, with [updates] at its end.
      AcpTimeline rest(
        int firstOrder, [
        List<(Map<String, Object?>, String?)> updates = const [],
      ]) {
        final earlier = AcpTimelineBuilder(firstOrder: firstOrder);
        _wire(earlier, _text('user_message_chunk', 'u0', 'zeroth'));
        _wire(earlier, _text('agent_message_chunk', 'a0', 'zero'));
        for (final (update, child) in updates) {
          _wire(earlier, update, child: child);
        }
        return earlier.snapshot();
      }

      Map<String, Object?> subagent(String id, String state) => {
        'sessionUpdate': 'subagent_update',
        'sessionId': id,
        'title': id,
        'state': {'state': state},
      };

      test('keeps what was removed until the rest is here', () {
        cursor('user_message', 'u2', 'before');
        final order = builder.awaitRewound();
        expect(_left(builder), ['first', 'one', 'second', 't2', 'two']);
        // No message that is gone can be edited or forked from.
        expect(builder.snapshot().cursors.isEmpty, isTrue);
        _wire(builder, _text('user_message_chunk', 'u9', 'edited'));
        _wire(builder, _text('agent_message_chunk', 'a9', 'nine'));

        final before = builder.snapshot();
        builder.takeRewound(rest(order));
        final after = builder.snapshot();
        expect(_left(builder), ['zeroth', 'zero', 'edited', 'nine']);
        expect(after.rewinds, before.rewinds + 1);
        final orders = [for (final entry in after.entries) entry.order];
        expect(orders, List.of(orders)..sort());
        expect(orders.toSet(), hasLength(4));

        // The next messages go on from there.
        _wire(builder, _text('agent_message_chunk', 'a9', ' and more'));
        _wire(builder, _text('user_message_chunk', 'u10', 'tenth'));
        expect(_left(builder), [
          'zeroth',
          'zero',
          'edited',
          'nine and more',
          'tenth',
        ]);
      });

      test('has the cursors of the rest and those that came since', () {
        cursor('user_message', 'u2', 'before', cursorId: 'gone');
        final order = builder.awaitRewound();
        _wire(builder, _text('user_message_chunk', 'u9', 'edited'));
        cursor('user_message', 'u9', 'before', cursorId: 'new');
        final earlier = AcpTimelineBuilder(firstOrder: order);
        _wire(earlier, _text('user_message_chunk', 'u0', 'zeroth'));
        earlier.apply(
          _update(
            'old',
            anchorType: 'user_message',
            anchorId: 'u0',
            position: 'before',
            capabilities: _rewind,
          ),
        );
        builder.takeRewound(earlier.snapshot());
        expect(
          [for (final c in builder.snapshot().cursors.values) c.cursorId],
          ['old', 'new'],
        );
        _wire(builder, {...(_rewound), 'cursorId': 'new'});
        expect(_left(builder), ['zeroth']);
      });

      test('keeps the plan, and a tool call that went on since', () {
        _wire(builder, {
          'sessionUpdate': 'plan_update',
          'plan': {
            'type': 'items',
            'planId': 'plan',
            'entries': [
              {'content': 'Step', 'priority': 'high', 'status': 'pending'},
            ],
          },
        });
        final planned = _left(builder).last;
        expect(planned, startsWith('plan:'));
        final order = builder.awaitRewound();
        _wire(builder, {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 't0',
          'status': 'completed',
        });
        builder.takeRewound(rest(order, [(_tool('t0'), null)]));
        expect(_left(builder), [planned, 'zeroth', 'zero', 't0']);
        final tool = builder
            .snapshot()
            .entries
            .whereType<AcpToolCallEntry>()
            .single;
        expect(tool.status, 'completed');
      });

      test(
        'goes on with a subagent that stays, and drops one that does not',
        () {
          for (final id in ['stays', 'goes']) {
            _wire(builder, subagent(id, 'running'));
            _wire(
              builder,
              _text('agent_message_chunk', 'early-$id', 'early $id'),
              child: id,
            );
          }
          final order = builder.awaitRewound();
          void late(String id, String word) => _wire(
            builder,
            _text('agent_message_chunk', '$word-$id', '$word $id'),
            child: id,
          );

          late('stays', 'meanwhile');
          late('goes', 'meanwhile');
          builder.takeRewound(
            rest(order, [
              (subagent('stays', 'running'), null),
              (
                _text('agent_message_chunk', 'early-stays', 'early stays'),
                'stays',
              ),
            ]),
          );
          late('stays', 'later');
          expect(_left(builder), [
            'zeroth',
            'zero',
            'child:stays',
            'early stays',
            'meanwhile stays',
            'later stays',
          ]);
        },
      );

      test('does not go on with a removed message that has no ID', () {
        _wire(builder, _unnamed('removed'));
        final order = builder.awaitRewound();
        _wire(builder, _unnamed('new'));
        builder.takeRewound(rest(order));
        expect(_left(builder), ['zeroth', 'zero', 'new']);
      });

      group('goes on with a message of a subagent that has no ID', () {
        void says(String text) =>
            _wire(builder, _unnamed(text), child: 'early');
        setUp(() {
          _wire(builder, subagent('early', 'running'));
          says('one');
        });

        for (final (where, isInRest) in [
          ('that the rest has', true),
          ('from before the rest', false),
        ]) {
          for (final (time, meanwhile) in [
            ('', false),
            (', also while the host answers', true),
          ]) {
            test('$where$time', () {
              final order = builder.awaitRewound();
              if (meanwhile) says(' two');
              builder.takeRewound(
                rest(order, [
                  if (isInRest) ...[
                    (subagent('early', 'running'), null),
                    (_unnamed('one'), 'early'),
                  ],
                ]),
                children: {'early'},
              );
              if (!meanwhile) says(' two');
              says(' three');
              expect(
                _left(builder),
                unorderedEquals([
                  'zeroth',
                  'zero',
                  'child:early',
                  'one two three',
                ]),
              );
            });
          }
        }

        test('that ended before a second rewind', () {
          builder.awaitRewound();
          says(' two');
          _wire(builder, _tool('t'), child: 'early');
          final order = builder.awaitRewound();
          says('three');
          builder.takeRewound(
            rest(order, [
              (subagent('early', 'running'), null),
              (_unnamed('one two'), 'early'),
              (_tool('t'), 'early'),
            ]),
          );
          expect(_left(builder), [
            'zeroth',
            'zero',
            'child:early',
            'one two',
            't',
            'three',
          ]);
        });

        test('that went on before a second rewind', () {
          builder.awaitRewound();
          says(' two');
          final order = builder.awaitRewound();
          says(' three');
          builder.takeRewound(
            rest(order, [
              (subagent('early', 'running'), null),
              (_unnamed('one two'), 'early'),
            ]),
          );
          says(' four');
          expect(_left(builder), [
            'zeroth',
            'zero',
            'child:early',
            'one two three four',
          ]);
        });
      });

      test('takes in what went on while the host answered', () {
        _wire(builder, _tool('t0'));
        _wire(builder, subagent('early', 'running'));
        void says(String id, String text) => _wire(
          builder,
          _text('agent_message_chunk', id, text),
          child: 'early',
        );
        says('m1', 'one');
        final order = builder.awaitRewound();
        _wire(builder, {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 't0',
          'status': 'completed',
        });
        _wire(builder, subagent('early', 'idle'));
        says('m1', ' and two');
        // This copy had dropped the start of it.
        says('m2', ' and four');
        builder.takeRewound(
          rest(order, [
            (_tool('t0'), null),
            (subagent('early', 'running'), null),
            (_text('agent_message_chunk', 'm1', 'one'), 'early'),
            (_text('agent_message_chunk', 'm2', 'three'), 'early'),
          ]),
        );
        expect(_left(builder), [
          'zeroth',
          'zero',
          't0',
          'child:early',
          'one and two',
          'three and four',
        ]);
        final entries = builder.snapshot().entries;
        expect(
          entries.whereType<AcpToolCallEntry>().single.status,
          'completed',
        );
        expect(entries.whereType<AcpActivityRecord>().single.fields['state'], {
          'state': 'idle',
        });
        final orders = [for (final entry in entries) entry.order];
        expect(orders, List.of(orders)..sort());

        // They go on where they are.
        says('m2', ' and five');
        expect(_left(builder).last, 'three and four and five');
        expect(_left(builder), hasLength(6));
      });

      test('keeps the subagents that started before the rest', () {
        for (final id in ['stays', 'heard', 'goes']) {
          _wire(builder, subagent(id, 'running'));
          _wire(builder, subagent('below-$id', 'running'), child: id);
          _wire(
            builder,
            _text('agent_message_chunk', 'early-$id', 'early $id'),
            child: 'below-$id',
          );
        }
        final order = builder.awaitRewound();
        _wire(builder, subagent('stays', 'idle'));
        for (final id in ['stays', 'heard', 'goes']) {
          _wire(
            builder,
            _text('agent_message_chunk', 'late-$id', 'late $id'),
            child: 'below-$id',
          );
        }
        builder.takeRewound(
          rest(order, [
            (_text('agent_message_chunk', 'm', 'from heard'), 'heard'),
          ]),
          children: {'stays', 'below-stays'},
        );
        expect(_left(builder), [
          'child:stays',
          'child:below-stays',
          'early stays',
          'child:heard',
          'child:below-heard',
          'early heard',
          'zeroth',
          'zero',
          'from heard',
          'late stays',
          'late heard',
        ]);
        final entries = builder.snapshot().entries;
        expect((entries.first as AcpActivityRecord).fields['state'], {
          'state': 'idle',
        });
        final orders = [for (final entry in entries) entry.order];
        expect(orders, List.of(orders)..sort());
      });

      test('leaves a tool call from before the rest to its page', () {
        Map<String, Object?> part(String tool, String text) => {
          ..._text('agent_message_chunk', '$tool-$text', '$tool $text'),
          '_meta': {
            'claudeCode': {'parentToolUseId': tool},
          },
        };
        for (final tool in ['stays', 'goes']) {
          _wire(builder, _tool(tool));
          _wire(builder, part(tool, 'early'));
        }
        final order = builder.awaitRewound();
        for (final tool in ['stays', 'goes']) {
          _wire(builder, part(tool, 'late'));
        }
        builder.takeRewound(rest(order, [(part('stays', 'on'), null)]));
        expect(_left(builder), [
          'stays early',
          'zeroth',
          'zero',
          'stays on',
          'stays late',
        ]);
      });

      group('goes on with the terminals of the rest,', () {
        Map<String, Object?> output(String id, List<int> bytes) => {
          'sessionUpdate': 'terminal_output_chunk',
          'terminalId': id,
          'data': base64Encode(bytes),
        };
        Map<String, Object?> terminal(String id) => {
          'sessionUpdate': 'terminal_update',
          'terminalId': id,
          'command': 'run $id',
          'size': {'cols': 100, 'rows': 30},
          'capabilities': {'cancel': <String, Object?>{}},
        };
        Map<String, Object?> tool(String terminal) => {
          ..._tool('tool-$terminal'),
          'content': [
            {'type': 'terminal', 'terminalId': terminal},
          ],
        };
        final emoji = utf8.encode('\u{1F600}');

        test('also when their output came first', () {
          final order = builder.awaitRewound();
          _wire(builder, output('term', utf8.encode(' late')));
          // Half of a character.
          _wire(builder, output('term', emoji.sublist(0, 2)));
          builder.takeRewound(
            rest(order, [
              (tool('term'), null),
              (terminal('term'), null),
              (output('term', utf8.encode('early')), null),
            ]),
          );
          var here = builder.snapshot().terminals['term']!;
          expect(here.output, 'early late');
          expect(here.command, 'run term');
          expect(here.size?.cols, 100);
          expect(here.canCancel, isTrue);
          AcpToolCallEntry shown() =>
              builder.snapshot().entries.whereType<AcpToolCallEntry>().single;
          expect(shown().streamedTerminalOutput, 'early late');

          _wire(builder, output('term', emoji.sublist(2)));
          here = builder.snapshot().terminals['term']!;
          expect(here.output, 'early late\u{1F600}');
          expect(shown().streamedTerminalOutput, here.output);
        });

        for (final (time, meanwhile) in [
          ('while the host answers', true),
          ('after the host has answered', false),
        ]) {
          test('when a character of the output ends $time', () {
            for (var cut = 1; cut < emoji.length; cut++) {
              builder = AcpTimelineBuilder();
              _wire(builder, _text('agent_message_chunk', 'a', 'removed'));
              final order = builder.awaitRewound();
              void goOn() => _wire(
                builder,
                output('term', [...emoji.skip(cut), ...utf8.encode(' on')]),
              );
              if (meanwhile) goOn();
              builder.takeRewound(
                rest(order, [
                  (tool('term'), null),
                  (terminal('term'), null),
                  (
                    output('term', [
                      ...utf8.encode('It is '),
                      ...emoji.take(cut),
                    ]),
                    null,
                  ),
                ]),
              );
              if (!meanwhile) goOn();
              final here = builder.snapshot();
              const whole = 'It is \u{1F600} on';
              expect(here.terminals['term']!.output, whole);
              expect(
                here.entries
                    .whereType<AcpToolCallEntry>()
                    .single
                    .streamedTerminalOutput,
                whole,
              );
            }
          });
        }

        test('and knows what the first character lacks', () {
          final order = builder.awaitRewound();
          final later = [...emoji.skip(1), ...utf8.encode(' on')];
          builder.takeRewound(rest(order, [(output('term', later), null)]));
          final earlier = AcpTimelineBuilder();
          _wire(earlier, output('term', emoji.sublist(0, 1)));
          expect(
            earlier
                .snapshot()
                .terminals['term']!
                .continuedBy(builder.snapshot().terminals['term']!)
                .output,
            '\u{1F600} on',
          );
        });

        test('but not with one that can no longer be stopped', () {
          _wire(builder, {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'tool',
            'status': 'completed',
            'capabilities': null,
          });
          _wire(builder, {
            'sessionUpdate': 'terminal_update',
            'terminalId': 'term',
            'exitStatus': {'exitCode': 0},
            'capabilities': null,
          });
          // Also once the chat was saved and opened again.
          builder = acpTimelineBuilderFromRecord(
            jsonDecode(jsonEncode(builder.record()!.toJson()))
                as Map<String, Object?>,
          );
          final order = builder.awaitRewound();
          builder.takeRewound(
            rest(order, [
              (
                {
                  ..._tool('tool'),
                  'capabilities': {'cancel': <String, Object?>{}},
                },
                null,
              ),
              (terminal('term'), null),
            ]),
          );
          final tool = builder
              .snapshot()
              .entries
              .whereType<AcpToolCallEntry>()
              .single;
          expect(tool.title, 'tool');
          expect(tool.canCancel, isFalse);
          final here = builder.snapshot().terminals['term']!;
          expect(here.canCancel, isFalse);
          expect(here.exitStatus?.exitCode, 0);
          expect(here.command, 'run term');
        });

        test('and drops the oldest past the bound', () {
          for (var i = 0; i < 256; i++) {
            _wire(builder, terminal('old-$i'));
          }
          for (var time = 0; time < 2; time++) {
            final order = builder.awaitRewound();
            _wire(builder, terminal('since-$time'));
            builder.takeRewound(
              rest(order, [
                for (var i = 0; i < 100; i++) (terminal('$time-$i'), null),
              ]),
            );
          }
          final left = builder.snapshot().terminals.keys.toList();
          expect(left, hasLength(256));
          expect(left, [
            for (var i = 202; i < 256; i++) 'old-$i',
            for (var i = 0; i < 100; i++) '0-$i',
            'since-0',
            for (var i = 0; i < 100; i++) '1-$i',
            'since-1',
          ]);
        });
      });

      test('has a new message that uses the ID of a removed one', () {
        for (final kind in ['agent_message_chunk', 'agent_message']) {
          final order = builder.awaitRewound();
          _wire(builder, _text('user_message_chunk', 'u9', 'edited'));
          _wire(
            builder,
            kind == 'agent_message'
                ? {
                    'sessionUpdate': kind,
                    'messageId': 'a0',
                    'content': [
                      {'type': 'text', 'text': 'new'},
                    ],
                  }
                : _text(kind, 'a0', 'new'),
          );
          builder.takeRewound(rest(order));
          expect(_left(builder), ['zeroth', 'zero', 'edited', 'new']);
        }
      });

      test('goes on with the message that it went back to', () {
        final order = builder.awaitRewound();
        _wire(builder, _text('agent_message_chunk', 'a0', ' and more'));
        builder.takeRewound(rest(order));
        expect(_left(builder), ['zeroth', 'zero and more']);
      });

      test('knows the subagents that started before a cursor', () {
        _wire(builder, subagent('early', 'running'));
        _wire(builder, _text('user_message_chunk', 'u3', 'third'));
        _wire(builder, subagent('late', 'running'));
        cursor('user_message', 'u3', 'before');
        cursor('user_message', 'elsewhere', 'before', cursorId: 'unplaced');
        expect(builder.childrenBefore('c'), {'early'});
        expect(builder.childrenBefore('unplaced'), isEmpty);
        expect(builder.childrenBefore('unknown'), isEmpty);
      });

      test('says whether the host had to leave any of it out', () {
        final small = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntries: 3),
        );
        for (final id in ['u1', 'u2', 'u3', 'u4']) {
          _wire(small, _text('user_message_chunk', id, id));
        }
        expect(small.snapshot().overflowed, isTrue);
        final order = small.awaitRewound();
        small.takeRewound(rest(order));
        expect(_left(small), ['zeroth', 'zero']);
        expect(small.snapshot().overflowed, isFalse);

        // Its own limits hold for the rest too.
        small.takeRewound(
          rest(small.awaitRewound(), [
            (_tool('t1'), null),
            (_tool('t2'), null),
          ]),
        );
        expect(_left(small), hasLength(lessThanOrEqualTo(3)));
        expect(small.snapshot().overflowed, isTrue);
      });
    });

    test('grants rewind apart from fork', () {
      cursor('user_message', 'u2', 'before');
      final cursors = builder.snapshot().cursors;
      expect(cursors.canRewind('c'), isTrue);
      expect(cursors.canFork('c'), isFalse);
      builder.apply(_update('c', capabilities: _fork));
      expect(builder.snapshot().cursors.canRewind('c'), isFalse);
      expect(builder.snapshot().cursors.canFork('c'), isTrue);
    });
  });

  group('cursor and suggestion parsing', () {
    test('an anchor without a side keeps it empty', () {
      final update = _update('c1', anchorType: 'user_message', anchorId: 'm1');
      expect(update.anchor?.position, '');
      expect(update.anchor?.isAfter, isFalse);
    });

    test('skips a suggestion with a block the client cannot offer', () {
      final update = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'prompt_suggestions_update',
        'suggestions': [
          {
            'prompt': [
              {'type': 'text', 'text': 'Describe '},
              {'type': 'image', 'data': 'AA==', 'mimeType': 'image/png'},
            ],
          },
          {
            'prompt': [
              {'type': 'text', 'text': '   '},
            ],
          },
          {
            'prompt': [
              {'type': 'text', 'text': 'Add tests for '},
              {
                'type': 'resource_link',
                'uri': 'file:///repo/parser.rs',
                'name': 'parser.rs',
              },
            ],
          },
        ],
      }) as AcpPromptSuggestionsUpdate;
      expect(update.suggestions, hasLength(1));
      expect(update.suggestions.single.text, 'Add tests for ');
      expect(update.suggestions.single.prompt, hasLength(2));
    });
  });
}
