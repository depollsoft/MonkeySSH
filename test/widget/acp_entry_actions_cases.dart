// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_trailing_corner.dart';
import 'package:monkeyssh/presentation/widgets/acp_user_prompt.dart';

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

Finder get _time => find.byKey(const ValueKey('acp-entry-time'));
Finder get _corner => find.byKey(const ValueKey('acp-entry-corner'));

AcpForkPoint _point(
  String cursor,
  AcpForkSide side, {
  String noun = 'message',
}) => AcpForkPoint(cursorId: cursor, side: side, noun: noun);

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

/// The corner layout that holds the corner's actions.
RenderAcpTrailingCorner _layout(WidgetTester tester) =>
    tester.renderObject<RenderAcpTrailingCorner>(
      find.ancestor(of: _corner, matching: find.byType(AcpTrailingCorner)),
    );

/// Registers tests for the time and actions in transcript entry corners.
void registerWidgetAcpEntryActionsTests() {
  group('entry corner actions', () {
    testWidgets('a prompt shows its time and copies its text parts', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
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
      expect(find.text('9:42 PM'), findsOneWidget);
      expect(find.bySemanticsLabel('Sent 9:42 PM'), findsOneWidget);
      semantics.dispose();
      // The corner sits inside the prompt's bubble, not on a row below it.
      expect(
        find.descendant(of: find.byType(AcpUserPromptView), matching: _corner),
        findsOneWidget,
      );

      await tester.tap(findTooltip('Copy message'));
      await tester.pumpAndSettle();
      expect(_copies, [('Run the tests\n\nPasted log', 'Message')]);
    });

    testWidgets('a reply copies its Markdown and forks after itself', (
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
            _point('c-before', AcpForkSide.before),
            _point('c-after', AcpForkSide.after),
          ],
        },
      );
      // History has no time, so none is shown.
      expect(_time, findsNothing);
      expect(findTooltip('Fork before this message'), findsNothing);

      await tester.tap(findTooltip('Copy message'));
      await tester.tap(findTooltip('Fork after this message'));
      await tester.pumpAndSettle();
      expect(_copies, [('All **42** tests pass.', 'Message')]);
      expect(_forks, ['c-after']);
    });

    testWidgets('a prompt forks before itself when it can', (tester) async {
      await _pumpThread(
        tester,
        [
          AcpUserPromptEntry(id: 'msg-0', parts: const [AcpTextPart('Hi')]),
        ],
        forkPoints: {
          'msg-0': [
            _point('c-after', AcpForkSide.after),
            _point('c-before', AcpForkSide.before),
          ],
        },
      );
      expect(findTooltip('Fork after this message'), findsNothing);
      await tester.tap(findTooltip('Fork before this message'));
      await tester.pumpAndSettle();
      expect(_forks, ['c-before']);
    });

    testWidgets('a thought shows its time and copy in its header', (
      tester,
    ) async {
      await _pumpThread(tester, [
        AcpThoughtEntry(
          id: 'msg-2',
          markdown: 'Build the table once.',
          startedAt: _sent,
        ),
      ]);
      expect(_time, findsOneWidget);
      await tester.tap(findTooltip('Copy thought'));
      await tester.pumpAndSettle();
      expect(_copies, [('Build the table once.', 'Thought')]);
    });

    testWidgets('a tool call shows only a rewind, and only with a cursor', (
      tester,
    ) async {
      await _pumpThread(tester, [_tool(startedAt: _sent)]);
      // Its card shows a duration and copies its own output.
      expect(_corner, findsNothing);

      await _pumpThread(
        tester,
        [_tool(startedAt: _sent)],
        forkPoints: {
          'tool-t1': [_point('c-tool', AcpForkSide.after, noun: 'tool call')],
        },
      );
      expect(_time, findsNothing);
      expect(findTooltip('Copy message'), findsNothing);
      await tester.tap(findTooltip('Fork after this tool call'));
      await tester.pumpAndSettle();
      expect(_forks, ['c-tool']);
    });

    testWidgets('no row gets a menu button, and empty rows get no corner', (
      tester,
    ) async {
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
        const AcpAssistantMessageEntry(id: 'msg-1', markdown: 'Done.'),
      ]);
      expect(_corner, findsOneWidget);
      expect(findTooltip('More actions'), findsNothing);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
    });

    testWidgets('shares a short last line and moves under a full one', (
      tester,
    ) async {
      await _pumpThread(tester, [
        const AcpAssistantMessageEntry(id: 'msg-1', markdown: 'Sure.'),
      ]);
      expect(_layout(tester).debugSharesLastLine, isTrue);

      await _pumpThread(tester, [
        AcpAssistantMessageEntry(
          id: 'msg-1',
          markdown: List.filled(40, 'word').join(' '),
        ),
      ]);
      expect(_layout(tester).debugSharesLastLine, isFalse);
      // On a line of its own it sits below every line of the reply.
      final text = tester.getRect(find.byType(SelectableText).last);
      expect(tester.getRect(_corner).top, greaterThanOrEqualTo(text.bottom));

      await _pumpThread(tester, [
        const AcpAssistantMessageEntry(
          id: 'msg-1',
          markdown: 'Code:\n\n```dart\nfinal x = 1;\n```\n',
        ),
      ]);
      expect(_layout(tester).debugSharesLastLine, isFalse);
    });

    testWidgets('labels times relative to today', (tester) async {
      await _pumpThread(tester, const []);
      expect(_label(tester, _sent), '9:42 PM');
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
