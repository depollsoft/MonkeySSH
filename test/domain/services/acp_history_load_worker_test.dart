import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';

import '../../support/acp_timeline_description.dart';

const _bridge = 'bridge-1';
const _session = 'session-1';

var _sequence = 0;

String _frame(Map<String, Object?> data, {String type = 'output', int? at}) =>
    '${jsonEncode({'version': 1, 'type': type, 'bridgeId': _bridge, if (type == 'output') 'sequence': at ?? ++_sequence, 'data': data})}\n';

String _hello() =>
    '${jsonEncode({'version': 1, 'type': 'hello', 'bridgeId': _bridge})}\n';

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

AcpHistoryAbsorber _absorber({Set<String> children = const {}}) =>
    AcpHistoryAbsorber(
      bridgeId: _bridge,
      sessionId: _session,
      loadRequestId: 7,
      childSessionIds: children,
    );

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
          'child_session',
          _frame(
            _update({'sessionUpdate': 'subagent_update', 'sessionId': 'child'}),
          ),
        ),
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
      final absorber = _absorber(children: {'child'});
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
  });
}
