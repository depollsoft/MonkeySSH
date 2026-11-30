// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';

import '../helpers/tooltip_finder.dart';

final _now = DateTime(2026, 11, 29, 22, 5);
final _sent = DateTime(2026, 11, 29, 21, 42);

final _copies = <(String, String)>[];
final _forks = <String>[];

Future<void> _pumpThread(
  WidgetTester tester,
  List<AcpTimelineEntry> entries, {
  Map<String, List<AcpForkPoint>> forkPoints = const {},
}) async {
  FluttyTheme.debugUseSystemFonts = true;
  addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
  _copies.clear();
  _forks.clear();
  await tester.pumpWidget(
    MaterialApp(
      theme: FluttyTheme.light,
      home: Scaffold(
        body: AcpMessageThread(
          entries: entries,
          entryActions: AcpEntryActions(
            forkPoints: forkPoints,
            onFork: (point) => _forks.add(point.cursorId),
            onCopy: (text, label) => _copies.add((text, label)),
            now: () => _now,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(findTooltip('More actions'));
  await tester.pumpAndSettle();
}

Finder get _time => find.byKey(const ValueKey('acp-entry-time'));

AcpToolCallEntry _tool({DateTime? startedAt}) => AcpToolCallEntry(
  id: 'tool-t1',
  toolCall: AcpToolCall(
    id: 't1',
    title: 'Run flutter test',
    status: AcpToolStatus.completed,
    rawOutput: 'All tests passed',
    startedAt: startedAt,
  ),
);

String _label(WidgetTester tester, DateTime time) =>
    acpEntryTimeLabel(tester.element(find.byType(Scaffold)), time, now: _now);

/// Registers tests for the transcript entry actions menu.
void registerWidgetAcpEntryActionsTests() {
  group('entry actions menu', () {
    testWidgets('a prompt shows its time and copies its text parts', (
      tester,
    ) async {
      await _pumpThread(tester, [
        AcpUserPromptEntry(
          id: 'msg-0',
          startedAt: _sent,
          parts: const [
            AcpTextPart('Run the tests'),
            AcpResourcePart(
              AcpResourceRef(uri: 'file:///repo/notes.md', name: 'notes.md'),
            ),
            AcpTextPart('Pasted log'),
          ],
        ),
      ]);
      await _openMenu(tester);
      expect(find.text('Today 9:42 PM'), findsOneWidget);

      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(_copies, [('Run the tests\n\nPasted log', 'Message')]);
    });

    testWidgets('a reply copies its Markdown and keeps its fork items', (
      tester,
    ) async {
      await _pumpThread(
        tester,
        [
          const AcpAssistantMessageEntry(
            id: 'msg-1',
            markdown: 'All **42** tests pass.',
          ),
        ],
        forkPoints: {
          'msg-1': [
            const AcpForkPoint(
              cursorId: 'c1',
              side: AcpForkSide.after,
              noun: 'message',
            ),
          ],
        },
      );
      await _openMenu(tester);
      // History has no time, so the line is left out.
      expect(_time, findsNothing);
      expect(find.text('Fork after this message'), findsOneWidget);

      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(_copies, [('All **42** tests pass.', 'Message')]);

      await _openMenu(tester);
      await tester.tap(find.text('Fork after this message'));
      await tester.pumpAndSettle();
      expect(_forks, ['c1']);
    });

    testWidgets('a thought copies as a thought', (tester) async {
      await _pumpThread(tester, [
        AcpThoughtEntry(
          id: 'msg-2',
          markdown: 'Build the table once.',
          startedAt: _sent,
        ),
      ]);
      await _openMenu(tester);
      expect(_time, findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(_copies, [('Build the table once.', 'Thought')]);
    });

    testWidgets('a timed tool call offers its time but no second copy', (
      tester,
    ) async {
      await _pumpThread(tester, [_tool(startedAt: _sent)]);
      await _openMenu(tester);
      expect(find.text('Today 9:42 PM'), findsOneWidget);
      expect(find.text('Copy'), findsNothing);
    });

    testWidgets('rows with nothing to offer get no button', (tester) async {
      await _pumpThread(tester, [
        AcpUserPromptEntry(
          id: 'msg-0',
          parts: const [
            AcpResourcePart(
              AcpResourceRef(uri: 'file:///repo/notes.md', name: 'notes.md'),
            ),
          ],
        ),
        _tool(),
      ]);
      expect(findTooltip('More actions'), findsNothing);
    });

    testWidgets('labels times relative to today', (tester) async {
      await _pumpThread(tester, const []);
      expect(_label(tester, _sent), 'Today 9:42 PM');
      expect(
        _label(tester, DateTime(2026, 11, 28, 23, 59)),
        'Yesterday 11:59 PM',
      );
      expect(_label(tester, DateTime(2026, 11, 2, 8, 5)), 'Nov 2, 8:05 AM');
      expect(
        _label(tester, DateTime(2025, 12, 31, 9)),
        startsWith('Dec 31, 2025'),
      );
    });
  });
}
