import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_history_pages.dart';

const _session = 'session-1';

String _body(Map<String, Object?> answer) =>
    base64Encode(gzip.encode(utf8.encode(jsonEncode(answer))));

Map<String, Object?> _frame(
  Map<String, Object?> update, {
  String session = _session,
}) => {
  'jsonrpc': '2.0',
  'method': 'session/update',
  'params': {'sessionId': session, 'update': update},
};

Map<String, Object?> _text(String kind, String text, {String? id}) => {
  'sessionUpdate': kind,
  'messageId': ?id,
  'content': {'type': 'text', 'text': text},
};

List<String> _messagesOf(AcpTimeline timeline) => [
  for (final entry in timeline.entries.whereType<AcpMessageEntry>())
    entry.content.whereType<AcpTextContent>().map((it) => it.text).join(),
];

void main() {
  group('an index', () {
    test('lists the prompts and where the chat starts', () async {
      final index = await readAcpHistoryIndex(
        _body({
          'epoch': 3,
          'complete': true,
          'anchor': 1,
          'anchorStart': 12,
          'prompts': [
            {'start': 0, 'text': 'First'},
            {'start': 5, 'text': '${kAcpHandoffContextHeaderPrefix}x'},
            {'start': 6, 'text': '$kAcpHandoffMessageHeader done'},
            {'start': 9},
            {'text': 'nowhere'},
            {'start': 12, 'text': ''},
          ],
        }),
      );
      expect(index.epoch, 3);
      expect(index.complete, isTrue);
      expect(index.anchor, 1);
      expect(index.anchorStart, 12);
      expect(index.kept, isNull);
      expect(index.prompts, const [
        AcpHistoryPrompt(start: 0, text: 'First'),
        AcpHistoryPrompt(start: 5, text: 'Handed-off chat'),
        AcpHistoryPrompt(start: 12, text: ''),
      ]);
    });

    test('has a place that is zero, which the bridge leaves out', () async {
      final found = await readAcpHistoryIndex(_body({'epoch': 1, 'anchor': 0}));
      expect(found.anchorStart, 0);
      expect(found.complete, isFalse);
      expect(found.prompts, isEmpty);
      final none = await readAcpHistoryIndex(_body({'epoch': 1}));
      expect(none.anchor, isNull);
      expect(none.anchorStart, isNull);
    });

    test('says up to where earlier positions hold', () async {
      for (final kept in [0, 9]) {
        final index = await readAcpHistoryIndex(
          _body({'epoch': 2, 'kept': kept}),
        );
        expect(index.kept, kept);
      }
    });

    test('that is no answer is refused', () async {
      await expectLater(readAcpHistoryIndex('no'), throwsFormatException);
      await expectLater(
        readAcpHistoryIndex(base64Encode(gzip.encode(utf8.encode('[]')))),
        throwsFormatException,
      );
    });
  });

  group('a page', () {
    test('holds its messages in order, below any live one', () async {
      Future<AcpHistoryPage> page(int from) => readAcpHistoryPage(
        _body({
          'epoch': 2,
          if (from > 0) 'from': from,
          'to': from + 3,
          if (from == 0) 'first': true,
          'frames': [
            _frame(_text('user_message_chunk', 'Question $from')),
            _frame({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'tool-$from',
              'title': 'Read',
              'status': 'completed',
            }),
            _frame(_text('agent_message_chunk', 'Answer', id: 'answer-$from')),
            _frame(_text('agent_message_chunk', ' $from', id: 'answer-$from')),
          ],
        }),
        sessionId: _session,
      );
      final first = await page(0);
      final second = await page(3);
      expect((first.from, first.to, first.first), (0, 3, true));
      expect((second.from, second.to, second.first), (3, 6, false));
      expect(first.epoch, 2);
      expect(first.isEmpty, isFalse);
      expect(first.size, greaterThan(0));
      expect(_messagesOf(first.timeline), ['Question 0', 'Answer 0']);
      expect(first.timeline.entries, hasLength(3));

      final live = AcpTimelineBuilder()
        ..apply(
          AcpSessionNotification.fromJson({
            'sessionId': _session,
            'update': _text('agent_message_chunk', 'Now', id: 'now'),
          }).update,
        );
      final orders = [
        for (final timeline in [
          first.timeline,
          second.timeline,
          live.snapshot(),
        ])
          for (final entry in timeline.entries) entry.order,
      ];
      expect(orders, List.of(orders)..sort());
      expect(orders.toSet(), hasLength(orders.length));
    });

    test('has the cursors of its messages', () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 1,
          'to': 1,
          'frames': [
            _frame(_text('user_message_chunk', 'Hello', id: 'u1')),
            _frame({
              'sessionUpdate': 'cursor_update',
              'cursorId': 'before:u1',
              'anchor': {
                'type': 'user_message',
                'messageId': 'u1',
                'position': 'before',
              },
              'capabilities': {'rewind': <String, Object?>{}},
            }),
          ],
        }),
        sessionId: _session,
      );
      final cursor = page.timeline.cursors.values.single;
      expect(cursor.cursorId, 'before:u1');
      expect(cursor.anchor?.entityId, 'u1');
      expect((cursor.canRewind, cursor.canFork), (true, false));
    });

    test('can go where the live messages were', () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 2,
          'from': 7,
          'to': 9,
          'first': true,
          'complete': true,
          'frames': [
            _frame(_text('user_message_chunk', 'Left')),
            _frame(_text('agent_message_chunk', 'Too')),
          ],
        }),
        sessionId: _session,
        firstOrder: 500,
      );
      expect(
        [for (final entry in page.timeline.entries) entry.order],
        [500, 501],
      );
      expect((page.first, page.complete), (true, true));
    });

    test('leaves out what is not of the conversation', () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 1,
          'to': 4,
          'frames': [
            _frame(_text('agent_message_chunk', 'Other'), session: 'other'),
            _frame({'sessionUpdate': 'usage_update', 'used': 1, 'size': 2}),
            {'jsonrpc': '2.0', 'id': 1, 'method': 'session/update'},
            'nonsense',
            _frame(_text('agent_message_chunk', 'Mine')),
          ],
        }),
        sessionId: _session,
      );
      expect(_messagesOf(page.timeline), ['Mine']);
    });

    test("shows a subagent's work with it", () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 1,
          'to': 2,
          'frames': [
            _frame({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child',
              'title': 'Look around',
              'state': {'state': 'idle'},
            }),
            _frame(
              _text('agent_message_chunk', 'Found it', id: 'c1'),
              session: 'child',
            ),
          ],
        }),
        sessionId: _session,
      );
      expect(
        page.timeline.entries.whereType<AcpActivityRecord>().map((it) => it.id),
        contains('child'),
      );
      final said = page.timeline.entries.whereType<AcpMessageEntry>().single;
      expect(said.parentToolCallId, isNotNull);
    });

    test('has the work of a subagent that started on an earlier one', () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 1,
          'from': 5,
          'to': 6,
          'parents': {'grandchild': 'child', 'child': _session, 'bad': 1},
          'frames': [
            _frame(
              _text('agent_message_chunk', 'Found it', id: 'c1'),
              session: 'grandchild',
            ),
            _frame(_text('agent_message_chunk', 'Other'), session: 'bad'),
          ],
        }),
        sessionId: _session,
      );
      expect(_messagesOf(page.timeline), ['Found it']);
      final said = page.timeline.entries.single as AcpMessageEntry;
      expect(acpChildSessionId(said.parentToolCallId), 'grandchild');
    });

    test('can be of an earlier conversation, or empty', () async {
      final stale = await readAcpHistoryPage(
        _body({'epoch': 9, 'stale': true}),
        sessionId: _session,
      );
      expect(stale.stale, isTrue);
      expect(stale.epoch, 9);
      final empty = await readAcpHistoryPage(
        _body({'epoch': 1, 'from': 7, 'to': 7}),
        sessionId: _session,
      );
      expect(empty.isEmpty, isTrue);
      expect(empty.stale, isFalse);
    });

    test('names the subagents that a rewind left', () async {
      final page = await readAcpHistoryPage(
        _body({
          'epoch': 2,
          'to': 1,
          'children': ['one', '', 3, 'two'],
        }),
        sessionId: _session,
      );
      expect(page.children, {'one', 'two'});
      final other = await readAcpHistoryPage(
        _body({'epoch': 2, 'to': 1}),
        sessionId: _session,
      );
      expect(other.children, isEmpty);
    });

    test('that is large is read on another isolate', () async {
      final body = _body({
        'epoch': 1,
        'to': 1,
        'frames': [
          for (var i = 0; i < 3000; i++)
            _frame(
              _text(
                'agent_message_chunk',
                '${i * 7919 % 100003} ${i * 104729 % 1000003}',
                id: 'm$i',
              ),
            ),
        ],
      });
      expect(body.length, greaterThan(32 * 1024));
      final page = await readAcpHistoryPage(body, sessionId: _session);
      expect(page.timeline.length, 2000);
    });
  });

  group('the names of live entries', () {
    AcpTimelineBuilder builderWith(List<Map<String, Object?>> updates) {
      final builder = AcpTimelineBuilder();
      for (final update in updates) {
        builder.apply(
          AcpSessionNotification.fromJson({
            'sessionId': _session,
            'update': update,
          }).update,
        );
      }
      return builder;
    }

    test('are their IDs, and the text of a prompt', () {
      final live = builderWith([
        _text('user_message_chunk', 'Do it', id: 'u1'),
        _text('agent_thought_chunk', 'Hm', id: 't1'),
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call',
          'title': 'Run',
          'status': 'completed',
        },
        _text('agent_message_chunk', 'No ID'),
        _text('user_message_chunk', '$kAcpHandoffMessageHeader done'),
        _text('agent_message_chunk', 'Done', id: 'a1'),
      ]).snapshot();
      final anchors = acpHistoryAnchors(live);
      expect(
        [for (final anchor in anchors) anchor.wire],
        [
          {'entity': 'user_message', 'id': 'u1'},
          {'prompt': 'Do it'},
          {'entity': 'agent_thought', 'id': 't1'},
          {'entity': 'tool_call', 'id': 'call'},
          {'entity': 'agent_message', 'id': 'a1'},
        ],
      );
      final orders = [for (final anchor in anchors) anchor.order];
      expect(orders, List.of(orders)..sort());
    });

    test('are the oldest that will be there when the answer is', () {
      final live = builderWith([
        for (var i = 0; i < 2100; i++)
          _text('agent_message_chunk', 'Message $i', id: 'a$i'),
      ]).snapshot();
      expect(live.overflowed, isTrue);
      final anchors = acpHistoryAnchors(live);
      expect(anchors, hasLength(64));
      expect(anchors.first.order, greaterThan(live.entries.first.order));
      expect(
        anchors.first.order - live.entries.first.order,
        lessThan(live.length ~/ 10),
      );
    });
  });
}
