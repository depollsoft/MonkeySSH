import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';

import '../../support/acp_timeline_description.dart';

const _bridge = 'bridge-1';
const _session = 'session-1';

var _sequence = 0;

String _frame(
  Map<String, Object?> data, {
  String type = 'output',
  int? at,
  bool historicalChild = false,
}) =>
    '${jsonEncode({'version': 1, 'type': type, 'bridgeId': _bridge, if (type == 'output') 'sequence': at ?? ++_sequence, 'historicalChild': ?(historicalChild ? true : null), 'data': data})}\n';

String _hello({int? nextSequence}) =>
    '${jsonEncode({
      'version': 1,
      'type': 'hello',
      'bridgeId': _bridge,
      'bridge': {'id': _bridge, 'nextSequence': ?nextSequence},
    })}\n';

Map<String, Object?> _update(
  Map<String, Object?> update, {
  String session = _session,
}) => {
  'jsonrpc': '2.0',
  'method': 'session/update',
  'params': {'sessionId': session, 'update': update},
};

Map<String, Object?> _chunk(String kind, String text, {String? id}) => {
  'sessionUpdate': kind,
  'messageId': ?id,
  'content': {'type': 'text', 'text': text},
};

/// A history with prompts, thoughts, answers, tool calls and state updates.
List<Map<String, Object?>> _history(int turns) => [
  for (var turn = 0; turn < turns; turn++) ...[
    _chunk(
      'user_message_chunk',
      'Prompt $turn with "quotes", <tags> & émoji 🐒',
    ),
    _chunk('agent_thought_chunk', 'Thinking about $turn\n'),
    _chunk('agent_thought_chunk', 'still thinking'),
    {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'tool-$turn',
      'title': 'Read file $turn',
      'kind': 'read',
      'status': 'pending',
    },
    {
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'tool-$turn',
      'status': 'completed',
      'content': [
        {
          'type': 'content',
          'content': {'type': 'text', 'text': 'line one\r\nline two $turn'},
        },
      ],
    },
    {
      'sessionUpdate': 'plan',
      'entries': [
        {'content': 'Step $turn', 'priority': 'medium', 'status': 'pending'},
      ],
    },
    {'sessionUpdate': 'usage_update', 'used': turn * 10, 'size': 1000},
    _chunk('agent_message_chunk', 'Answer $turn, part one. '),
    _chunk('agent_message_chunk', 'Part two.'),
  ],
];

/// What the session controller's loading timeline holds after [updates].
List<Object?> _reference(Iterable<Map<String, Object?>> updates) {
  final builder = AcpTimelineBuilder(recordTimestamps: false);
  for (final update in updates) {
    builder.apply(
      AcpSessionNotification.fromJson({'sessionId': _session, 'update': update})
          .update,
      createSnapshot: false,
      recordTimestamps: false,
    );
  }
  return describeAcpTimeline(builder.snapshot());
}

AcpHistoryAbsorber _absorber({Map<String, String> children = const {}}) =>
    AcpHistoryAbsorber(
      bridgeId: _bridge,
      sessionId: _session,
      loadRequestId: 7,
      childParents: children,
    );

Map<String, Object?> _subagent(String child) => {
  'sessionUpdate': 'subagent_update',
  'sessionId': child,
  'title': 'Helper $child',
  'state': {'state': 'running'},
};

/// A history in which the root starts `kid`, and `kid` starts `grandkid`.
/// Each entry is the session an update is for and the update.
List<(String, Map<String, Object?>)> _familyHistory() => [
  (_session, _chunk('user_message_chunk', 'Do it with help')),
  (_session, _subagent('kid')),
  ('kid', _chunk('agent_message_chunk', 'Kid here. ')),
  (
    'kid',
    {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'kid-tool',
      'title': 'Kid reads',
      'kind': 'read',
      'status': 'completed',
    },
  ),
  ('kid', _subagent('grandkid')),
  ('grandkid', _chunk('agent_message_chunk', 'Grandkid here.')),
  (
    'kid',
    {
      'sessionUpdate': 'plan',
      'entries': [
        {'content': 'Kid step', 'priority': 'medium', 'status': 'pending'},
      ],
    },
  ),
  (_session, _subagent('kid')),
  (_session, _chunk('agent_message_chunk', 'All done.')),
];

/// What the controller's loading timeline holds after [updates], given the
/// sessions it [owns].
List<Object?> _familyReference(
  Iterable<(String, Map<String, Object?>)> updates, {
  Set<String> owns = const {_session, 'kid', 'grandkid'},
}) {
  final builder = AcpTimelineBuilder(recordTimestamps: false);
  for (final (session, update) in updates) {
    if (!owns.contains(session)) continue;
    if (update['sessionUpdate'] == 'subagent_update' &&
        !owns.contains(update['sessionId'])) {
      continue;
    }
    final parsed = AcpSessionUpdate.fromJson(update);
    if (parsed is AcpPlanUpdate && session == _session) continue;
    builder.apply(
      parsed,
      createSnapshot: false,
      childSessionId: session == _session ? null : session,
      recordTimestamps: false,
    );
  }
  return describeAcpTimeline(builder.snapshot());
}

/// Feeds [text] in pieces of [size], answering each child query with
/// [adopt]. Returns the queries in order.
List<AcpChildSessionQuery> _feed(
  AcpHistoryAbsorber absorber,
  String text,
  List<Object> items, {
  int? size,
  bool Function(AcpChildSessionQuery query)? adopt,
}) {
  final queries = <AcpChildSessionQuery>[];
  void answer() {
    for (
      var query = absorber.childQuery;
      query != null;
      query = absorber.childQuery
    ) {
      expect(items.last, same(query));
      queries.add(query);
      absorber.resolveChild(query.id, items, adopt: adopt?.call(query) ?? true);
    }
  }

  final step = size ?? text.length;
  for (var at = 0; at < text.length; at += step) {
    absorber.addWireText(
      text.substring(at, (at + step).clamp(0, text.length)),
      items,
    );
    answer();
  }
  return queries;
}

List<int> _absorbed(List<Object> items) => [
  for (final item in items)
    if (item is AcpAbsorbedSequences)
      for (var s = item.first; s <= item.last; s++) s,
];

List<Map<String, Object?>> _passed(List<Object> items) => [
  for (final item in items)
    if (item is Uint8List)
      (jsonDecode(utf8.decode(item)) as Map<String, Object?>),
];

void main() {
  setUp(() => _sequence = 0);

  group('AcpHistoryAbsorber', () {
    test('builds the timeline the controller would, whatever the chunking', () {
      final history = _history(12);
      final wire = StringBuffer(_hello());
      history.map(_update).map(_frame).forEach(wire.write);
      final text = wire.toString();
      final expected = _reference(history);
      expect(expected.length, greaterThan(12));
      for (final size in [1, 7, 64, 4096, text.length]) {
        final absorber = _absorber();
        final items = <Object>[];
        for (var at = 0; at < text.length; at += size) {
          absorber.addWireText(
            text.substring(at, (at + size).clamp(0, text.length)),
            items,
          );
        }
        expect(
          describeAcpTimeline(absorber.timeline.snapshot()),
          expected,
          reason: 'size $size',
        );
        expect(absorber.stopReason, isNull);
        expect(absorber.takeCarry(), isEmpty);
        // State updates are left to the controller; the timeline ignores
        // them. Everything applied is reported for the transport to commit.
        final passed = _passed(items);
        expect(passed.map((frame) => frame['type']), [
          'hello',
          ...List.filled(24, 'output'),
        ]);
        final absorbed = [
          for (final item in items)
            if (item is AcpAbsorbedSequences)
              for (var s = item.first; s <= item.last; s++) s,
        ];
        final passedSequences = passed.skip(1).map((f) => f['sequence']);
        expect(
          {...absorbed, ...passedSequences},
          {for (var s = 1; s <= history.length; s++) s},
        );
        expect(absorbed.length, history.length - 24);
      }
    });

    test('applies a replayed message header before its text', () {
      // ACP v2 replays each message as a header with empty content, then a
      // chunk with the text. A header replaces its message's content, so one
      // applied after the chunk would leave the message empty.
      final history = <Map<String, Object?>>[
        for (final (kind, id, text) in [
          ('user_message', 'user-1', 'Run it'),
          ('agent_thought', 'thought-1', 'Planning'),
          ('agent_message', 'answer-1', 'Running.'),
        ]) ...[
          {'sessionUpdate': kind, 'messageId': id, 'content': <Object?>[]},
          _chunk('${kind}_chunk', text, id: id),
        ],
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'tool-1',
          'title': 'Run tests',
          'kind': 'execute',
          'status': 'in_progress',
          'content': [
            {'type': 'terminal', 'terminalId': 'term-1'},
          ],
        },
        {
          'sessionUpdate': 'terminal_update',
          'terminalId': 'term-1',
          'command': 'make test',
          'output': {'data': base64Encode(utf8.encode('ok '))},
        },
        {
          'sessionUpdate': 'terminal_output_chunk',
          'terminalId': 'term-1',
          'data': base64Encode(utf8.encode('done\n')),
        },
        {
          'sessionUpdate': 'tool_call_content_chunk',
          'toolCallId': 'tool-1',
          'content': {
            'type': 'content',
            'content': {'type': 'text', 'text': 'All passed'},
          },
        },
        {
          'sessionUpdate': 'terminal_update',
          'terminalId': 'term-1',
          'exitStatus': {'exitCode': 0},
        },
      ];
      final absorber = _absorber();
      final items = <Object>[];
      absorber.addWireText(
        _hello() + history.map(_update).map(_frame).join(),
        items,
      );
      expect(absorber.stopReason, isNull);
      // Nothing is left for the controller to apply out of order.
      expect(_passed(items).map((frame) => frame['type']), ['hello']);
      expect(absorber.absorbedCount, history.length);
      final timeline = absorber.timeline.snapshot();
      expect(describeAcpTimeline(timeline), _reference(history));
      expect(
        [
          for (final entry in timeline.entries.whereType<AcpMessageEntry>())
            [
              for (final block in entry.content)
                if (block is AcpTextContent) block.text,
            ].join(),
        ],
        ['Run it', 'Planning', 'Running.'],
      );
      final tool = timeline.entries.whereType<AcpToolCallEntry>().single;
      expect(tool.streamedTerminalOutput, 'ok done\n');
      expect(tool.streamedTerminalExitCode, 0);
    });

    test('keeps passthrough frames and absorbed runs in wire order', () {
      final absorber = _absorber();
      final items = <Object>[];
      absorber.addWireText(
        _hello() +
            _frame(_update(_chunk('agent_message_chunk', 'a'))) +
            _frame(_update(_chunk('agent_message_chunk', 'b'))) +
            _frame(
              _update({'sessionUpdate': 'usage_update', 'used': 1, 'size': 2}),
            ) +
            _frame(_update(_chunk('agent_message_chunk', 'c'))),
        items,
      );
      expect(items, hasLength(4));
      expect(items[0], isA<Uint8List>());
      expect(items[1], (first: 1, last: 2));
      expect(_passed([items[2]]).single['sequence'], 3);
      expect(items[3], (first: 4, last: 4));
    });

    test('stops at the load response and leaves what follows unread', () {
      final absorber = _absorber();
      final items = <Object>[];
      final live = _frame(_update(_chunk('agent_message_chunk', 'live')));
      absorber.addWireText(
        '${_hello()}${_frame(_update(_chunk('agent_message_chunk', 'old')))}'
        '${_frame({'jsonrpc': '2.0', 'id': 7, 'result': <String, Object?>{}})}'
        '$live{"partial',
        items,
      );
      expect(absorber.stopReason, 'loaded');
      expect(_passed(items).last['data'], containsPair('id', 7));
      absorber.addWireText('":1}\n', items);
      expect(absorber.takeCarry(), '$live{"partial":1}\n');
      expect(absorber.timeline.snapshot().entries, hasLength(1));
    });

    test('another request answering does not end the load', () {
      final absorber = _absorber();
      final items = <Object>[];
      absorber.addWireText(
        '${_hello()}'
        '${_frame({'jsonrpc': '2.0', 'id': 8, 'result': <String, Object?>{}})}'
        '${_frame({'jsonrpc': '2.0', 'id': '7', 'result': <String, Object?>{}})}'
        '${_frame(_update(_chunk('agent_message_chunk', 'old')))}',
        items,
      );
      expect(absorber.stopReason, isNull);
      expect(absorber.absorbedCount, 1);
    });

    test('stops before what the controller writes to the timeline itself', () {
      for (final (reason, frame) in [
        (
          'timeline_event',
          _frame({
            'jsonrpc': '2.0',
            'id': 3,
            'method': 'session/request_permission',
            'params': {'sessionId': _session},
          }),
        ),
        (
          'timeline_event',
          _frame({
            'jsonrpc': '2.0',
            'method': 'monkeyssh/mcp_ui/tool_event',
            'params': <String, Object?>{},
          }),
        ),
        (
          'pending_replay',
          _frame(_update(_chunk('agent_message_chunk', 'x')), type: 'pending'),
        ),
      ]) {
        final absorber = _absorber();
        final items = <Object>[];
        final after = _frame(_update(_chunk('agent_message_chunk', 'after')));
        absorber.addWireText('${_hello()}$frame$after', items);
        expect(absorber.stopReason, reason);
        expect(absorber.takeCarry(), '$frame$after');
        expect(absorber.absorbedCount, 0);
      }
    });

    test('applies an owned child session and leaves other sessions alone', () {
      final absorber = _absorber(children: {'child': _session});
      final items = <Object>[];
      absorber.addWireText(
        _hello() +
            _frame(_update(_chunk('agent_message_chunk', 'root'))) +
            _frame(
              _update(_chunk('agent_message_chunk', 'kid'), session: 'child'),
            ) +
            _frame(
              _update(_chunk('agent_message_chunk', 'x'), session: 'other'),
            ),
        items,
      );
      final expected = AcpTimelineBuilder(recordTimestamps: false)
        ..apply(
          AcpSessionUpdate.fromJson(_chunk('agent_message_chunk', 'root')),
          createSnapshot: false,
        )
        ..apply(
          AcpSessionUpdate.fromJson(_chunk('agent_message_chunk', 'kid')),
          createSnapshot: false,
          childSessionId: 'child',
        );
      expect(
        describeAcpTimeline(absorber.timeline.snapshot()),
        describeAcpTimeline(expected.snapshot()),
      );
      expect(_passed(items).last['sequence'], 3);
    });

    test('asks about each new child session and applies what it brings', () {
      final history = _familyHistory();
      final text =
          _hello() +
          [
            for (final (session, update) in history)
              _frame(_update(update, session: session)),
          ].join();
      for (final size in [1, 9, 200, text.length]) {
        final absorber = _absorber();
        final items = <Object>[];
        final queries = _feed(absorber, text, items, size: size);
        expect(
          [for (final query in queries) (query.parent, query.child)],
          [(_session, 'kid'), ('kid', 'grandkid')],
          reason: 'size $size',
        );
        expect(
          describeAcpTimeline(absorber.timeline.snapshot()),
          _familyReference(history),
          reason: 'size $size',
        );
        expect(absorber.stopReason, isNull);
        expect(absorber.takeCarry(), isEmpty);
        // The kid's plan is the only update here the worker applies; the
        // controller keeps none of a child's state.
        expect(_absorbed(items), [for (var s = 1; s <= history.length; s++) s]);
        expect(_passed(items), hasLength(1));
        _sequence = 0;
      }
    });

    test('reads nothing past a child query until it is answered', () {
      final absorber = _absorber();
      final items = <Object>[];
      final before = _frame(_update(_chunk('agent_message_chunk', 'before')));
      final asks = _frame(_update(_subagent('kid')));
      final after = _frame(
        _update(_chunk('agent_message_chunk', 'kid'), session: 'kid'),
      );
      absorber.addWireText('${_hello()}$before$asks${after}partial', items);
      final query = absorber.childQuery!;
      expect(items.last, same(query));
      expect(items[items.length - 2], (first: 1, last: 1));
      expect(absorber.absorbedCount, 1);
      // More input only waits, however much of it there is.
      final more = _frame(
        _update(_chunk('agent_message_chunk', ' more'), session: 'kid'),
      );
      items.clear();
      absorber.addWireText(' frame\n$more', items);
      expect(items, isEmpty);
      expect(absorber.stopReason, isNull);
      absorber
        ..resolveChild(query.id + 1, items, adopt: true)
        ..resolveChild(query.id, items, adopt: true);
      expect(absorber.childQuery, isNull);
      expect(_absorbed(items), [2, 3, 4]);
      expect(utf8.decode(items.whereType<Uint8List>().single), 'partial frame');
      expect(absorber.absorbedCount, 4);
      // A finish while it waits hands the asking update back unread.
      final again = _absorber();
      items.clear();
      again.addWireText('${_hello()}$asks$after', items);
      expect(again.childQuery, isNotNull);
      expect(again.takeCarry(), '$asks$after');
    });

    test('leaves a child the controller refuses to its own handling', () {
      final history = _familyHistory();
      final absorber = _absorber();
      final items = <Object>[];
      final text =
          _hello() +
          [
            for (final (session, update) in history)
              _frame(_update(update, session: session)),
          ].join();
      final queries = _feed(absorber, text, items, adopt: (_) => false);
      // Asked at each announcement: the controller may answer differently.
      expect(queries.map((query) => query.child), ['kid', 'kid']);
      expect(
        describeAcpTimeline(absorber.timeline.snapshot()),
        _familyReference(history, owns: {_session}),
      );
      // The refused announcements are committed and dropped, as the
      // controller does. The refused child's own updates pass through.
      expect(_absorbed(items), [1, 2, 8, 9]);
      expect(_passed(items).skip(1).map((frame) => frame['sequence']), [
        3,
        4,
        5,
        6,
        7,
      ]);
    });

    test('drops announcements the controller would drop without asking', () {
      final absorber = _absorber(children: {'kid': _session, 'pet': 'kid'});
      final items = <Object>[];
      // Itself, its announcer, nothing, and another parent's child.
      absorber.addWireText(
        _hello() +
            _frame(_update(_subagent(_session))) +
            _frame(_update(_subagent('kid'), session: 'kid')) +
            _frame(_update({'sessionUpdate': 'subagent_update'})) +
            _frame(_update(_subagent('pet'))) +
            _frame(_update(_subagent('pet'), session: 'kid')),
        items,
      );
      expect(absorber.childQuery, isNull);
      expect(_absorbed(items), [1, 2, 3, 4, 5]);
      expect(absorber.absorbedCount, 1);
      expect(
        describeAcpTimeline(absorber.timeline.snapshot()),
        _familyReference([('kid', _subagent('pet'))], owns: {'kid', 'pet'}),
      );
    });

    test('leaves a subagent that a rewind removed to the controller', () {
      final removed = {
        ..._subagent('kid'),
        '_meta': {
          'monkeyssh': {'removed': true},
        },
      };
      for (final children in [
        const <String, String>{},
        const {'kid': _session},
      ]) {
        _sequence = 0;
        final absorber = _absorber(children: children);
        final items = <Object>[];
        absorber.addWireText(_hello() + _frame(_update(removed)), items);
        expect(absorber.childQuery, isNull);
        expect(absorber.timeline.isEmpty, isTrue);
        expect(_passed(items).last['sequence'], 1);
      }
    });

    test('applies a historical announcement as the transport delivers it', () {
      final announcement = {
        ..._subagent('kid'),
        'cwd': '/somewhere',
        'additionalDirectories': ['/else'],
      };
      final withoutState = Map.of(announcement)..remove('state');
      final bare = Map.of(withoutState)
        ..remove('cwd')
        ..remove('additionalDirectories');
      for (final (label, hello, historical, expected) in [
        // The bridge marks announcements made while the parent loads.
        ('marked', _hello(), true, bare),
        // Output up to the handshake's high water is the bridge's replay.
        ('replayed', _hello(nextSequence: 1), false, withoutState),
        ('live', _hello(), false, announcement),
      ]) {
        _sequence = 0;
        final absorber = _absorber(children: {'kid': _session})
          ..addWireText(
            hello + _frame(_update(announcement), historicalChild: historical),
            [],
          );
        expect(
          describeAcpTimeline(absorber.timeline.snapshot()),
          _familyReference([(_session, expected)]),
          reason: label,
        );
      }
    });

    test('asks again when the channel is replaced under an open query', () {
      final absorber = _absorber();
      final items = <Object>[];
      final first = _frame(_update(_chunk('agent_message_chunk', 'one')));
      final asks = _frame(_update(_subagent('kid')));
      final kid = _frame(
        _update(_chunk('agent_message_chunk', 'kid'), session: 'kid'),
      );
      absorber.addWireText('${_hello()}$first$asks$kid', items);
      final stale = absorber.childQuery!;
      absorber.reset();
      expect(absorber.childQuery, isNull);
      items.clear();
      // The answer to the lost channel's query changes nothing.
      absorber.resolveChild(stale.id, items, adopt: true);
      expect(items, isEmpty);
      final queries = _feed(absorber, '${_hello()}$first$asks$kid', items);
      expect(queries.single.id, isNot(stale.id));
      expect(_absorbed(items), [1, 2, 3]);
      expect(absorber.absorbedCount, 3);
      // A later resend of the announcement is committed, not applied again.
      absorber.reset();
      items.clear();
      absorber.addWireText('${_hello()}$asks$kid', items);
      expect(absorber.childQuery, isNull);
      expect(_absorbed(items), [2, 3]);
      expect(absorber.absorbedCount, 3);
    });

    test('names what a transport skips when the bridge resends it', () {
      final parents = {'kid': _session};
      bool applied(Map<String, Object?> update, {String session = _session}) =>
          AcpHistoryAbsorber.appliedUpdate(
            _update(update, session: session),
            sessionId: _session,
            childParents: parents,
          ) !=
          null;
      expect(applied(_chunk('agent_message_chunk', 'x')), isTrue);
      expect(
        applied(_chunk('agent_message_chunk', 'x'), session: 'kid'),
        isTrue,
      );
      expect(applied(_subagent('kid')), isTrue);
      // The controller still has to judge these itself.
      expect(applied(_subagent('kid'), session: 'kid'), isFalse);
      expect(applied(_subagent('stranger')), isFalse);
      expect(
        applied(_chunk('agent_message_chunk', 'x'), session: 'x'),
        isFalse,
      );
    });

    test('applies an update whose id is null, a notification all the same', () {
      final absorber = _absorber();
      final items = <Object>[];
      absorber.addWireText(
        _hello() +
            _frame({
              ..._update(_chunk('user_message_chunk', 'Prompt')),
              'id': null,
            }) +
            _frame(_update(_chunk('agent_message_chunk', 'Answer'))),
        items,
      );
      expect(_absorbed(items), [1, 2]);
      expect(
        describeAcpTimeline(absorber.timeline.snapshot()),
        _reference([
          _chunk('user_message_chunk', 'Prompt'),
          _chunk('agent_message_chunk', 'Answer'),
        ]),
      );
    });

    test('commits a resent update again without applying it twice', () {
      final absorber = _absorber();
      final items = <Object>[];
      final first = _frame(_update(_chunk('agent_message_chunk', 'one')));
      final second = _frame(_update(_chunk('agent_message_chunk', 'two')));
      absorber
        ..addWireText('${_hello()}$first$second', items)
        ..reset();
      items.clear();
      // The transport had committed only the first before the channel broke.
      absorber.addWireText(second, items);
      expect(
        items.single,
        isA<Uint8List>(),
        reason: 'no handshake on the new channel yet',
      );
      items.clear();
      absorber
        ..reset()
        ..addWireText('${_hello()}$second', items);
      expect(items.last, (first: 2, last: 2));
      expect(absorber.absorbedCount, 2);
      expect(
        describeAcpTimeline(absorber.timeline.snapshot()),
        _reference([
          _chunk('agent_message_chunk', 'one'),
          _chunk('agent_message_chunk', 'two'),
        ]),
      );
    });

    test('leaves frames the transport must judge to the transport', () {
      final absorber = _absorber();
      final items = <Object>[];
      final chunk = _update(_chunk('agent_message_chunk', 'x'));
      final frames = [
        'not json\n',
        '   \n',
        '[1]\n',
        '${jsonEncode({'version': 2, 'type': 'output', 'bridgeId': _bridge, 'sequence': 1, 'data': chunk})}\n',
        '${jsonEncode({'version': 1, 'type': 'output', 'bridgeId': 'other', 'sequence': 1, 'data': chunk})}\n',
        '${jsonEncode({'version': 1, 'type': 'output', 'bridgeId': _bridge, 'sequence': -1, 'data': chunk})}\n',
        '${jsonEncode({
          'version': 1,
          'type': 'output',
          'bridgeId': _bridge,
          'sequence': 1,
          'data': {...chunk, 'id': 3},
        })}\n',
        '${jsonEncode({
          'version': 1,
          'type': 'output',
          'bridgeId': _bridge,
          'sequence': 1,
          'data': {...chunk, 'jsonrpc': '1.0'},
        })}\n',
      ];
      absorber.addWireText(_hello() + frames.join(), items);
      expect(items.whereType<Uint8List>(), hasLength(frames.length + 1));
      expect(absorber.absorbedCount, 0);
      expect(absorber.stopReason, isNull);
    });

    test('absorbs nothing before the channel handshake', () {
      final absorber = _absorber();
      final items = <Object>[];
      absorber.addWireText(
        _frame(_update(_chunk('agent_message_chunk', 'x'))),
        items,
      );
      expect(absorber.absorbedCount, 0);
      expect(items.single, isA<Uint8List>());
    });
  });

  group('AcpHistoryLoadWorker', () {
    test(
      'hands back the built timeline and everything it left unread',
      () async {
        final history = _history(40);
        final lines = [
          _hello(),
          ...history.map(_update).map(_frame),
          _frame({'jsonrpc': '2.0', 'id': 7, 'result': <String, Object?>{}}),
          _frame(_update(_chunk('agent_message_chunk', 'live'))),
        ];
        final batches = <AcpHistoryLoadBatch>[];
        final stopped = Completer<void>();
        final worker = AcpHistoryLoadWorker.start(
          bridgeId: _bridge,
          sessionId: _session,
          loadRequestId: 7,
          onBatch: (batch) {
            batches.add(batch);
            if (batch.stopReason != null && !stopped.isCompleted) {
              stopped.complete();
            }
          },
          onLost: () => fail('worker lost'),
        );
        // Half as raw control lines, cut mid-frame, and half as wire bytes.
        final text = lines.join();
        final cut = text.length ~/ 2;
        worker
          ..addControlLine(
            utf8.encode(
              jsonEncode({
                'type': 'acp_stream_data',
                'data': text.substring(0, cut),
                'stream': 's1',
                'bytes': cut,
              }),
            ),
            3,
          )
          ..addWireBytes(utf8.encode(text.substring(cut)), 3);
        await stopped.future;
        final extra = utf8.encode('later\n');
        worker.addWireBytes(extra, 3);
        final result = (await worker.finish())!;
        expect(result.stopReason, 'loaded');
        expect(
          describeAcpTimeline(result.timeline.snapshot()),
          _reference(history),
        );
        expect(utf8.decode(result.carry), lines.last);
        expect(result.carryGeneration, 3);
        expect(result.unread.single.bytes, extra);
        expect(result.unread.single.controlLine, isFalse);
        expect(batches, hasLength(2));
        expect(batches.every((batch) => batch.consumed), isTrue);
        // The builder works on this isolate after the handover.
        final now = DateTime.utc(2026, 12);
        result.timeline
          ..rebindClock(() => now)
          ..apply(
            AcpSessionUpdate.fromJson(_chunk('agent_message_chunk', '!')),
          );
        expect(
          result.timeline.snapshot().entries.length,
          _reference(history).length - 1,
        );
      },
    );

    test('waits for the answer about a child, holding later input', () async {
      final asks = _frame(_update(_subagent('kid')));
      final kid = _frame(
        _update(_chunk('agent_message_chunk', 'Kid. '), session: 'kid'),
      );
      final more = _frame(
        _update(_chunk('agent_message_chunk', 'More.'), session: 'kid'),
      );
      final batches = <AcpHistoryLoadBatch>[];
      final settled = Completer<void>();
      late final AcpHistoryLoadWorker worker;
      worker = AcpHistoryLoadWorker.start(
        bridgeId: _bridge,
        sessionId: _session,
        loadRequestId: 7,
        onBatch: (batch) {
          batches.add(batch);
          if (batch.items.lastOrNull case final AcpChildSessionQuery query) {
            expect((query.parent, query.child), (_session, 'kid'));
            // Input that arrives before the answer is read after it.
            worker
              ..addWireBytes(utf8.encode(more), 1)
              ..answerChild(query.id + 5, adopt: false)
              ..answerChild(query.id, adopt: true);
          }
          if (batches.length == 3) settled.complete();
        },
        onLost: () => fail('worker lost'),
      )..addWireBytes(utf8.encode('${_hello()}$asks$kid'), 1);
      await settled.future;
      expect(batches.map((batch) => batch.consumed), [true, false, true]);
      expect(_absorbed(batches[1].items), [1, 2]);
      expect(_absorbed(batches[2].items), [3]);
      final result = (await worker.finish())!;
      expect(result.unread, isEmpty);
      expect(
        describeAcpTimeline(result.timeline.snapshot()),
        _familyReference([
          (_session, _subagent('kid')),
          ('kid', _chunk('agent_message_chunk', 'Kid. ')),
          ('kid', _chunk('agent_message_chunk', 'More.')),
        ]),
      );
    });

    test(
      'asks again after the channel is replaced, and frees what waited',
      () async {
        final asks = _frame(_update(_subagent('kid')));
        final kid = _frame(
          _update(_chunk('agent_message_chunk', 'Kid.'), session: 'kid'),
        );
        final batches = <AcpHistoryLoadBatch>[];
        final settled = Completer<void>();
        var asked = 0;
        late final AcpHistoryLoadWorker worker;
        worker = AcpHistoryLoadWorker.start(
          bridgeId: _bridge,
          sessionId: _session,
          loadRequestId: 7,
          onBatch: (batch) {
            batches.add(batch);
            if (batch.items.lastOrNull case final AcpChildSessionQuery query) {
              asked += 1;
              if (asked == 1) {
                // The channel drops with the query open and input behind it.
                worker
                  ..addWireBytes(utf8.encode(kid), 1)
                  ..reset()
                  ..addWireBytes(utf8.encode('${_hello()}$asks$kid'), 2);
              } else {
                worker.answerChild(query.id, adopt: true);
              }
            }
            if (batches.length == 4) settled.complete();
          },
          onLost: () => fail('worker lost'),
        )..addWireBytes(utf8.encode('${_hello()}$asks'), 1);
        await settled.future;
        expect(asked, 2);
        expect(
          [for (final batch in batches) (batch.generation, batch.consumed)],
          [(1, true), (1, true), (2, true), (2, false)],
        );
        expect(batches[1].items, isEmpty);
        expect(_absorbed(batches[3].items), [1, 2]);
        final result = (await worker.finish())!;
        expect(result.absorbedCount, 2);
        expect(result.unread, isEmpty);
      },
    );

    test('hands back the update that asked when it ends unanswered', () async {
      final asks = _frame(_update(_subagent('kid')));
      final kid = utf8.encode(
        _frame(_update(_chunk('agent_message_chunk', 'Kid.'), session: 'kid')),
      );
      final asked = Completer<void>();
      final worker = AcpHistoryLoadWorker.start(
        bridgeId: _bridge,
        sessionId: _session,
        loadRequestId: 7,
        connected: true,
        onBatch: (batch) {
          if (batch.items.lastOrNull is AcpChildSessionQuery) asked.complete();
        },
        onLost: () => fail('worker lost'),
      )..addWireBytes(utf8.encode('${asks}half'), 4);
      await asked.future;
      worker.addWireBytes(kid, 4);
      final result = (await worker.finish())!;
      expect(result.stopReason, isNull);
      expect(utf8.decode(result.carry), '${asks}half');
      expect(result.carryGeneration, 4);
      expect(result.unread.single.bytes, kid);
      expect(result.timeline.isEmpty, isTrue);
    });

    test('reads wire bytes cut inside a character', () async {
      final history = _history(3);
      final bytes = utf8.encode(
        _hello() + history.map(_update).map(_frame).join(),
      );
      final batches = <AcpHistoryLoadBatch>[];
      final worker = AcpHistoryLoadWorker.start(
        bridgeId: _bridge,
        sessionId: _session,
        loadRequestId: 7,
        onBatch: batches.add,
        onLost: () => fail('worker lost'),
      );
      // Every cut inside the four bytes of 🐒 and the two of é happens.
      for (var at = 0; at < bytes.length; at += 5) {
        worker.addWireBytes(
          Uint8List.sublistView(bytes, at, (at + 5).clamp(0, bytes.length)),
          1,
        );
      }
      // The handover keeps the start of a character still waiting for
      // its end.
      final cut = utf8.encode('🐒').sublist(0, 2);
      worker.addWireBytes(Uint8List.fromList(cut), 1);
      final result = (await worker.finish())!;
      expect(result.stopReason, isNull);
      expect(batches.every((batch) => batch.consumed), isTrue);
      expect(
        describeAcpTimeline(result.timeline.snapshot()),
        _reference(history),
      );
      expect(result.carry, cut);
      expect(result.unread, isEmpty);
    });

    test('returns an input it cannot decode instead of dropping it', () async {
      final stopped = Completer<AcpHistoryLoadBatch>();
      final worker = AcpHistoryLoadWorker.start(
        bridgeId: _bridge,
        sessionId: _session,
        loadRequestId: 7,
        onBatch: stopped.complete,
        onLost: () => fail('worker lost'),
      );
      final line = utf8.encode('{"type":"window_list"}');
      worker.addControlLine(line, 1);
      final batch = await stopped.future;
      expect(batch.consumed, isFalse);
      expect(batch.stopReason, 'undecodable_input');
      final result = (await worker.finish())!;
      expect(result.unread.single.bytes, line);
      expect(result.unread.single.controlLine, isTrue);
    });

    test(
      'preserves ask and readOnly overrides from _meta.monkeyssh.permissionPolicy on '
      'subagent_update during history replay and tightens ask to readOnly',
      () {
        final absorber = _absorber();
        final items = <Object>[];
        final queries = _feed(
          absorber,
          _hello() +
              [
                _update({
                  'sessionUpdate': 'subagent_update',
                  'sessionId': 'handoff-ask-child',
                  'title': 'Codex · Careful',
                  '_meta': {
                    'monkeyssh': {'permissionPolicy': 'ask'},
                  },
                }),
                _update({
                  'sessionUpdate': 'subagent_update',
                  'sessionId': 'handoff-ask-child',
                  'title': 'Codex · Careful',
                  '_meta': {
                    'monkeyssh': {'permissionPolicy': 'readOnly'},
                  },
                }),
                _update({
                  'sessionUpdate': 'subagent_update',
                  'sessionId': 'handoff-ro-child',
                  'title': 'Claude · Review',
                  '_meta': {
                    'monkeyssh': {'permissionPolicy': 'readOnly'},
                  },
                }),
                _update({
                  'sessionUpdate': 'subagent_update',
                  'sessionId': 'normal-child',
                  'title': 'Helper',
                }),
              ].map(_frame).join(),
          items,
          adopt: (_) => true,
        );

        expect(queries, hasLength(4));
        expect(queries[0].child, 'handoff-ask-child');
        expect(queries[0].requireApproval, isTrue);
        expect(queries[0].permissionPolicy, 'ask');
        expect(queries[1].child, 'handoff-ask-child');
        expect(queries[1].requireApproval, isTrue);
        expect(queries[1].permissionPolicy, 'readOnly');
        expect(queries[2].child, 'handoff-ro-child');
        expect(queries[2].requireApproval, isTrue);
        expect(queries[2].permissionPolicy, 'readOnly');
        expect(queries[3].child, 'normal-child');
        expect(queries[3].requireApproval, isFalse);
        expect(queries[3].permissionPolicy, isNull);
      },
    );
  });
}
