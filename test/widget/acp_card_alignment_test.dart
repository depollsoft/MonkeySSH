// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_floating_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_thought.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';

Widget _wrap(Widget child, {double textScale = 1}) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: MediaQueryData(
      disableAnimations: true,
      textScaler: TextScaler.linear(textScale),
    ),
    child: Scaffold(body: SizedBox(width: 360, child: child)),
  ),
);

AcpToolCall _command(
  String id, {
  AcpToolStatus status = AcpToolStatus.completed,
  String? reason,
}) => AcpToolCall(
  id: id,
  title: 'git status --short',
  kind: AcpToolKind.execute,
  status: status,
  reason: reason,
  presentation: const AcpCommandToolPresentation(
    command: 'git status --short',
    stdout: ' M lib/main.dart',
    exitCode: 0,
  ),
);

Rect _iconRect(WidgetTester tester, Finder within, IconData icon) => tester
    .getRect(find.descendant(of: within, matching: find.byIcon(icon)).first);

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  testWidgets(
    'tool cards, groups and thoughts share icon, text and chevron columns',
    (tester) async {
      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              AcpToolCallView(
                key: const ValueKey('tool'),
                toolCall: _command('a', reason: 'Show working tree status'),
              ),
              AcpToolCallGroupView(
                key: const ValueKey('group'),
                entries: [
                  AcpToolCallEntry(id: 'b', toolCall: _command('b')),
                  AcpToolCallEntry(id: 'c', toolCall: _command('c')),
                ],
              ),
              const AcpThoughtView(
                key: ValueKey('thought'),
                entry: AcpThoughtEntry(id: 't', markdown: 'Checking the tree'),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      final tool = find.byKey(const ValueKey('tool'));
      final group = find.byKey(const ValueKey('group'));
      final thought = find.byKey(const ValueKey('thought'));
      final leading = [
        _iconRect(tester, tool, AcpToolKind.execute.icon),
        _iconRect(tester, group, Icons.check_rounded),
        _iconRect(tester, thought, Icons.psychology_outlined),
      ];
      final chevrons = [
        for (final card in [tool, group, thought])
          _iconRect(tester, card, Icons.expand_more),
      ];
      final text = [
        tester.getTopLeft(find.text('Show working tree status')).dx,
        tester.getTopLeft(find.text('2 commands')).dx,
        tester.getTopLeft(find.text('Checking the tree')).dx,
      ];

      const leadingCenter =
          AcpCardMetrics.inset + AcpCardMetrics.leadingExtent / 2;
      for (final rect in leading) {
        expect(rect.center.dx, moreOrLessEquals(leadingCenter));
      }
      for (final dx in text) {
        expect(
          dx,
          moreOrLessEquals(AcpCardMetrics.inset + AcpCardMetrics.textIndent),
        );
      }
      for (final rect in chevrons) {
        expect(rect.right, moreOrLessEquals(360 - AcpCardMetrics.inset));
      }
      // Every collapsed single-line card is the same height.
      expect(tester.getSize(group).height, tester.getSize(thought).height);
    },
  );

  testWidgets('a wrapped headline keeps the icon on its first line', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        AcpToolCallView(
          initiallyExpanded: true,
          toolCall: _command(
            'a',
            reason:
                'Add slow-frame widget attribution to the harness and '
                'rebuild the profile build',
          ),
        ),
      ),
    );
    await tester.pump();

    final headline = tester.getRect(find.textContaining('Add slow-frame'));
    final icon = _iconRect(
      tester,
      find.byType(AcpToolCallView),
      AcpToolKind.execute.icon,
    );
    final chevron = _iconRect(
      tester,
      find.byType(AcpToolCallView),
      Icons.expand_less,
    );
    expect(headline.height, greaterThan(icon.height * 2));
    expect(icon.center.dy, lessThan(headline.top + headline.height / 3));
    expect(chevron.center.dy, moreOrLessEquals(icon.center.dy));
  });

  testWidgets(
    'a wrapped headline at a small chat zoom keeps full-size icon and chevron',
    (tester) async {
      // The chat's smallest zoom, 8 pt against the 14 pt default, makes the
      // headline's line shorter than the icon and chevron.
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            initiallyExpanded: true,
            toolCall: _command(
              'a',
              reason:
                  'Add slow-frame widget attribution to the harness and '
                  'rebuild the profile build, then compare the frame '
                  'timings against the baseline trace from yesterday',
            ),
          ),
          textScale: 8 / 14,
        ),
      );
      await tester.pump();

      final card = find.byType(AcpToolCallView);
      final headline = tester.getRect(find.textContaining('Add slow-frame'));
      final icon = _iconRect(tester, card, AcpToolKind.execute.icon);
      final chevron = _iconRect(tester, card, Icons.expand_less);
      // Wrapped onto more than one short line.
      expect(headline.height, greaterThan(AcpCardMetrics.disclosureSize));
      expect(icon.size, const Size.square(AcpCardMetrics.leadingExtent));
      expect(chevron.size, const Size.square(AcpCardMetrics.disclosureSize));
      expect(chevron.center.dy, moreOrLessEquals(icon.center.dy));
      expect(icon.top, greaterThanOrEqualTo(headline.top - 4));
    },
  );

  testWidgets('the card outline is painted over full-bleed body sections', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(AcpToolCallView(initiallyExpanded: true, toolCall: _command('a'))),
    );
    await tester.pump();

    final outline = tester.widget<DecoratedBox>(
      find
          .descendant(
            of: find.byType(AcpCardFrame),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    expect(outline.position, DecorationPosition.foreground);
    expect((outline.decoration as BoxDecoration).border, isNotNull);
  });

  testWidgets('the activity bar shares the card icon and chevron columns', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        AcpOngoingActivityBar(
          items: const [
            AcpOngoingItem(
              AcpActivityKind.tool,
              AcpActivityPhase.running,
              'Run tests',
              'running',
              AcpActivityEntryTarget(0, 'a'),
            ),
          ],
          agents: const [],
          onOpenAgent: (_) {},
          onSelect: (_) {},
          maxDetailHeight: 300,
        ),
      ),
    );
    await tester.pump();

    final bar = tester.getRect(find.byType(AcpOngoingActivityBar));
    final leading = tester.getRect(find.byIcon(Icons.graphic_eq_rounded));
    final chevron = tester.getRect(find.byIcon(Icons.expand_less));
    expect(
      leading.center.dx - bar.left,
      moreOrLessEquals(AcpCardMetrics.inset + AcpCardMetrics.leadingExtent / 2),
    );
    expect(chevron.size, const Size.square(AcpCardMetrics.disclosureSize));
    expect(bar.right - chevron.right, moreOrLessEquals(AcpCardMetrics.inset));
  });

  testWidgets("a running agent's status keeps WCAG AA on the activity bar", (
    tester,
  ) async {
    final agent = AcpSubagentTranscriptEntry(
      id: 'subagent-running',
      launchToolCallId: 'launch',
      owner: AcpToolCallEntry(
        id: 'tool',
        isSubagent: true,
        toolCall: AcpToolCall(
          id: 'launch',
          title: 'Explore repo',
          status: AcpToolStatus.running,
        ),
      ),
      entries: const [],
    );
    await tester.pumpWidget(
      _wrap(
        AcpOngoingActivityBar(
          items: const [],
          agents: [agent],
          onOpenAgent: (_) {},
          onSelect: (_) {},
          maxDetailHeight: 300,
        ),
      ),
    );
    await tester.tap(find.text('1 subagent'));
    await tester.pump();

    final fill = resolveAcpFloatingSurfaceColor(FluttyTheme.dark.colorScheme);
    final status = tester.widget<Text>(find.text('Running'));
    expect(
      contrastRatio(status.style!.color!, fill),
      greaterThanOrEqualTo(4.5),
    );
  });
}
