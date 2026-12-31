// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';

const _path = '/work/lib/file.dart';

void _apply(AcpTimelineBuilder chat, AcpJsonMap update) =>
    chat.apply(AcpSessionUpdate.fromJson(AcpJson.object(update)!));

AcpTimelineBuilder _chat(
  List<(String?, String)> edits, {
  AcpJsonMap? rawInput,
  Object? rawOutput,
}) {
  final chat = AcpTimelineBuilder(clock: () => DateTime(2026));
  _apply(chat, {
    'sessionUpdate': 'tool_call',
    'toolCallId': 'edit',
    'title': 'edit file.dart',
    'kind': 'edit',
    'status': 'completed',
    'rawInput': ?rawInput,
    'rawOutput': ?rawOutput,
    'content': [
      for (final (oldText, newText) in edits)
        {'type': 'diff', 'path': _path, 'oldText': oldText, 'newText': newText},
    ],
  });
  return chat;
}

p.AcpToolCall _card(AcpTimelineBuilder chat) => mapAcpSessionTimeline(
  AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: 'pi',
      bridgeId: 'bridge',
      acpSessionId: 'session',
    ),
    providerLabel: 'Pi',
    cwd: '/work',
    status: AcpConnectionStatus.ready,
    createdAt: DateTime(2026),
    lastActivityAt: DateTime(2026),
    timeline: chat.snapshot(),
  ),
).whereType<p.AcpToolCallEntry>().single.toolCall;

p.AcpDiff _diff(String? oldText, String newText) =>
    _card(_chat([(oldText, newText)])).diffs.single;

Iterable<String> _starting(p.AcpDiff diff, String mark) =>
    diff.unifiedDiff.split('\n').skip(2).where((line) => line.startsWith(mark));

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  final lines = [for (var line = 0; line < 9000; line++) 'line $line of it'];
  final file = lines.join('\n');
  String changed(Map<int, String> changes) =>
      [for (final (index, line) in lines.indexed) changes[index] ?? line]
          .join('\n');

  test('shows a change past the limit with its place', () {
    expect(file.length, greaterThan(kAcpMapperMaxDiffSourceChars));
    final diff = _diff(file, changed({8990: 'other'}));
    expect(diff.unifiedDiff.split('\n'), [
      '--- a/$_path',
      '+++ b/$_path',
      '@@ -8988,7 +8988,7 @@',
      ' line 8987 of it',
      ' line 8988 of it',
      ' line 8989 of it',
      '-line 8990 of it',
      '+other',
      ' line 8991 of it',
      ' line 8992 of it',
      ' line 8993 of it',
    ]);
    expect(diff.fastLineCounts, (added: 1, removed: 1));
  });

  test('shows two changes far from each other', () {
    final diff = _diff(file, changed({3: 'first', 8990: 'second'}));
    expect('@@ -'.allMatches(diff.unifiedDiff), hasLength(2));
    expect(_starting(diff, '+'), ['+first', '+second']);
    expect(diff.unifiedDiff, isNot(contains(kAcpDiffCutNotice)));
    expect(diff.fastLineCounts, (added: 2, removed: 2));
  });

  test('shows where a line longer than the limit differs', () {
    // One of the cuts would be between the two halves of a character.
    for (final start in ['😀' * 100000, 'a${'😀' * 100000}']) {
      final diff = _diff('$start old end', '$start new end');
      expect(
        _starting(diff, '-').single,
        allOf(startsWith('-…😀'), endsWith('😀 old end')),
      );
      expect(
        _starting(diff, '+').single,
        allOf(startsWith('+…😀'), endsWith('😀 new end')),
      );
      expect(diff.unifiedDiff, endsWith(kAcpDiffCutNotice));
      expect(diff.fastLineCounts, (added: 1, removed: 1));
    }
  });

  test('shows a line as far as there is room for it', () {
    const limit = kAcpMapperMaxDiffSourceChars;
    final long = 'b' * 200000;
    for (final (name, old, now, shown) in [
      ('a new file of one line', null, long, ['+${'b' * limit}…']),
      ('an empty file', '', long, ['+${'b' * limit}…']),
      ('a deleted file', long, '', ['-${'b' * limit}…']),
      (
        'a short line first',
        null,
        'a\n$long',
        ['+a', '+${'b' * (limit - 2)}…'],
      ),
      (
        'in the middle of a file',
        'begin\nend',
        'begin\na\n$long\nz\nend',
        ['+a', '+${'b' * (limit - 2)}…'],
      ),
      (
        'nothing of a later change',
        'begin\n$file\nend',
        'begin\n$long\n$file\nother',
        ['+${'b' * limit}…'],
      ),
      ('a line that just fits', null, 'b' * limit, ['+${'b' * limit}']),
      (
        'lines that just fit',
        null,
        '${'b' * (limit - 2)}\na',
        ['+${'b' * (limit - 2)}', '+a'],
      ),
    ]) {
      final diff = _diff(old, now);
      final lines = [..._starting(diff, '-'), ..._starting(diff, '+')];
      expect(lines.length, shown.length, reason: name);
      for (final (index, line) in lines.indexed) {
        expect(line == shown[index], isTrue, reason: '$name, line $index');
      }
      expect(
        diff.unifiedDiff.endsWith(kAcpDiffCutNotice),
        !name.endsWith('fit') && !name.endsWith('fits'),
        reason: name,
      );
    }
  });

  test('a long line beside a change leaves room for it', () {
    final long = 'a' * 300000;
    final diff = _diff('$long\nold', '$long\nnew');
    expect(diff.unifiedDiff.split('\n').sublist(2), [
      '@@ -1,2 +1,2 @@',
      ' ${'a' * (kAcpMapperMaxDiffSourceChars ~/ 8)}…',
      '-old',
      '+new',
    ]);
  });

  test('shows a change after one in a line that is too long', () {
    String text(String word, String last) => [
      '${'a' * 90000} $word ${'b' * 90000}',
      ...lines.take(20),
      last,
    ].join('\n');
    final diff = _diff(text('old', 'was'), text('new', 'is'));
    expect(_starting(diff, '+'), ['+…${'a' * 199} new ${'b' * 199}…', '+is']);
    expect(diff.unifiedDiff, contains('@@ -19,4 +19,4 @@'));
    expect(diff.unifiedDiff, endsWith(kAcpDiffCutNotice));
  });

  test('looks for what changed in a long line in the line it replaced', () {
    final long = 'a' * 150000;
    for (final between in ['', '${lines.take(20).join('\n')}\n']) {
      final diff = _diff(
        'before\n$between$long OLD',
        'after\n$between$long NEW',
      );
      expect(_starting(diff, '-'), ['-before', '-…${'a' * 199} OLD']);
      expect(_starting(diff, '+'), ['+after', '+…${'a' * 199} NEW']);
    }
    final diff = _diff('$long OLD', 'one more\n$long NEW');
    expect(_starting(diff, '-'), ['-…${'a' * 199} OLD']);
    expect(_starting(diff, '+'), ['+one more', '+…${'a' * 199} NEW']);
  });

  test('stops looking through many long lines that are alike', () {
    String text(String end) =>
        [for (var line = 10; line < 52; line++) '${'a' * 11998}$line$end']
            .join('\n');
    debugAcpPairComparisons = 0;
    final diff = _diff(text('x'), text('y'));
    expect(diff.unifiedDiff, endsWith(kAcpDiffCutNotice));
    for (final (mark, end) in [('-', 'x'), ('+', 'y')]) {
      // Each is shown from where it differs from the one in its place.
      final shown = _starting(diff, mark).toList();
      expect(shown, hasLength(42));
      expect(shown.first, '$mark${'a' * 11998}10$end');
      final cut = shown.indexWhere((line) => line.contains('…'));
      expect(shown.skip(cut), [
        for (var line = 10 + cut; line < 52; line++)
          '$mark…${'a' * 198}$line$end',
      ]);
    }
    expect(debugAcpPairComparisons, lessThan(6 * 1000 * 1000));
  });

  test('cuts so much that the view need not cut the rest', () {
    const limit = kAcpMapperMaxDiffSourceChars;
    // Both sides are just as long as they may be, without what is around them.
    final letters = _diff('a' * limit, '${'a' * (limit - 1)}b');
    expect(_starting(letters, '-'), ['-…${'a' * 201}']);
    expect(_starting(letters, '+'), ['+…${'a' * 200}b']);

    final long = 'a' * 16000;
    String text(String word) =>
        [for (var line = 0; line < 30; line++) '$long\n$word $line'].join('\n');
    final beside = _diff(text('old'), text('new'));
    expect(_starting(beside, '-').last, '-old 29');
    expect(_starting(beside, '+'), hasLength(30));
    expect(beside.unifiedDiff, isNot(contains(kAcpDiffCutNotice)));

    for (final diff in [letters, beside, _diff(file, file.toUpperCase())]) {
      expect(diff.unifiedDiff.length, lessThan(kAcpDiffMaxSourceChars));
    }
  });

  test('cuts a change that is too large itself, and says so', () {
    const limit = kAcpMapperMaxDiffSourceChars;
    for (final (name, old, now, added, removed) in [
      ('all of it', file, file.toUpperCase(), 9000, 9000),
      ('a new file', null, file, 9000, 0),
      ('an emptied file', file, '', 0, 9000),
      ('added lines', 'begin\nend', 'begin\n$file\nend', 9000, 0),
      ('removed lines', 'begin\n$file\nend', 'begin\nend', 0, 9000),
      ('one line added', 'end', '${'a' * 200000}\nend', 1, 0),
    ]) {
      final diff = _diff(old, now);
      expect(diff.unifiedDiff, endsWith(kAcpDiffCutNotice), reason: name);
      expect(diff.unifiedDiff.length, lessThan(2 * limit), reason: name);
      expect(diff.fastLineCounts, (
        added: added,
        removed: removed,
      ), reason: name);
      for (final (mark, count) in [('+', added), ('-', removed)]) {
        final shown = _starting(diff, mark);
        expect(shown.isEmpty, count == 0, reason: name);
        expect(shown.length, lessThanOrEqualTo(count), reason: name);
        expect(shown.join().length, lessThan(1.1 * limit), reason: name);
      }
    }
  });

  test('says that a change is too large to compare or to keep', () {
    const notice =
        '--- a/$_path\n+++ b/$_path\n'
        '$kAcpDiffLeftOutNotice';
    final short = _diff('\n' * 300000, '${'\n' * 300000}a');
    expect(short.unifiedDiff, notice);
    expect(short.fastLineCounts, (added: 1, removed: 1));

    final huge = file * 9;
    final chat = _chat([(huge, '$huge!'), ('a\nb', 'a\nc'), (huge, '!$huge')]);
    final entry = chat.snapshot().entries.whereType<AcpToolCallEntry>().single;
    expect(entry.content.cast<AcpToolDiff>().map((diff) => diff.isLeftOut), [
      true,
      false,
      true,
    ]);
    final record = jsonDecode(jsonEncode(chat.record()!.toJson()));
    for (final view in [
      chat,
      acpTimelineBuilderFromRecord(AcpJson.object(record)!),
    ]) {
      final diffs = _card(view).diffs;
      expect(diffs.map((diff) => diff.path), everyElement(_path));
      expect(diffs.map((diff) => diff.unifiedDiff == notice), [
        false,
        true,
        true,
      ]);
      expect(diffs.first.unifiedDiff, contains('+c'));
    }
  });

  test('an omission retains paths without descriptor or patch metadata', () {
    final payload = 'sensitive-data' * 160000;
    for (final patch in ['small', file * 9]) {
      final chat = AcpTimelineBuilder();
      _apply(chat, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'edit',
        'title': 'edit',
        'kind': 'edit',
        'status': 'completed',
        'content': [
          {
            'type': 'diff',
            'changes': [
              {
                'operation': 'move',
                'path': _path,
                'oldPath': '/work/before',
                '_meta': {'data': payload},
                'extra': payload,
              },
            ],
            'patch': {'format': 'git_patch', 'text': patch},
          },
        ],
      });
      final record = jsonEncode(chat.record()!.toJson());
      expect(record.length, lessThan(1024 * 1024));
      expect(record.contains('sensitive-data'), isFalse);
      final diff = _card(chat).diffs.single;
      expect(diff.changes.single.oldPath, '/work/before');
      expect(diff.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
    }
  });

  test('a dropped output block keeps its warning after saving the chat', () {
    final chat = AcpTimelineBuilder();
    const patch = '--- a/$_path\n+++ b/$_path\n@@ -1 +1 @@\n-before\n+after';
    _apply(chat, {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'edit',
      'title': 'edit',
      'kind': 'edit',
      'status': 'completed',
      'content': [
        {'type': 'diff', 'path': _path, 'newText': file * 9},
        for (final text in ['$patch${file * 9}', patch])
          {
            'type': 'content',
            'content': {'type': 'text', 'text': text},
          },
      ],
    });
    final record = jsonDecode(jsonEncode(chat.record()!.toJson()));
    for (final view in [
      chat,
      acpTimelineBuilderFromRecord(AcpJson.object(record)!),
    ]) {
      final diffs = _card(view).diffs;
      expect(diffs.first.unifiedDiff, contains('+after'));
      expect(diffs.last.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
    }
  });

  test('a skipped second section cannot prove a complete patch', () {
    final huge = file * 9;
    const header = '--- a/$_path\n+++ b/$_path';
    const patch = '$header\n@@ -1 +1 @@\n-before\n+after';
    for (final source in [
      '$patch\n$header\n-old\n+new',
      '$patch\n$header',
      '$patch\ndiff --git a/$_path b/$_path',
      '$patch\n$patch',
    ]) {
      for (final viaInput in [true, false]) {
        final diffs = _card(
          _chat(
            [(huge, '$huge!')],
            rawInput: viaInput ? {'patch': source} : null,
            rawOutput: viaInput ? null : source,
          ),
        ).diffs;
        expect(diffs.first.unifiedDiff, contains('+after'));
        expect(
          diffs.last.unifiedDiff.endsWith(kAcpDiffLeftOutNotice),
          source != '$patch\n$patch',
          reason: source,
        );
      }
    }
  });

  test('names every file of a patch that is too large to keep', () {
    List<p.AcpDiff> shown(List<AcpJsonMap> changes) {
      final chat = AcpTimelineBuilder(clock: () => DateTime(2026));
      _apply(chat, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'edit',
        'title': 'edit',
        'kind': 'edit',
        'status': 'completed',
        'content': [
          {
            'type': 'diff',
            'changes': changes,
            'patch': {'format': 'git_patch', 'text': file * 9},
          },
        ],
      });
      final record = jsonDecode(jsonEncode(chat.record()!.toJson()));
      final diffs = _card(chat).diffs;
      expect(
        _card(acpTimelineBuilderFromRecord(AcpJson.object(record)!)).diffs,
        diffs,
      );
      return diffs;
    }

    final three = shown([
      {'operation': 'modify', 'path': '/work/a.dart'},
      {'operation': 'delete', 'path': '/work/b.dart'},
      {'operation': 'move', 'path': '/work/c.dart', 'oldPath': '/work/d.dart'},
    ]);
    expect(three.map((diff) => diff.path), [
      '/work/a.dart',
      '/work/b.dart',
      '/work/c.dart',
    ]);
    expect(three.map((diff) => diff.changes.single.operation), [
      'modify',
      'delete',
      'move',
    ]);
    expect(three.last.changes.single.oldPath, '/work/d.dart');
    for (final diff in three) {
      expect(diff.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
    }

    final many = shown([
      for (var index = 0; index < 9000; index++)
        {'operation': 'modify', 'path': '/work/${'a' * 90}/$index.dart'},
    ]);
    expect(many.single.path, '9000 files changed');
    expect(many.single.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
  });

  test('says so for every file, also when nothing else fits', () {
    var full = 0;
    for (var spare = 0; spare < 400; spare += 10) {
      final large = 'a' * (512 * 1024 - spare);
      final chat = _chat([(large, '$large!'), (file, 'a'), ('', file)]);
      expect(_card(chat).diffs, hasLength(3), reason: '$spare');
      final entry = chat.snapshot().entries.single as AcpToolCallEntry;
      final isLeftOut = [
        for (final diff in entry.content) (diff as AcpToolDiff).isLeftOut,
      ];
      if (isLeftOut.first) continue;
      expect(isLeftOut, [false, true, true], reason: '$spare');
      if (full++ > 0) continue;
      const most = 1024 * 1024;
      expect(
        approximateTimelineEntryBytes(entry),
        inInclusiveRange(most - 20, most),
      );
    }
    expect(full, inExclusiveRange(10, 40));
  });

  test('warns when even a file name cannot fit on a permission card', () {
    for (final keepOne in [true, false]) {
      final chat = AcpTimelineBuilder(
        limits: const AcpTimelineLimits(maxEntryBytes: 256),
      );
      _apply(chat, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'edit',
        'title': 'edit',
        'kind': 'edit',
        'status': 'pending',
        'content': [
          if (keepOne) {'type': 'diff', 'path': _path, 'newText': 'visible'},
          {'type': 'diff', 'path': 'x' * 300, 'newText': 'hidden'},
        ],
      });
      final record = jsonDecode(jsonEncode(chat.record()!.toJson()));
      for (final view in [
        chat,
        acpTimelineBuilderFromRecord(AcpJson.object(record)!),
      ]) {
        final diffs = _card(view).diffs;
        expect(diffs.map((diff) => diff.path), [
          if (keepOne) _path,
          'Unlisted changes',
        ]);
        expect(diffs.last.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
        expect(
          approximateTimelineEntryBytes(view.snapshot().entries.single),
          lessThanOrEqualTo(256),
        );
      }
    }
  });

  test('names every file only when each change has its notice', () {
    AcpJsonMap patch(int files) => {
      'type': 'diff',
      'changes': [
        for (var index = 0; index < files; index++)
          {'operation': 'modify', 'path': '/work/${'$index'.padLeft(74, 'a')}'},
      ],
      'patch': {'format': 'git_patch', 'text': file * 9},
    };
    var listed = 0;
    // The 80-byte path, operation, two empty metadata maps and overhead
    // now all count toward the descriptor's cost.
    const bytesPerFile = 80 + 6 + 2 + 2 + 32;
    const boundary = 1024 * 1024 ~/ bytesPerFile;
    for (var files = boundary - 20; files < boundary + 20; files++) {
      final chat = AcpTimelineBuilder(clock: () => DateTime(2026));
      _apply(chat, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'edit',
        'title': 'edit',
        'kind': 'edit',
        'status': 'pending',
        'content': [
          patch(files),
          {
            'type': 'diff',
            'path': '/work/other.dart',
            'oldText': file * 9,
            'newText': '$file!',
          },
          patch(2),
        ],
      });
      final diffs = _card(chat).diffs;
      final names = [for (final diff in diffs) diff.path];
      expect(names, contains('/work/other.dart'), reason: '$files');
      if (names.first != '$files files changed') {
        // The two files of the last patch may have to share a notice.
        expect(names.length - files, inInclusiveRange(2, 3), reason: '$files');
        listed++;
      } else {
        expect(names, hasLength(4), reason: '$files');
      }
      final entry = chat.snapshot().entries.single;
      expect(approximateTimelineEntryBytes(entry), lessThan(1024 * 1024 + 1));
    }
    expect(listed, inExclusiveRange(0, 40));
  });

  test('inline UI cannot fund a comparison synthesized from raw input', () {
    final pair = {'oldText': 'a' * 600000, 'newText': 'b' * 600000};
    for (final input in [
      pair,
      {
        'edits': [pair],
      },
      {'oldText': '界' * 200000, 'newText': '字' * 200000},
      {'content': 'x' * 1200000},
    ]) {
      final chat = AcpTimelineBuilder();
      _apply(chat, {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'raw-ui',
        'title': 'edit',
        'kind': 'edit',
        'status': 'completed',
        'rawInput': {'path': _path, ...input},
        'content': [
          {
            'type': 'content',
            'content': {'type': 'text', 'text': 'x' * 1500000},
          },
          {
            'type': 'content',
            'content': {
              'type': 'resource',
              'resource': {
                'uri': 'ui://example/resource',
                'mimeType': 'text/html;profile=mcp-app',
                'text': 'x' * 2000000,
              },
            },
          },
        ],
      });
      final diff = _card(chat).diffs.single;
      expect(diff.path, _path);
      expect(diff.fastLineCounts, isNull);
      expect(diff.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
      expect(diff.oldText, isNull);
      expect(diff.newText, isNull);
    }
  });

  test('inline UI cannot pay for an oversized structured diff', () {
    final chat = AcpTimelineBuilder();
    _apply(chat, {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'large-ui',
      'title': 'edit',
      'kind': 'edit',
      'status': 'completed',
      'content': [
        {
          'type': 'diff',
          'path': _path,
          'oldText': 'a' * 600000,
          'newText': 'b' * 600000,
        },
        {
          'type': 'content',
          'content': {
            'type': 'resource',
            'resource': {
              'uri': 'ui://example/resource',
              'mimeType': 'text/html;profile=mcp-app',
              'text': 'x' * 500000,
            },
          },
        },
      ],
    });
    final entry = chat.snapshot().entries.single as AcpToolCallEntry;
    expect(entry.mcpUiAttachments, hasLength(1));
    expect(
      _card(chat).diffs.single.unifiedDiff,
      endsWith(kAcpDiffLeftOutNotice),
    );
  });

  test('only complete raw-input patches replace an omitted diff', () {
    final huge = file * 9;
    const patch = '--- a/$_path\n+++ b/$_path\n@@ -1 +1 @@\n-before\n+after';
    const codex =
        '*** Begin Patch\n*** Update File: $_path\n@@\n-before\n+after';
    for (final (input, complete) in [
      ({'patch': patch.replaceFirst('+1 @@', '+1,2 @@')}, false),
      ({'input': codex}, false),
      ({'diff': '…\n$patch'}, false),
      ({'patch': patch}, true),
      ({'diff': '$codex\n*** End Patch'}, true),
      ({'path': _path, 'oldText': 'before', 'newText': 'after'}, true),
    ]) {
      final diffs = _card(_chat([(huge, '$huge!')], rawInput: input)).diffs;
      expect(diffs.first.unifiedDiff, contains('+after'));
      expect(
        diffs.last.unifiedDiff.endsWith(kAcpDiffLeftOutNotice),
        !complete,
        reason: '$input',
      );
    }
  });

  test('a retained image and patch respect the output truncation flag', () {
    final huge = file * 9;
    const patch = '--- a/$_path\n+++ b/$_path\n@@ -1 +1 @@\n-before\n+after';
    for (final truncated in [false, true]) {
      final output = {
        if (truncated) '_truncated': true,
        'content': [
          {
            'type': 'image',
            'mimeType': 'image/png',
            'data': 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
          },
          {'type': 'text', 'text': patch},
        ],
      };
      final card = _card(_chat([(huge, '$huge!')], rawOutput: output));
      expect(card.diffs.first.unifiedDiff, contains('+after'));
      expect(
        card.diffs.last.unifiedDiff.endsWith(kAcpDiffLeftOutNotice),
        truncated,
      );
    }
  });

  test('only a complete text patch for the omitted file replaces its notice', () {
    final huge = file * 9;
    const patch = '--- a/$_path\n+++ b/$_path\n@@ -1 +1 @@\n-before\n+after';
    for (final (name, output, notice) in [
      ('complete', patch, false),
      ('SQL deletion', patch.replaceFirst('-before', '--- comment'), false),
      (
        'added pluses',
        patch
            .replaceFirst('+after', '+++ comment\n+after')
            .replaceFirst('+1 @@', '+1,2 @@'),
        false,
      ),
      (
        'Codex SQL deletion',
        '*** Begin Patch\n*** Update File: $_path\n@@\n--- comment\n+after\n*** End Patch',
        false,
      ),
      (
        'Codex',
        '*** Begin Patch\n*** Update File: $_path\n@@\n-before\n+after\n*** End Patch',
        false,
      ),
      (
        'partial Codex',
        '*** Begin Patch\n*** Update File: $_path\n@@\n-before\n+after',
        true,
      ),
      for (final prefix in ['Summary\n*** Begin Patch\n', 'Summary\n'])
        (
          'partial Codex with prefix $prefix',
          '$prefix*** Update File: $_path\n@@\n-before\n+after',
          true,
        ),
      (
        'complete Codex after a summary',
        'Summary\n*** Begin Patch\n*** Update File: $_path\n@@\n-before\n+after\n*** End Patch',
        false,
      ),
      ('another file', patch.replaceAll(_path, 'other.dart'), true),
      (
        'clipped by the mapper',
        '$patch${'a' * kAcpMapperMaxToolTextChars}',
        true,
      ),
      ('missing a hunk line', patch.replaceFirst('+1 @@', '+1,2 @@'), true),
      ('clipped by retention', '…\n$patch', true),
      ('clipped tail', '$patch\n…', true),
      ('clipped middle', 'earlier\n…\n$patch', true),
    ]) {
      final diffs = _card(_chat([(huge, '$huge!')], rawOutput: output)).diffs;
      expect(diffs.first.unifiedDiff, contains('+after'), reason: name);
      expect(
        diffs.where((d) => d.unifiedDiff.endsWith(kAcpDiffLeftOutNotice)),
        notice ? hasLength(1) : isEmpty,
        reason: name,
      );
    }
  });

  test('prefers what the agent was asked to do over that notice', () {
    const edits = [
      {'oldText': 'before', 'newText': 'after'},
    ];
    final huge = file * 9;
    for (final (name, input, path, count) in [
      ('the whole edit', {'path': _path, 'edits': edits}, _path, 1),
      ('that of another file', {'path': '/a', 'edits': edits}, '/a', 2),
      (
        'only a part of it',
        {'path': _path, 'edits': edits, 'more': huge * 9},
        _path,
        2,
      ),
    ]) {
      final diffs = _card(_chat([(huge, '$huge!')], rawInput: input)).diffs;
      expect(diffs, hasLength(count), reason: name);
      expect(diffs.first.path, path, reason: name);
      expect(diffs.first.unifiedDiff, contains('+after'), reason: name);
      if (count == 1) continue;
      expect(diffs.last.path, _path, reason: name);
      expect(diffs.last.unifiedDiff, endsWith(kAcpDiffLeftOutNotice));
    }
  });

  test('gives up on many changes in a long file that repeats itself', () {
    // Lines fit in many places here, and all of them are tried.
    String text(int changed) => [
      for (var line = 0; line < 100000; line++)
        if (line % 2000 == changed) 'line $line' else line % 2,
    ].join('\n');
    final diff = _diff(text(0), text(1000));
    expect(diff.fastLineCounts!.added, greaterThan(90000));
    expect(diff.unifiedDiff, endsWith(kAcpDiffCutNotice));
  });

  testWidgets('a card can be opened to see that a change is too large', (
    tester,
  ) async {
    for (final text in ['\n' * 300000, file * 9]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark.copyWith(
            splashFactory: NoSplash.splashFactory,
          ),
          home: Scaffold(
            body: AcpToolCallView(
              key: ValueKey(text.length),
              toolCall: _card(_chat([(text, '$text!')])),
            ),
          ),
        ),
      );
      expect(find.text(kAcpDiffLeftOutNotice), findsNothing);
      await tester.tap(find.byType(InkWell).first);
      await tester.pumpAndSettle();
      expect(find.text(kAcpDiffLeftOutNotice), findsOneWidget);
    }
  });

  testWidgets('compares the files of an edit once', (tester) async {
    final chat = _chat([
      (file, changed({8990: 'other'})),
    ]);
    debugAcpDiffComparisons = 0;
    Future<void> show({required bool open}) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Scaffold(
            body: ListView(
              children: [
                AcpToolCallView(
                  key: ValueKey(open),
                  toolCall: _card(chat),
                  initiallyExpanded: open,
                ),
                const SizedBox(height: 5000),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await show(open: false);
    expect(find.textContaining('+1', findRichText: true), findsOneWidget);
    expect(debugAcpDiffComparisons, 1);
    await show(open: true);
    expect(find.text('+other'), findsOneWidget);
    expect(find.byType(AcpDiffView), findsOneWidget);
    expect(debugAcpDiffComparisons, 2);

    for (var update = 0; update < 5; update++) {
      _apply(chat, {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': 'Done. '},
      });
      await show(open: update.isEven);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await tester.pump();
      await tester.drag(find.byType(ListView), const Offset(0, 2000));
      await tester.pump();
    }
    _apply(chat, {
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'edit',
      'status': 'completed',
    });
    await show(open: true);
    expect(debugAcpDiffComparisons, 2);
  });
}
