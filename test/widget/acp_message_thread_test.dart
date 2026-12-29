// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/acp_audio_clip_cache.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_search.dart';
import 'package:monkeyssh/presentation/widgets/acp_audio_player.dart';
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
import 'package:monkeyssh/presentation/widgets/acp_entry_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_paths.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_virtualization.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_plan.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';
import 'package:monkeyssh/presentation/widgets/acp_queued_prompt_stack.dart';
import 'package:monkeyssh/presentation/widgets/acp_resource_chip.dart';
import 'package:monkeyssh/presentation/widgets/acp_status_entry.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/acp_usage.dart';
import 'package:monkeyssh/presentation/widgets/acp_user_prompt.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';
import 'package:monkeyssh/presentation/widgets/viewport_end_anchored_scroll_physics.dart';

import '../helpers/prompt_rail.dart';
import '../helpers/tap_selectable_text.dart';
import '../helpers/test_png.dart';
import '../helpers/tooltip_finder.dart';
import '../support/generated_chat.dart';

// A tiny valid 1x1 PNG.
final _pngBytes = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

Widget wrap(
  Widget child, {
  Brightness brightness = Brightness.dark,
  Size size = const Size(400, 800),
  bool disableAnimations = true,
}) => MaterialApp(
  theme: brightness == Brightness.dark ? FluttyTheme.dark : FluttyTheme.light,
  home: MediaQuery(
    data: MediaQueryData(size: size, disableAnimations: disableAnimations),
    child: Scaffold(body: child),
  ),
);

String _codeLine(int i, int first, String indent) =>
    '${i == first ? '$indent```text\n' : ''}$indent$i ${'word ' * 12}\n';

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  for (final terminal in [TerminalThemes.dracula, TerminalThemes.nord]) {
    testWidgets('sent time contrasts with the actual ${terminal.name} bubble', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.fromTerminalTheme(
            terminal,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: AcpMessageThread(
              entryActions: const AcpEntryActions(),
              entries: [
                AcpUserPromptEntry(
                  id: 'sent',
                  startedAt: DateTime(2026),
                  parts: const [AcpTextPart('Hello')],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final timestamp = find.byKey(const ValueKey('acp-entry-time'));
      final ink = tester.widget<Text>(timestamp).style!.color!;
      final bubble = find.ancestor(
        of: timestamp,
        matching: find.byWidgetPredicate(
          (w) =>
              w is DecoratedBox &&
              w.decoration is ShapeDecoration &&
              (w.decoration as ShapeDecoration).shape
                  is AcpUserPromptBubbleShape,
        ),
      );
      final fill =
          (tester.widget<DecoratedBox>(bubble).decoration as ShapeDecoration)
              .color!;
      expect(
        contrastRatio(Color.alphaBlend(ink, fill), fill),
        greaterThanOrEqualTo(4.5),
      );
    });
  }

  testWidgets(
    'opens the reported plan file and reveals the compaction summary',
    (tester) async {
      String? opened;
      var pausedFollowing = false;
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            onStickyPromptTap: () => pausedFollowing = true,
            onOpenLocation: (location) => opened = location.path,
            entries: [
              AcpPlanEntry(
                id: 'plan',
                plan: AcpPlan(
                  markdown: 'Review the changes.',
                  path: '/repo/plan.md',
                ),
              ),
              const AcpStatusEntry(
                id: 'summary',
                message: 'Context compacted',
                body: AcpAssistantMessageEntry(
                  id: 'body',
                  markdown: 'Retained decisions',
                ),
              ),
              const AcpUsageEntry(
                id: 'credits',
                usage: AcpUsage(costAmount: 1.25, currency: 'credits'),
              ),
              const AcpUsageEntry(
                id: 'usage',
                usage: AcpUsage(
                  contextUsedTokens: 50,
                  contextWindow: 100,
                  costAmount: 0.001,
                  currency: 'USD',
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('<USD 0.01'), findsOneWidget);
      expect(find.text('1.25 credits'), findsOneWidget);
      await tester.tap(find.text('Open plan file'));
      expect(opened, '/repo/plan.md');
      expect(find.text('Retained decisions', findRichText: true), findsNothing);
      await tester.tap(find.text('Context compacted'));
      expect(pausedFollowing, isTrue);
      await tester.pumpAndSettle();
      expect(find.text('Retained decisions', findRichText: true), findsWidgets);
    },
  );

  testWidgets('tool-result paths use the native thread link handler', (
    tester,
  ) async {
    String? openedPath;
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpToolCallEntry(
              id: 'tool',
              toolCall: AcpToolCall(
                id: 'tool',
                title: 'Read source',
                status: AcpToolStatus.running,
                rawOutput: '`lib/main.dart`',
              ),
            ),
          ],
          onTapLink: (_, href, _) => openedPath = resolveAcpMarkdownPath(href!),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('lib/main.dart', findRichText: true).first);
    await tester.pump();
    expect(openedPath, 'lib/main.dart');
    expect(tester.takeException(), isNull);
  });

  for (final entry in [
    AcpToolCallEntry(
      id: 'tool-plain',
      toolCall: AcpToolCall(
        id: 'tool-plain',
        title: 'Read source',
        status: AcpToolStatus.running,
        rawOutput: 'See lib/main.dart:42',
      ),
    ),
    AcpUserPromptEntry(
      id: 'user-path',
      parts: const [AcpTextPart('Read lib/main.dart')],
    ),
  ]) {
    testWidgets(
      'literal text paths in ${entry.id} use the native link handler',
      (tester) async {
        String? opened;
        await tester.pumpWidget(
          wrap(
            AcpMessageThread(
              entries: [entry],
              onTapLink: (_, href, _) => opened = resolveAcpMarkdownPath(href!),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tapSelectableSubstring(tester, 'lib/main.dart');
        await tester.pump();
        expect(opened, 'lib/main.dart');
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('answers wrap, stay searchable and copy in question order', (
    tester,
  ) async {
    final entry = AcpQuestionResponseEntry(
      id: 'response',
      sentAt: DateTime(2026, 1, 1, 14, 30),
      answers: const [
        (
          question: 'Which environment should receive the update first?',
          answer: 'Staging',
          note: 'Wait for **review**.',
        ),
        (question: 'Which platforms?', answer: 'iOS, Android', note: null),
      ],
    );
    String? copied;
    await tester.pumpWidget(
      wrap(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.4)),
          child: SizedBox(
            width: 320,
            child: AcpMessageThread(
              entries: [entry],
              entryActions: AcpEntryActions(onCopy: (text, _) => copied = text),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(entry.answers.first.question), findsOneWidget);
    expect(find.text('Staging'), findsOneWidget);
    expect(find.text('Wait for **review**.'), findsOneWidget);
    expect(find.text('iOS, Android'), findsOneWidget);
    expect(find.byType(AcpUserPromptView), findsNothing);
    final match = searchAcpTranscript([entry], 'review').matches.single;
    expect(match.source, AcpTranscriptMatchSource.user);
    await tester.tap(find.byKey(const ValueKey('acp-entry-corner')));
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Copy answers'));
    await tester.pumpAndSettle();
    expect(
      copied,
      'Which environment should receive the update first?\n'
      'Staging\nWait for **review**.\n\nWhich platforms?\niOS, Android',
    );
  });

  test('finds an entry again after a load numbered them anew', () {
    AcpStatusEntry announced(int id, String group) =>
        AcpStatusEntry(id: 'activity-$id', groupId: group, message: 'Agent');
    AcpStatusEntry compacted(int id) =>
        AcpStatusEntry(id: 'activity-$id', message: 'Compacted');
    AcpAssistantMessageEntry said(int id, String text) =>
        AcpAssistantMessageEntry(id: 'msg-$id', markdown: text);
    AcpModelChangeEntry switched(int id, String model) => AcpModelChangeEntry(
      id: 'model-change-$id',
      previousModelLabel: 'A',
      modelLabel: model,
    );
    AcpPlanEntry planned(String id, String text) => AcpPlanEntry(
      id: id,
      plan: AcpPlan(markdown: text),
    );
    const warning = AcpStatusEntry(id: 'status-warning', message: 'Missing');
    final before = [
      announced(0, 'two'),
      compacted(1),
      switched(2, 'C'),
      said(3, 'cut short'),
      said(4, 'Done'),
      planned('activity-5', 'new'),
      planned('plan', 'now'),
      warning,
    ];
    final now = [
      announced(0, 'one'),
      compacted(1),
      switched(2, 'B'),
      said(3, 'Done'),
      planned('activity-4', 'old'),
      announced(5, 'two'),
      compacted(6),
      switched(7, 'C'),
      said(8, 'not cut short'),
      said(9, 'Done'),
      planned('activity-10', 'new'),
      planned('plan', 'now'),
    ];
    expect(
      [for (final entry in before) acpEntryIdAfterLoad(before, now, entry.id)],
      [
        'activity-5',
        'activity-6',
        'model-change-7',
        'msg-8',
        'msg-9',
        'activity-10',
        'plan',
        // Gone with the load, so the last one stands in.
        'plan',
      ],
    );
    expect(
      [
        for (final entry in before)
          acpEntryIdAfterLoad(before, before, entry.id),
      ],
      [for (final entry in before) entry.id],
    );
  });

  testWidgets('says what becomes of the earlier messages', (tester) async {
    Future<void> show(AcpThreadEarlierMessages? earlier) => tester.pumpWidget(
      wrap(
        AcpMessageThread(
          earlierMessages: earlier,
          entries: [
            for (var i = 0; i < 60; i++)
              AcpStatusEntry(id: 'entry-$i', message: 'status $i'),
          ],
        ),
      ),
    );
    Future<void> toTop() async {
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      for (var i = 0; i < 10; i++) {
        position.jumpTo(position.minScrollExtent);
        await tester.pump();
      }
    }

    var asked = 0;
    await show(AcpThreadEarlierMessages(onLoad: () => asked++));
    await toTop();
    await tester.tap(find.text('Load earlier messages'));
    expect(asked, 1);

    await show(const AcpThreadEarlierMessages());
    await toTop();
    await tester.tap(find.text('Load earlier messages'));
    expect(asked, 1);

    await show(
      const AcpThreadEarlierMessages(loading: true, waitsForAgent: true),
    );
    await toTop();
    expect(
      find.text('Earlier messages load once the agent is done'),
      findsOneWidget,
    );
    expect(find.text('Load earlier messages'), findsNothing);

    await show(null);
    await toTop();
    expect(find.textContaining('arlier messages'), findsNothing);
  });

  testWidgets('uses a dense native transcript viewport', (tester) async {
    await tester.pumpWidget(
      wrap(
        const AcpMessageThread(
          entries: [AcpAssistantMessageEntry(id: 'a1', markdown: 'hello')],
        ),
      ),
    );
    await tester.pump();

    final viewport = tester.widget<CustomScrollView>(
      find.byType(CustomScrollView),
    );
    final padding = tester.widget<SliverPadding>(find.byType(SliverPadding));
    expect(viewport.shrinkWrap, isFalse);
    expect(
      padding.padding,
      const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: FluttyTheme.spacingSm,
      ),
    );
  });

  group('reading column', () {
    String longResponse(String label) => List.generate(
      18,
      (index) => '$label response paragraph $index with enough text to wrap.',
    ).join('\n\n');
    final entries = [
      AcpUserPromptEntry(
        id: 'u1',
        parts: const [AcpTextPart('first user request')],
      ),
      AcpAssistantMessageEntry(id: 'a1', markdown: longResponse('first')),
      AcpUserPromptEntry(
        id: 'u2',
        parts: const [AcpTextPart('second user request')],
      ),
      AcpAssistantMessageEntry(id: 'a2', markdown: longResponse('second')),
    ];

    /// Pumps a thread [width] wide whose content is capped at 400, scrolled
    /// until the first prompt is pinned and the prompt navigation shows.
    Future<void> pumpScrolled(WidgetTester tester, double width) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(Size(width, 800));
      await tester.pumpWidget(
        wrap(
          size: Size(width, 800),
          SizedBox(
            height: 240,
            child: AcpMessageThread(entries: entries, maxContentWidth: 400),
          ),
        ),
      );
      await tester.pump();
      for (var attempt = 0; attempt < 10; attempt++) {
        if (find
            .byKey(const ValueKey('acp-sticky-user-prompt'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -100));
        await tester.pump();
      }
      expect(
        find.byKey(const ValueKey('acp-sticky-user-prompt')),
        findsOneWidget,
      );
    }

    testWidgets('centres capped content in a wider viewport', (tester) async {
      await pumpScrolled(tester, 1000);

      // The scroll view, and so its scrollbar and drag area, spans the
      // viewport; only the content keeps to a 400 pt column, centred.
      expect(tester.getSize(find.byType(CustomScrollView)).width, 1000);
      final row = tester.getRect(find.byKey(const ValueKey('a1')));
      expect(row.left, 300);
      expect(row.width, 400);

      // The pinned summary still spans the viewport, with its text in the
      // column. The navigation sits just outside the column.
      expect(
        tester.getSize(find.byKey(const ValueKey('acp-sticky-user-prompt'))),
        const Size(1000, 44),
      );
      // Its icon sits on the tool cards' icon column.
      expect(
        tester.getCenter(find.byIcon(Icons.person_outline_rounded)).dx,
        row.left + AcpCardMetrics.inset + AcpCardMetrics.leadingExtent / 2,
      );
      expect(
        tester
            .getRect(find.byKey(const ValueKey('acp-user-prompt-navigation')))
            .left,
        row.right + kAcpMessageThreadPadding.right,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a small gutter keeps navigation inside the viewport', (
      tester,
    ) async {
      await pumpScrolled(tester, 520);

      final row = tester.getRect(find.byKey(const ValueKey('a1')));
      final navigation = tester.getRect(
        find.byKey(const ValueKey('acp-user-prompt-navigation')),
      );
      expect(navigation.left, greaterThan(row.right));
      expect(navigation.right, 520 - FluttyTheme.spacingSm);
    });

    testWidgets('scrolling a capped thread rebuilds none of its rows', (
      tester,
    ) async {
      await pumpScrolled(tester, 1000);
      await tester.pump(const Duration(seconds: 3));
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(CustomScrollView)),
      );
      // Past the touch slop, so the frames below scroll.
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      // Rows the list keeps built, including those in its cache extent.
      final rows = find
          .byType(AcpUserPromptView, skipOffstage: false)
          .evaluate()
          .toSet();
      expect(rows, isNotEmpty);
      final rebuilt = <Element>{};
      debugOnRebuildDirtyWidget = (element, _) {
        if (rows.contains(element)) rebuilt.add(element);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);
      final before = tester.getTopLeft(find.byKey(const ValueKey('a1'))).dy;
      for (var frame = 0; frame < 5; frame++) {
        await gesture.moveBy(const Offset(0, -4));
        await tester.pump();
      }
      await gesture.up();

      expect(
        tester.getTopLeft(find.byKey(const ValueKey('a1'))).dy,
        lessThan(before),
      );
      expect(rebuilt, isEmpty);
    });

    testWidgets('a viewport narrower than the cap keeps its layout', (
      tester,
    ) async {
      await pumpScrolled(tester, 380);

      final row = tester.getRect(find.byKey(const ValueKey('a1')));
      expect(row.left, 12);
      expect(row.right, 368);
      expect(
        tester.getCenter(find.byIcon(Icons.person_outline_rounded)).dx,
        12 + AcpCardMetrics.inset + AcpCardMetrics.leadingExtent / 2,
      );
      expect(
        tester.getRect(promptRail),
        // In the margin at the edge, a touch over the text.
        isA<Rect>()
            .having((rect) => rect.right, 'right', 380)
            .having((rect) => rect.width, 'width', 28),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'places prompt navigation in the vertical bar gutter when it fits',
      (tester) async {
        const windowSize = Size(466, 678);
        const freeBand = Rect.fromLTRB(396, 226, 440, 384);
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.binding.setSurfaceSize(windowSize);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.light,
            home: VerticalBarRailSpaceScope(
              freeBand: freeBand,
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.only(right: 84),
                  child: AcpMessageThread(
                    entries: entries,
                    controller: controller,
                    maxContentWidth: 400,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        // Drag upward so prompt navigation fades in.
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -180));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final threadRect = tester.getRect(find.byType(AcpMessageThread));
        final navRect = tester.getRect(
          find.byKey(const ValueKey('acp-user-prompt-navigation')),
        );
        expect(navRect.left, greaterThanOrEqualTo(threadRect.right));
        expect(navRect.center.dx, closeTo(freeBand.center.dx, 0.01));
        expect(navRect.center.dy, closeTo(freeBand.center.dy, 0.01));
        expect(navRect.width, verticalBarItemExtent);
        expect(navRect.height, AcpPromptRail.heightFor(2, freeBand.height));

        await jumpToPromptStop(tester, 0);
        await tester.pumpAndSettle();
        expect(controller.offset, closeTo(0, 1));
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      'keeps prompt navigation inside the viewport when the vertical bar band '
      'is too short',
      (tester) async {
        const windowSize = Size(466, 678);
        const shortBand = Rect.fromLTRB(396, 226, 440, 266);
        final controller = ScrollController();
        addTearDown(controller.dispose);
        await tester.binding.setSurfaceSize(windowSize);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.light,
            home: VerticalBarRailSpaceScope(
              freeBand: shortBand,
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.only(right: 84),
                  child: AcpMessageThread(
                    entries: entries,
                    controller: controller,
                    maxContentWidth: 400,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -180));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final threadRect = tester.getRect(find.byType(AcpMessageThread));
        final navRect = tester.getRect(
          find.byKey(const ValueKey('acp-user-prompt-navigation')),
        );
        expect(navRect.right, lessThanOrEqualTo(threadRect.right));
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets('the measure follows the prose style and text scale', (
      tester,
    ) async {
      late double measure;
      late double scaled;
      late double letterSpacing;
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) {
              letterSpacing =
                  Theme.of(context).textTheme.bodyMedium?.letterSpacing ?? 0;
              measure = acpReadingMeasure(context);
              return MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(1.5)),
                child: Builder(
                  builder: (context) {
                    scaled = acpReadingMeasure(context);
                    return const SizedBox.shrink();
                  },
                ),
              );
            },
          ),
        ),
      );
      // The test font sets every character 1 em wide, so a character of
      // 15 pt prose takes 15 pt plus the body style's letter spacing.
      expect(
        measure,
        closeTo(kAcpReadingMeasureCharacters * (15 + letterSpacing), 0.01),
      );
      // Text scaling enlarges the glyphs, not the letter spacing.
      expect(
        scaled,
        closeTo(kAcpReadingMeasureCharacters * (22.5 + letterSpacing), 0.01),
      );
    });
  });

  testWidgets('pins and swaps the user prompt governing visible responses', (
    tester,
  ) async {
    final controller = ScrollController();
    String longResponse(String label) => List.generate(
      18,
      (index) => '$label response paragraph $index with enough text to wrap.',
    ).join('\n\n');
    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 240,
          child: AcpMessageThread(
            controller: controller,
            entries: [
              AcpUserPromptEntry(
                id: 'u1',
                parts: const [AcpTextPart('first user request')],
              ),
              AcpAssistantMessageEntry(
                id: 'a1',
                markdown: longResponse('first'),
              ),
              AcpUserPromptEntry(
                id: 'u2',
                parts: const [AcpTextPart('second user request')],
              ),
              AcpAssistantMessageEntry(
                id: 'a2',
                markdown: longResponse('second'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('acp-sticky-user-prompt')), findsNothing);

    String? stickyText() => find
        .byKey(const ValueKey('acp-sticky-user-prompt-text'))
        .evaluate()
        .map((element) => (element.widget as Text).data)
        .firstOrNull;

    Future<void> scrollUntil(String expected, double delta) async {
      for (var attempt = 0; attempt < 30; attempt++) {
        if ((stickyText() ?? '').contains(expected)) return;
        await tester.drag(find.byType(CustomScrollView), Offset(0, delta));
        await tester.pump();
      }
      fail('Sticky prompt never became $expected; was ${stickyText()}');
    }

    await scrollUntil('first user request', -100);
    final sticky = tester.widget<Text>(
      find.byKey(const ValueKey('acp-sticky-user-prompt-text')),
    );
    expect(sticky.maxLines, 1);
    expect(
      tester
          .getSize(find.byKey(const ValueKey('acp-sticky-user-prompt')))
          .height,
      44,
    );
    expect(
      find.bySemanticsLabel(
        'Current user prompt: first user request. Show original message.',
      ),
      findsOneWidget,
    );

    final offsetBeforeTap = controller.offset;
    await tester.tap(find.byKey(const ValueKey('acp-sticky-user-prompt')));
    await tester.pumpAndSettle();
    expect(controller.offset, lessThan(offsetBeforeTap));
    expect(find.text('first user request'), findsOneWidget);
    expect(find.byKey(const ValueKey('acp-sticky-user-prompt')), findsNothing);

    await scrollUntil('second user request', -120);
    await scrollUntil('first user request', 120);

    controller.jumpTo(0);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('acp-sticky-user-prompt')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets(
    'sticky prompt finds its disposed message above a long response',
    (tester) async {
      final controller = ScrollController();
      final longResponse = List.generate(
        36,
        (index) =>
            'Response paragraph $index with enough words to wrap across '
            'multiple lines and push this assistant response well past the '
            'markdown virtualization threshold so the thread splits it into '
            'several sliver children while keeping layout work fast. '
            'Additional context for paragraph $index ensures each chunk '
            'exercises multi-child scrolling and anchor recovery cleanly.',
      ).join('\n\n');
      expect(
        splitAcpMarkdownForVirtualization(longResponse).length,
        greaterThan(1),
      );
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              entries: [
                AcpUserPromptEntry(
                  id: 'far-prompt',
                  parts: const [AcpTextPart('take me back to the original')],
                ),
                AcpAssistantMessageEntry(
                  id: 'very-long-response',
                  markdown: longResponse,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('acp-sticky-user-prompt')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('far-prompt')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('acp-sticky-user-prompt')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('far-prompt')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('acp-sticky-user-prompt')),
        findsNothing,
      );
      expect(controller.offset, lessThan(40));

      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  testWidgets('keeps the last prompt pinned when the footer reaches the top', (
    tester,
  ) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 120,
          child: AcpMessageThread(
            controller: controller,
            entries: [
              AcpUserPromptEntry(
                id: 'u1',
                parts: const [AcpTextPart('footer context')],
              ),
            ],
            footer: const SizedBox(height: 300),
          ),
        ),
      ),
    );
    await tester.pump();
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pump();
    await tester.pump();

    expect(find.text('you · footer context'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets(
    'anchors live-follow transcripts at the tail and scrolls earlier history continuously',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 200,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              entries: [
                for (var index = 0; index < 200; index++)
                  AcpStatusEntry(
                    id: 'tail-status-$index',
                    message: 'status $index',
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(controller.position.pixels, controller.position.maxScrollExtent);
      expect(find.byKey(const ValueKey('tail-status-199')), findsOneWidget);
      expect(find.byKey(const ValueKey('tail-status-0')), findsNothing);
      expect(find.text('Earlier messages'), findsNothing);
      expect(controller.position.minScrollExtent, lessThan(0));

      // Continuous upward drags cross past the initial 48-row tail window into
      // earlier history without hitting a wall or tapping a load button.
      for (var step = 0; step < 30; step++) {
        if (find
            .byKey(const ValueKey('tail-status-145'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
        await tester.pump();
      }
      expect(controller.offset, lessThan(0));
      expect(find.byKey(const ValueKey('tail-status-145')), findsOneWidget);
      expect(find.text('Earlier messages'), findsNothing);

      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 200,
            child: AcpMessageThread(
              entries: [
                for (var index = 0; index < 10; index++)
                  AcpStatusEntry(
                    id: 'short-status-$index',
                    message: 'short $index',
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a resize keeps the end of the viewport, new content the start', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    List<AcpTimelineEntry> entries(int count) => [
      for (var index = 0; index < count; index++)
        AcpStatusEntry(id: 'resize-status-$index', message: 'status $index'),
    ];
    var shown = entries(40);
    late StateSetter setEntries;
    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) {
            setEntries = setState;
            return ValueListenableBuilder<double>(
              valueListenable: height,
              builder: (_, value, _) => Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  height: value,
                  child: AcpMessageThread(
                    controller: controller,
                    entries: shown,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    final position = controller.position;
    // The first jump lays out the end, which settles the lazy list's
    // estimated extent.
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    position.jumpTo(position.maxScrollExtent - 30);
    await tester.pump();
    final fromEnd = position.maxScrollExtent - position.pixels;
    expect(fromEnd, closeTo(30, 0.01));

    // Taking room from the viewport, as the keyboard does, moves the lines
    // at its end up with the edge in the same frame.
    for (final value in [560.0, 450.0, 300.0]) {
      height.value = value;
      await tester.pump();
      expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
    }
    // Giving it back brings them down again.
    height.value = 600;
    await tester.pump();
    expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));

    // Output appended below the viewport moves nothing on screen.
    final pixels = position.pixels;
    setEntries(() => shown = entries(44));
    await tester.pump();
    expect(position.pixels, pixels);
    expect(position.maxScrollExtent - position.pixels, greaterThan(fromEnd));

    // Content shorter than the viewport stays at the start.
    setEntries(() => shown = entries(2));
    await tester.pump();
    height.value = 200;
    await tester.pump();
    expect(position.pixels, position.minScrollExtent);
  });

  testWidgets('a resize mid-history moves the end once while the lazy '
      'extent changes', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    // Rows of very different heights make the lazy list re-estimate its
    // extent whenever a different set of them is laid out.
    final entries = [
      for (var index = 0; index < 120; index++)
        AcpStatusEntry(
          id: 'mixed-$index',
          message: List.filled(1 + index * 7 % 9, 'status $index').join('\n'),
        ),
    ];
    await tester.pumpWidget(
      wrap(
        ValueListenableBuilder<double>(
          valueListenable: height,
          builder: (_, value, _) => Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: value,
              child: AcpMessageThread(controller: controller, entries: entries),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    controller.jumpTo(controller.position.maxScrollExtent / 2);
    await tester.pump();
    await tester.pump();

    final viewport = find.byType(CustomScrollView);
    // A row in the bottom 250 points, which still fit after the resize.
    final bottom = tester.getRect(viewport).bottom;
    final row =
        [
          for (var index = 0; index < entries.length; index++)
            find.byKey(ValueKey('mixed-$index')),
        ].lastWhere((row) {
          if (row.evaluate().isEmpty) return false;
          final rect = tester.getRect(row);
          return rect.top > bottom - 250 && rect.bottom < bottom;
        });
    final fromBottom = bottom - tester.getRect(row).bottom;

    height.value = 300;
    await tester.pump();
    expect(row, findsOneWidget);
    expect(
      tester.getRect(viewport).bottom - tester.getRect(row).bottom,
      closeTo(fromBottom, 1),
    );
  });

  testWidgets('a resize keeps a target the thread placed at the top', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    final entries = [
      for (var index = 0; index < 60; index++)
        AcpStatusEntry(id: 'top-status-$index', message: 'status $index'),
    ];
    await tester.pumpWidget(
      wrap(
        ValueListenableBuilder<double>(
          valueListenable: height,
          builder: (_, value, _) => Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: value,
              child: AcpMessageThread(
                controller: controller,
                entries: entries,
                searchFocus: const AcpThreadSearchFocus(
                  entryIndex: 20,
                  childKey: 'top-status-20',
                  entryId: 'top-status-20',
                  serial: 1,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final match = find.byKey(const ValueKey('top-status-20'));
    final top = tester.getRect(match).top;

    // The composer coming back below a search match, or the keyboard,
    // leaves the match where search put it.
    height.value = 300;
    await tester.pump();
    expect(tester.getRect(match).top, closeTo(top, 0.01));

    // Once the reader scrolls, a resize keeps the end again.
    await tester.drag(find.byType(AcpMessageThread), const Offset(0, -40));
    await tester.pumpAndSettle();
    final position = controller.position;
    final fromEnd = position.maxScrollExtent - position.pixels;
    height.value = 200;
    await tester.pump();
    expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
  });

  testWidgets('a resize keeps a search match near the end at the end', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    await tester.pumpWidget(
      wrap(
        ValueListenableBuilder<double>(
          valueListenable: height,
          builder: (_, value, _) => Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: value,
              child: AcpMessageThread(
                controller: controller,
                entries: [
                  for (var index = 0; index < 60; index++)
                    AcpStatusEntry(
                      id: 'end-status-$index',
                      message: 'status $index',
                    ),
                ],
                // Too near the end to reach the top, so the reveal stops at
                // the end.
                searchFocus: const AcpThreadSearchFocus(
                  entryIndex: 58,
                  childKey: 'end-status-58',
                  entryId: 'end-status-58',
                  serial: 1,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final position = controller.position;
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));

    height.value = 300;
    await tester.pump();
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
    expect(find.byKey(const ValueKey('end-status-59')), findsOneWidget);
  });

  testWidgets('a resize keeps the end after the offset jumped since the last '
      'layout', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    var count = 40;
    late StateSetter setEntries;
    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) {
            setEntries = setState;
            return ValueListenableBuilder<double>(
              valueListenable: height,
              builder: (_, value, _) => Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  height: value,
                  child: AcpMessageThread(
                    controller: controller,
                    entries: [
                      for (var index = 0; index < count; index++)
                        AcpStatusEntry(
                          id: 'jump-status-$index',
                          message: 'status $index',
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    final position = controller.position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();

    // Output streams in while the keyboard rises, and each frame the chat's
    // tail follow jumps to the end after layout, so every resize finds the
    // offset moved since the layout before it.
    for (final value in [540.0, 480.0, 420.0, 360.0]) {
      setEntries(() => count += 1);
      await tester.pump();
      position.jumpTo(position.maxScrollExtent);
      height.value = value;
      await tester.pump();
      expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
    }
  });

  testWidgets('a target the keyboard closing moved off the top gives the '
      'end back', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    // The keyboard is up.
    final height = ValueNotifier<double>(250);
    addTearDown(height.dispose);
    final entries = [
      for (var index = 0; index < 60; index++)
        AcpStatusEntry(id: 'close-status-$index', message: 'status $index'),
    ];
    Future<void> reveal(int index) async {
      await tester.pumpWidget(
        wrap(
          ValueListenableBuilder<double>(
            valueListenable: height,
            builder: (_, value, _) => Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                height: value,
                child: AcpMessageThread(
                  controller: controller,
                  entries: entries,
                  searchFocus: AcpThreadSearchFocus(
                    entryIndex: index,
                    childKey: 'close-status-$index',
                    entryId: 'close-status-$index',
                    serial: index,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // A match that reaches the top with the keyboard up, but sits too near
    // the end to stay there once the keyboard closes.
    int? found;
    for (var index = entries.length - 1; index > 0; index--) {
      await reveal(index);
      final position = controller.position;
      final max = position.maxScrollExtent;
      if (position.pixels < max - 1 && position.pixels > max - 349) {
        found = index;
        break;
      }
    }
    expect(found, isNotNull);
    final position = controller.position;

    // Closing the keyboard pulls the view back to the content's end...
    height.value = 600;
    await tester.pump();
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
    // ...so reopening it keeps the end, rather than the offset that left the
    // match below the shorter viewport.
    height.value = 250;
    await tester.pump();
    expect(position.pixels, closeTo(position.maxScrollExtent, 0.5));
  });

  testWidgets('a resize keeps an unread divider the jump put at the top', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final height = ValueNotifier<double>(600);
    addTearDown(height.dispose);
    final entries = [
      for (var index = 0; index < 60; index++)
        AcpStatusEntry(id: 'unread-status-$index', message: 'status $index'),
    ];
    Future<void> pumpThread(int dividerIndex, int jumpSerial) =>
        tester.pumpWidget(
          wrap(
            ValueListenableBuilder<double>(
              valueListenable: height,
              builder: (_, value, _) => Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  height: value,
                  child: AcpMessageThread(
                    controller: controller,
                    entries: entries,
                    unreadDivider: AcpThreadUnreadDivider(
                      entryIndex: dividerIndex,
                      earlierHistoryUnavailable: false,
                    ),
                    unreadJumpSerial: jumpSerial,
                  ),
                ),
              ),
            ),
          ),
        );
    final divider = find.byKey(const ValueKey('acp-unread-divider'));
    // A divider just short of the end: it reaches the top only together
    // with the room the jump leaves above it.
    int? dividerIndex;
    // The last rows together are too short to be the one searched for.
    for (var index = entries.length - 14; index > 0; index--) {
      await pumpThread(index, 0);
      await tester.pump();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      // The jump reveals the divider's whole row in the list.
      var row = tester.renderObject(divider);
      while (row.parent is! RenderSliverMultiBoxAdaptor) {
        row = row.parent!;
      }
      final reveal = RenderAbstractViewport.of(row)
          .getOffsetToReveal(row, 0)
          .offset;
      final max = controller.position.maxScrollExtent;
      if (reveal > max + 1 && reveal - 44 < max - 1) {
        dividerIndex = index;
        break;
      }
    }
    expect(dividerIndex, isNotNull);

    await pumpThread(dividerIndex!, 1);
    await tester.pumpAndSettle();
    final top = tester.getRect(divider).top;
    expect(
      top - tester.getRect(find.byType(CustomScrollView)).top,
      lessThan(60),
    );

    height.value = 300;
    await tester.pump();
    expect(tester.getRect(divider).top, closeTo(top, 0.01));
  });

  test('viewport-end anchoring anchors a resize once and leaves an animating '
      'or overscrolled position to the parent physics', () {
    const physics = ViewportEndAnchoredScrollPhysics();
    FixedScrollMetrics metrics({
      required double pixels,
      double viewport = 300,
      double max = 700,
    }) => FixedScrollMetrics(
      minScrollExtent: 0,
      maxScrollExtent: max,
      pixels: pixels,
      viewportDimension: viewport,
      axisDirection: AxisDirection.down,
      devicePixelRatio: 1,
    );
    double adjust(
      FixedScrollMetrics oldPosition,
      FixedScrollMetrics newPosition, {
      bool isScrolling = false,
      double velocity = 0,
    }) => physics.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling || velocity != 0,
      velocity: velocity,
    );
    FixedScrollMetrics atEnd() => metrics(pixels: 500, viewport: 500, max: 500);

    final settled = atEnd();
    expect(adjust(settled, metrics(pixels: 500)), 700);
    // A retry of that layout reports the same old metrics: the offset holds
    // the lost height already, and only stays within the new extents.
    expect(adjust(settled, metrics(pixels: 704, max: 710)), 704);
    expect(adjust(settled, metrics(pixels: 704, max: 690)), 690);
    // A jump since the last layout moved the offset: anchor from there.
    expect(
      adjust(
        metrics(pixels: 400, viewport: 500, max: 500),
        metrics(pixels: 500),
      ),
      700,
    );
    expect(adjust(atEnd(), metrics(pixels: 500), velocity: 900), 500);
    expect(
      adjust(
        metrics(pixels: 0, viewport: 500, max: 500),
        metrics(pixels: -20),
        isScrolling: true,
      ),
      -20,
      reason: 'a drag pulled past the start keeps its overscroll',
    );
    // At rest, a sliver's correction may have moved the offset past the
    // last layout's end; the resize is still anchored from there.
    expect(
      adjust(
        metrics(pixels: 400, viewport: 500, max: 500),
        metrics(pixels: 1150, max: 1600),
      ),
      1350,
    );
    expect(
      adjust(
        metrics(pixels: 540, viewport: 500, max: 500),
        metrics(pixels: 540),
      ),
      540,
      reason: 'an overscrolled position springs back on its own',
    );
    expect(
      adjust(
        metrics(pixels: 100, viewport: 500, max: 500),
        metrics(pixels: 100, viewport: 900, max: 100),
      ),
      0,
      reason: 'a grown viewport clamps to the start',
    );
  });

  test('followsContentEnd pins tail growth in layout with bounded steps and '
      'respects scroll state, jumpTo, and resizes', () {
    var follow = true;
    final physics = ViewportEndAnchoredScrollPhysics(
      followsContentEnd: () => follow,
    );
    FixedScrollMetrics metrics({
      required double pixels,
      double viewport = 360,
      double min = 0,
      double max = 500,
    }) => FixedScrollMetrics(
      minScrollExtent: min,
      maxScrollExtent: max,
      pixels: pixels,
      viewportDimension: viewport,
      axisDirection: AxisDirection.down,
      devicePixelRatio: 1,
    );
    double adjust(
      FixedScrollMetrics oldPosition,
      FixedScrollMetrics newPosition, {
      bool isScrolling = false,
      double velocity = 0,
    }) => physics.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling || velocity != 0,
      velocity: velocity,
    );

    // First overflow (0 -> >0) and incremental growth while at the end pin on
    // the same layout pass.
    expect(adjust(metrics(pixels: 0, max: 0), metrics(pixels: 0, max: 48)), 48);
    expect(
      adjust(metrics(pixels: 500, max: 500), metrics(pixels: 500, max: 540)),
      540,
    );

    // Large extrapolated jumps step by at most one viewport per layout cycle
    // and stop retrying after the retry cap.
    final leapStart = metrics(pixels: 0, viewport: 360, max: 0);
    expect(
      adjust(leapStart, metrics(pixels: 0, viewport: 360, max: 1244)),
      360,
    );
    expect(
      adjust(leapStart, metrics(pixels: 360, viewport: 360, max: 522)),
      522,
    );
    expect(
      adjust(leapStart, metrics(pixels: 522, viewport: 360, max: 522)),
      522,
    );

    final cappedStart = metrics(pixels: 0, viewport: 100, max: 0);
    for (var cycle = 0; cycle < 4; cycle++) {
      expect(
        adjust(
          cappedStart,
          metrics(pixels: cycle * 100.0, viewport: 100, max: 2000),
        ),
        (cycle + 1) * 100.0,
      );
    }
    expect(
      adjust(cappedStart, metrics(pixels: 400, viewport: 100, max: 2000)),
      400,
      reason: 'retry cap prevents exceeding RenderViewport layout cycles',
    );

    // Reading away from the end or jumping away from it is never pulled back.
    expect(
      adjust(metrics(pixels: 200, max: 500), metrics(pixels: 200, max: 540)),
      200,
    );
    expect(
      adjust(
        metrics(pixels: 500, min: -1000, max: 500),
        metrics(pixels: -1000, min: -1000, max: 540),
      ),
      -1000,
    );

    // Active gestures, velocity, overscroll, and disabled follow delegate to
    // parent physics.
    expect(
      adjust(
        metrics(pixels: 500, max: 500),
        metrics(pixels: 500, max: 540),
        isScrolling: true,
      ),
      500,
    );
    expect(
      adjust(
        metrics(pixels: 500, max: 500),
        metrics(pixels: 500, max: 540),
        velocity: 120,
      ),
      500,
    );
    expect(
      adjust(metrics(pixels: 520, max: 500), metrics(pixels: 520, max: 540)),
      520,
    );
    follow = false;
    expect(
      adjust(metrics(pixels: 500, max: 500), metrics(pixels: 500, max: 540)),
      500,
    );
    follow = true;

    // A viewport grow (e.g. keyboard closing) while at the end clamps once and
    // marks the resize resolved so the retry cycle does not subtract the delta
    // a second time.
    final kbOpen = metrics(pixels: 500, viewport: 300, max: 500);
    expect(adjust(kbOpen, metrics(pixels: 500, viewport: 500, max: 300)), 300);
    expect(adjust(kbOpen, metrics(pixels: 300, viewport: 500, max: 300)), 300);
  });

  testWidgets('preserves loaded history until new followed content arrives', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var followTail = false;
    var entries = <AcpTimelineEntry>[
      for (var index = 0; index < 200; index++)
        AcpStatusEntry(id: 'resume-$index', message: 'resume $index'),
    ];

    await tester.pumpWidget(
      wrap(
        StatefulBuilder(
          builder: (context, setState) => Column(
            children: [
              TextButton(
                onPressed: () => setState(() => followTail = true),
                child: const Text('Resume follow'),
              ),
              TextButton(
                onPressed: () => setState(
                  () => entries = [
                    ...entries,
                    const AcpStatusEntry(
                      id: 'resume-new',
                      message: 'new update',
                    ),
                  ],
                ),
                child: const Text('Append update'),
              ),
              Expanded(
                child: AcpMessageThread(
                  controller: controller,
                  entries: entries,
                  followTail: followTail,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .semanticChildCount,
      200,
    );

    await tester.tap(find.text('Resume follow'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(
      tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .semanticChildCount,
      200,
    );
    expect(controller.position.pixels, controller.position.maxScrollExtent);

    await tester.tap(find.text('Append update'));
    await tester.pump();
    await tester.pump();
    expect(
      tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .semanticChildCount,
      201,
    );
    expect(find.byKey(const ValueKey('resume-new')), findsOneWidget);
    expect(find.byKey(const ValueKey('resume-0')), findsNothing);
  });

  testWidgets('anchors a maximum-size history without laying out older chunks', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final entries = <AcpTimelineEntry>[
      for (var index = 0; index < 120; index++)
        AcpAssistantMessageEntry(
          id: 'large-$index',
          markdown: 'entry $index\n\n${'x' * 32000} LATEST-END-$index',
        ),
    ];

    final tailLayout = Stopwatch()..start();
    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 800,
          child: AcpMessageThread(
            controller: controller,
            entries: entries,
            followTail: true,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      tailLayout.elapsed,
      lessThan(const Duration(seconds: 5)),
      reason:
          'initial layout must mount the final virtual chunk directly instead '
          'of seeking through the preceding large Markdown window',
    );
    expect(controller.position.pixels, controller.position.maxScrollExtent);
    expect(find.textContaining('LATEST-END-119'), findsOneWidget);
    expect(find.byKey(const ValueKey('large-118')), findsNothing);
  });

  testWidgets('continuous scrolling reveals oversized history without pausing', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final paragraphBody = List.filled(14, 'oversized history words').join(' ');
    final markdown = List.generate(
      90,
      (index) => 'large paragraph $index $paragraphBody',
    ).join('\n\n');
    final chunks = splitAcpMarkdownForVirtualization(markdown);
    expect(chunks.length, greaterThanOrEqualTo(4));
    final finalChunkKey = ValueKey(
      'paged-large-markdown-part-${chunks.length - 1}',
    );

    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 240,
          child: AcpMessageThread(
            controller: controller,
            followTail: true,
            entries: [
              const AcpStatusEntry(id: 'paged-older', message: 'older entry'),
              AcpAssistantMessageEntry(id: 'paged-large', markdown: markdown),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byKey(finalChunkKey), findsOneWidget);
    expect(find.byKey(const ValueKey('paged-large')), findsNothing);
    expect(find.byKey(const ValueKey('paged-older')), findsNothing);
    expect(find.text('Earlier messages'), findsNothing);

    // Scroll continuously upward to the very start without tapping any button.
    for (var step = 0; step < 24; step++) {
      controller.jumpTo(controller.position.minScrollExtent);
      await tester.pump();
      if (find.byKey(const ValueKey('paged-older')).evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.byKey(const ValueKey('paged-older')), findsOneWidget);
    expect(find.byKey(const ValueKey('paged-large')), findsOneWidget);
    expect(find.text('Earlier messages'), findsNothing);
  });

  testWidgets(
    'continuous upward drag crosses the center seam smoothly with sticky prompt, last-visible tracking, and prompt navigation',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      (int, String)? lastVisible;
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 80; i++)
          if (i % 10 == 0)
            AcpUserPromptEntry(
              id: 'seam-prompt-$i',
              parts: [AcpTextPart('Prompt number $i')],
            )
          else
            AcpAssistantMessageEntry(
              id: 'seam-msg-$i',
              markdown: 'Message body $i with a bit of prose to fill rows.',
            ),
      ];
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              entries: entries,
              onLastVisibleEntryChanged: (index, id) =>
                  lastVisible = (index, id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('seam-msg-79')), findsOneWidget);
      expect(lastVisible?.$1, 79);

      // Drag steadily upward across offset 0.0 into the reverse sliver; each
      // move must shift visible rows by the exact drag delta without jumping.
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(CustomScrollView)),
      );
      await gesture.moveBy(const Offset(0, 30));
      await tester.pump();
      var crossedZero = false;
      for (var step = 0; step < 80; step++) {
        final beforeOffset = controller.offset;
        await gesture.moveBy(const Offset(0, 40));
        await tester.pump();
        expect(
          controller.offset,
          lessThan(beforeOffset),
          reason: 'step $step should keep moving upward without stalling',
        );
        if (controller.offset < -400) {
          crossedZero = true;
          break;
        }
      }
      await gesture.up();
      await tester.pumpAndSettle();

      expect(crossedZero, isTrue);
      expect(lastVisible, isNotNull);
      expect(lastVisible!.$1, lessThan(40));
      expect(
        find.byKey(const ValueKey('acp-sticky-user-prompt')),
        findsOneWidget,
      );

      // The rail's start reaches entry 0 cleanly across the reverse sliver.
      await jumpToChatStart(tester);
      await tester.pumpAndSettle();
      expect(
        controller.offset,
        closeTo(controller.position.minScrollExtent, 1),
      );
      expect(find.byKey(const ValueKey('seam-prompt-0')), findsOneWidget);
    },
  );

  testWidgets(
    'reveals specific chunks and entry starts when the center splits a virtualized entry',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final paragraphBody = List.filled(14, 'split history words').join(' ');
      final markdown = List.generate(
        100,
        (index) => 'split paragraph $index $paragraphBody',
      ).join('\n\n');
      final chunks = splitAcpMarkdownForVirtualization(markdown);
      expect(chunks.length, greaterThanOrEqualTo(4));
      final entries = <AcpTimelineEntry>[
        const AcpStatusEntry(id: 'before-split', message: 'before'),
        AcpAssistantMessageEntry(id: 'split-reply', markdown: markdown),
      ];
      Widget buildThread({
        AcpThreadSearchFocus? searchFocus,
        int unreadJumpSerial = 0,
      }) => wrap(
        SizedBox(
          height: 240,
          child: AcpMessageThread(
            controller: controller,
            followTail: true,
            entries: entries,
            searchFocus: searchFocus,
            unreadDivider: const AcpThreadUnreadDivider(
              entryIndex: 1,
              earlierHistoryUnavailable: false,
            ),
            unreadJumpSerial: unreadJumpSerial,
          ),
        ),
      );

      await tester.pumpWidget(buildThread());
      await tester.pump();
      await tester.pump();
      final finalChunkKey = ValueKey(
        'split-reply-markdown-part-${chunks.length - 1}',
      );
      expect(find.byKey(finalChunkKey), findsOneWidget);

      // Searching for an earlier chunk of the split entry must reveal that
      // exact chunk in the reverse sliver rather than falling back to the
      // forward sliver's final chunk.
      await tester.pumpWidget(
        buildThread(
          searchFocus: const AcpThreadSearchFocus(
            entryIndex: 1,
            childKey: 'split-reply-markdown-part-1',
            entryId: 'split-reply',
            serial: 1,
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey('split-reply-markdown-part-1')),
        findsOneWidget,
      );

      // An entry-only jump (unread divider) must land on the entry's first
      // chunk in the reverse sliver rather than the forward chunk.
      await tester.pumpWidget(buildThread(unreadJumpSerial: 1));
      await tester.pumpAndSettle(const Duration(milliseconds: 260));
      expect(find.byKey(const ValueKey('split-reply')), findsOneWidget);
      expect(find.byKey(const ValueKey('acp-unread-divider')), findsOneWidget);
    },
  );

  testWidgets(
    'seeks back into an unmounted forward target from a negative scroll offset',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 72; i++)
          AcpAssistantMessageEntry(
            id: 'seek-msg-$i',
            markdown: 'Entry $i\n\nBody line $i',
          ),
      ];
      Widget buildThread({AcpThreadSearchFocus? focus}) => wrap(
        SizedBox(
          height: 200,
          child: AcpMessageThread(
            controller: controller,
            followTail: true,
            entries: entries,
            searchFocus: focus,
          ),
        ),
      );

      await tester.pumpWidget(buildThread());
      await tester.pump();
      await tester.pump();
      // Scroll far into the reverse sliver so the forward target near the end
      // is unmounted while forwardSliver.constraints.scrollOffset is 0.
      controller.jumpTo(controller.position.minScrollExtent);
      await tester.pump();
      await tester.pump();
      expect(controller.offset, lessThan(-500));
      expect(find.byKey(const ValueKey('seek-msg-70')), findsNothing);

      await tester.pumpWidget(
        buildThread(
          focus: const AcpThreadSearchFocus(
            entryIndex: 70,
            childKey: 'seek-msg-70',
            entryId: 'seek-msg-70',
            serial: 1,
          ),
        ),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 260));
      expect(find.byKey(const ValueKey('seek-msg-70')), findsOneWidget);
      expect(controller.offset, greaterThan(0));
    },
  );

  testWidgets(
    'assigns chronological semantic indexes across earlier and forward slivers',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              footer: const SizedBox(height: 12),
              entries: [
                for (var i = 0; i < 200; i++)
                  AcpStatusEntry(id: 'sem-$i', message: 'status $i'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      int semanticIndexOf(String key) {
        final indexed = find
            .ancestor(
              of: find.byKey(ValueKey(key)),
              matching: find.byType(IndexedSemantics),
            )
            .first;
        return tester.widget<IndexedSemantics>(indexed).index;
      }

      // Forward sliver tail rows keep their chronological indexes (not 0..47)
      // and the trailing footer is not indexed as a transcript row.
      expect(semanticIndexOf('sem-199'), 199);
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('acp-message-thread-footer')),
          matching: find.byType(IndexedSemantics),
        ),
        findsNothing,
      );

      // Crossing the center seam yields contiguous chronological indexes:
      // 151 in the earlier sliver immediately before 152 in the forward sliver.
      controller.jumpTo(-80);
      await tester.pumpAndSettle();
      expect(semanticIndexOf('sem-151'), 151);
      expect(semanticIndexOf('sem-152'), 152);

      // The oldest row at the top of the reverse sliver has semantic index 0.
      for (var step = 0; step < 8; step++) {
        controller.jumpTo(controller.position.minScrollExtent);
        await tester.pump();
        if (find.byKey(const ValueKey('sem-0')).evaluate().isNotEmpty) break;
      }
      expect(find.byKey(const ValueKey('sem-0')), findsOneWidget);
      expect(semanticIndexOf('sem-0'), 0);
    },
  );

  testWidgets(
    'reindexes both slivers when lazy materialization refines the earlier child count',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      // Three 4,201-char lines total 12,603 chars (estimated as
      // ceil(12603/8192)=2 rows), while line-boundary splitting produces 3
      // separate chunks.
      final line = '${'word ' * 840}\n';
      final threeLineMarkdown = '$line$line$line';
      expect(
        splitAcpMarkdownForVirtualization(threeLineMarkdown),
        hasLength(3),
      );
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              entries: [
                AcpAssistantMessageEntry(
                  id: 'tricky-earlier',
                  markdown: threeLineMarkdown,
                ),
                for (var i = 0; i < 60; i++)
                  AcpStatusEntry(id: 'reindex-$i', message: 'status $i'),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Scroll up to materialize 'tricky-earlier' so the earlier count grows
      // from its estimate (14) to its exact count (15), triggering a reindex.
      for (var step = 0; step < 12; step++) {
        controller.jumpTo(controller.position.minScrollExtent);
        await tester.pump();
        if (find
            .byKey(const ValueKey('tricky-earlier'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      await tester.pump();

      expect(
        tester
            .widget<CustomScrollView>(find.byType(CustomScrollView))
            .semanticChildCount,
        63,
      );
      final firstIndexed = find
          .ancestor(
            of: find.byKey(const ValueKey('tricky-earlier')),
            matching: find.byType(IndexedSemantics),
          )
          .first;
      expect(tester.widget<IndexedSemantics>(firstIndexed).index, 0);

      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();
      final lastIndexed = find
          .ancestor(
            of: find.byKey(const ValueKey('reindex-59')),
            matching: find.byType(IndexedSemantics),
          )
          .first;
      expect(tester.widget<IndexedSemantics>(lastIndexed).index, 62);
    },
  );

  testWidgets(
    'replacing a split center entry with a shorter one drops obsolete earlier chunks',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final paragraphBody = List.filled(
        14,
        'shrinkable history text',
      ).join(' ');
      final longMarkdown = List.generate(
        90,
        (index) => 'shrinkable paragraph $index $paragraphBody',
      ).join('\n\n');
      final entries = ValueNotifier<List<AcpTimelineEntry>>([
        const AcpStatusEntry(id: 'before-shrink', message: 'before'),
        AcpAssistantMessageEntry(id: 'shrink-entry', markdown: longMarkdown),
      ]);
      addTearDown(entries.dispose);

      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: ValueListenableBuilder<List<AcpTimelineEntry>>(
              valueListenable: entries,
              builder: (_, current, _) => AcpMessageThread(
                controller: controller,
                followTail: true,
                entries: current,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Replace the split entry with a single-chunk version.
      entries.value = const [
        AcpStatusEntry(id: 'before-shrink', message: 'before'),
        AcpAssistantMessageEntry(id: 'shrink-entry', markdown: 'Short now'),
      ];
      await tester.pump();
      await tester.pump();

      expect(find.byKey(const ValueKey('shrink-entry')), findsOneWidget);
      expect(find.text('Short now', findRichText: true), findsOneWidget);
      expect(
        find.byKey(const ValueKey('shrink-entry-markdown-part-1')),
        findsNothing,
      );
      expect(
        tester
            .widget<CustomScrollView>(find.byType(CustomScrollView))
            .semanticChildCount,
        2,
      );
    },
  );

  testWidgets(
    'live-follow remount ignores an old scroll anchor and uses the current tail',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      AcpThreadScrollAnchor? reportedAnchor;
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              initialScrollAnchor: const AcpThreadScrollAnchor(
                entryId: 'remount-0',
                childKey: 'remount-0',
              ),
              onReaderMoved: (row, _) => reportedAnchor = row,
              entries: [
                for (var i = 0; i < 120; i++)
                  AcpStatusEntry(id: 'remount-$i', message: 'status $i'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(reportedAnchor?.entryId, isNot('remount-0'));
      expect(find.byKey(const ValueKey('remount-119')), findsOneWidget);
      expect(find.byKey(const ValueKey('remount-0')), findsNothing);
    },
  );

  testWidgets(
    'growing the viewport far into negative offsets keeps visible history steady',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final height = ValueNotifier<double>(240);
      addTearDown(height.dispose);
      final followTail = ValueNotifier<bool>(true);
      addTearDown(followTail.dispose);
      await tester.pumpWidget(
        wrap(
          ValueListenableBuilder<double>(
            valueListenable: height,
            builder: (_, currentHeight, _) => ValueListenableBuilder<bool>(
              valueListenable: followTail,
              builder: (_, following, _) => Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  height: currentHeight,
                  child: AcpMessageThread(
                    controller: controller,
                    followTail: following,
                    entries: [
                      for (var i = 0; i < 100; i++)
                        AcpStatusEntry(id: 'neg-grow-$i', message: 'status $i'),
                      AcpThoughtEntry(
                        id: 'neg-thought',
                        markdown: 'reasoning ' * 5000,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Leave live-follow and scroll far into negative offsets so reverse
      // child 0 is unmounted while the forward tail is ~268 px tall.
      followTail.value = false;
      await tester.pump();
      controller.jumpTo(-1200);
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(-1200, 1));
      final before = chatRowsOnScreen(tester);

      // Grow the viewport taller than the forward sliver (as closing the
      // keyboard does); promotion must defer while reverse child 0 is unmounted
      // so the center anchor does not move without an offset correction.
      height.value = 600;
      await tester.pumpAndSettle();
      final after = chatRowsOnScreen(tester);
      for (final MapEntry(key: row, value: top) in before.entries) {
        expect(after[row], closeTo(top + 360, 0.5), reason: row);
      }
      expect(controller.offset, closeTo(-1200 - 360, 1));
    },
  );

  testWidgets('Run this only appears on completed agent Bash blocks', (
    tester,
  ) async {
    final inserted = <String>[];
    Future<void> show(AcpStreamStatus status, {bool readOnly = false}) async {
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'user',
                parts: const [AcpTextPart('```bash\npwd\n```')],
              ),
              AcpAssistantMessageEntry(
                id: 'answer',
                markdown: '```text\nls\n```\n\n```bash\n  \n```\n\n```Bash\nls -l\n```',
                status: status,
              ),
            ],
            onInsertCommand: readOnly ? null : inserted.add,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await show(AcpStreamStatus.streaming);
    expect(findTooltip('Run this'), findsNothing);
    await show(AcpStreamStatus.complete);
    expect(find.text('Run this'), findsNothing);
    expect(findTooltip('Run this'), findsOneWidget);
    expect(find.byIcon(Icons.terminal_rounded), findsOneWidget);
    expect(findTooltip('Copy code'), findsNWidgets(4));
    await tester.tap(findTooltip('Run this'));
    expect(inserted, ['ls -l']);
    await show(AcpStreamStatus.complete, readOnly: true);
    expect(findTooltip('Run this'), findsNothing);
  });

  testWidgets('a split Bash fence stages every row from one header', (
    tester,
  ) async {
    final code =
        'echo start\n# ${'x' * kAcpMarkdownVirtualChunkChars}\necho end';
    final inserted = <String>[];
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpAssistantMessageEntry(
              id: 'script',
              markdown: '```bash\n$code\n```',
            ),
          ],
          onInsertCommand: inserted.add,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AcpCodeBlock), findsAtLeastNWidgets(2));
    expect(findTooltip('Run this'), findsOneWidget);
    await tester.tap(findTooltip('Run this'));
    expect(inserted, [code]);
  });

  testWidgets('one long Markdown fence has one header and copies every row', (
    tester,
  ) async {
    final table = [
      for (var i = 0; i < 9; i++) '| $i | `main` | ${'long column ' * 74}|',
      for (var i = 9; i < 15; i++) '| $i | `main` | short |',
    ].join('\n');
    final clipboard = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    String? copied;
    Future<void> showTable(String content, AcpStreamStatus status) async {
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpAssistantMessageEntry(
                id: 'table',
                markdown: 'Review\n\n```markdown\n$content',
                status: status,
              ),
            ],
            onCopyCode: (value) => copied = value,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await showTable(table, AcpStreamStatus.streaming);
    expect(find.text('markdown'), findsOneWidget);
    final complete = '$table\n| 15 | last | row |';
    await showTable('$complete\n```\n\nDone', AcpStreamStatus.complete);
    expect(find.text('Review'), findsOneWidget);
    expect(find.text('Done'), findsOneWidget);
    expect(find.text('markdown'), findsOneWidget);
    expect(findTooltip('Copy code'), findsOneWidget);
    // Both halves are still lazy transcript rows. Their text meets without
    // a gap, and dragging either half keeps the columns aligned.
    final views = find.descendant(
      of: find.byType(AcpCodeBlock),
      matching: find.byType(SingleChildScrollView),
    );
    expect(views, findsNWidgets(2));
    expect(tester.getBottomLeft(views.first), tester.getTopLeft(views.last));
    await tester.timedDrag(
      views.last,
      const Offset(-140, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();
    final offsets = tester
        .widgetList<SingleChildScrollView>(views)
        .map((view) => view.controller!.offset);
    expect(offsets.first, greaterThan(0));
    expect(offsets.last, offsets.first);
    await tester.tap(findTooltip('Copy code'));
    await tester.pump();
    expect(clipboard, [complete]);
    expect(copied, complete);
    await tester.pump(const Duration(seconds: 2));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'growing a fence keeps the columns in view and clamps an edge drag',
    (tester) async {
      final row = '| ${'column ' * 80}|\n';
      Future<void> show(int count) async {
        await tester.pumpWidget(
          wrap(
            AcpMessageThread(
              entries: [
                AcpAssistantMessageEntry(
                  id: 'growing',
                  markdown: 'Intro\n\n```markdown\n${row * count}',
                  status: AcpStreamStatus.streaming,
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final views = find.descendant(
        of: find.byType(AcpCodeBlock),
        matching: find.byType(SingleChildScrollView),
      );
      Iterable<double> offsets() => tester
          .stateList<ScrollableState>(
            find.descendant(of: views, matching: find.byType(Scrollable)),
          )
          .where((state) => state.position.axis == Axis.horizontal)
          .map((state) => state.position.pixels);
      await show(12);
      expect(views, findsOneWidget);
      await tester.timedDrag(
        views.first,
        const Offset(-140, 0),
        const Duration(milliseconds: 300),
      );
      await tester.pumpAndSettle();
      final before = offsets().first;
      expect(before, greaterThan(0));
      await show(18);
      expect(views, findsNWidgets(2));
      expect(offsets(), [before, before]);

      final gesture = await tester.startGesture(tester.getCenter(views.last));
      await gesture.moveBy(const Offset(50, 0));
      await gesture.moveBy(Offset(before + 100, 0));
      await tester.pump();
      expect(offsets(), [0, 0]);
      await gesture.up();
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  for (final panFirst in [false, true]) {
    testWidgets(
      'only the open fence inherits its pan after long prose (pan first: $panFirst)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 1500));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final row = '| ${'column ' * 80}|\n';
        final intro = '${'More detail. ' * 750}\n\n```text\n${row * 5}```\n';
        Future<void> show(int count) async {
          await tester.pumpWidget(
            wrap(
              AcpMessageThread(
                followTail: true,
                entries: [
                  AcpAssistantMessageEntry(
                    id: 'after-prose',
                    markdown: '$intro```text\n${row * count}',
                    status: AcpStreamStatus.streaming,
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        Iterable<ScrollPosition> positions() => tester
            .stateList<ScrollableState>(
              find.descendant(
                of: find.byType(AcpCodeBlock),
                matching: find.byType(Scrollable),
              ),
            )
            .map((state) => state.position)
            .where((position) => position.axis == Axis.horizontal);
        await show(5);
        expect(positions(), hasLength(2));
        (panFirst ? positions().first : positions().last).jumpTo(100);
        await tester.pumpAndSettle();
        await show(18);
        expect(positions().last.pixels, panFirst ? 0 : 100);
      },
    );
  }

  testWidgets('a code fence in a long plan has no gap between rows', (
    tester,
  ) async {
    final row = '| ${'column ' * 80}|\n';
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpPlanEntry(
              id: 'plan',
              plan: AcpPlan(markdown: '```markdown\n${row * 18}```'),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final views = find.descendant(
      of: find.byType(AcpCodeBlock),
      matching: find.byType(SingleChildScrollView),
    );
    expect(views, findsNWidgets(2));
    expect(tester.getBottomLeft(views.first), tester.getTopLeft(views.last));
  });

  testWidgets(
    'a long fence restores its pan and remeasures at a smaller scale',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      var entries = [
        AcpAssistantMessageEntry(
          id: 'wide',
          markdown: '```text\n${'long row ' * 905}\n${'short\n' * 16}```',
        ),
        AcpAssistantMessageEntry(id: 'next', markdown: 'more text\n\n' * 200),
      ];
      Future<void> show(double scale) async {
        await tester.pumpWidget(
          wrap(
            MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: AcpMessageThread(entries: entries, controller: controller),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final views = find.descendant(
        of: find.byType(AcpCodeBlock),
        matching: find.byType(SingleChildScrollView),
      );
      ScrollController horizontal() =>
          tester.widget<SingleChildScrollView>(views.first).controller!;
      await show(1.5);
      final wide = horizontal().position.maxScrollExtent;
      horizontal().jumpTo(200);
      await tester.pumpAndSettle();
      controller.jumpTo(3500);
      await tester.pumpAndSettle();
      expect(views, findsNothing);
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(horizontal().offset, 200);
      await show(1);
      expect(horizontal().position.maxScrollExtent, lessThan(wide * 0.8));
      expect(
        tester
            .widgetList<SingleChildScrollView>(views)
            .map((v) => v.controller!.offset),
        [200, 200],
      );

      // The entry and opening fence stay in place, but the widest line is gone.
      entries = [
        AcpAssistantMessageEntry(
          id: 'wide',
          markdown: '```text\n${'short row\n' * 850}```',
        ),
        entries.last,
      ];
      await show(1);
      expect(horizontal().position.maxScrollExtent, 0);
    },
  );

  final words = List.filled(20, 'words').join(' ');
  for (final (what, block) in [
    ('list', (int i) => '- item $i with [a link](/$i), `code` and $words\n'),
    ('table', (int i) => i == 0 ? '| a |\n|---|\n' : '| cell $i $words |\n'),
    (
      'fence after a list',
      (int i) => i < 9 ? '- item $i\n' : _codeLine(i, 9, ''),
    ),
    (
      'fence in an item',
      (int i) => i < 9 ? '- item $i\n' : _codeLine(i, 9, '  '),
    ),
  ]) {
    testWidgets('a $what that streams past the split looks as if it were new', (
      tester,
    ) async {
      const size = Size(800, 5000);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      // The reply shortly before the split, at it and after it, each with a
      // line that has only started.
      final replies = <String>[];
      final source = StringBuffer();
      for (var i = 0; replies.length < 3; i++) {
        source.write(block(i));
        if (source.length >
            kAcpMarkdownVirtualChunkChars + 400 * (replies.length - 1)) {
          replies.add('$source${block(i + 1).substring(0, 6)}');
        }
      }
      Future<List<Object>> shown(Key key, String markdown) async {
        await tester.pumpWidget(
          wrap(
            AcpMessageThread(
              key: key,
              entries: [
                AcpAssistantMessageEntry(
                  id: 'reply',
                  markdown: markdown,
                  status: AcpStreamStatus.streaming,
                ),
              ],
            ),
            size: size,
          ),
        );
        await tester.pump(const Duration(seconds: 1));
        return [
          for (final text in tester.widgetList<EditableText>(
            find.byType(EditableText),
          ))
            (tester.getRect(find.byWidget(text)), text.controller.text),
          for (final block in tester.widgetList<AcpCodeBlock>(
            find.byType(AcpCodeBlock),
          ))
            block.code,
        ];
      }

      const grown = ValueKey('grown');
      final streamed = [for (final reply in replies) await shown(grown, reply)];
      expect(find.byType(AcpMarkdown), findsAtLeastNWidgets(2));
      for (final (i, reply) in replies.indexed) {
        expect(streamed[i], isNotEmpty);
        expect(streamed[i], await shown(UniqueKey(), reply));
      }
    });
  }

  testWidgets('keeps long transcripts lazy', (tester) async {
    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 200,
          child: AcpMessageThread(
            entries: [
              for (var index = 0; index < 200; index++)
                AcpStatusEntry(id: 'status-$index', message: 'status $index'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('status-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('status-199')), findsNothing);
  });

  testWidgets('virtualizes one oversized assistant response', (tester) async {
    final markdown = List.generate(
      600,
      (index) =>
          'Paragraph **$index** with enough content to resemble a long response.',
    ).join('\n\n');
    final chunks = splitAcpMarkdownForVirtualization(markdown);

    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 240,
          child: AcpMessageThread(
            entries: [
              AcpAssistantMessageEntry(id: 'long-response', markdown: markdown),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('long-response')), findsOneWidget);
    expect(
      find.byKey(ValueKey('long-response-markdown-part-${chunks.length - 1}')),
      findsNothing,
    );
  });

  testWidgets(
    'a collapsed thought at the end leaves earlier messages scrollable',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 240,
            child: AcpMessageThread(
              controller: controller,
              followTail: true,
              entries: [
                for (var i = 0; i < 80; i++)
                  AcpStatusEntry(id: 'prior-$i', message: 'Earlier message $i'),
                AcpThoughtEntry(id: 'thought', markdown: 'reasoning ' * 5000),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.position.maxScrollExtent, greaterThan(0));
      final tail = controller.offset;
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 200));
      await tester.pump();
      expect(controller.offset, lessThan(tail));
    },
  );

  group('an image loading above the viewport', () {
    setUp(clearAcpInlineImageCache);

    late Map<String, Completer<Uint8List?>> pending;

    Future<Uint8List?> resolve(AcpImageContent image) =>
        pending.putIfAbsent(image.uri!, Completer<Uint8List?>.new).future;

    Finder reading() =>
        find.textContaining('Reading line', findRichText: true).first;

    Future<ScrollController> pumpThread(
      WidgetTester tester, {
      String shots = '![shot](/tmp/shot.png)',
    }) async {
      pending = {};
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final below = List.generate(
        16,
        (index) => 'Paragraph $index under the screenshot.',
      ).join('\n\n');
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 600,
            child: AcpMessageThread(
              controller: controller,
              imageResolver: resolve,
              entries: [
                AcpAssistantMessageEntry(
                  id: 'shots',
                  markdown: 'Screenshot:\n\n$shots\n\n$below',
                ),
                AcpAssistantMessageEntry(
                  id: 'later',
                  markdown: [
                    'Reading line.',
                    for (var index = 0; index < 40; index++)
                      'Later paragraph $index.',
                  ].join('\n\n'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(pending, isNotEmpty);
      // Scroll the screenshots' placeholders out above the viewport.
      final shotBottom = tester
          .getBottomLeft(find.byType(AcpInlineImage).first)
          .dy;
      final threadTop = tester.getTopLeft(find.byType(AcpMessageThread)).dy;
      controller.jumpTo(shotBottom - threadTop + 40);
      await tester.pump();
      for (final shot in find.byType(AcpInlineImage).evaluate()) {
        final box = shot.renderObject! as RenderBox;
        expect(
          box.localToGlobal(Offset(0, box.size.height)).dy,
          lessThan(threadTop),
        );
      }
      return controller;
    }

    testWidgets('keeps the reader\'s place when it loads', (tester) async {
      await pumpThread(tester);
      final before = tester.getTopLeft(reading()).dy;

      pending['/tmp/shot.png']!.complete(buildTestPng(400, 800));
      for (var frame = 0; frame < 6; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(
        tester.getSize(find.byType(AcpInlineImage)).height,
        moreOrLessEquals(260),
      );
      expect(tester.getTopLeft(reading()).dy, moreOrLessEquals(before));
    });

    testWidgets('keeps the reader\'s place when it loads beside a taller '
        'one', (tester) async {
      // Images in one paragraph share a line, so the shorter one moves
      // nothing after it when it loads.
      await pumpThread(
        tester,
        shots: '![tall](/tmp/tall.png) ![short](/tmp/short.png)',
      );
      expect(
        pending.keys,
        unorderedEquals(['/tmp/tall.png', '/tmp/short.png']),
      );
      pending['/tmp/tall.png']!.complete(buildTestPng(100, 400));
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final before = tester.getTopLeft(reading()).dy;
      final images = find.byType(AcpInlineImage);
      final tall = tester.getRect(images.first);
      expect(tester.getSize(images.last).height, lessThan(tall.height));

      // From the 120 px placeholder to 200 px, still shorter than its
      // neighbour, so the line keeps its height.
      pending['/tmp/short.png']!.complete(buildTestPng(200, 200));
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(tester.getSize(images.last), const Size(200, 200));
      expect(tester.getRect(images.first), tall);
      expect(tester.getTopLeft(reading()).dy, moreOrLessEquals(before));
    });

    testWidgets('keeps the reader\'s place inside the last message', (
      tester,
    ) async {
      pending = {};
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 600,
            child: AcpMessageThread(
              controller: controller,
              imageResolver: resolve,
              entries: [
                AcpAssistantMessageEntry(
                  id: 'last',
                  markdown: [
                    'Screenshot:',
                    '![shot](/tmp/shot.png)',
                    for (var index = 0; index < 50; index++)
                      'Paragraph $index under the screenshot.',
                    'Reading line.',
                    for (var index = 0; index < 30; index++)
                      'Closing paragraph $index.',
                  ].join('\n\n'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      final threadTop = tester.getTopLeft(find.byType(AcpMessageThread)).dy;
      // The reading line sits 200 px into the viewport, the screenshot far
      // above it, in the same message, with nothing after the message.
      controller.jumpTo(
        tester.getTopLeft(reading()).dy - threadTop - 200 + controller.offset,
      );
      await tester.pump();
      expect(
        tester.getBottomLeft(find.byType(AcpInlineImage)).dy,
        lessThan(threadTop),
      );
      final before = tester.getTopLeft(reading()).dy;

      pending['/tmp/shot.png']!.complete(buildTestPng(400, 800));
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }

      expect(
        tester.getSize(find.byType(AcpInlineImage)).height,
        moreOrLessEquals(260),
      );
      expect(tester.getTopLeft(reading()).dy, moreOrLessEquals(before));
    });

    testWidgets('keeps the dragged content under the finger', (tester) async {
      await pumpThread(tester);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(AcpMessageThread)),
      );
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump();
      final dragged = tester.getTopLeft(reading()).dy;

      pending['/tmp/shot.png']!.complete(buildTestPng(400, 800));
      await tester.pump();
      await tester.pump();
      expect(tester.getTopLeft(reading()).dy, moreOrLessEquals(dragged));

      await gesture.moveBy(const Offset(0, -20));
      await tester.pump();
      expect(tester.getTopLeft(reading()).dy, moreOrLessEquals(dragged - 20));
      await gesture.up();
      await tester.pump();
    });

    testWidgets('a drag up from the end through many images stays with the '
        'finger', (tester) async {
      // The transcript in the report: screenshots in several messages that
      // load, unmount and mount again while the reader drags up from the end.
      final requests = <String, Completer<Uint8List?>>{};
      final sizes = <String, (int, int)>{};
      Future<Uint8List?> resolveAgain(AcpImageContent image) {
        final completer = Completer<Uint8List?>();
        requests[image.uri!] = completer;
        return completer.future;
      }

      final entries = <AcpTimelineEntry>[];
      for (var message = 0; message < 4; message++) {
        final parts = <String>['Message $message start.'];
        for (var image = 0; image < 3; image++) {
          final uri = '/tmp/m$message-i$image.png';
          sizes[uri] = (300 + 97 * image, 200 + 211 * ((message + image) % 4));
          parts
            ..add('![shot $message $image]($uri)')
            ..add('Paragraph $message.$image after the shot.');
        }
        entries.add(
          AcpAssistantMessageEntry(
            id: 'm$message',
            markdown: parts.join('\n\n'),
          ),
        );
      }
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        wrap(
          SizedBox(
            height: 600,
            child: AcpMessageThread(
              controller: controller,
              imageResolver: resolveAgain,
              entries: entries,
            ),
          ),
        ),
      );
      await tester.pump();
      for (var frame = 0; frame < 12; frame++) {
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pump();
      }
      final thread = tester.getRect(find.byType(AcpMessageThread));

      // Loads only images out of view, so every visible line must move with
      // the finger alone.
      void loadImagesOutOfView() {
        for (final element in find.byType(AcpInlineImage).evaluate()) {
          final uri = (element.widget as AcpInlineImage).image.uri!;
          final request = requests[uri];
          if (request == null || request.isCompleted) continue;
          final box = element.renderObject! as RenderBox;
          final top = box.localToGlobal(Offset.zero).dy;
          if (top + box.size.height < thread.top || top > thread.bottom) {
            final (width, height) = sizes[uri]!;
            request.complete(buildTestPng(width, height));
          }
        }
      }

      Map<String, double> visibleParagraphs() => {
        for (final element
            in find.textContaining('Paragraph', findRichText: true).evaluate())
          if (element.widget case EditableText(:final controller))
            if ((element.renderObject! as RenderBox).localToGlobal(Offset.zero)
                case Offset(:final dy)
                when dy > thread.top + 40 && dy < thread.bottom - 40)
              controller.text: dy,
      };

      final gesture = await tester.startGesture(thread.center);
      await gesture.moveBy(const Offset(0, 30));
      await tester.pump();
      var loadsWhileDragging = 0;
      var checked = 0;
      // Nothing is pumped between one frame's check and the next drag.
      var before = visibleParagraphs();
      for (var frame = 0; frame < 200; frame++) {
        final loaded = requests.values.where((r) => r.isCompleted).length;
        loadImagesOutOfView();
        if (requests.values.where((r) => r.isCompleted).length > loaded) {
          loadsWhileDragging++;
        }
        await gesture.moveBy(const Offset(0, 12));
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 1));
        final after = visibleParagraphs();
        for (final MapEntry(:key, :value) in before.entries) {
          final moved = after[key];
          if (moved == null) continue;
          checked++;
          expect(
            moved - value,
            moreOrLessEquals(12, epsilon: 0.01),
            reason: 'frame $frame: "$key" moved ${moved - value}',
          );
        }
        if (controller.offset <= controller.position.minScrollExtent) break;
        before = after;
      }
      await gesture.up();
      expect(loadsWhileDragging, greaterThan(4));
      expect(checked, greaterThan(100));
      for (final request in requests.values) {
        if (!request.isCompleted) request.complete(null);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('underfilled last-image tail remains scrollable', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final prose = List.generate(
      1200,
      (index) => 'Earlier paragraph $index with enough text to wrap.',
    ).join('\n\n');
    final payload = List.filled(30000, 'A').join();
    final markdown = '$prose\n\n![last image](data:image/png;base64,$payload)';
    var followTail = true;
    late StateSetter setThreadState;

    await tester.pumpWidget(
      wrap(
        SizedBox(
          height: 700,
          child: StatefulBuilder(
            builder: (context, setState) {
              setThreadState = setState;
              return AcpMessageThread(
                controller: controller,
                followTail: followTail,
                entries: [
                  AcpAssistantMessageEntry(
                    id: 'image-tail',
                    markdown: markdown,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    for (
      var attempt = 0;
      attempt < 12 &&
          (!controller.hasClients || controller.position.maxScrollExtent <= 0);
      attempt++
    ) {
      await tester.pump();
    }

    expect(controller.position.maxScrollExtent, greaterThan(0));
    setThreadState(() => followTail = false);
    await tester.pump();
    final before = controller.offset;

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pump();
    expect(controller.offset, lessThan(before));

    for (var frame = 0; frame < 6; frame++) {
      await tester.pump();
    }
    expect(
      controller.offset,
      lessThan(before),
      reason:
          'late image layout must not snap a manual scroll back to the tail',
    );
  });

  testWidgets('virtualizes one full-screen user diagnostics prompt', (
    tester,
  ) async {
    final diagnostics = List.generate(
      9000,
      (index) => 'diagnostic line $index: state and timing details',
    ).join('\n');
    final chunks = splitAcpPromptForVirtualization(diagnostics).chunks;

    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 320,
          height: 240,
          child: AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'long-user-prompt',
                parts: [AcpTextPart(diagnostics)],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('long-user-prompt')), findsOneWidget);
    expect(
      find.byKey(ValueKey('long-user-prompt-user-part-${chunks.length - 1}')),
      findsNothing,
    );

    // Expanding still virtualizes across chunks instead of mounting all 9000
    // lines at once.
    await tester.tap(
      find.byKey(const ValueKey('acp-user-text-toggle-long-user-prompt-0')),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('long-user-prompt')), findsOneWidget);
    expect(
      find.byKey(ValueKey('long-user-prompt-user-part-${chunks.length - 1}')),
      findsNothing,
    );
  });

  testWidgets(
    'collapses large pasted user text with full copy and expands without seams',
    (tester) async {
      final largePaste = List.generate(
        60,
        (index) =>
            '2026-12-05T18:55:${index.toString().padLeft(2, '0')}Z DEBUG '
            'acp.transport payload_line_$index details=enabled',
      ).join('\n');
      final chunks = splitAcpPromptForVirtualization(largePaste).chunks;
      expect(chunks.length, greaterThanOrEqualTo(3));

      final controller = ScrollController();
      addTearDown(controller.dispose);
      String? copiedText;
      String? copiedLabel;

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 600,
            child: AcpMessageThread(
              controller: controller,
              entryActions: AcpEntryActions(
                onCopy: (text, label) {
                  copiedText = text;
                  copiedLabel = label;
                },
              ),
              entries: [
                AcpUserPromptEntry(
                  id: 'paste-prompt',
                  parts: [
                    const AcpTextPart('Why did Android back break?'),
                    AcpTextPart(largePaste),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Typed text stays inline; the large pasted part starts collapsed.
      expect(find.text('Why did Android back break?'), findsOneWidget);
      expect(find.textContaining('60 lines ·'), findsOneWidget);
      expect(find.textContaining('payload_line_59'), findsNothing);

      // Collapsed copy button meets accessibility touch-target minimums.
      final collapsedCopyFinder = find.byKey(
        const ValueKey('acp-user-text-copy-paste-prompt-1'),
      );
      final collapsedCopySize = tester.getSize(collapsedCopyFinder);
      expect(collapsedCopySize.width, greaterThanOrEqualTo(48));
      expect(collapsedCopySize.height, greaterThanOrEqualTo(48));

      // Copy button copies the full pasted payload without expanding.
      await tester.tap(collapsedCopyFinder);
      await tester.pump();
      expect(copiedText, largePaste);
      expect(copiedLabel, 'Text');
      expect(find.textContaining('payload_line_59'), findsNothing);

      // Tapping the collapsed block expands it into seamless virtual segments.
      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-toggle-paste-prompt-1')),
      );
      await tester.pump();

      final expandedCopySize = tester.getSize(
        find.byKey(const ValueKey('acp-user-text-copy-paste-prompt-1')),
      );
      expect(expandedCopySize.width, greaterThanOrEqualTo(48));
      expect(expandedCopySize.height, greaterThanOrEqualTo(48));

      Finder bubbleBoxOf(Key childKey) => find
          .descendant(
            of: find.byKey(childKey),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is DecoratedBox &&
                  widget.decoration is ShapeDecoration &&
                  (widget.decoration as ShapeDecoration).shape
                      is AcpUserPromptBubbleShape,
            ),
          )
          .first;

      AcpUserPromptBubbleShape shapeOf(Key childKey) {
        final box = tester.widget<DecoratedBox>(bubbleBoxOf(childKey));
        return (box.decoration as ShapeDecoration).shape
            as AcpUserPromptBubbleShape;
      }

      final firstShape = shapeOf(const ValueKey('paste-prompt'));
      final chunk0Shape = shapeOf(const ValueKey('paste-prompt-user-p1'));
      expect(firstShape.paintTop, isTrue);
      expect(firstShape.paintBottom, isFalse);
      expect(chunk0Shape.paintTop, isFalse);
      expect(chunk0Shape.paintBottom, isFalse);

      // Short intro segment and expanded header segment share identical left
      // and right bubble edges.
      final firstBubbleRect = tester.getRect(
        bubbleBoxOf(const ValueKey('paste-prompt')),
      );
      final chunk0BubbleRect = tester.getRect(
        bubbleBoxOf(const ValueKey('paste-prompt-user-p1')),
      );
      expect(chunk0BubbleRect.left, closeTo(firstBubbleRect.left, 0.01));
      expect(chunk0BubbleRect.right, closeTo(firstBubbleRect.right, 0.01));

      final chunk0Selectable = tester.widget<SelectableText>(
        find
            .descendant(
              of: find.byKey(const ValueKey('paste-prompt-user-p1')),
              matching: find.byType(SelectableText),
            )
            .first,
      );
      expect(
        chunk0Selectable.data ?? chunk0Selectable.textSpan!.toPlainText(),
        isNot(endsWith('\n')),
      );

      // Position the viewport right over the boundary between chunk 0 and
      // chunk 1 so both chunks are visible simultaneously.
      final initialChunk0Rect = tester.getRect(
        find.byKey(const ValueKey('paste-prompt-user-p1')),
      );
      controller.jumpTo(initialChunk0Rect.bottom - 300);
      await tester.pump();

      final chunk1Shape = shapeOf(const ValueKey('paste-prompt-user-p1-1'));
      expect(chunk1Shape.paintTop, isFalse);
      expect(chunk1Shape.paintBottom, isFalse);

      // Consecutive text chunks sit flush with aligned left/right edges.
      final chunk0Rect = tester.getRect(
        find.byKey(const ValueKey('paste-prompt-user-p1')),
      );
      final chunk1Rect = tester.getRect(
        find.byKey(const ValueKey('paste-prompt-user-p1-1')),
      );
      final chunk1BubbleRect = tester.getRect(
        bubbleBoxOf(const ValueKey('paste-prompt-user-p1-1')),
      );
      expect(chunk1Rect.top, closeTo(chunk0Rect.bottom, 0.01));
      expect(chunk1BubbleRect.left, closeTo(firstBubbleRect.left, 0.01));
      expect(chunk1BubbleRect.right, closeTo(firstBubbleRect.right, 0.01));

      // Scroll to the bottom of the expanded paste and verify the closing
      // border and footer collapse action.
      final footerFinder = find.byKey(
        const ValueKey('acp-user-text-collapse-footer-paste-prompt-1'),
      );
      await tester.scrollUntilVisible(
        footerFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      expect(find.textContaining('payload_line_59'), findsOneWidget);
      expect(tester.getSize(footerFinder).height, greaterThanOrEqualTo(48));
      final lastKey = ValueKey('paste-prompt-user-p1-${chunks.length - 1}');
      final lastShape = shapeOf(lastKey);
      expect(lastShape.paintTop, isFalse);
      expect(lastShape.paintBottom, isTrue);

      // Bottom footer collapses the expanded paste and brings the prompt back.
      await tester.tap(footerFinder);
      await tester.pumpAndSettle();
      expect(find.textContaining('payload_line_59'), findsNothing);
      expect(
        find.byKey(const ValueKey('paste-prompt-user-p1-1')),
        findsNothing,
      );
      expect(find.text('Why did Android back break?'), findsOneWidget);
    },
  );

  testWidgets(
    'aligns bubble borders across short intro and narrow middle paste chunks',
    (tester) async {
      final shortLinesPaste = List.generate(
        500,
        (index) => 'x$index',
      ).join('\n');
      expect(shortLinesPaste.length, greaterThan(kAcpTextVirtualChunkChars));
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 600,
            child: AcpMessageThread(
              controller: controller,
              entries: [
                AcpUserPromptEntry(
                  id: 'narrow-chunks',
                  parts: [
                    const AcpTextPart('hi'),
                    AcpTextPart(shortLinesPaste),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      Finder bubbleBoxOf(Key childKey) => find
          .descendant(
            of: find.byKey(childKey),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is DecoratedBox &&
                  widget.decoration is ShapeDecoration &&
                  (widget.decoration as ShapeDecoration).shape
                      is AcpUserPromptBubbleShape,
            ),
          )
          .first;

      // Collapsed: short intro and collapsed card have identical bubble bounds.
      final introCollapsed = tester.getRect(
        bubbleBoxOf(const ValueKey('narrow-chunks')),
      );
      final cardCollapsed = tester.getRect(
        bubbleBoxOf(const ValueKey('narrow-chunks-user-p1')),
      );
      expect(introCollapsed.left, closeTo(cardCollapsed.left, 0.01));
      expect(introCollapsed.right, closeTo(cardCollapsed.right, 0.01));

      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-toggle-narrow-chunks-1')),
      );
      await tester.pump();

      final chunk1Finder = find.byKey(
        const ValueKey('narrow-chunks-user-p1-1'),
      );
      await tester.scrollUntilVisible(
        chunk1Finder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      final middleBubble = tester.getRect(
        bubbleBoxOf(const ValueKey('narrow-chunks-user-p1-1')),
      );
      expect(middleBubble.left, closeTo(cardCollapsed.left, 0.01));
      expect(middleBubble.right, closeTo(cardCollapsed.right, 0.01));
    },
  );

  testWidgets(
    'unsplit line-count paste renders bottom Show less footer with 48px target',
    (tester) async {
      final multilineShort = List.generate(
        28,
        (index) => 'row $index',
      ).join('\n');
      expect(multilineShort.length, lessThan(kAcpTextVirtualChunkChars));
      expect(shouldCollapseAcpUserText(multilineShort), isTrue);

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 340,
            height: 400,
            child: AcpMessageThread(
              entries: [
                AcpUserPromptEntry(
                  id: 'line-only-paste',
                  parts: [AcpTextPart(multilineShort)],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('row 27'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-toggle-line-only-paste-0')),
      );
      await tester.pump();

      final footerFinder = find.byKey(
        const ValueKey('acp-user-text-collapse-footer-line-only-paste-0'),
      );
      await tester.scrollUntilVisible(
        footerFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      expect(footerFinder, findsOneWidget);
      expect(tester.getSize(footerFinder).height, greaterThanOrEqualTo(48));
      expect(find.textContaining('row 27'), findsOneWidget);

      await tester.tap(footerFinder);
      await tester.pumpAndSettle();
      expect(find.textContaining('row 27'), findsNothing);
    },
  );

  testWidgets(
    'search focus highlights and reveals later parts beside a collapsed large paste',
    (tester) async {
      final hugePaste = List.generate(
        180,
        (index) =>
            '2026-12-05T18:55:$index DEBUG acp.transport filler_line_$index',
      ).join('\n');
      final secondPaste = [
        for (var i = 0; i < 23; i++) 'tail $i',
        'needle_in_second_paste',
      ].join('\n');
      expect(hugePaste.length, greaterThan(kAcpTextVirtualChunkChars));
      expect(secondPaste.length, lessThan(kAcpTextVirtualChunkChars));
      expect(shouldCollapseAcpUserText(secondPaste), isTrue);

      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(
          id: 'mixed-paste',
          parts: [
            const AcpTextPart('intro_needle_here'),
            AcpTextPart(hugePaste),
            AcpTextPart(secondPaste),
          ],
        ),
      ];
      final part2Match = searchAcpTranscript(
        entries,
        'needle_in_second_paste',
      ).matches.single;
      final part0Match = searchAcpTranscript(
        entries,
        'intro_needle_here',
      ).matches.single;
      expect(part2Match.childKey, 'mixed-paste-user-p2');
      expect(part0Match.childKey, 'mixed-paste');

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 340,
            height: 300,
            child: AcpMessageThread(
              entries: entries,
              searchFocus: AcpThreadSearchFocus(
                entryIndex: part2Match.entryIndex,
                childKey: part2Match.childKey,
                entryId: part2Match.entryId,
                serial: 1,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Part 2 expands and highlights while huge part 1 stays collapsed.
      expect(find.byKey(const ValueKey('mixed-paste-user-p2')), findsOneWidget);
      expect(find.textContaining('needle_in_second_paste'), findsOneWidget);
      expect(find.textContaining('filler_line_179'), findsNothing);
      final highlightInPart2 = find.descendant(
        of: find.byKey(const ValueKey('mixed-paste-user-p2')),
        matching: find.byKey(const ValueKey('acp-search-match-highlight')),
      );
      expect(highlightInPart2, findsOneWidget);
      final part2Rect = tester.getRect(
        find.byKey(const ValueKey('mixed-paste-user-p2')),
      );
      expect(part2Rect.top, lessThan(300));
      expect(part2Rect.bottom, greaterThan(0));

      // Searching a non-collapsible part highlights it without expanding pastes.
      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 340,
            height: 300,
            child: AcpMessageThread(
              entries: entries,
              searchFocus: AcpThreadSearchFocus(
                entryIndex: part0Match.entryIndex,
                childKey: part0Match.childKey,
                entryId: part0Match.entryId,
                serial: 2,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final highlightInPart0 = find.descendant(
        of: find.byKey(const ValueKey('mixed-paste')),
        matching: find.byKey(const ValueKey('acp-search-match-highlight')),
      );
      expect(highlightInPart0, findsOneWidget);
      expect(find.textContaining('filler_line_179'), findsNothing);
    },
  );

  testWidgets(
    'expanding a paste in earlier history keeps its header and opening lines visible',
    (tester) async {
      final multilinePaste = List.generate(
        45,
        (index) => 'older line $index',
      ).join('\n');
      expect(multilinePaste.length, lessThan(kAcpTextVirtualChunkChars));
      expect(shouldCollapseAcpUserText(multilinePaste), isTrue);

      final controller = ScrollController();
      addTearDown(controller.dispose);
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 6; i++)
          AcpAssistantMessageEntry(
            id: 'earlier-msg-$i',
            markdown: 'Earlier message $i\n\nSecond paragraph $i.',
          ),
        AcpUserPromptEntry(
          id: 'earlier-paste',
          parts: [AcpTextPart(multilinePaste)],
        ),
        for (var i = 0; i < 6; i++)
          AcpAssistantMessageEntry(
            id: 'later-msg-$i',
            markdown: 'Later message $i\n\nSecond paragraph $i.',
          ),
      ];

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 340,
            height: 360,
            child: AcpMessageThread(
              controller: controller,
              entries: entries,
              initialScrollAnchor: const AcpThreadScrollAnchor(
                entryId: 'later-msg-0',
                childKey: 'later-msg-0',
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Scroll up into the reverse-growing earlier sliver so the collapsed
      // paste right before the center anchor sits visibly in the viewport.
      final toggleFinder = find.byKey(
        const ValueKey('acp-user-text-toggle-earlier-paste-0'),
      );
      await tester.scrollUntilVisible(
        toggleFinder,
        -120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      // Ensure the collapsed header is inside the viewport before expanding.
      controller.jumpTo(controller.offset - 80);
      await tester.pump();

      final beforeRect = tester.getRect(toggleFinder);
      expect(beforeRect.top, greaterThanOrEqualTo(0));
      expect(beforeRect.bottom, lessThanOrEqualTo(360));

      await tester.tap(toggleFinder);
      await tester.pumpAndSettle();

      // Expanding in the reverse sliver keeps the header and first lines in view.
      expect(toggleFinder, findsOneWidget);
      final afterRect = tester.getRect(toggleFinder);
      expect(afterRect.top, greaterThanOrEqualTo(0));
      expect(afterRect.top, lessThan(360));
      expect(find.textContaining('older line 0'), findsOneWidget);
    },
  );

  testWidgets(
    'keyboard activation preserves focus across expand, header collapse, and footer collapse',
    (tester) async {
      final multilinePaste = List.generate(
        26,
        (index) => 'kbd line $index',
      ).join('\n');

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 900,
            child: AcpMessageThread(
              entries: [
                AcpUserPromptEntry(
                  id: 'kbd-paste',
                  parts: [AcpTextPart(multilinePaste)],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final toggleFinder = find.byKey(
        const ValueKey('acp-user-text-toggle-kbd-paste-0'),
      );
      final collapsedInkWell = tester.widget<InkWell>(toggleFinder);
      collapsedInkWell.focusNode!.requestFocus();
      await tester.pump();
      expect(collapsedInkWell.focusNode!.hasPrimaryFocus, isTrue);

      // Press Enter to expand: primary focus stays on the expanded header.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.textContaining('kbd line 25'), findsOneWidget);
      final expandedInkWell = tester.widget<InkWell>(toggleFinder);
      expect(expandedInkWell.focusNode!.hasPrimaryFocus, isTrue);

      // Press Enter again to collapse: primary focus returns to collapsed card.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.textContaining('kbd line 25'), findsNothing);
      expect(
        tester.widget<InkWell>(toggleFinder).focusNode!.hasPrimaryFocus,
        isTrue,
      );

      // Expand again, focus the bottom footer, and press Enter to collapse.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final footerInkWell = tester.widget<InkWell>(
        find.descendant(
          of: find.byKey(
            const ValueKey('acp-user-text-collapse-footer-kbd-paste-0'),
          ),
          matching: find.byType(InkWell),
        ),
      );
      footerInkWell.focusNode!.requestFocus();
      await tester.pump();
      expect(footerInkWell.focusNode!.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.textContaining('kbd line 25'), findsNothing);
      expect(
        tester.widget<InkWell>(toggleFinder).focusNode!.hasPrimaryFocus,
        isTrue,
      );
    },
  );

  testWidgets(
    'expanded paste header and footer do not overflow at narrow width and 2x text scale',
    (tester) async {
      final multilinePaste = List.generate(
        24,
        (index) => 'compact line $index',
      ).join('\n');

      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: SizedBox(
                width: 220,
                height: 600,
                child: AcpMessageThread(
                  entries: [
                    AcpUserPromptEntry(
                      id: 'narrow-paste',
                      parts: [AcpTextPart(multilinePaste)],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-toggle-narrow-paste-0')),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(
          const ValueKey('acp-user-text-collapse-footer-narrow-paste-0'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('reveals fading chevrons that jump between user messages', (
    tester,
  ) async {
    final controller = ScrollController();
    final diagnostics = List.generate(
      120,
      (index) => 'diagnostic line $index: state and timing details',
    ).join('\n');
    String response(String label) => List.generate(
      20,
      (index) => '$label response paragraph $index with enough text to wrap.',
    ).join('\n\n');
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 320,
          height: 240,
          child: AcpMessageThread(
            controller: controller,
            entries: [
              AcpUserPromptEntry(
                id: 'prompt-1',
                parts: [AcpTextPart(diagnostics)],
              ),
              AcpAssistantMessageEntry(
                id: 'answer-1',
                markdown: response('first'),
              ),
              AcpUserPromptEntry(
                id: 'prompt-2',
                parts: const [AcpTextPart('second prompt')],
              ),
              AcpAssistantMessageEntry(
                id: 'answer-2',
                markdown: response('second'),
              ),
              AcpUserPromptEntry(
                id: 'prompt-3',
                parts: const [AcpTextPart('third prompt')],
              ),
              AcpAssistantMessageEntry(
                id: 'answer-3',
                markdown: response('third'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(promptRailShows(tester), isFalse);
    expect(promptRailStops(tester), (count: 3, current: 0));

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
    await tester.pump();
    await tester.pump();
    expect(promptRailShows(tester), isTrue);

    await jumpToPromptStop(tester, 0);
    await tester.pumpAndSettle();
    expect(controller.offset, controller.position.minScrollExtent);
    expect(find.byKey(const ValueKey('prompt-1')), findsOneWidget);

    for (final stop in [1, 0, 2, 1]) {
      await jumpToPromptStop(tester, stop);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('prompt-${stop + 1}')), findsOneWidget);
      expect(promptRailStops(tester), (count: 3, current: stop));
    }

    // Scrolling on moves the dot with the reader.
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 100));
    await tester.pumpAndSettle();
    expect(promptRailStops(tester).current, 0);

    await tester.pump(const Duration(seconds: 4));
    expect(promptRailShows(tester), isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('the prompt rail keeps its message as history is trimmed', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final controller = ScrollController();
    addTearDown(controller.dispose);
    // Three prompts from [first] on: each step drops the oldest and adds one.
    Future<void> pumpFrom(int first, {String text = 'prompt number'}) =>
        tester.pumpWidget(
          wrap(
            SizedBox(
              width: 320,
              height: 240,
              child: AcpMessageThread(
                controller: controller,
                entries: [
                  for (var n = first; n < first + 3; n += 1) ...[
                    AcpUserPromptEntry(
                      id: 'prompt-$n',
                      parts: [AcpTextPart('$text $n')],
                    ),
                    AcpAssistantMessageEntry(
                      id: 'answer-$n',
                      markdown: List.generate(
                        20,
                        (line) => 'answer $n line $line',
                      ).join('\n\n'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
    final rail = find.semantics.byLabel('Your messages');
    await pumpFrom(1);
    await tester.pump();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
    await tester.pumpAndSettle();
    await jumpToPromptStop(tester, 1);
    await tester.pumpAndSettle();
    expect(rail, isSemantics(value: 'Message 2 of 3: prompt number 2'));

    await pumpFrom(2);
    await tester.pumpAndSettle();
    expect(rail, isSemantics(value: 'Message 1 of 3: prompt number 2'));

    // A message can change in place.
    await pumpFrom(2, text: 'reworded prompt');
    expect(rail, isSemantics(value: 'Message 1 of 3: reworded prompt 2'));

    // At the start of the chat, the first dot names the next message as soon as
    // its own is gone.
    controller.jumpTo(controller.position.minScrollExtent);
    await tester.pumpAndSettle();
    await pumpFrom(3);
    expect(rail, isSemantics(value: 'Message 1 of 3: prompt number 3'));
    await tester.pump(const Duration(seconds: 4));
    semantics.dispose();
  });

  testWidgets('animates prompt jumps in their scroll direction', (
    tester,
  ) async {
    final controller = ScrollController();
    final response = List.generate(
      90,
      (index) => 'Response paragraph $index with enough text to wrap.',
    ).join('\n\n');
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 320,
          height: 240,
          child: AcpMessageThread(
            controller: controller,
            entries: [
              AcpUserPromptEntry(
                id: 'motion-prompt-1',
                parts: const [AcpTextPart('first motion prompt')],
              ),
              AcpAssistantMessageEntry(id: 'motion-answer', markdown: response),
              AcpUserPromptEntry(
                id: 'motion-prompt-2',
                parts: const [AcpTextPart('second motion prompt')],
              ),
            ],
          ),
        ),
        disableAnimations: false,
      ),
    );
    await tester.pump();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
    await tester.pump();
    await tester.pump();

    final downwardStart = controller.offset;
    await jumpToPromptStop(tester, 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(controller.offset, greaterThan(downwardStart));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('motion-prompt-2')), findsOneWidget);

    final upwardStart = controller.offset;
    await jumpToPromptStop(tester, 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(controller.offset, lessThan(upwardStart));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('motion-prompt-1')), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  for (final queued in [false, true]) {
    testWidgets(
      'renders Markdown and opens links in ${queued ? 'queued' : 'sent'} prompts',
      (tester) async {
        final links = <String>[];
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (_) async => null,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.pumpWidget(
          wrap(
            AcpMessageThread(
              entries: [
                AcpUserPromptEntry(
                  id: 'prompt',
                  queued: queued,
                  parts: const [
                    AcpTextPart(
                      'Check **this** in `lib/main.dart` and [the docs](https://example.com).\n\n'
                      '- Run tests\n\n'
                      '```dart\nvoid main() {}\n```',
                    ),
                  ],
                ),
              ],
              onTapLink: (_, href, _) => links.add(href!),
              onCopyCode: (code) => copied = code,
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (queued) {
          expect(find.byType(AcpCodeBlock), findsNothing);
          expect(
            find.textContaining('Check this in lib/main.dart and the docs.'),
            findsOneWidget,
          );
          await tester.tap(
            find.byKey(const ValueKey('acp-queued-stack-header')),
          );
          await tester.pumpAndSettle();
        }

        expect(
          find.text('Check this in lib/main.dart and the docs.'),
          findsOneWidget,
        );
        expect(find.text('Run tests'), findsOneWidget);
        expect(
          tester.widget<AcpCodeBlock>(find.byType(AcpCodeBlock)).language,
          'dart',
        );
        await tapSelectableSubstring(tester, 'lib/main.dart');
        await tester.pump();
        expect(resolveAcpMarkdownPath(links.single), 'lib/main.dart');
        await tapSelectableSubstring(tester, 'the docs');
        await tester.pump();
        expect(links.last, 'https://example.com');
        await tester.tap(findTooltip('Copy code'));
        await tester.pump();
        expect(copied, 'void main() {}');
        await tester.pump(const Duration(seconds: 2));
      },
    );
  }

  testWidgets(
    'keeps prompt code fenced across segments and copies the source',
    (tester) async {
      final line = 'x' * 1100;
      final source = '  ```text\n  $line\n  $line\n  ```';
      String? copied;
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(id: 'paste', parts: [AcpTextPart(source)]),
            ],
            entryActions: AcpEntryActions(onCopy: (text, _) => copied = text),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AcpCodeBlock), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-toggle-paste-0')),
      );
      await tester.pumpAndSettle();
      final blocks = tester.widgetList<AcpCodeBlock>(find.byType(AcpCodeBlock));
      expect(blocks.map((block) => block.language), ['text', 'text']);
      expect(blocks.map((block) => block.code), [line, line]);
      expect(findTooltip('Copy code'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('acp-user-text-copy-paste-0')),
      );
      await tester.pump();
      expect(copied, source);
    },
  );

  testWidgets(
    'keeps wrapped image syntax inside a longer prompt code fence literal',
    (tester) async {
      const code = '```\n![literal](data:image/\npng;base64,AAAA\nBBBB)';
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'literal',
                parts: const [AcpTextPart('````text\n$code\n````')],
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<AcpCodeBlock>(find.byType(AcpCodeBlock)).code, code);
      expect(find.byType(AcpInlineImage), findsNothing);
    },
  );

  testWidgets('keeps links tappable across a prompt chunk boundary', (
    tester,
  ) async {
    String? opened;
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(
              id: 'linked',
              parts: [AcpTextPart('${'x' * 2040} [the docs](a.md)')],
            ),
          ],
          onTapLink: (_, href, _) => opened = href,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('acp-user-text-toggle-linked-0')),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('acp-user-text-collapse-footer-linked-0')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tapSelectableSubstring(tester, 'the docs');
    await tester.pump();
    expect(opened, 'a.md');
  });

  testWidgets('resolves inline prompt images through the chat image resolver', (
    tester,
  ) async {
    final resolved = <String?>[];
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(
              id: 'diagram',
              parts: const [AcpTextPart('![diagram](/repo/diagram.png)')],
            ),
          ],
          imageResolver: (image) async {
            resolved.add(image.uri);
            return _pngBytes;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(resolved, ['/repo/diagram.png']);
    final image = tester.widget<AcpInlineImage>(find.byType(AcpInlineImage));
    expect(image.image.label, 'diagram');
  });

  testWidgets('preserves user prompt part order', (tester) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(
              id: 'u1',
              parts: [
                const AcpTextPart('first'),
                AcpImagePart(
                  AcpImageContent(bytes: _pngBytes, label: 'diagram'),
                ),
                const AcpTextPart('second'),
                const AcpResourcePart(
                  AcpResourceRef(uri: 'file:///a/main.dart'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    // The column of parts must appear top-to-bottom in the given order.
    final firstText = tester.getTopLeft(find.text('first')).dy;
    final image = tester.getTopLeft(find.byType(AcpInlineImage)).dy;
    final secondText = tester.getTopLeft(find.text('second')).dy;
    final chip = tester.getTopLeft(find.byType(AcpResourceChip)).dy;
    expect(firstText, lessThan(image));
    expect(image, lessThan(secondText));
    expect(secondText, lessThan(chip));
    expect(find.text('main.dart'), findsOneWidget);
    final promptTextFinder = find.widgetWithText(SelectableText, 'first');
    final promptText = tester.widget<SelectableText>(promptTextFinder);
    final bodyFamily = Theme.of(tester.element(promptTextFinder))
        .textTheme
        .bodyMedium
        ?.fontFamily;
    expect(promptText.style?.fontFamily, bodyFamily);
    expect(
      promptText.style?.fontFamily,
      isNot(FluttyTheme.monoStyle.fontFamily),
    );
  });

  testWidgets('shows queued prompt status visibly and semantically', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(
              id: 'queued',
              queued: true,
              parts: const [AcpTextPart('follow up')],
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
    expect(find.text('queued'), findsOneWidget);
    expect(find.text('follow up'), findsOneWidget);
    expect(find.text('Steer now'), findsNothing);
    final semantics = tester.getSemantics(
      find.byKey(const ValueKey('acp-queued-stack-header')),
    );
    expect(semantics.label, contains('Your message, queued'));
  });

  testWidgets(
    'keeps a single multi-line queued prompt compact until expanded',
    (tester) async {
      const longPrompt =
          'Line one of the queued prompt\n'
          'Line two with more detail\n'
          'Line three explaining the edge case\n'
          'Line four describing expected behavior\n'
          'Line five asking for tests\n'
          'Line six closing note';
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'queued-long',
                localMessageId: 'local-long',
                queued: true,
                parts: const [AcpTextPart(longPrompt)],
              ),
            ],
            onSteerQueuedPrompt: (_) {},
            onEditQueuedPrompt: (_) {},
            onCancelQueuedPrompt: (_) {},
          ),
        ),
      );
      await tester.pump();

      final collapsedHeight = tester
          .getRect(find.byType(AcpQueuedPromptStack))
          .height;
      expect(collapsedHeight, lessThanOrEqualTo(56));
      expect(find.text('Steer now'), findsNothing);
      expect(
        find.byKey(const ValueKey('acp-queued-stack-deck-1')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      final expandedHeight = tester
          .getRect(find.byType(AcpQueuedPromptStack))
          .height;
      expect(expandedHeight, greaterThan(collapsedHeight + 80));
      expect(find.text(longPrompt), findsOneWidget);
      expect(find.text('Steer now'), findsOneWidget);
    },
  );

  testWidgets(
    'collapses multiple queued messages into a single compact expandable stack',
    (tester) async {
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'q1',
                localMessageId: 'local-1',
                queued: true,
                parts: const [AcpTextPart('First follow up message')],
              ),
              AcpUserPromptEntry(
                id: 'q2',
                localMessageId: 'local-2',
                queued: true,
                parts: const [AcpTextPart('Second follow up message')],
              ),
              AcpUserPromptEntry(
                id: 'q3',
                localMessageId: 'local-3',
                queued: true,
                parts: const [AcpTextPart('Third follow up message')],
              ),
            ],
            onSteerQueuedPrompt: (_) {},
            onEditQueuedPrompt: (_) {},
            onCancelQueuedPrompt: (_) {},
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
      expect(find.text('3 queued'), findsOneWidget);
      expect(find.text('First follow up message'), findsOneWidget);
      expect(find.text('Second follow up message'), findsNothing);
      expect(find.text('Third follow up message'), findsNothing);
      expect(
        find.byKey(const ValueKey('acp-queued-stack-deck-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('acp-queued-stack-deck-2')),
        findsOneWidget,
      );

      final collapsedHeight = tester
          .getRect(find.byType(AcpQueuedPromptStack))
          .height;
      expect(collapsedHeight, lessThanOrEqualTo(64));

      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      expect(find.text('3 queued'), findsOneWidget);
      expect(find.text('First follow up message'), findsOneWidget);
      expect(find.text('Second follow up message'), findsOneWidget);
      expect(find.text('Third follow up message'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('acp-queued-stack-deck-1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('acp-queued-stack-deck-2')),
        findsNothing,
      );
      expect(find.text('Steer now'), findsNWidgets(3));

      // Collapse back down.
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      expect(find.text('Second follow up message'), findsNothing);
      expect(
        tester.getRect(find.byType(AcpQueuedPromptStack)).height,
        moreOrLessEquals(collapsedHeight, epsilon: 1),
      );
    },
  );

  testWidgets('keeps the live cursor above waiting prompts', (tester) async {
    const cursor = ValueKey('live cursor');
    final waiting = AcpUserPromptEntry(
      id: 'waiting',
      queued: true,
      parts: const [AcpTextPart('follow up')],
    );
    for (final showUsage in [false, true]) {
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              const AcpAssistantMessageEntry(id: 'reply', markdown: 'Working'),
              if (showUsage)
                const AcpUsageEntry(
                  id: 'usage',
                  usage: AcpUsage(contextUsedTokens: 10),
                ),
              waiting,
            ],
            footer: const SizedBox(key: cursor, height: 12),
          ),
        ),
      );
      expect(
        tester.getRect(find.byKey(cursor)).bottom,
        lessThan(tester.getRect(find.byType(AcpQueuedPromptStack)).top),
      );
    }
  });

  testWidgets(
    'keeps the live cursor visible directly above a collapsed multi-message '
    'queued stack',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      const cursor = ValueKey('live cursor');
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            controller: controller,
            followTail: true,
            entries: [
              for (var i = 0; i < 12; i++)
                AcpUserPromptEntry(
                  id: 'queued-$i',
                  queued: true,
                  parts: [AcpTextPart('Queued follow-up $i ${'x' * 200}')],
                ),
            ],
            footer: const SizedBox(key: cursor, height: 12),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('12 queued'), findsOneWidget);
      expect(find.byKey(cursor), findsOneWidget);
      expect(
        tester.getRect(find.byKey(cursor)).bottom,
        lessThanOrEqualTo(
          tester.getRect(find.byType(AcpQueuedPromptStack)).top,
        ),
      );
    },
  );

  testWidgets('Steer now targets only the selected queued message', (
    tester,
  ) async {
    String? steered;
    final entries = [
      AcpUserPromptEntry(id: 'sent', parts: const [AcpTextPart('first')]),
      AcpUserPromptEntry(
        id: 'msg-2',
        localMessageId: 'local-2',
        queued: true,
        parts: const [AcpTextPart('follow up')],
      ),
    ];
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: entries,
          onSteerQueuedPrompt: (id) => steered = id,
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();

    final button = find.widgetWithText(TextButton, 'Steer now');
    expect(button, findsOneWidget);
    expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
    final stack = find.byType(AcpQueuedPromptStack);
    final card = tester.getRect(stack);

    await tester.tap(button);
    expect(steered, 'local-2');
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: entries,
          onSteerQueuedPrompt: (id) => steered = id,
          canSteerQueuedPrompt: false,
          steeringMessageId: steered,
        ),
      ),
    );
    expect(find.text('steering…'), findsOneWidget);
    expect(button.hitTestable(), findsNothing);
    // Losing the button does not make the card jump.
    expect(
      tester.getRect(stack).height,
      moreOrLessEquals(card.height, epsilon: 1),
    );
  });

  group('queued item keeps its height when steering starts', () {
    final entries = [
      AcpUserPromptEntry(
        id: 'msg',
        localMessageId: 'local',
        queued: true,
        parts: const [AcpTextPart('follow up')],
      ),
    ];
    Widget thread({
      required double width,
      double textScale = 1,
      String? steering,
      bool withEditCancel = false,
    }) => MediaQuery(
      data: MediaQueryData(
        size: Size(width, 800),
        textScaler: TextScaler.linear(textScale),
        disableAnimations: true,
      ),
      child: MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: AcpMessageThread(
                entries: entries,
                // As AgentChatScreen wires it: the callback stays while a
                // steer is in flight, and Steer is disabled instead.
                onSteerQueuedPrompt: (_) {},
                canSteerQueuedPrompt: steering == null,
                steeringMessageId: steering,
                onEditQueuedPrompt: withEditCancel ? (_) {} : null,
                onCancelQueuedPrompt: withEditCancel ? (_) {} : null,
              ),
            ),
          ),
        ),
      ),
    );
    final stack = find.byType(AcpQueuedPromptStack);

    Future<void> expectSteadyWhenSteering(
      WidgetTester tester, {
      required double width,
      double textScale = 1,
      bool withEditCancel = false,
    }) async {
      final queued = tester.getRect(stack);
      await tester.pumpWidget(
        thread(
          width: width,
          textScale: textScale,
          steering: 'local',
          withEditCancel: withEditCancel,
        ),
      );
      expect(find.text('steering…').hitTestable(), findsOneWidget);
      expect(find.text('Steer now').hitTestable(), findsNothing);
      // Hidden from screen readers too, not only from taps.
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(find.semantics.byLabel('Steer now'), findsNothing);
      semantics.dispose();
      expect(
        tester.getRect(stack).height,
        moreOrLessEquals(queued.height, epsilon: 0.5),
      );
    }

    testWidgets('when expanded at a narrow width and large text', (
      tester,
    ) async {
      await tester.pumpWidget(thread(width: 220, textScale: 2));
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      await expectSteadyWhenSteering(tester, width: 220, textScale: 2);
    });

    testWidgets(
      'when expanded at a narrow width and large text with Edit and Cancel',
      (tester) async {
        await tester.pumpWidget(
          thread(width: 220, textScale: 2, withEditCancel: true),
        );
        await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await expectSteadyWhenSteering(
          tester,
          width: 220,
          textScale: 2,
          withEditCancel: true,
        );
      },
    );

    testWidgets('when collapsed and steering starts directly from composer', (
      tester,
    ) async {
      await tester.pumpWidget(thread(width: 340));
      await expectSteadyWhenSteering(tester, width: 340);
    });
  });

  testWidgets('other queued prompts keep a disabled Steer while one steers', (
    tester,
  ) async {
    final entries = [
      for (final id in ['a', 'b'])
        AcpUserPromptEntry(
          id: id,
          localMessageId: 'local-$id',
          queued: true,
          parts: [AcpTextPart('follow up $id')],
        ),
    ];
    Widget thread({String? steering}) => wrap(
      AcpMessageThread(
        entries: entries,
        onSteerQueuedPrompt: (_) {},
        canSteerQueuedPrompt: steering == null,
        steeringMessageId: steering,
      ),
    );
    await tester.pumpWidget(thread());
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();

    final other = find.byKey(const ValueKey('queued-stack-item-b'));
    final before = tester.getRect(other);
    await tester.pumpWidget(thread(steering: 'local-a'));
    final otherButton = find.descendant(
      of: other,
      matching: find.byWidgetPredicate((widget) => widget is TextButton),
    );
    expect(tester.widget<TextButton>(otherButton).onPressed, isNull);
    expect(
      find.descendant(of: other, matching: find.text('Steer now')),
      findsOneWidget,
    );
    expect(tester.getRect(other).height, before.height);
  });

  testWidgets('queued message offers Edit and Cancel actions even without '
      'steering', (tester) async {
    String? edited;
    String? cancelled;
    final entries = [
      AcpUserPromptEntry(
        id: 'msg-1',
        localMessageId: 'local-1',
        queued: true,
        parts: const [AcpTextPart('follow up')],
      ),
    ];
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: entries,
          onEditQueuedPrompt: (id) => edited = id,
          onCancelQueuedPrompt: (id) => cancelled = id,
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();

    expect(find.text('queued'), findsOneWidget);
    expect(find.text('Steer now'), findsNothing);
    final editButton = findTooltip('Edit queued message');
    final cancelButton = findTooltip('Cancel queued message');
    expect(editButton, findsOneWidget);
    expect(cancelButton, findsOneWidget);

    await tester.tap(editButton);
    expect(edited, 'local-1');
    await tester.tap(cancelButton);
    expect(cancelled, 'local-1');
  });

  testWidgets('queued message highlights editing state and hides all actions '
      'while steering without jumping height', (tester) async {
    final entries = [
      AcpUserPromptEntry(
        id: 'msg-1',
        localMessageId: 'local-1',
        queued: true,
        parts: const [AcpTextPart('follow up')],
      ),
    ];
    Widget buildThread({String? editing, String? steering}) => wrap(
      AcpMessageThread(
        entries: entries,
        onSteerQueuedPrompt: (_) {},
        canSteerQueuedPrompt: steering == null,
        steeringMessageId: steering,
        onEditQueuedPrompt: (_) {},
        onCancelQueuedPrompt: (_) {},
        editingQueuedMessageId: editing,
      ),
    );

    await tester.pumpWidget(buildThread());
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();
    final initialHeight = tester
        .getRect(find.byType(AcpQueuedPromptStack))
        .height;

    await tester.pumpWidget(buildThread(editing: 'local-1'));
    expect(find.text('editing'), findsOneWidget);
    final steerButton = tester.widget<TextButton>(
      find.widgetWithText(TextButton, 'Steer now'),
    );
    expect(steerButton.onPressed, isNull);
    final editIcon = tester.widget<IconButton>(
      find.byKey(const ValueKey('acp-queued-edit')),
    );
    expect(editIcon.onPressed, isNull);
    final cancelIcon = tester.widget<IconButton>(
      find.byKey(const ValueKey('acp-queued-cancel')),
    );
    expect(cancelIcon.onPressed, isNotNull);

    await tester.pumpWidget(buildThread(steering: 'local-1'));
    expect(find.text('steering…').hitTestable(), findsOneWidget);
    expect(find.text('Steer now').hitTestable(), findsNothing);
    expect(
      find.byKey(const ValueKey('acp-queued-edit')).hitTestable(),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('acp-queued-cancel')).hitTestable(),
      findsNothing,
    );
    expect(
      tester.getRect(find.byType(AcpQueuedPromptStack)).height,
      moreOrLessEquals(initialHeight, epsilon: 1),
    );
  });

  testWidgets(
    'editing one row in a multi-message stack preserves row height and '
    'renders compact resource chips',
    (tester) async {
      final entries = [
        AcpUserPromptEntry(
          id: 'q1',
          localMessageId: 'local-1',
          queued: true,
          parts: const [
            AcpTextPart('First follow-up'),
            AcpResourcePart(
              AcpResourceRef(
                name: 'trace.log',
                uri: 'file:///tmp/trace.log',
                mimeType: 'text/plain',
              ),
            ),
          ],
        ),
        AcpUserPromptEntry(
          id: 'q2',
          localMessageId: 'local-2',
          queued: true,
          parts: const [AcpTextPart('Second follow-up')],
        ),
      ];
      Widget buildThread({String? editing}) => wrap(
        AcpMessageThread(
          entries: entries,
          onSteerQueuedPrompt: (_) {},
          onEditQueuedPrompt: (_) {},
          onCancelQueuedPrompt: (_) {},
          editingQueuedMessageId: editing,
        ),
      );

      await tester.pumpWidget(buildThread());
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      // Resource renders as a compact single-line chip without MIME subtitle.
      expect(find.text('trace.log'), findsOneWidget);
      expect(find.text('text/plain'), findsNothing);

      final secondRow = find.byKey(const ValueKey('queued-stack-item-q2'));
      final beforeRowHeight = tester.getRect(secondRow).height;
      final beforeStackHeight = tester
          .getRect(find.byType(AcpQueuedPromptStack))
          .height;

      await tester.pumpWidget(buildThread(editing: 'local-2'));
      await tester.pump();

      expect(find.text('editing'), findsOneWidget);
      expect(
        find
            .descendant(
              of: secondRow,
              matching: find.byKey(const ValueKey('acp-queued-edit')),
            )
            .hitTestable(),
        findsNothing,
      );
      expect(
        tester.getRect(secondRow).height,
        moreOrLessEquals(beforeRowHeight, epsilon: 0.5),
      );
      expect(
        tester.getRect(find.byType(AcpQueuedPromptStack)).height,
        moreOrLessEquals(beforeStackHeight, epsilon: 0.5),
      );
    },
  );

  testWidgets(
    'expanding a queued stack at the tail keeps it above bottomOverlayInset',
    (tester) async {
      final entries = <AcpTimelineEntry>[
        for (var i = 0; i < 8; i++)
          AcpAssistantMessageEntry(
            id: 'a$i',
            markdown: 'Completed step $i with detailed verification notes.',
          ),
        for (var i = 0; i < 3; i++)
          AcpUserPromptEntry(
            id: 'q$i',
            localMessageId: 'local-$i',
            queued: true,
            parts: [AcpTextPart('Queued follow-up message $i')],
          ),
      ];
      const overlayInset = 140.0;
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 700,
              child: AcpMessageThread(
                entries: entries,
                followTail: true,
                bottomOverlayInset: overlayInset,
                onSteerQueuedPrompt: (_) {},
                onEditQueuedPrompt: (_) {},
                onCancelQueuedPrompt: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      final stackRect = tester.getRect(find.byType(AcpQueuedPromptStack));
      expect(stackRect.bottom, lessThanOrEqualTo(700 - overlayInset + 1));
    },
  );

  testWidgets(
    'keeps stack expanded when head message dispatches and resets when empty',
    (tester) async {
      final first = AcpUserPromptEntry(
        id: 'q1',
        localMessageId: 'local-1',
        queued: true,
        parts: const [AcpTextPart('first queued')],
      );
      final second = AcpUserPromptEntry(
        id: 'q2',
        localMessageId: 'local-2',
        queued: true,
        parts: const [AcpTextPart('second queued')],
      );

      await tester.pumpWidget(wrap(AcpMessageThread(entries: [first, second])));
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      expect(find.text('second queued'), findsOneWidget);

      // Promote first prompt to sent; stack remains expanded for second.
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'q1',
                parts: const [AcpTextPart('first queued')],
              ),
              second,
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('queued-stack-item-q2')),
        findsOneWidget,
      );

      // Drain queue completely.
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'q1',
                parts: const [AcpTextPart('first queued')],
              ),
              AcpUserPromptEntry(
                id: 'q2',
                parts: const [AcpTextPart('second queued')],
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AcpQueuedPromptStack), findsNothing);

      // Next queued prompt starts freshly collapsed.
      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'q3',
                localMessageId: 'local-3',
                queued: true,
                parts: const [AcpTextPart('fresh queued')],
              ),
              AcpUserPromptEntry(
                id: 'q4',
                localMessageId: 'local-4',
                queued: true,
                parts: const [AcpTextPart('hidden queued')],
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('2 queued'), findsOneWidget);
      expect(find.text('hidden queued'), findsNothing);
    },
  );

  testWidgets('transcript search reveals a match inside a collapsed queued '
      'stack', (tester) async {
    final entries = <AcpTimelineEntry>[
      AcpUserPromptEntry(
        id: 'q1',
        localMessageId: 'local-1',
        queued: true,
        parts: const [AcpTextPart('first item')],
      ),
      AcpUserPromptEntry(
        id: 'q2',
        localMessageId: 'local-2',
        queued: true,
        parts: const [AcpTextPart('needle inside second queued')],
      ),
    ];

    await tester.pumpWidget(wrap(AcpMessageThread(entries: entries)));
    await tester.pumpAndSettle();
    expect(find.text('needle inside second queued'), findsNothing);

    final match = searchAcpTranscript(entries, 'needle').matches.single;
    expect(match.childKey, 'q2');
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: entries,
          searchFocus: AcpThreadSearchFocus(
            entryIndex: match.entryIndex,
            childKey: match.childKey,
            entryId: match.entryId,
            serial: 1,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('needle inside second queued'), findsOneWidget);
  });

  testWidgets('expanding a large pasted text block in a queued stack renders bounded '
      'virtual chunks and collapses cleanly', (tester) async {
    final hugePaste = List.generate(
      105,
      (index) =>
          '2026-12-09T18:55:$index DEBUG queued.diagnostics payload_line_$index',
    ).join('\n');
    expect(hugePaste.length, greaterThan(kAcpTextVirtualChunkChars * 3));
    final chunks = splitAcpPromptForVirtualization(hugePaste).chunks;
    expect(chunks.length, greaterThanOrEqualTo(3));

    final entries = <AcpTimelineEntry>[
      AcpUserPromptEntry(
        id: 'q1',
        localMessageId: 'local-1',
        queued: true,
        parts: [
          const AcpTextPart('Check this diagnostics dump'),
          AcpTextPart(hugePaste),
        ],
      ),
      AcpUserPromptEntry(
        id: 'q2',
        localMessageId: 'local-2',
        queued: true,
        parts: const [AcpTextPart('Then run the migration')],
      ),
    ];

    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 360,
          height: 460,
          child: AcpMessageThread(
            entries: entries,
            onSteerQueuedPrompt: (_) {},
            onEditQueuedPrompt: (_) {},
            onCancelQueuedPrompt: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Expand the queued stack; the large paste stays collapsed by default.
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('acp-user-text-toggle-q1-1')),
      findsOneWidget,
    );
    expect(find.textContaining('payload_line_104'), findsNothing);

    // Expand the large paste: stack transitions to sliver-virtualized chunks
    // so distant tail lines are not built until scrolled into view.
    await tester.tap(find.byKey(const ValueKey('acp-user-text-toggle-q1-1')));
    await tester.pumpAndSettle();

    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsOneWidget);
    expect(find.byKey(const ValueKey('q1-user-p1')), findsOneWidget);
    expect(
      find.byKey(ValueKey('q1-user-p1-${chunks.length - 1}')),
      findsNothing,
    );
    expect(find.textContaining('payload_line_104'), findsNothing);

    // Scroll down to the last chunk and collapse via the footer button.
    final footerFinder = find.byKey(
      const ValueKey('acp-user-text-collapse-footer-q1-1'),
    );
    await tester.scrollUntilVisible(
      footerFinder,
      300,
      maxScrolls: 80,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    expect(find.textContaining('payload_line_104'), findsOneWidget);
    expect(find.text('Then run the migration'), findsOneWidget);

    await tester.tap(footerFinder);
    await tester.pumpAndSettle();
    expect(find.textContaining('payload_line_104'), findsNothing);
    expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
    expect(find.text('Check this diagnostics dump'), findsOneWidget);

    // Re-expand the large paste, then collapse the whole stack via header.
    await tester.tap(find.byKey(const ValueKey('acp-user-text-toggle-q1-1')));
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsNothing);
    expect(find.text('Then run the migration'), findsNothing);
  });

  testWidgets(
    'transcript search inside a large pasted queued prompt opens the stack '
    'and expands only the matching text block',
    (tester) async {
      final hugePaste = List.generate(
        180,
        (index) =>
            '2026-12-09T18:55:$index DEBUG queued.search filler_line_$index',
      ).join('\n');
      final secondPaste = [
        for (var i = 0; i < 23; i++) 'queued tail $i',
        'needle_in_queued_second_paste',
      ].join('\n');
      expect(hugePaste.length, greaterThan(kAcpTextVirtualChunkChars));
      expect(secondPaste.length, lessThan(kAcpTextVirtualChunkChars));
      expect(shouldCollapseAcpUserText(secondPaste), isTrue);

      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(
          id: 'q1',
          localMessageId: 'local-1',
          queued: true,
          parts: const [AcpTextPart('First queued message')],
        ),
        AcpUserPromptEntry(
          id: 'q2',
          localMessageId: 'local-2',
          queued: true,
          parts: [
            const AcpTextPart('Queued prompt intro'),
            AcpTextPart(hugePaste),
            AcpTextPart(secondPaste),
          ],
        ),
      ];

      final part2Match = searchAcpTranscript(
        entries,
        'needle_in_queued_second_paste',
      ).matches.single;
      final hugeMatch = searchAcpTranscript(
        entries,
        'filler_line_179',
      ).matches.single;
      expect(part2Match.childKey, 'q2-user-p2');
      expect(hugeMatch.childKey, startsWith('q2-user-p1-'));

      // Revealing the line-count-only paste opens the stack and expands part 2
      // while leaving huge part 1 collapsed.
      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 360,
            child: AcpMessageThread(
              entries: entries,
              searchFocus: AcpThreadSearchFocus(
                entryIndex: part2Match.entryIndex,
                childKey: part2Match.childKey,
                entryId: part2Match.entryId,
                serial: 1,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('needle_in_queued_second_paste'),
        findsOneWidget,
      );
      expect(find.textContaining('filler_line_179'), findsNothing);

      // Revealing a match deep inside the oversized paste virtualizes and
      // scrolls directly to the matching chunk.
      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 360,
            child: AcpMessageThread(
              entries: entries,
              searchFocus: AcpThreadSearchFocus(
                entryIndex: hugeMatch.entryIndex,
                childKey: hugeMatch.childKey,
                entryId: hugeMatch.entryId,
                serial: 2,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey(hugeMatch.childKey)), findsOneWidget);
      expect(find.textContaining('filler_line_179'), findsOneWidget);
    },
  );

  testWidgets(
    'queued compact resource chip retains Copy path action and 48px touch '
    'targets',
    (tester) async {
      String? clipboardText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<dynamic, dynamic>;
            clipboardText = args['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      AcpResourceRef? opened;
      AcpResourceRef? copied;
      const resource = AcpResourceRef(
        name: 'trace.log',
        uri: 'file:///tmp/trace.log',
        mimeType: 'text/plain',
      );

      await tester.pumpWidget(
        wrap(
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'q-res',
                localMessageId: 'local-res',
                queued: true,
                parts: const [
                  AcpTextPart('Inspect attached trace'),
                  AcpResourcePart(resource),
                ],
              ),
            ],
            onOpenResource: (ref) => opened = ref,
            onCopyResource: (ref) => copied = ref,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();

      final openInkWell = find.ancestor(
        of: find.text('trace.log'),
        matching: find.byType(InkWell),
      );
      expect(openInkWell, findsOneWidget);
      expect(tester.getSize(openInkWell).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(openInkWell).width, greaterThanOrEqualTo(48));

      final copyTooltip = findTooltip('Copy path');
      expect(copyTooltip, findsOneWidget);
      final copyInkWell = find.descendant(
        of: copyTooltip,
        matching: find.byType(InkWell),
      );
      expect(copyInkWell, findsOneWidget);
      expect(tester.getSize(copyInkWell).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(copyInkWell).width, greaterThanOrEqualTo(48));

      await tester.tap(openInkWell);
      await tester.pump();
      expect(opened, resource);

      await tester.tap(copyInkWell);
      await tester.pump();
      expect(clipboardText, 'file:///tmp/trace.log');
      expect(copied, resource);
    },
  );

  testWidgets(
    'prompt navigation and sticky header exclude queued prompts from both '
    'directions',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(
          id: 'u1',
          parts: const [AcpTextPart('First sent prompt')],
        ),
        AcpAssistantMessageEntry(
          id: 'a1',
          markdown: List.generate(
            24,
            (i) => 'First reply line $i with enough text to scroll',
          ).join('\n\n'),
        ),
        AcpUserPromptEntry(
          id: 'u2',
          parts: const [AcpTextPart('Last sent prompt')],
        ),
        AcpAssistantMessageEntry(
          id: 'a2',
          markdown: List.generate(
            24,
            (i) => 'Second reply line $i with enough text to scroll',
          ).join('\n\n'),
        ),
        AcpUserPromptEntry(
          id: 'q1',
          localMessageId: 'local-q1',
          queued: true,
          parts: const [AcpTextPart('First queued prompt')],
        ),
        AcpUserPromptEntry(
          id: 'q2',
          localMessageId: 'local-q2',
          queued: true,
          parts: const [AcpTextPart('Second queued prompt')],
        ),
        AcpUserPromptEntry(
          id: 'q3',
          localMessageId: 'local-q3',
          queued: true,
          parts: const [AcpTextPart('Third queued prompt')],
        ),
      ];

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 360,
            child: AcpMessageThread(
              controller: controller,
              entries: entries,
              onCancelQueuedPrompt: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger prompt navigation overlay via a small user drag, then jump
      // from the first sent prompt to the last sent prompt.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -120));
      await tester.pumpAndSettle();
      // The queued prompts get no dots.
      expect(promptRailStops(tester), (count: 2, current: 0));

      await jumpToPromptStop(tester, 1);
      await tester.pumpAndSettle();
      expect(promptRailStops(tester), (count: 2, current: 1));

      // Scroll down to the queued stack and expand it; sticky header stays on
      // the last sent prompt, and so does the rail.
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -80));
      await tester.pumpAndSettle();

      final stickyFinder = find.byKey(
        const ValueKey('acp-sticky-user-prompt-text'),
      );
      expect(stickyFinder, findsOneWidget);
      expect(tester.widget<Text>(stickyFinder).data, 'you · Last sent prompt');
      expect(promptRailStops(tester), (count: 2, current: 1));
    },
  );

  testWidgets(
    'queued stack preserves Show more pagination across queue-head removal '
    'and oversized paste collapse, then resets after draining',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final hugePaste = List.generate(
        80,
        (index) =>
            '2026-12-09T19:00:$index INFO queued.pagination line_$index payload',
      ).join('\n');

      List<AcpTimelineEntry> buildEntries(List<int> queuedIds) => [
        const AcpAssistantMessageEntry(id: 'a1', markdown: 'Working…'),
        for (final i in queuedIds)
          AcpUserPromptEntry(
            id: 'q$i',
            localMessageId: 'local-q$i',
            queued: true,
            parts: [
              AcpTextPart(i == 7 ? hugePaste : 'Queued message number $i'),
            ],
          ),
      ];

      Widget buildThread(List<AcpTimelineEntry> entries) => wrap(
        SizedBox(
          width: 360,
          height: 520,
          child: AcpMessageThread(
            controller: controller,
            followTail: true,
            entries: entries,
            onCancelQueuedPrompt: (_) {},
          ),
        ),
      );

      await tester.pumpWidget(
        buildThread(buildEntries([0, 1, 2, 3, 4, 5, 6, 7, 8])),
      );
      await tester.pumpAndSettle();

      // Expand stack: first 6 visible, q7 behind Show more.
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('queued-stack-item-q7')), findsNothing);
      final showMore = find.byKey(const ValueKey('acp-queued-stack-show-more'));
      await tester.scrollUntilVisible(
        showMore,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(showMore);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('queued-stack-item-q7')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('queued-stack-item-q8')),
        findsOneWidget,
      );

      // Cancel/dispatch the queue head (q0): q7 is still item #7 (index 6) and
      // must remain visible without resetting pagination to 6.
      await tester.pumpWidget(
        buildThread(buildEntries([1, 2, 3, 4, 5, 6, 7, 8])),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('queued-stack-item-q7')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('queued-stack-item-q8')),
        findsOneWidget,
      );

      // Expand q7's oversized paste (switches to virtualized segments), then
      // collapse via the keyboard-focused footer button (switches back to
      // AcpQueuedPromptStack). q7 must stay visible and reclaim focus.
      final q7Toggle = find.byKey(const ValueKey('acp-user-text-toggle-q7-0'));
      await tester.scrollUntilVisible(
        q7Toggle,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(q7Toggle);
      await tester.pumpAndSettle();
      expect(find.byType(AcpQueuedPromptStackItemSegment), findsWidgets);

      final collapseFooter = find.byKey(
        const ValueKey('acp-user-text-collapse-footer-q7-0'),
      );
      await tester.scrollUntilVisible(
        collapseFooter,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      final footerInkWell = tester.widget<InkWell>(
        find.descendant(of: collapseFooter, matching: find.byType(InkWell)),
      );
      footerInkWell.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
      expect(
        find.byKey(const ValueKey('queued-stack-item-q7')),
        findsOneWidget,
      );
      expect(q7Toggle, findsOneWidget);
      final restoredInkWell = tester.widget<InkWell>(q7Toggle);
      expect(restoredInkWell.focusNode!.hasPrimaryFocus, isTrue);

      // Drain the queue completely, then enqueue 8 fresh prompts: pagination
      // resets back to 6 per page.
      await tester.pumpWidget(buildThread(buildEntries(const [])));
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        buildThread(buildEntries([10, 11, 12, 13, 14, 15, 16, 17])),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('queued-stack-item-q16')), findsNothing);
      expect(showMore, findsOneWidget);
    },
  );

  testWidgets(
    'transcript search scrolls to a later part of a queued prompt when an '
    'earlier oversized paste stays collapsed',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final hugePaste = List.generate(
        80,
        (index) =>
            '2026-12-09T19:15:$index WARN queued.anchor filler_part_0_$index',
      ).join('\n');
      final entries = <AcpTimelineEntry>[
        const AcpAssistantMessageEntry(
          id: 'a1',
          markdown: 'Earlier assistant response',
        ),
        AcpUserPromptEntry(
          id: 'q1',
          localMessageId: 'local-q1',
          queued: true,
          parts: [
            AcpTextPart(hugePaste),
            for (var i = 1; i <= 8; i++)
              AcpResourcePart(
                AcpResourceRef(
                  name: 'attachment_$i.log',
                  uri: 'file:///tmp/attachment_$i.log',
                  mimeType: 'text/plain',
                ),
              ),
            const AcpTextPart('needle_in_queued_part_9'),
          ],
        ),
        AcpUserPromptEntry(
          id: 'q2',
          localMessageId: 'local-q2',
          queued: true,
          parts: const [AcpTextPart('Queued trailing message two')],
        ),
        AcpUserPromptEntry(
          id: 'q3',
          localMessageId: 'local-q3',
          queued: true,
          parts: const [AcpTextPart('Queued trailing message three')],
        ),
        AcpUserPromptEntry(
          id: 'q4',
          localMessageId: 'local-q4',
          queued: true,
          parts: const [AcpTextPart('Queued trailing message four')],
        ),
      ];

      final match = searchAcpTranscript(
        entries,
        'needle_in_queued_part_9',
      ).matches.single;
      expect(match.childKey, 'q1-user-p9');

      await tester.pumpWidget(
        wrap(
          SizedBox(
            width: 360,
            height: 300,
            child: AcpMessageThread(
              controller: controller,
              entries: entries,
              searchFocus: AcpThreadSearchFocus(
                entryIndex: match.entryIndex,
                childKey: match.childKey,
                entryId: match.entryId,
                serial: 1,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // The oversized paste in part 0 stays collapsed (grouped stack path).
      expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
      expect(find.textContaining('filler_part_0_79'), findsNothing);

      // Part 9 must be scrolled directly inside the 300px viewport despite the
      // ~450px of collapsed paste + 8 resource chips preceding it inside q1.
      final needleFinder = find.text('needle_in_queued_part_9');
      expect(needleFinder, findsOneWidget);
      final threadRect = tester.getRect(find.byType(AcpMessageThread));
      final needleRect = tester.getRect(needleFinder);
      expect(needleRect.top, greaterThanOrEqualTo(threadRect.top - 1));
      expect(needleRect.bottom, lessThanOrEqualTo(threadRect.bottom + 1));
    },
  );

  testWidgets('virtualized queued stack header preserves keyboard focus across '
      'collapse and re-expand', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final hugePaste = List.generate(
      80,
      (index) => '2026-12-09T20:00:$index INFO queued.focus line_$index',
    ).join('\n');
    final entries = <AcpTimelineEntry>[
      const AcpAssistantMessageEntry(id: 'a1', markdown: 'Working…'),
      AcpUserPromptEntry(
        id: 'q1',
        localMessageId: 'local-q1',
        queued: true,
        parts: [AcpTextPart(hugePaste)],
      ),
      AcpUserPromptEntry(
        id: 'q2',
        localMessageId: 'local-q2',
        queued: true,
        parts: const [AcpTextPart('Second queued follow-up')],
      ),
    ];

    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 360,
          height: 520,
          child: AcpMessageThread(
            controller: controller,
            entries: entries,
            onCancelQueuedPrompt: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final headerFinder = find.byKey(const ValueKey('acp-queued-stack-header'));
    await tester.tap(headerFinder);
    await tester.pumpAndSettle();

    // Expand the oversized paste so the stack switches to virtualized rows.
    await tester.tap(find.byKey(const ValueKey('acp-user-text-toggle-q1-0')));
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsOneWidget);
    expect(find.byType(AcpQueuedPromptStack), findsNothing);

    // Focus the virtualized header and collapse with Enter: focus must stay
    // on the collapsed grouped stack header.
    final virtualHeader = tester.widget<InkWell>(headerFinder);
    expect(virtualHeader.focusNode, isNotNull);
    virtualHeader.focusNode!.requestFocus();
    await tester.pump();
    expect(virtualHeader.focusNode!.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsNothing);
    final collapsedHeader = tester.widget<InkWell>(headerFinder);
    expect(collapsedHeader.focusNode, same(virtualHeader.focusNode));
    expect(collapsedHeader.focusNode!.hasPrimaryFocus, isTrue);

    // Re-expand with Space back to virtualized rows: focus must stay on the
    // virtualized header, then survive another Space collapse.
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStackHeaderSegment), findsOneWidget);
    final reExpandedHeader = tester.widget<InkWell>(headerFinder);
    expect(reExpandedHeader.focusNode!.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byType(AcpQueuedPromptStack), findsOneWidget);
    expect(
      tester.widget<InkWell>(headerFinder).focusNode!.hasPrimaryFocus,
      isTrue,
    );
  });

  testWidgets(
    'editing a multi-message queue without Steer preserves height and control '
    'positions at narrow width and large text',
    (tester) async {
      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(
          id: 'q1',
          localMessageId: 'local-1',
          queued: true,
          parts: const [AcpTextPart('First follow-up while setting up')],
        ),
        AcpUserPromptEntry(
          id: 'q2',
          localMessageId: 'local-2',
          queued: true,
          parts: const [AcpTextPart('Second follow-up while setting up')],
        ),
      ];

      Widget buildThread({String? editing}) => wrap(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 220,
              child: AcpMessageThread(
                entries: entries,
                onEditQueuedPrompt: (_) {},
                onCancelQueuedPrompt: (_) {},
                editingQueuedMessageId: editing,
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildThread());
      await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('editing'), findsNothing);

      final stack = find.byType(AcpQueuedPromptStack);
      final firstRow = find.byKey(const ValueKey('queued-stack-item-q1'));
      final secondRow = find.byKey(const ValueKey('queued-stack-item-q2'));
      final firstCancel = find.descendant(
        of: firstRow,
        matching: find.byKey(const ValueKey('acp-queued-cancel')),
      );

      final beforeStackRect = tester.getRect(stack);
      final beforeFirstRowRect = tester.getRect(firstRow);
      final beforeSecondRowRect = tester.getRect(secondRow);
      final beforeCancelRect = tester.getRect(firstCancel);

      await tester.pumpWidget(buildThread(editing: 'local-1'));
      await tester.pump();
      expect(tester.takeException(), isNull);

      expect(find.text('editing'), findsOneWidget);
      expect(find.text('editing').hitTestable(), findsOneWidget);
      expect(
        find
            .descendant(
              of: firstRow,
              matching: find.byKey(const ValueKey('acp-queued-edit')),
            )
            .hitTestable(),
        findsNothing,
      );
      expect(
        tester.getRect(stack).height,
        moreOrLessEquals(beforeStackRect.height, epsilon: 0.5),
      );
      expect(
        tester.getRect(firstRow).height,
        moreOrLessEquals(beforeFirstRowRect.height, epsilon: 0.5),
      );
      expect(
        tester.getRect(secondRow).top,
        moreOrLessEquals(beforeSecondRowRect.top, epsilon: 0.5),
      );
      expect(
        tester.getRect(firstCancel).top,
        moreOrLessEquals(beforeCancelRect.top, epsilon: 0.5),
      );
      expect(
        tester.getRect(firstCancel).left,
        moreOrLessEquals(beforeCancelRect.left, epsilon: 0.5),
      );
    },
  );

  testWidgets('dispatches each entry type', (tester) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(id: 'u1', parts: const [AcpTextPart('hello')]),
            const AcpAssistantMessageEntry(id: 'a1', markdown: 'world'),
            AcpPlanEntry(
              id: 'p1',
              plan: AcpPlan(items: const [AcpPlanItem(title: 'task')]),
            ),
            AcpToolCallEntry(
              id: 't1',
              toolCall: AcpToolCall(id: 't1', title: 'Read file'),
            ),
            const AcpUsageEntry(
              id: 'us1',
              usage: AcpUsage(contextUsedTokens: 1200),
            ),
            const AcpStatusEntry(id: 's1', message: 'Done'),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpUserPromptView), findsOneWidget);
    expect(find.byType(AcpPlanView), findsOneWidget);
    expect(find.byType(AcpToolCallView), findsOneWidget);
    expect(find.byType(AcpUsageView), findsOneWidget);
    expect(find.byType(AcpStatusEntryView), findsOneWidget);
    expect(find.text('Read file'), findsOneWidget);
  });

  testWidgets('a tool-launched subagent opens from a single summary row', (
    tester,
  ) async {
    final agent = AcpSubagentTranscriptEntry(
      id: 'subagent-launch',
      launchToolCallId: 'launch',
      owner: AcpToolCallEntry(
        id: 'tool',
        isSubagent: true,
        toolCall: AcpToolCall(
          id: 'launch',
          title: 'Explore repo',
          status: AcpToolStatus.completed,
          rawOutput: 'Launch details',
        ),
      ),
      entries: const [
        AcpAssistantMessageEntry(id: 'reply', markdown: 'Nested response'),
      ],
    );
    AcpSubagentTranscriptEntry? opened;
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [agent],
          onOpenSubagent: (item) => opened = item,
        ),
      ),
    );
    expect(find.text('Nested response'), findsNothing);
    expect(find.textContaining('Launch details'), findsNothing);
    expect(find.text('Completed'), findsOneWidget);
    await tester.tap(find.text('Explore repo'));
    expect(opened, same(agent));
  });

  testWidgets('renders a tool image inline without expansion', (tester) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpToolCallEntry(
              id: 'image-tool',
              toolCall: AcpToolCall(
                id: 'image-tool',
                title: 'Show image',
                status: AcpToolStatus.completed,
                images: [AcpImageContent(bytes: _pngBytes)],
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpInlineImage), findsOneWidget);
    expect(find.byIcon(Icons.expand_more), findsNothing);
  });

  testWidgets('renders audio for prompts, agent messages, and tool calls', (
    tester,
  ) async {
    const clip = AcpAudioClip(data: 'AAAA', mimeType: 'audio/mpeg');
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(
              id: 'u1',
              parts: const [AcpTextPart('transcribe'), AcpAudioPart(clip)],
            ),
            const AcpAssistantMessageEntry(
              id: 'a1',
              markdown: 'Here is the reading:',
              audio: [clip],
            ),
            const AcpAssistantMessageEntry(
              id: 'a2',
              markdown: '',
              audio: [clip],
            ),
            AcpToolCallEntry(
              id: 'speak',
              toolCall: AcpToolCall(
                id: 'speak',
                title: 'speak',
                status: AcpToolStatus.completed,
                audio: const [clip],
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpAudioPlayer), findsNWidgets(4));
    expect(find.text('Here is the reading:'), findsOneWidget);
    expect(find.byIcon(Icons.expand_more), findsNothing);
    // Rendering never decodes; only an explicit play does.
    expect(AcpAudioClipCache.instance.length, 0);
    expect(
      acpUserPromptSummary(
        AcpUserPromptEntry(id: 'u2', parts: const [AcpAudioPart(clip)]),
      ),
      'Audio clip',
    );
  });

  testWidgets('builds agent audio only with the final virtual segment', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final markdown = List.generate(
      (kAcpMarkdownVirtualChunkChars ~/ 200) * 3,
      (index) =>
          'Paragraph $index carries enough words to wrap across multiple '
          'lines so virtualization splits into multiple chunks without needing '
          'hundreds of tiny markdown block widgets in layout.\n',
    ).join('\n');
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          controller: controller,
          entries: [
            AcpAssistantMessageEntry(
              id: 'long',
              markdown: markdown,
              audio: const [AcpAudioClip(data: 'AAAA', mimeType: 'audio/mpeg')],
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpAudioPlayer), findsNothing);

    for (var attempt = 0; attempt < 40; attempt++) {
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      if (find.byType(AcpAudioPlayer).evaluate().isNotEmpty) break;
    }
    expect(find.byType(AcpAudioPlayer), findsOneWidget);
  });

  testWidgets('renders in narrow and wide constraints', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final size in [const Size(280, 640), const Size(1100, 800)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        wrap(
          size: size,
          AcpMessageThread(
            entries: [
              AcpUserPromptEntry(
                id: 'u1',
                parts: const [
                  AcpTextPart(
                    'A fairly long prompt that should wrap on narrow '
                    'screens without overflowing its constraints.',
                  ),
                  AcpResourcePart(
                    AcpResourceRef(
                      uri:
                          'file:///very/long/path/to/some/deeply/nested/file'
                          '/that/keeps/going/component.tsx',
                      sizeBytes: 4096,
                      mimeType: 'text/tsx',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(tester.getSize(find.byType(AcpMessageThread)).width, size.width);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('plan shows progress fraction and items', (tester) async {
    await tester.pumpWidget(
      wrap(
        AcpPlanView(
          plan: AcpPlan(
            items: const [
              AcpPlanItem(title: 'Design', status: AcpPlanItemStatus.completed),
              AcpPlanItem(title: 'Build', status: AcpPlanItemStatus.inProgress),
              AcpPlanItem(title: 'Ship'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('1/3'), findsOneWidget);
    expect(find.text('Design'), findsOneWidget);
    expect(find.text('Ship'), findsOneWidget);
    final progress = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(progress.value, closeTo(1 / 3, 0.001));
  });

  testWidgets('usage hides when empty and shows when populated', (
    tester,
  ) async {
    await tester.pumpWidget(wrap(const AcpUsageView(usage: AcpUsage())));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);

    await tester.pumpWidget(
      wrap(
        const AcpUsageView(
          usage: AcpUsage(contextWindow: 1000, contextUsedTokens: 400),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('40%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('exposes semantics for entries', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpUserPromptEntry(id: 'u1', parts: const [AcpTextPart('hi')]),
            const AcpStatusEntry(
              id: 's1',
              message: 'Failed',
              severity: AcpStatusSeverity.error,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(find.bySemanticsLabel('Your message'), findsOneWidget);
    final statusSemantics = tester.getSemantics(
      find.byType(AcpStatusEntryView),
    );
    expect(statusSemantics.label, contains('Failed'));
    handle.dispose();
  });

  testWidgets(
    'merging separate tool rows leaves only their group in the list',
    (tester) async {
      AcpToolCallEntry read(String id) => AcpToolCallEntry(
        id: id,
        toolCall: AcpToolCall(
          id: id,
          title: 'Read $id',
          kind: AcpToolKind.read,
          status: AcpToolStatus.completed,
        ),
      );
      final first = read('first');
      final second = read('second');
      Future<void> show({required bool separate}) async {
        await tester.pumpWidget(
          wrap(
            AcpMessageThread(
              entries: [
                if (separate)
                  const AcpStatusEntry(id: 'head', message: 'Starting'),
                first,
                if (separate)
                  const AcpStatusEntry(id: 'gap', message: 'Working'),
                second,
                const AcpStatusEntry(id: 'tail', message: 'Done'),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(separate: true);
      expect(find.byType(AcpToolCallView), findsNWidgets(2));
      await show(separate: false);
      expect(tester.takeException(), isNull);
      expect(find.byType(AcpToolCallView), findsNothing);
      expect(find.byType(AcpToolCallGroupView), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
    },
  );

  testWidgets('groups consecutive tool calls into a collapsible summary', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpToolCallEntry(
              id: 't1',
              toolCall: AcpToolCall(
                id: 't1',
                title: 'Read a.dart',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
                locations: const [AcpToolLocation(path: 'lib/a.dart')],
                rawOutput: 'alpha output',
              ),
            ),
            AcpToolCallEntry(
              id: 't2',
              toolCall: AcpToolCall(
                id: 't2',
                title: 'Read b.dart',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
                locations: const [AcpToolLocation(path: 'lib/b.dart')],
                rawOutput: 'beta output',
              ),
            ),
            AcpToolCallEntry(
              id: 't3',
              toolCall: AcpToolCall(
                id: 't3',
                title: 'Read c.dart',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
                locations: const [AcpToolLocation(path: 'lib/c.dart')],
                rawOutput: 'gamma output',
              ),
            ),
            AcpToolCallEntry(
              id: 't4',
              toolCall: AcpToolCall(
                id: 't4',
                title: 'Read d.dart',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
                locations: const [AcpToolLocation(path: 'lib/d.dart')],
                rawOutput: 'delta output',
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AcpToolCallGroupView), findsOneWidget);
    expect(find.byType(AcpToolCallView), findsNothing);
    expect(find.textContaining('4 reads', findRichText: true), findsOneWidget);
    final collapsedHeight = tester
        .getSize(find.byType(AcpToolCallGroupView))
        .height;
    expect(collapsedHeight, lessThan(80));

    await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
    await tester.pumpAndSettle();
    expect(find.byType(AcpToolCallView), findsNWidgets(4));

    await tester.tap(find.text('Read b.dart', findRichText: true));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('beta output', findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('keeps standalone, image, and subagent launch tools ungrouped', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        AcpMessageThread(
          entries: [
            AcpToolCallEntry(
              id: 'solo',
              toolCall: AcpToolCall(
                id: 'solo',
                title: 'Solo read',
                kind: AcpToolKind.read,
                status: AcpToolStatus.completed,
              ),
            ),
            const AcpAssistantMessageEntry(id: 'msg', markdown: 'Between'),
            AcpToolCallEntry(
              id: 'img',
              toolCall: AcpToolCall(
                id: 'img',
                title: 'Screenshot',
                status: AcpToolStatus.completed,
                images: [AcpImageContent(bytes: _pngBytes)],
              ),
            ),
            AcpToolCallEntry(
              id: 'launch',
              isSubagent: true,
              toolCall: AcpToolCall(
                id: 'launch',
                title: 'Delegate task',
                status: AcpToolStatus.completed,
              ),
            ),
            AcpSubagentTranscriptEntry(
              id: 'subagent-launch',
              launchToolCallId: 'launch',
              entries: [
                AcpToolCallEntry(
                  id: 'sub-1',
                  parentToolCallId: 'launch',
                  toolCall: AcpToolCall(
                    id: 'sub-1',
                    title: 'Sub read 1',
                    kind: AcpToolKind.read,
                    status: AcpToolStatus.completed,
                  ),
                ),
                AcpToolCallEntry(
                  id: 'sub-2',
                  parentToolCallId: 'launch',
                  toolCall: AcpToolCall(
                    id: 'sub-2',
                    title: 'Sub read 2',
                    kind: AcpToolKind.read,
                    status: AcpToolStatus.completed,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Solo read', findRichText: true), findsOneWidget);
    expect(find.text('Screenshot', findRichText: true), findsOneWidget);
    expect(find.text('Delegate task', findRichText: true), findsOneWidget);
    expect(find.byType(AcpToolCallView), findsNWidgets(3));
    expect(find.byType(AcpToolCallGroupView), findsNothing);
    expect(find.textContaining('2 reads', findRichText: true), findsNothing);
  });

  testWidgets('status entry aligns its icon with the first line of text', (
    tester,
  ) async {
    Future<void> expectAligned({
      required AcpStatusEntry entry,
      double textScale = 1.0,
      double width = 600,
      int expectedLines = 1,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
            child: Scaffold(
              body: SizedBox(
                width: width,
                child: AcpStatusEntryView(entry: entry),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final iconRect = tester.getRect(find.byIcon(Icons.info_outline));
      final textRect = tester.getRect(find.text(entry.message));
      final firstLineHeight = textRect.height / expectedLines;
      final firstLineCenterY = textRect.top + firstLineHeight / 2;
      expect(iconRect.center.dy, closeTo(firstLineCenterY, 0.5));
    }

    await expectAligned(
      entry: const AcpStatusEntry(
        id: 'switch-1',
        message: 'Antigravity · Gemini 4 Neon',
      ),
    );
    await expectAligned(
      entry: const AcpStatusEntry(
        id: 'switch-2',
        message: 'Antigravity · Gemini 4 Neon',
      ),
      textScale: 1.5,
    );
    await expectAligned(
      entry: const AcpStatusEntry(
        id: 'switch-3',
        message: 'Antigravity · Gemini 4 Neon',
      ),
      textScale: 0.8,
    );
    await expectAligned(
      entry: const AcpStatusEntry(
        id: 'switch-wrapped',
        message: 'Antigravity · Gemini 4 Neon',
      ),
      width: 240,
      expectedLines: 2,
    );
    await expectAligned(
      entry: const AcpStatusEntry(
        id: 'switch-detail',
        message: 'Antigravity · Gemini 4 Neon',
        detail: 'Second line of detail text',
      ),
    );
  });

  testWidgets('bottomOverlayInset excludes hidden rows from last-visible reporting and '
      'anchors scroll position when the inset changes', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final entries = <AcpTimelineEntry>[
      for (var i = 0; i < 40; i++)
        if (i.isEven)
          AcpUserPromptEntry(
            id: 'inset-u-$i',
            parts: [AcpTextPart('Prompt $i')],
          )
        else
          AcpAssistantMessageEntry(
            id: 'inset-a-$i',
            markdown: 'Reply body $i\n\nSecond paragraph $i.',
          ),
    ];
    (int, String)? lastVisibleNoInset;
    (int, String)? lastVisibleWithInset;

    Widget buildThread({
      required double inset,
      required void Function(int, String) onLastVisible,
    }) => MaterialApp(
      theme: FluttyTheme.dark,
      home: Scaffold(
        body: SizedBox(
          width: 390,
          height: 400,
          child: AcpMessageThread(
            controller: controller,
            entries: entries,
            bottomOverlayInset: inset,
            onLastVisibleEntryChanged: onLastVisible,
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      buildThread(
        inset: 0,
        onLastVisible: (index, id) => lastVisibleNoInset = (index, id),
      ),
    );
    await tester.pumpAndSettle();
    expect(lastVisibleNoInset, isNotNull);

    // Mount a new thread, by its key, at scroll offset 0 with a 180px floating
    // overlay at the bottom: entries hidden behind the bottom 180px must not
    // count as seen. Updating the first thread would keep its end anchored
    // and its last visible entry.
    final insetController = ScrollController();
    addTearDown(insetController.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: SizedBox(
            width: 390,
            height: 400,
            child: AcpMessageThread(
              key: const ValueKey('inset-thread'),
              controller: insetController,
              entries: entries,
              bottomOverlayInset: 180,
              onLastVisibleEntryChanged: (index, id) =>
                  lastVisibleWithInset = (index, id),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(lastVisibleWithInset, isNotNull);
    expect(lastVisibleWithInset!.$1, lessThan(lastVisibleNoInset!.$1));

    // Scroll to mid-thread, then grow and shrink bottomOverlayInset and
    // verify end-anchored scroll keeps distance from maxScrollExtent stable.
    final position = insetController.position;
    insetController.jumpTo(position.maxScrollExtent - 150);
    await tester.pumpAndSettle();
    final fromEnd = position.maxScrollExtent - position.pixels;

    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: SizedBox(
            width: 390,
            height: 400,
            child: AcpMessageThread(
              key: const ValueKey('inset-thread'),
              controller: insetController,
              entries: entries,
              bottomOverlayInset: 240,
              onLastVisibleEntryChanged: (index, id) =>
                  lastVisibleWithInset = (index, id),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));

    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: SizedBox(
            width: 390,
            height: 400,
            child: AcpMessageThread(
              key: const ValueKey('inset-thread'),
              controller: insetController,
              entries: entries,
              bottomOverlayInset: 120,
              onLastVisibleEntryChanged: (index, id) =>
                  lastVisibleWithInset = (index, id),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
  });

  testWidgets(
    'the first bottomOverlayInset change after mounting keeps the end anchored',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final inset = ValueNotifier<double>(100);
      addTearDown(inset.dispose);
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: 300,
              child: ValueListenableBuilder<double>(
                valueListenable: inset,
                builder: (_, value, _) => AcpMessageThread(
                  controller: controller,
                  bottomOverlayInset: value,
                  entries: [
                    for (var i = 0; i < 12; i++)
                      AcpStatusEntry(
                        id: 'first-inset-$i',
                        message: 'status $i',
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final position = controller.position;
      expect(position.maxScrollExtent, greaterThan(60));
      // Every row is laid out, so a jump re-measures nothing: the dock
      // growing is the first change to the scroll extents since mounting.
      controller.jumpTo(position.maxScrollExtent - 40);
      await tester.pump();
      final fromEnd = position.maxScrollExtent - position.pixels;

      inset.value = 160;
      await tester.pump();
      expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
    },
  );

  testWidgets(
    'a bottomOverlayInset change that leaves the scroll extents alone still '
    'keeps the end anchored',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final height = ValueNotifier<double>(240);
      addTearDown(height.dispose);
      final inset = ValueNotifier<double>(0);
      addTearDown(inset.dispose);
      final followTail = ValueNotifier<bool>(true);
      addTearDown(followTail.dispose);
      await tester.pumpWidget(
        wrap(
          ListenableBuilder(
            listenable: Listenable.merge([height, inset, followTail]),
            builder: (_, _) => Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                height: height.value,
                child: AcpMessageThread(
                  controller: controller,
                  followTail: followTail.value,
                  bottomOverlayInset: inset.value,
                  entries: [
                    for (var i = 0; i < 100; i++)
                      AcpStatusEntry(id: 'neg-inset-$i', message: 'status $i'),
                    AcpThoughtEntry(
                      id: 'neg-inset-thought',
                      markdown: 'reasoning ' * 5000,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Read history far above a tail that is shorter than the viewport, so
      // a taller dock changes neither scroll extent.
      followTail.value = false;
      await tester.pump();
      controller.jumpTo(-1200);
      await tester.pumpAndSettle();
      height.value = 600;
      await tester.pumpAndSettle();
      final position = controller.position;
      expect(position.maxScrollExtent, 0);
      final before = position.pixels;
      expect(before, lessThan(-1200));

      inset.value = 100;
      await tester.pump();
      expect(position.maxScrollExtent, 0);
      expect(position.pixels, closeTo(before + 100, 1));

      inset.value = 0;
      await tester.pump();
      expect(position.pixels, closeTo(before, 1));

      // The viewport's own resizes are still anchored after those.
      height.value = 500;
      await tester.pump();
      expect(position.pixels, closeTo(before + 100, 1));
    },
  );

  testWidgets(
    'streaming growth at the tail stays above bottomOverlayInset on the first frame',
    (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      const bottomInset = 96.0;
      final thoughtText = ValueNotifier<String>('Initial reasoning line.');
      addTearDown(thoughtText.dispose);
      final followTail = ValueNotifier<bool>(true);
      addTearDown(followTail.dispose);

      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 390,
              height: 360,
              child: ListenableBuilder(
                listenable: Listenable.merge([thoughtText, followTail]),
                builder: (_, _) => AcpMessageThread(
                  controller: controller,
                  followTail: followTail.value,
                  bottomOverlayInset: bottomInset,
                  entries: [
                    AcpThoughtEntry(
                      id: 'stream-thought',
                      status: AcpStreamStatus.streaming,
                      markdown: thoughtText.value,
                    ),
                    const AcpUsageEntry(
                      id: 'stream-usage',
                      usage: AcpUsage(
                        contextUsedTokens: 216000,
                        contextWindow: 872000,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Expand the streaming thought card just like the user viewing live
      // reasoning above the context row and floating composer.
      await tester.tap(find.text('Initial reasoning line.'));
      await tester.pumpAndSettle();
      expect(find.text('Thinking…'), findsOneWidget);

      final viewportBottom = tester
          .getRect(find.byType(CustomScrollView))
          .bottom;
      final overlayTop = viewportBottom - bottomInset;
      final position = controller.position;

      // First chunk pushes the transcript past the viewport height in one jump
      // (even past the cache window); subsequent small and multi-paragraph
      // chunks extend an already-scrolled tail. Every frame must keep the
      // expanded thought card mounted and the usage row above bottomOverlayInset.
      var previousMax = position.maxScrollExtent;
      final firstChunk = List.generate(
        5,
        (i) =>
            'Streaming paragraph $i explaining how the bridge routes shared '
            'ACP client frames without duplicating terminal execution.',
      ).join('\n\n');
      final chunks = <String>[
        firstChunk,
        // Small incremental line wrap matching token-by-token streaming.
        '$firstChunk\n\nOne more streamed line that wraps onto a new row.',
        // Another multi-line growth chunk.
        List.generate(
          8,
          (i) =>
              'Streaming paragraph $i explaining how the bridge routes shared '
              'ACP client frames without duplicating terminal execution.',
        ).join('\n\n'),
      ];
      for (var index = 0; index < chunks.length; index++) {
        thoughtText.value = chunks[index];
        await tester.pump();

        expect(
          find.text('Thinking…'),
          findsOneWidget,
          reason: 'chunk $index must keep the thought card expanded',
        );
        expect(position.maxScrollExtent, greaterThan(previousMax));
        expect(
          position.pixels,
          closeTo(position.maxScrollExtent, 0.5),
          reason:
              'chunk $index must reach the new tail on the same frame instead '
              'of waiting for a post-frame jump',
        );
        expect(
          tester.getRect(find.byType(AcpUsageView)).bottom,
          lessThanOrEqualTo(overlayTop + 0.5),
          reason:
              'chunk $index must not push the usage row behind the floating '
              'bottom overlay on frame 1',
        );
        previousMax = position.maxScrollExtent;
      }

      // Once the user scrolls away from the tail, further streaming leaves
      // their reading position alone.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 140));
      await tester.pumpAndSettle();
      followTail.value = false;
      await tester.pump();
      final readingOffset = position.pixels;
      expect(readingOffset, lessThan(position.maxScrollExtent - 50));

      thoughtText.value =
          '${thoughtText.value}\n\nAnother streamed paragraph while scrolled up.';
      await tester.pump();
      expect(position.pixels, closeTo(readingOffset, 0.5));
    },
  );
}
