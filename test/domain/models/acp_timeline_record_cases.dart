// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';

AcpSessionUpdate _update(String kind, AcpJsonMap fields) =>
    AcpSessionUpdate.fromJson({'sessionUpdate': kind, ...fields});

AcpJsonMap _text(String text) => {'type': 'text', 'text': text};

/// Steps of a conversation that between them reach every kind of entry, with
/// the child session each belongs to.
final _steps = <(String?, void Function(AcpTimelineBuilder, String?))>[
  for (final (child, update) in <(String?, AcpSessionUpdate)>[
    (null, _update('user_message_chunk', {'content': _text('Fix it')})),
    (
      null,
      _update('agent_thought_chunk', {
        'content': _text('Hm'),
        '_meta': {'a': 1},
        'later': true,
      }),
    ),
    (
      null,
      _update('agent_message_chunk', {
        'messageId': 'm1',
        'content': {
          'type': 'image',
          'data': 'AAAA',
          'mimeType': 'image/png',
          'annotations': {
            'audience': ['user'],
          },
        },
      }),
    ),
    (
      null,
      _update('agent_message_chunk', {
        'messageId': 'm1',
        'content': {'type': 'hologram', 'depth': 3},
      }),
    ),
    (
      null,
      _update('tool_call', {
        'toolCallId': 't1',
        'title': 'Edit',
        'kind': 'edit',
        'status': 'in_progress',
        'rawInput': {
          'path': 'a.dart',
          'nested': [
            1,
            2.5,
            null,
            {'x': false},
          ],
        },
        'locations': [
          {'path': '/a.dart', 'line': 3, 'column': 9},
        ],
        '_meta': {
          'toolName': 'Edit',
          'terminal_info': {'terminal_id': 'x', 'cwd': '/w'},
        },
      }),
    ),
    (
      null,
      _update('tool_call_update', {
        'toolCallId': 't1',
        'status': 'completed',
        'capabilities': null,
        'content': [
          {'type': 'diff', 'path': '/a.dart', 'oldText': 'a', 'newText': 'b'},
          {
            'type': 'diff',
            'changes': [
              {'operation': 'move', 'path': 'n', 'oldPath': 'o', 'mode': 1},
            ],
            'patch': {'format': 'git_patch', 'text': '@@'},
          },
          {'type': 'terminal', 'terminalId': 'x'},
          {'type': 'session', 'sessionId': 'child'},
          {'type': 'content', 'content': _text('done')},
          {'type': 'chart', 'points': <Object?>[]},
        ],
        'rawOutput': 'ok',
        '_meta': {
          'terminal_output': {'terminal_id': 'x', 'data': 'line\n'},
          'terminal_exit': {'terminal_id': 'x', 'exit_code': 2},
        },
      }),
    ),
    (
      null,
      _update('subagent_update', {
        'sessionId': 'child',
        'title': 'Look around',
        'agent': 'Codex',
        'model': 'big',
      }),
    ),
    ('child', _update('agent_message_chunk', {'content': _text('Found ')})),
    ('child', _update('agent_message_chunk', {'content': _text('it')})),
    (
      'child',
      _update('tool_call', {'toolCallId': 't1', 'title': 'Read', 'kind': 'x'}),
    ),
    (
      null,
      _update('compaction_update', {
        'compactionId': 'c',
        'status': 'completed',
        'summary': [_text('Short')],
      }),
    ),
    (
      null,
      _update('terminal_update', {
        'terminalId': 'v2',
        'command': 'ls',
        'cwd': '/w',
        'size': {'cols': 80, 'rows': 24},
        'output': {'data': base64.encode(utf8.encode('file\n'))},
      }),
    ),
    (
      null,
      _update('terminal_output_chunk', {
        'terminalId': 'v2',
        'data': base64.encode(utf8.encode('more\n')),
      }),
    ),
    // A terminal whose start is not here, cut inside of a character.
    (
      null,
      _update('terminal_output_chunk', {
        'terminalId': 'cut',
        'data': base64.encode([0x9F, 0x98]),
      }),
    ),
    (
      null,
      _update('terminal_output_chunk', {
        'terminalId': 'cut',
        'data': base64.encode([0x80, 0x0A, 0xE2]),
      }),
    ),
    // A character the agent sent in three parts.
    for (final part in [
      [0x20, 0xF0, 0x9F],
      [0x98],
      [0x80, 0x0A],
    ])
      (
        null,
        _update('terminal_output_chunk', {
          'terminalId': 'v2',
          'data': base64.encode(part),
        }),
      ),
    (
      null,
      _update('terminal_update', {
        'terminalId': 'v2',
        'exitStatus': {'exitCode': 0, 'signal': null},
        'capabilities': null,
      }),
    ),
    (null, _update('plan', {'entries': <Object?>[]})),
    (
      null,
      _update('cursor_update', {
        'cursorId': 'cur',
        'anchor': {
          'type': 'user_message',
          'messageId': 'remote-1',
          'position': 'before',
        },
        'capabilities': {'fork': <String, Object?>{}, 'rewind': true},
      }),
    ),
    // It does not say what the cursor grants.
    (null, _update('cursor_update', {'cursorId': 'unsaid'})),
  ])
    (child, (builder, child) => builder.apply(update, childSessionId: child)),
  (
    null,
    (builder, _) => builder.appendQuestionResponse(const [
      (question: 'Which?', answer: 'This', note: null),
      (question: 'Why?', answer: null, note: 'No reason'),
    ], toolCallId: 't1'),
  ),
  (
    null,
    (builder, _) => builder.appendModelChange(
      previousModelLabel: 'Small',
      modelLabel: 'Big',
      previousModelId: 's',
      modelId: 'b',
    ),
  ),
  (
    null,
    (builder, _) {
      final id = builder.appendLocalUserPrompt(const [AcpTextContent('Next')]);
      builder
        ..correlatePromptRemoteMessageId(id, 'remote-1')
        ..closeOpenMessage();
    },
  ),
  (
    null,
    (builder, _) => builder.apply(
      _update('agent_message_chunk', {'content': _text('Bye')}),
    ),
  ),
  (null, (builder, _) => builder.closeOpenMessage()),
  (
    null,
    (builder, _) =>
        builder.apply(_update('session_rewound', {'cursorId': 'cur'})),
  ),
];

/// All that a builder shows and goes on from.
Object? _contents(AcpTimelineBuilder builder) =>
    jsonDecode(jsonEncode(builder.record()!.toJson()));

/// What the chat shows of [tool]. Not all of it can be compared as a whole.
List<Object?> _shown(AcpToolCallEntry tool) => [
  tool.toolCallId,
  tool.order,
  tool.title,
  tool.name,
  tool.toolKind,
  tool.status,
  for (final item in tool.content)
    switch (item) {
      AcpToolTerminal(:final terminalId) => terminalId,
      AcpToolSessionReference(:final sessionId) => sessionId,
      AcpToolContentBlock(:final content) => content.toJson(),
      AcpUnknownToolContent(:final raw) => raw,
      AcpToolDiff() => item,
    },
  tool.hasWholeContent,
  tool.imageResults,
  for (final location in tool.locations) (location.path, location.line),
  tool.rawInput,
  tool.rawOutput,
  tool.canCancel,
  tool.hasCapabilities,
  tool.parentToolCallId,
  tool.isSubagent,
  tool.meta,
  tool.startedAt,
  tool.updatedAt,
  tool.completedAt,
  tool.streamUpdateCount,
  tool.streamedTerminalOutput,
  tool.streamedTerminalId,
  tool.streamedTerminalCwd,
];

AcpTimelineBuilder _reopened(
  AcpTimelineBuilder builder,
  DateTime Function() clock,
) => acpTimelineBuilderFromRecord(
  jsonDecode(jsonEncode(builder.record()!.toJson())) as AcpJsonMap,
  clock: clock,
);

/// Registers tests of saving a timeline and building on it.
void registerDomainModelsAcpTimelineRecordTests() {
  group('acp_timeline_record', () {
    DateTime clock() => DateTime(2026, 12, 24, 9, 30);

    test('a restored timeline goes on as the one it was saved from', () {
      for (var cut = 0; cut <= _steps.length; cut++) {
        final original = AcpTimelineBuilder(clock: clock);
        for (final (child, step) in _steps.take(cut)) {
          step(original, child);
        }
        final restored = _reopened(original, clock);
        expect(_contents(restored), _contents(original), reason: 'cut $cut');
        expect(
          restored.snapshot().entries.length,
          original.snapshot().entries.length,
        );
        for (final (index, (child, step)) in _steps.indexed.skip(cut)) {
          step(original, child);
          step(restored, child);
          expect(
            _contents(restored),
            _contents(original),
            reason: 'cut $cut, step $index',
          );
        }
      }
    });

    test('keeps what the chat shows', () {
      final original = AcpTimelineBuilder(clock: clock);
      for (final (child, step) in _steps.take(_steps.length - 1)) {
        step(original, child);
      }
      final before = original.snapshot();
      final after = _reopened(original, clock).snapshot();
      final tool = after.entries.whereType<AcpToolCallEntry>().first;
      expect(
        _shown(tool),
        _shown(before.entries.whereType<AcpToolCallEntry>().first),
      );
      expect(tool.streamedTerminalOutput, 'line\n');
      expect(tool.streamedTerminalExitCode, 2);
      List<Object?> messages(AcpTimeline timeline) => [
        for (final entry in timeline.entries.whereType<AcpMessageEntry>()) ...[
          entry.role,
          entry.order,
          entry.messageId,
          entry.parentToolCallId,
          entry.startedAt,
          entry.isLocalPrompt,
          for (final block in entry.content) block.toJson(),
        ],
      ];
      expect(messages(after), messages(before));
      expect(tool.hasWholeContent, isTrue);
      final summary = after.entries.whereType<AcpActivityRecord>().singleWhere(
        (entry) => entry.kind == 'compaction',
      );
      expect(summary.body.isWhole, isTrue);
      expect(after.terminals, before.terminals);
      expect(after.terminals['v2']?.output, 'file\nmore\n \u{1F600}\n');
      final cut = after.terminals['cut']!;
      expect(cut.output, '\uFFFD\uFFFD\uFFFD\n');
      expect(cut.strayBytes, [0x9F, 0x98, 0x80]);
      expect(cut.pendingBytes, [0xE2]);
      expect(after.cursors, before.cursors);
      expect(after.userMessageAliases, before.userMessageAliases);
      expect(after.userMessageAliases, isNotEmpty);
      expect(after.childLabels, before.childLabels);
      expect(after.childRuntimes, before.childRuntimes);
    });

    test('new prompts do not reuse a saved prompt id', () {
      final original = AcpTimelineBuilder(clock: clock);
      final first = original.appendLocalUserPrompt(const [AcpTextContent('a')]);
      final second = _reopened(
        original,
        clock,
      ).appendLocalUserPrompt(const [AcpTextContent('b')]);
      expect(second, isNot(first));
    });

    test('says when a restart could not restore the timeline', () {
      final waiting = AcpTimelineBuilder(clock: clock)
        ..appendLocalUserPrompt(const [AcpTextContent('later')], queued: true);
      expect(waiting.record(), isNull);
      final app = AcpTimelineBuilder(clock: clock)
        ..applyMcpUiToolEvent(
          McpUiToolEvent.tryFromJson({
            'eventId': 'e',
            'serverId': 's',
            'toolName': 'show',
            'resourceUri': 'ui://s/view',
            'phase': 'input',
          })!,
        );
      expect(app.snapshot().entries, isNotEmpty);
      expect(app.record(), isNull);
    });

    test('refuses what it did not write', () {
      final json = jsonDecode(
        jsonEncode(
          (AcpTimelineBuilder(clock: clock)
                ..appendLocalUserPrompt(const [AcpTextContent('a')]))
              .record()!
              .toJson(),
        ),
      ) as AcpJsonMap;
      for (final damaged in <AcpJsonMap>[
        const {},
        {...json, 'version': kAcpTimelineRecordVersion + 1},
        {...json, 'nextOrder': 'x'},
        {
          ...json,
          'entries': [
            {'kind': 'message', 'order': 0, 'role': 'nobody'},
          ],
        },
        {
          ...json,
          'entries': [
            {'kind': 'other', 'order': 0},
          ],
        },
      ]) {
        expect(
          () => acpTimelineBuilderFromRecord(damaged),
          throwsFormatException,
        );
      }
    });
  });
}
