// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';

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
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_search.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_summary.dart';

const _path = '/work/lib/file.dart';

/// Written by TestAcpEditHunksMakeTheNewFile in remote/monkeymux.
final _cases = [
  for (final json in jsonDecode(
    File('remote/monkeymux/testdata/acp_edit_patches.json').readAsStringSync(),
  ) as List)
    (json as Map).cast<String, String>(),
];

AcpJsonMap _whole(String? oldText, String newText) => {
  'type': 'diff',
  'path': _path,
  'oldText': oldText,
  'newText': newText,
};

AcpJsonMap _patched(String hunks) => {
  'type': 'diff',
  'path': _path,
  'patch': {'format': kMonkeyMuxHunksFormat, 'text': hunks},
};

AcpTimelineBuilder _chat(AcpJsonMap diff) {
  final builder = AcpTimelineBuilder(clock: () => DateTime(2026));
  for (final update in <AcpJsonMap>[
    {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'edit',
      'title': 'edit file.dart',
      'kind': 'edit',
      'status': 'in_progress',
    },
    {
      'sessionUpdate': 'tool_call_update',
      'toolCallId': 'edit',
      'status': 'completed',
      'content': [diff],
    },
  ]) {
    builder.apply(AcpSessionUpdate.fromJson(AcpJson.object(update)!));
  }
  return builder;
}

/// The chat as it is again after the app saved it and started.
AcpTimelineBuilder _restored(AcpTimelineBuilder chat) =>
    acpTimelineBuilderFromRecord(
      AcpJson.object(jsonDecode(jsonEncode(chat.record()!.toJson())))!,
    );

List<p.AcpTimelineEntry> _rows(AcpTimelineBuilder chat) =>
    mapAcpSessionTimeline(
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
    );

p.AcpToolCall _card(List<p.AcpTimelineEntry> rows) =>
    rows.whereType<p.AcpToolCallEntry>().single.toolCall;

/// All that the rest of the app reads of an edit: the card, the numbers on it,
/// the lines, the exported chat, and what a search finds.
List<Object?> _facts(AcpTimelineBuilder chat) {
  final rows = _rows(chat);
  final card = _card(rows);
  final edit = card.presentation! as p.AcpEditToolPresentation;
  final diff = card.diffs.single;
  final source = AcpTranscriptExportSource(
    title: 'Chat',
    agentLabel: 'Pi',
    entries: rows,
  );
  return [
    diff.path,
    diff.unifiedDiff,
    diff.fastLineCounts,
    diff.hasPatch,
    diff.isPatchless,
    diff.changes,
    diff.patchFormat,
    acpToolCallDiffStats(card),
    edit.addedLines,
    edit.removedLines,
    edit.isNewFile,
    edit.filePath,
    edit.textBeforeDiffs,
    card.subject,
    card.rawInput,
    card.rawOutput,
    buildAcpTranscriptMarkdown(source, exportedAt: DateTime(2026)).markdown,
    for (final query in ['line', 'return', '@@', '}', 'file.dart'])
      searchAcpTranscript(rows, query).matches.length,
  ];
}

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  test('an edit reads the same from a patch as from whole files', () {
    var compared = 0;
    for (final {'name': name, 'old': old, 'new': now, 'hunks': hunks}
        in _cases) {
      if (hunks.isEmpty) continue;
      final whole = _chat(_whole(old, now));
      final patched = _chat(_patched(hunks));
      final facts = _facts(whole);
      expect(_facts(patched), facts, reason: name);
      expect(_facts(_restored(patched)), facts, reason: '$name, saved');
      compared++;
    }
    expect(compared, greaterThan(35));
  });

  test('only a patch as long as MonkeyMux makes them is taken as it is', () {
    const most = 128 * 1024; // acpEditMaxHunks in remote/monkeymux
    for (final (length, shown) in [
      (most, most),
      (most + 1, most + 1),
      (900 * 1024, 2 * most),
    ]) {
      const start = '@@ -1,1 +1,99999 @@\n a\n';
      final hunks = '$start${'+abcdef\n' * 200000}'.substring(0, length);
      final diff = _card(_rows(_chat(_patched(hunks)))).diffs.single;
      expect(diff.path, _path);
      expect(diff.unifiedDiff, contains(start));
      expect(diff.unifiedDiff.length, inInclusiveRange(shown, shown + 100));
      // Nothing but the size tells the two apart.
      expect(diff.patchFormat, length > most ? kMonkeyMuxHunksFormat : null);
    }
  });

  test('two edits with other lines are not equal', () {
    final (a, b) = (_cases[0]['hunks']!, _cases[8]['hunks']!);
    p.AcpDiff diff(String hunks) =>
        _card(_rows(_chat(_patched(hunks)))).diffs.single;
    expect(diff(a), diff(a));
    expect(diff(a), isNot(diff(b)));
  });

  testWidgets('a patch without hunks is not shown as an empty edit', (
    tester,
  ) async {
    for (final (hunks, shown) in [('', _path), ('no hunk', 'no hunk')]) {
      final card = _card(_rows(_chat(_patched(hunks))));
      expect(acpToolCallDiffStats(card), (additions: 0, deletions: 0));
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Scaffold(
            body: AcpToolCallView(
              key: ValueKey(hunks),
              toolCall: card,
              initiallyExpanded: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(AcpDiffView), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AcpDiffView),
          matching: find.textContaining(shown),
        ),
        findsWidgets,
        reason: hunks,
      );
    }
  });

  testWidgets('an edit looks the same from a patch as from whole files', (
    tester,
  ) async {
    Future<List<Object?>> look(AcpJsonMap diff, {required bool open}) async {
      p.AcpToolLocation? opened;
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: FluttyTheme.dark.copyWith(
            splashFactory: NoSplash.splashFactory,
          ),
          home: Scaffold(
            body: SingleChildScrollView(
              child: AcpToolCallView(
                toolCall: _card(_rows(_chat(diff))),
                initiallyExpanded: open,
                onOpenLocation: (location) => opened = location,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AcpDiffView), open ? findsOneWidget : findsNothing);
      if (open) await tester.tap(find.text(_path).last);
      return [
        opened?.path,
        tester.getSize(find.byType(AcpToolCallView)),
        for (final widget in tester.allWidgets)
          if (widget case Text(:final data, :final textSpan, :final style))
            (data ?? textSpan?.toPlainText(), style?.color)
          else if (widget case Container(:final color?))
            color
          else if (widget case Semantics(:final properties))
            properties.label,
      ];
    }

    for (final {'name': name, 'old': old, 'new': now, 'hunks': hunks}
        in _cases.where((test) => test['hunks']!.isNotEmpty).take(20)) {
      for (final open in [false, true]) {
        final whole = await look(_whole(old, now), open: open);
        expect(whole.length, greaterThan(open ? 20 : 3));
        expect(await look(_patched(hunks), open: open), whole, reason: name);
      }
    }
  });
}
