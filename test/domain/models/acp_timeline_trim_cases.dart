// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';

/// A chat that goes on at random. Two with the same seed go the same way.
///
/// Its few words, names and small limits make unlikely things common: late
/// updates for what was dropped or removed, names that come up again, echoes
/// that fit several prompts, and rewinds to what is here and what is not.
class RandomAcpChat {
  RandomAcpChat(int seed, this.limits) : _random = Random(seed) {
    builder = AcpTimelineBuilder(limits: limits, clock: _clock);
  }

  final AcpTimelineLimits limits;
  final Random _random;
  late AcpTimelineBuilder builder;

  /// What the last step did.
  String last = '';
  var _seconds = 0;
  final _names = <String, int>{};
  final _prompts = <String, List<AcpContentBlock>>{};
  final _markers = <int>[];
  int? _restOrder;

  DateTime _clock() => DateTime.utc(2026).add(Duration(seconds: _seconds++));

  bool _chance(int percent) => _random.nextInt(100) < percent;

  T _pick<T>(List<T> from) => from[_random.nextInt(from.length)];

  /// A new name, one of the last few, or one from long before.
  String _name(String kind) {
    final back = switch (_random.nextInt(10)) {
      < 4 => 0,
      < 8 => 1 + _random.nextInt(3),
      _ => 1 + _random.nextInt(40),
    };
    final last = (_names[kind] ?? 0) + (back == 0 ? 1 : 0);
    _names[kind] = last;
    return '$kind${max(0, last - back)}';
  }

  String? _child() => _chance(70) ? null : 'child${_random.nextInt(4)}';

  AcpJsonMap _text() => {
    'type': 'text',
    'text': _pick(const ['a', 'b', 'ab', 'a b c ', 'one two three four ']),
  };

  AcpJsonMap _meta() => switch (_random.nextInt(12)) {
    0 => {
      '_meta': {'a': 1},
    },
    1 => {
      '_meta': {
        'claudeCode': {'parentToolUseId': _name('t')},
      },
    },
    _ => const {},
  };

  void _apply(String kind, AcpJsonMap fields, {String? child}) => builder.apply(
    AcpSessionUpdate.fromJson({'sessionUpdate': kind, ...fields}),
    childSessionId: child,
    recordTimestamps: _chance(80),
  );

  AcpJsonMap _output() => {
    'output': {'data': base64.encode(utf8.encode('line $_seconds\n'))},
  };

  /// What [id] says, as the agent repeats it: whole, or its next part.
  void _echo(List<AcpContentBlock> content, String? remoteId) {
    final text = (content.first as AcpTextContent).text;
    if (_chance(30)) {
      _apply('user_message', {
        'messageId': remoteId ?? _name('u'),
        'content': [content.first.toJson()],
      });
      return;
    }
    final half = _chance(40) ? text.length ~/ 2 : text.length;
    for (final part in [text.substring(0, half), text.substring(half)]) {
      if (part.isEmpty || _chance(10)) continue;
      _apply('user_message_chunk', {
        'messageId': ?remoteId,
        'content': {'type': 'text', 'text': part},
      });
      if (_chance(15)) _tool();
    }
  }

  void _tool() {
    final child = _child();
    _apply(_pick(const ['tool_call', 'tool_call_update']), {
      'toolCallId': _name('t'),
      'title': _pick(const ['Read', 'Edit']),
      if (_chance(50))
        'status': _pick(const ['pending', 'in_progress', 'completed']),
      if (_chance(15))
        'content': [
          {'type': 'terminal', 'terminalId': _name('term')},
        ],
      ..._meta(),
    }, child: child);
  }

  void _message() {
    final child = _child();
    final kind = _pick(const ['agent_message', 'agent_thought']);
    if (_chance(12)) {
      _apply(kind, {
        'messageId': _name('m'),
        if (_chance(80)) 'content': [_text()],
      }, child: child);
      return;
    }
    final id = _chance(75) ? _name('m') : null;
    for (var i = _random.nextInt(4); i >= 0; i--) {
      _apply('${kind}_chunk', {
        'messageId': ?id,
        'content': _text(),
        ..._meta(),
      }, child: child);
    }
  }

  void _prompt() {
    final content = [AcpContentBlock.fromJson(_text())];
    final queued = _chance(25);
    final id = _chance(75)
        ? builder.appendLocalUserPrompt(content, queued: queued)
        : builder.appendPeerUserPrompt(content);
    _prompts[id] = content;
    if (_chance(30)) builder.expectSteerEcho(id, content);
    if (_chance(50)) _echo(content, _chance(60) ? _name('u') : null);
  }

  void _oldPrompt() {
    if (_prompts.isEmpty) return;
    final ids = _prompts.keys.toList();
    final id = _chance(70) ? ids.last : _pick(ids);
    final content = _prompts[id]!;
    switch (_random.nextInt(9)) {
      case 0:
        builder.markLocalUserPromptDispatched(id, content);
      case 1:
        builder.markLocalUserPromptSent(id);
      case 2:
        builder.markPeerUserPromptSent(id, content);
      case 3:
        builder.removeLocalUserPrompt(id);
      case 4:
        builder.restoreQueuedUserPrompt(id, queueOrder: [id]);
      case 5:
        builder.correlatePromptRemoteMessageId(id, _name('u'));
      case 6:
        builder.forgetSteerEcho(id);
      default:
        _echo(content, _chance(60) ? _name('u') : null);
    }
  }

  void _activity() {
    switch (_random.nextInt(5)) {
      case 0 || 1:
        _apply('subagent_update', {
          'sessionId': 'child${_random.nextInt(6)}',
          'title': 'Task',
          if (_chance(50))
            'state': {
              'state': _pick(const ['running', 'idle']),
            },
        }, child: _chance(80) ? null : 'child0');
      case 2:
        _apply('plan_update', {
          'plan': {
            'type': 'items',
            'planId': _name('p'),
            'entries': [
              {'content': 'Step', 'priority': 'high', 'status': 'pending'},
            ],
          },
        });
      case 3:
        _apply('plan_removed', {'planId': _name('p')});
      default:
        _apply('compaction_update', {
          'compactionId': _name('c'),
          'status': 'completed',
          'summary': [_text()],
        });
    }
  }

  void _marker() {
    if (_markers.isNotEmpty && _chance(40)) {
      builder.removeModelChange(_pick(_markers));
      return;
    }
    _markers.add(
      builder.appendModelChange(
        previousModelLabel: 'Small',
        modelLabel: 'Big',
        beforeMessageId: _prompts.isNotEmpty && _chance(60)
            ? _prompts.keys.last
            : null,
      ),
    );
  }

  void _mcp() {
    final event = McpUiToolEvent.tryFromJson({
      'eventId': _name('e'),
      'serverId': 'server',
      'serverName': 'Server',
      'toolName': _pick(const ['Read', 'Edit']),
      'phase': _pick(const ['input', 'result', 'error']),
      'resourceUri': 'ui://server/app',
    });
    if (event != null) builder.applyMcpUiToolEvent(event);
  }

  /// Places a cursor, mostly at one of the last entries.
  void _cursor() {
    var (type, id) = _pick([
      ('user_message', _name('u')),
      ('agent_message', _name('m')),
      ('tool_call', _name('t')),
    ]);
    if (_chance(80)) {
      final held = [
        for (final entry in builder.snapshot().entries.reversed.take(8))
          switch (entry) {
            AcpToolCallEntry(parentToolCallId: null, :final toolCallId) => (
              'tool_call',
              toolCallId,
            ),
            AcpMessageEntry(
              parentToolCallId: null,
              :final role,
              :final messageId?,
            )
                when role != AcpMessageRole.thought =>
              ('${role.name}_message', messageId),
            _ => null,
          },
      ].nonNulls.toList();
      if (held.isNotEmpty) (type, id) = _pick(held);
    }
    _apply('cursor_update', {
      'cursorId': _name('cursor'),
      'anchor': {
        'type': type,
        if (type == 'tool_call') 'toolCallId': id else 'messageId': id,
        'position': _pick(const ['before', 'after']),
      },
      'capabilities': {'rewind': <String, Object?>{}},
    });
  }

  /// Rewinds to a cursor the agent announced, also if what it is anchored to
  /// is long gone.
  void _rewind() {
    final known = [
      for (final cursor in builder.snapshot().cursors.values) cursor.cursorId,
    ];
    _apply('session_rewound', {
      'cursorId': known.isEmpty || _chance(10)
          ? 'unknown'
          : _chance(60)
          ? known.last
          : _pick(known),
    });
  }

  /// Rewinds to before what is here, and has the rest some steps later.
  void _rest() {
    final order = _restOrder;
    if (order == null) {
      _restOrder = builder.awaitRewound();
      return;
    }
    _restOrder = null;
    final live = builder;
    final earlier = builder = AcpTimelineBuilder(
      firstOrder: order,
      clock: _clock,
    );
    for (var i = 1 + _random.nextInt(8); i > 0; i--) {
      _pick([_message, _tool, _activity, _cursor])();
    }
    builder = live
      ..takeRewound(
        earlier.snapshot(),
        children: {if (_chance(50)) 'child0', if (_chance(50)) 'child1'},
      );
  }

  void _restore() {
    final record = builder.record();
    if (record == null) return;
    builder = acpTimelineBuilderFromRecord(
      jsonDecode(jsonEncode(record.toJson())) as AcpJsonMap,
      clock: _clock,
      limits: limits,
    );
  }

  void _terminal() => _chance(50)
      ? _apply('terminal_update', {'terminalId': _name('term'), ..._output()})
      : _apply('terminal_output_chunk', {
          'terminalId': _name('term'),
          'data': base64.encode(utf8.encode('more\n')),
        });

  void _answer() => builder.appendQuestionResponse(
    const [(question: 'Which?', answer: 'This', note: null)],
    childSessionId: _child(),
    toolCallId: _chance(50) ? _name('t') : null,
  );

  void _userMessage() {
    final id = _chance(70) ? _name('u') : null;
    _apply('user_message_chunk', {'messageId': ?id, 'content': _text()});
  }

  late final _steps = <(int, String, void Function())>[
    (30, 'message', _message),
    (24, 'tool', _tool),
    (10, 'user message', _userMessage),
    (10, 'prompt', _prompt),
    (10, 'old prompt', _oldPrompt),
    (10, 'activity', _activity),
    (4, 'terminal', _terminal),
    (4, 'answer', _answer),
    (3, 'model change', _marker),
    (2, 'MCP app', _mcp),
    (6, 'cursor', _cursor),
    (3, 'rewind', _rewind),
    (1, 'rest of a rewind', _rest),
    (1, 'restore', _restore),
    (1, 'close', () => builder.closeOpenMessage()),
    (1, 'idle', () => _apply('state_update', const {'state': 'idle'})),
  ];
  late final int _weight = _steps.fold(0, (sum, step) => sum + step.$1);

  void step() {
    var at = _random.nextInt(_weight);
    for (final (weight, name, take) in _steps) {
      if ((at -= weight) >= 0) continue;
      last = name;
      take();
      return;
    }
  }
}

/// What a chat shows of [builder].
String _shown(AcpTimelineBuilder builder) {
  final timeline = builder.snapshot();
  String message(AcpMessageEntry entry) => [
    entry.role.name,
    entry.messageId,
    entry.parentToolCallId,
    entry.queued,
    entry.isWhole,
    entry.startedAt,
    jsonEncode([for (final block in entry.content) block.toJson()]),
  ].join(' ');
  String shown(AcpTimelineEntry entry) => [
    entry.order,
    ...switch (entry) {
      AcpMessageEntry() => [message(entry)],
      AcpToolCallEntry() => [
        entry.toolCallId,
        entry.parentToolCallId,
        entry.title,
        entry.status?.value,
        entry.streamUpdateCount,
        entry.updatedAt,
        entry.completedAt,
        entry.content.length,
        entry.mcpUiAttachments.length,
      ],
      AcpActivityRecord() => [
        entry.kind,
        entry.scope,
        entry.id,
        entry.updateSequence,
        entry.contentRevision,
        entry.fields,
        message(entry.body),
      ],
      AcpQuestionResponseEntry() => ['answer', entry.parentToolCallId],
      AcpModelChangeEntry() => ['model change'],
    },
  ].join(' ');
  return [
    'overflowed ${timeline.overflowed}, rewinds ${timeline.rewinds}',
    ...timeline.entries.map(shown),
    ...timeline.queuedPrompts.map(shown),
  ].join('\n');
}

/// What [builder] saves. In which order the open messages come says nothing.
String _saved(AcpTimelineBuilder builder) {
  final json = builder.record()?.toJson();
  (json?['open'] as List?)?.sort((a, b) => '$a'.compareTo('$b'));
  return jsonEncode(json);
}

/// Registers tests of dropping the oldest entries at the limit.
void registerDomainModelsAcpTimelineTrimTests() {
  group('AcpTimelineBuilder at its limit', () {
    for (final (maxEntries, maxTotalBytes) in const [
      (4, 1 << 24),
      (12, 1 << 24),
      (30, 1 << 24),
      (1000, 4000),
    ]) {
      test('drops entries as if it found every position again after each: '
          '$maxEntries entries, $maxTotalBytes bytes', () {
        final limits = AcpTimelineLimits(
          maxEntries: maxEntries,
          maxTotalBytes: maxTotalBytes,
        );
        for (var seed = 0; seed < 40; seed++) {
          final chat = RandomAcpChat(seed, limits);
          final reference = RandomAcpChat(seed, limits);
          int? oldest() =>
              reference.builder.snapshot().entries.firstOrNull?.order;
          for (var step = 0; step < 300; step++) {
            final before = oldest();
            chat.step();
            reference.step();
            if (oldest() != before) reference.builder.debugRebuildIndexes();
            final reason = 'seed $seed, step $step: ${chat.last}';
            expect(
              _shown(chat.builder),
              _shown(reference.builder),
              reason: reason,
            );
            expect(
              _saved(chat.builder),
              _saved(reference.builder),
              reason: reason,
            );
          }
        }
      });
    }

    test('does not look at the entries it keeps to drop the oldest', () {
      final builder = AcpTimelineBuilder(
        limits: const AcpTimelineLimits(maxEntries: 50),
      );
      for (var i = 0; i < 200; i++) {
        for (final update in [
          {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'm$i',
            'content': {'type': 'text', 'text': 'Reply $i'},
          },
          {'sessionUpdate': 'tool_call', 'toolCallId': 't$i', 'title': 'Read'},
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 't$i',
            'status': 'completed',
          },
        ]) {
          builder.apply(AcpSessionUpdate.fromJson(update));
        }
      }
      expect(builder.snapshot().entries, hasLength(50));
      expect(builder.debugIndexRebuilds, 0);
    });

    test('a dropped prompt hides nothing that another client says', () {
      final builder = AcpTimelineBuilder(
        limits: const AcpTimelineLimits(maxEntries: 2),
      )..appendLocalUserPrompt(const [AcpTextContent('Go')]);
      for (final id in const ['a', 'b']) {
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': id,
          }),
          childSessionId: 'child',
        );
      }
      final timeline = builder.apply(
        AcpSessionUpdate.fromJson(const {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'Stop'},
        }),
      )!;
      expect(timeline.entries.last, isA<AcpMessageEntry>());
    });

    test('joins a reply that a rewind to before what is here cut', () {
      void send(AcpTimelineBuilder builder, String kind, AcpJsonMap fields) =>
          builder.apply(
            AcpSessionUpdate.fromJson({'sessionUpdate': kind, ...fields}),
            childSessionId: kind == 'agent_message_chunk' ? 'child' : null,
          );
      void say(AcpTimelineBuilder builder, String text) =>
          send(builder, 'agent_message_chunk', {
            'content': {'type': 'text', 'text': text},
          });
      final builder = AcpTimelineBuilder(
        limits: const AcpTimelineLimits(maxEntries: 3),
      );
      for (final id in const ['a', 'b', 'c', 'd']) {
        send(builder, 'tool_call', {'toolCallId': id});
      }
      send(builder, 'subagent_update', {'sessionId': 'child'});
      say(builder, 'Look');
      send(builder, 'tool_call', {'toolCallId': 'e'});
      final earlier = AcpTimelineBuilder(firstOrder: builder.awaitRewound());
      say(builder, 'ing');
      send(earlier, 'subagent_update', {'sessionId': 'child'});
      say(earlier, 'Look');
      builder.takeRewound(earlier.snapshot(), children: {'child'});
      expect(
        [
          for (final entry in builder.snapshot().entries)
            if (entry is AcpMessageEntry)
              [
                for (final block in entry.content)
                  (block as AcpTextContent).text,
              ].join(),
        ],
        ['Looking'],
      );
    });

    test('still finds the newer of two tool calls with one ID', () {
      AcpSessionUpdate tool(String id, String kind, [String? status]) =>
          AcpSessionUpdate.fromJson({
            'sessionUpdate': kind,
            'toolCallId': id,
            'status': ?status,
          });
      final saved = AcpTimelineBuilder()
        ..apply(tool('first', 'tool_call'))
        ..apply(tool('second', 'tool_call'));
      final json = saved.record()!.toJson();
      for (final entry in json['entries']! as List) {
        (entry as AcpJsonMap)['id'] = 'same';
      }
      final builder =
          acpTimelineBuilderFromRecord(
              json,
              limits: const AcpTimelineLimits(maxEntries: 2),
            )
            ..apply(tool('third', 'tool_call'))
            ..apply(tool('same', 'tool_call_update', 'completed'));
      expect(
        [
          for (final entry in builder.snapshot().entries)
            (entry as AcpToolCallEntry).toolCallId,
        ],
        ['same', 'third'],
      );
    });
  });
}
