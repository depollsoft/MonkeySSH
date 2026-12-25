// ignore_for_file: public_member_api_docs

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/controllers/acp_transcript_search_controller.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_thought.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_export_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_search_bar.dart';

Widget _app(
  Widget child, {
  Size size = const Size(400, 800),
  bool disableAnimations = true,
  EdgeInsets padding = EdgeInsets.zero,
}) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: MediaQueryData(
      size: size,
      disableAnimations: disableAnimations,
      padding: padding,
      viewPadding: padding,
    ),
    child: Scaffold(body: child),
  ),
);

List<AcpTimelineEntry> _longTranscript() => [
  for (var i = 0; i < 60; i++)
    if (i.isEven)
      AcpUserPromptEntry(
        id: 'user-$i',
        parts: [AcpTextPart(i == 10 ? 'Prompt $i has a needle' : 'Prompt $i')],
      )
    else
      AcpAssistantMessageEntry(
        id: 'agent-$i',
        markdown: i == 3 ? 'The needle is here.' : 'Reply $i\n\nfiller',
      ),
];

AcpTranscriptExportSource _exportSource({bool reasoning = true}) =>
    AcpTranscriptExportSource(
      title: 'Debug session',
      agentLabel: 'Copilot CLI',
      historyGaps: const {AcpTranscriptHistoryGap.trimmed},
      entries: [
        AcpUserPromptEntry(
          id: 'user',
          parts: const [AcpTextPart('Find the bug')],
        ),
        if (reasoning)
          const AcpThoughtEntry(id: 'thought', markdown: 'private chain'),
        const AcpAssistantMessageEntry(id: 'agent', markdown: 'Found it.'),
      ],
    );

void registerAcpTranscriptToolsTests() {
  group('transcript search', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('bar lines its contents up with a centred reading column', (
      tester,
    ) async {
      final search = AcpTranscriptSearchController()..open();
      addTearDown(search.dispose);
      Future<(Rect, Rect)> layout({required double gutter}) async {
        await tester.pumpWidget(
          _app(AcpTranscriptSearchBar(controller: search, gutter: gutter)),
        );
        return (
          tester.getRect(
            find.byKey(const ValueKey('acp-transcript-search-bar')),
          ),
          tester.getRect(
            find.byKey(const ValueKey('acp-transcript-search-field')),
          ),
        );
      }

      final (flushBar, flushField) = await layout(gutter: 0);
      final (bar, field) = await layout(gutter: 40);
      expect(field.left, flushField.left + 40);
      expect(field.right, flushField.right - 40);
      // The floating card insets with the column, leaving transparent gutters.
      expect(bar.left, flushBar.left + 40);
      expect(bar.right, flushBar.right - 40);
    });

    testWidgets('bar shows the count, the match context and navigates', (
      tester,
    ) async {
      final search = AcpTranscriptSearchController()
        ..updateEntries(_longTranscript())
        ..open();
      addTearDown(search.dispose);
      await tester.pumpWidget(_app(AcpTranscriptSearchBar(controller: search)));
      await tester.enterText(
        find.byKey(const ValueKey('acp-transcript-search-field')),
        'NEEDLE',
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('2/2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('acp-transcript-search-snippet')),
        findsOneWidget,
      );
      expect(find.text('you'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('acp-transcript-search-older')),
      );
      await tester.pump();
      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('agent'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('acp-transcript-search-newer')),
      );
      await tester.pump();
      expect(find.text('2/2'), findsOneWidget);
      final newer = tester.getSize(
        find.byKey(const ValueKey('acp-transcript-search-newer')),
      );
      expect(newer.width, greaterThanOrEqualTo(44));
      expect(newer.height, greaterThanOrEqualTo(44));
    });

    testWidgets('streamed output updates the count without announcing it', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final entries = _longTranscript();
      final search = AcpTranscriptSearchController()
        ..updateEntries(entries)
        ..open();
      addTearDown(search.dispose);
      await tester.pumpWidget(_app(AcpTranscriptSearchBar(controller: search)));
      await tester.enterText(
        find.byKey(const ValueKey('acp-transcript-search-field')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 200));
      final count = find.byKey(const ValueKey('acp-transcript-search-count'));
      String liveLabel() => tester.getSemantics(count).label;
      bool isLive() => tester
          .getSemantics(count)
          .getSemanticsData()
          .flagsCollection
          .isLiveRegion;
      expect(liveLabel(), startsWith('Match 2 of 2'));
      expect(isLive(), isTrue);

      search.updateEntries([
        ...entries,
        const AcpAssistantMessageEntry(id: 'more', markdown: 'another needle'),
      ]);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('2/3'), findsOneWidget);
      // A screen reader that moves onto the count hears it as it is, but the
      // change is not announced: the live region is off until the next one.
      expect(liveLabel(), startsWith('Match 2 of 3'));
      expect(isLive(), isFalse);

      // Stepping is announced.
      await tester.tap(
        find.byKey(const ValueKey('acp-transcript-search-older')),
      );
      await tester.pump();
      expect(liveLabel(), startsWith('Match 1 of 3'));
      expect(isLive(), isTrue);
      semantics.dispose();
    });

    testWidgets('bar keeps its height while a search waits for typing', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final search = AcpTranscriptSearchController()
        ..updateEntries(_longTranscript())
        ..open();
      addTearDown(search.dispose);
      await tester.pumpWidget(_app(AcpTranscriptSearchBar(controller: search)));
      final bar = find.byKey(const ValueKey('acp-transcript-search-bar'));
      final field = find.byKey(const ValueKey('acp-transcript-search-field'));
      await tester.enterText(field, 'needle');
      await tester.pump(const Duration(milliseconds: 200));
      final settled = tester.getSize(bar).height;

      await tester.enterText(field, 'needl');
      await tester.pump();
      expect(
        find.byKey(const ValueKey('acp-transcript-search-pending')),
        findsOneWidget,
      );
      expect(tester.getSize(bar).height, settled);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.getSize(bar).height, settled);

      // The field has a name of its own once the hint is gone.
      expect(tester.getSemantics(field).label, contains('Search chat'));
      semantics.dispose();
    });

    testWidgets('bar says when nothing matches and Escape closes it', (
      tester,
    ) async {
      final search = AcpTranscriptSearchController()
        ..updateEntries(_longTranscript())
        ..open();
      addTearDown(search.dispose);
      await tester.pumpWidget(_app(AcpTranscriptSearchBar(controller: search)));
      await tester.enterText(
        find.byKey(const ValueKey('acp-transcript-search-field')),
        'zebra',
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('0/0'), findsOneWidget);
      expect(find.text('No matches in the loaded transcript'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(search.isOpen, isFalse);
    });

    testWidgets(
      'a short thread leaves its overlays out and reveals the match',
      (tester) async {
        final entries = _longTranscript();
        final controller = ScrollController();
        addTearDown(controller.dispose);
        Widget thread(AcpThreadSearchFocus? focus) => _app(
          Align(
            alignment: Alignment.topCenter,
            // A phone in landscape with the keyboard and find bar up.
            child: SizedBox(
              height: 70,
              child: AcpMessageThread(
                entries: entries,
                controller: controller,
                searchFocus: focus,
              ),
            ),
          ),
        );
        await tester.pumpWidget(thread(null));
        await tester.pumpAndSettle();
        controller.jumpTo(controller.position.maxScrollExtent / 2);
        await tester.pumpAndSettle();
        // Neither the sticky prompt summary nor the prompt navigation fits.
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey('acp-user-prompt-navigation')),
          findsNothing,
        );
        expect(find.textContaining('you · '), findsNothing);

        await tester.pumpWidget(
          thread(
            const AcpThreadSearchFocus(
              entryIndex: 3,
              childKey: 'agent-3',
              entryId: 'agent-3',
              serial: 1,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        // With no summary over it, the match is revealed at the top.
        final match = tester.getRect(find.text('The needle is here.'));
        final viewport = tester.getRect(find.byType(AcpMessageThread));
        expect(match.top, greaterThanOrEqualTo(viewport.top));
        expect(match.bottom, lessThanOrEqualTo(viewport.bottom));
      },
    );

    testWidgets('the thread scrolls to and outlines the focused match', (
      tester,
    ) async {
      final entries = _longTranscript();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      Widget thread(AcpThreadSearchFocus? focus) => _app(
        AcpMessageThread(
          entries: entries,
          controller: controller,
          searchFocus: focus,
        ),
      );
      await tester.pumpWidget(thread(null));
      await tester.pumpAndSettle();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('The needle is here.'), findsNothing);

      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 3,
            childKey: 'agent-3',
            entryId: 'agent-3',
            serial: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('The needle is here.'), findsOneWidget);
      final highlight = find.byKey(
        const ValueKey('acp-search-match-highlight'),
      );
      expect(highlight, findsOneWidget);
      final needleTop = tester.getTopLeft(find.text('The needle is here.')).dy;
      expect(needleTop, greaterThanOrEqualTo(0));
      expect(needleTop, lessThan(200));
    });

    testWidgets('a running tool holding the match stays open when it ends', (
      tester,
    ) async {
      AcpToolCallEntry tool(AcpToolStatus status) => AcpToolCallEntry(
        id: 'tool',
        toolCall: AcpToolCall(
          id: 'tool',
          title: 'Run tests',
          status: status,
          rawOutput: 'needle in the output',
        ),
      );
      const focus = AcpThreadSearchFocus(
        entryIndex: 0,
        childKey: 'tool',
        entryId: 'tool',
        serial: 1,
      );
      await tester.pumpWidget(
        _app(
          AcpMessageThread(
            entries: [tool(AcpToolStatus.running)],
            searchFocus: focus,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        _app(
          AcpMessageThread(
            entries: [tool(AcpToolStatus.completed)],
            searchFocus: focus,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('needle in the output', findRichText: true),
        findsWidgets,
      );
    });

    testWidgets('stepping quickly ends on the latest match', (tester) async {
      final entries = _longTranscript();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      Widget thread(AcpThreadSearchFocus focus) => _app(
        AcpMessageThread(
          entries: entries,
          controller: controller,
          searchFocus: focus,
        ),
        disableAnimations: false,
      );
      await tester.pumpWidget(
        _app(AcpMessageThread(entries: entries, controller: controller)),
      );
      await tester.pumpAndSettle();
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();

      // A far, older target starts seeking; a nearer one supersedes it.
      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 3,
            childKey: 'agent-3',
            entryId: 'agent-3',
            serial: 1,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 55,
            childKey: 'agent-55',
            entryId: 'agent-55',
            serial: 2,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Reply 55'), findsOneWidget);
      expect(find.text('The needle is here.'), findsNothing);
    });

    for (final interruption in ['closing search', 'a drag']) {
      testWidgets('$interruption stops a seek to a far match', (tester) async {
        final entries = _longTranscript();
        final controller = ScrollController();
        addTearDown(controller.dispose);
        Widget thread(AcpThreadSearchFocus? focus) => _app(
          AcpMessageThread(
            entries: entries,
            controller: controller,
            searchFocus: focus,
          ),
          disableAnimations: false,
        );
        await tester.pumpWidget(thread(null));
        await tester.pumpAndSettle();
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();

        const far = AcpThreadSearchFocus(
          entryIndex: 3,
          childKey: 'agent-3',
          entryId: 'agent-3',
          serial: 1,
        );
        await tester.pumpWidget(thread(far));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 30));
        if (interruption == 'closing search') {
          await tester.pumpWidget(thread(null));
        } else {
          await tester.drag(
            find.byType(AcpMessageThread),
            const Offset(0, -40),
          );
        }
        await tester.pumpAndSettle();
        expect(find.text('The needle is here.'), findsNothing);
      });
    }

    testWidgets('a focused tool call or reasoning block expands', (
      tester,
    ) async {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool',
          toolCall: AcpToolCall(
            id: 'tool',
            title: 'Run tests',
            status: AcpToolStatus.completed,
            rawOutput: 'needle in the output',
          ),
        ),
        const AcpThoughtEntry(
          id: 'thought',
          markdown: 'Checking reasoning details\n\nneedle in reasoning',
        ),
      ];
      Widget thread(AcpThreadSearchFocus? focus) =>
          _app(AcpMessageThread(entries: entries, searchFocus: focus));
      await tester.pumpWidget(thread(null));
      await tester.pumpAndSettle();
      expect(find.textContaining('needle in the output'), findsNothing);
      expect(find.textContaining('needle in reasoning'), findsNothing);

      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 0,
            childKey: 'tool',
            entryId: 'tool',
            serial: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('needle in the output', findRichText: true),
        findsWidgets,
      );
      final highlightedCard = find.byWidgetPredicate(
        (widget) => widget is AcpCardFrame && widget.highlighted,
      );
      expect(
        find.descendant(
          of: find.byType(AcpToolCallView),
          matching: highlightedCard,
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 1,
            childKey: 'thought',
            entryId: 'thought',
            serial: 2,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(highlightedCard, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AcpThoughtView),
          matching: highlightedCard,
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('needle in reasoning', findRichText: true),
        findsWidgets,
      );
    });

    testWidgets('a focused tool call inside a collapsed group expands both', (
      tester,
    ) async {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool-1',
          toolCall: AcpToolCall(
            id: 'tool-1',
            title: 'Read first',
            kind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            rawOutput: 'ordinary output',
          ),
        ),
        AcpToolCallEntry(
          id: 'tool-2',
          toolCall: AcpToolCall(
            id: 'tool-2',
            title: 'Run checks',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.completed,
            rawOutput: 'needle inside grouped tool',
          ),
        ),
      ];
      Widget thread(AcpThreadSearchFocus? focus) =>
          _app(AcpMessageThread(entries: entries, searchFocus: focus));
      await tester.pumpWidget(thread(null));
      await tester.pumpAndSettle();
      expect(find.byType(AcpToolCallGroupView), findsOneWidget);
      expect(find.textContaining('needle inside grouped tool'), findsNothing);

      BorderSide frameBorder() {
        final frame = find.byType(AcpCardFrame);
        final outline = tester.widget<DecoratedBox>(
          find.descendant(of: frame, matching: find.byType(DecoratedBox)).first,
        );
        return ((outline.decoration as BoxDecoration).border! as Border).top;
      }

      final normalBorder = frameBorder();

      await tester.pumpWidget(
        thread(
          const AcpThreadSearchFocus(
            entryIndex: 1,
            childKey: 'tool-2',
            entryId: 'tool-2',
            serial: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('needle inside grouped tool', findRichText: true),
        findsWidgets,
      );
      expect(find.textContaining('ordinary output'), findsNothing);
      // Focus replaces the card hairline without outlining the whole row.
      expect(
        frameBorder(),
        BorderSide(color: FluttyTheme.dark.colorScheme.primary, width: 1.5),
      );
      expect(
        find.byKey(const ValueKey('acp-search-match-highlight')),
        findsNothing,
      );

      final expanded = tester.getRect(find.byType(AcpCardFrame));
      await tester.pumpWidget(thread(null));
      await tester.pumpAndSettle();
      expect(frameBorder(), normalBorder);
      expect(tester.getRect(find.byType(AcpCardFrame)), expanded);
      expect(
        find.textContaining('needle inside grouped tool', findRichText: true),
        findsWidgets,
      );
    });

    for (final disableAnimations in [true, false]) {
      testWidgets(
        'scrolls a search match near the end of a long tool group into view '
        '(disableAnimations: $disableAnimations)',
        (tester) async {
          final entries = <AcpTimelineEntry>[
            for (var i = 0; i < 25; i++)
              AcpToolCallEntry(
                id: 'tool-$i',
                toolCall: AcpToolCall(
                  id: 'tool-$i',
                  title: 'Tool step $i',
                  kind: AcpToolKind.execute,
                  status: AcpToolStatus.completed,
                  rawOutput: i == 24
                      ? 'needle at end of group'
                      : 'output $i\nline 2',
                ),
              ),
          ];
          final controller = ScrollController();
          addTearDown(controller.dispose);
          Widget thread(AcpThreadSearchFocus? focus) => _app(
            SizedBox(
              height: 300,
              child: AcpMessageThread(
                entries: entries,
                controller: controller,
                searchFocus: focus,
              ),
            ),
            disableAnimations: disableAnimations,
          );

          await tester.pumpWidget(thread(null));
          await tester.pumpAndSettle();
          expect(find.byType(AcpToolCallGroupView), findsOneWidget);
          expect(controller.offset, 0);

          await tester.pumpWidget(
            thread(
              const AcpThreadSearchFocus(
                entryIndex: 24,
                childKey: 'tool-24',
                entryId: 'tool-24',
                serial: 1,
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(controller.offset, greaterThan(0));
          final threadRect = tester.getRect(find.byType(AcpMessageThread));
          final toolRect = tester.getRect(
            find.byKey(const ValueKey('group-tool-tool-24')),
          );
          final matchText = find.textContaining(
            'needle at end of group',
            findRichText: true,
          );
          expect(matchText, findsWidgets);
          final matchRect = tester.getRect(matchText.first);
          expect(toolRect.top, greaterThanOrEqualTo(threadRect.top - 1));
          expect(toolRect.top, lessThan(threadRect.bottom));
          expect(matchRect.top, greaterThanOrEqualTo(threadRect.top - 1));
          expect(matchRect.top, lessThan(threadRect.bottom));
        },
      );
    }
  });

  group('transcript export sheet', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    Future<void> pumpSheet(
      WidgetTester tester, {
      required AcpTranscriptShare share,
      AcpTranscriptExportSource? source,
    }) async {
      await tester.pumpWidget(
        _app(
          AcpTranscriptExportSheet(
            source: source ?? _exportSource(),
            share: share,
            now: () => DateTime(2026, 10, 9, 14, 3),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('the dialog on a wide screen has a close button', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(1024, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showAcpTranscriptExportSheet(
                  context,
                  source: _exportSource(),
                  share: (_, _, _) async {},
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      final close = find.byKey(const ValueKey('acp-export-close'));
      expect(tester.getSize(close).width, greaterThanOrEqualTo(44));
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    });

    testWidgets('previews the export and shares it as a Markdown file', (
      tester,
    ) async {
      String? shared;
      String? sharedName;
      await pumpSheet(
        tester,
        share: (context, markdown, fileName) async {
          shared = markdown;
          sharedName = fileName;
        },
      );
      expect(find.text('Export chat'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('acp-export-history-notice')),
        findsOneWidget,
      );
      expect(find.textContaining('# Debug session'), findsOneWidget);
      expect(find.textContaining('private chain'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('acp-export-share')));
      await tester.pump();
      expect(shared, contains('Found it.'));
      expect(shared, isNot(contains('private chain')));
      expect(sharedName, 'monkeyssh-chat-20261009-1403.md');
    });

    testWidgets('a long preview leaves out an emoji at its cut', (
      tester,
    ) async {
      // One more character shifts the emoji pairs, so that one of the two
      // exports has a pair across the cut.
      for (final lead in ['', 'x']) {
        await pumpSheet(
          tester,
          share: (context, markdown, fileName) async {},
          source: AcpTranscriptExportSource(
            title: 'Long',
            agentLabel: 'Copilot CLI',
            entries: [
              AcpAssistantMessageEntry(
                id: 'agent',
                markdown: '$lead${'😀' * kAcpExportPreviewChars}',
              ),
            ],
          ),
        );
        final preview = tester
            .widget<SelectableText>(find.byType(SelectableText))
            .data!;
        expect(preview.length, greaterThan(kAcpExportPreviewChars - 2));
        expect(preview, endsWith('😀'));
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });

    testWidgets('includes reasoning only when switched on', (tester) async {
      String? shared;
      await pumpSheet(
        tester,
        share: (context, markdown, fileName) async => shared = markdown,
      );
      await tester.tap(
        find.byKey(const ValueKey('acp-export-include-reasoning')),
      );
      await tester.pump();
      expect(find.textContaining('private chain'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('acp-export-share')));
      await tester.pump();
      expect(shared, contains('private chain'));
    });

    testWidgets('hides the reasoning switch when there is none', (
      tester,
    ) async {
      await pumpSheet(
        tester,
        source: _exportSource(reasoning: false),
        share: (context, markdown, fileName) async {},
      );
      expect(
        find.byKey(const ValueKey('acp-export-include-reasoning')),
        findsNothing,
      );
    });

    testWidgets('copies the Markdown and confirms in place', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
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
      await pumpSheet(tester, share: (context, markdown, fileName) async {});
      await tester.tap(find.byKey(const ValueKey('acp-export-copy')));
      await tester.pump();
      expect(copied, startsWith('# Debug session'));
      expect(find.text('Copied'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Copy'), findsOneWidget);
    });

    testWidgets('keeps Copy and Share above the system navigation bar', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          AcpTranscriptExportSheet(
            source: _exportSource(),
            share: (context, markdown, fileName) async {},
          ),
          padding: const EdgeInsets.only(bottom: 48),
        ),
      );
      await tester.pump();
      final share = tester.getRect(
        find.byKey(const ValueKey('acp-export-share')),
      );
      expect(share.bottom, lessThanOrEqualTo(800 - 48));
    });

    testWidgets('says so when copying fails', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.setData'
            ? throw PlatformException(code: 'TransactionTooLarge')
            : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await pumpSheet(tester, share: (context, markdown, fileName) async {});
      await tester.tap(find.byKey(const ValueKey('acp-export-copy')));
      await tester.pump();
      expect(
        find.text('Couldn’t copy the transcript. Use Share instead.'),
        findsOneWidget,
      );
      expect(find.text('Copied'), findsNothing);
    });

    testWidgets(
      'does not copy an export too large for the Android clipboard',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        var copies = 0;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') copies++;
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await pumpSheet(
          tester,
          share: (context, markdown, fileName) async {},
          source: AcpTranscriptExportSource(
            title: 'Huge',
            agentLabel: 'Agent',
            entries: [
              AcpAssistantMessageEntry(
                id: 'big',
                markdown: 'y' * (kAcpExportMaxAndroidCopyBytes + 1),
              ),
            ],
          ),
        );
        await tester.tap(find.byKey(const ValueKey('acp-export-copy')));
        await tester.pump();
        expect(copies, 0);
        expect(
          find.text('This transcript is too large to copy. Use Share instead.'),
          findsOneWidget,
        );
      },
    );

    test('saves to a file only where sharing a file falls short', () {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      for (final (platform, saves) in [
        (TargetPlatform.android, false),
        (TargetPlatform.iOS, false),
        // The sandboxed macOS app has no Save-panel entitlement; its share
        // sheet reads a file private to the app container.
        (TargetPlatform.macOS, false),
        (TargetPlatform.linux, true),
        (TargetPlatform.windows, true),
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        expect(acpExportSavesToFile, saves, reason: '$platform');
      }
    });

    test('a new export file replaces what earlier exports left', () async {
      final temp = Directory.systemTemp.createTempSync('acp-export-test');
      addTearDown(() => temp.deleteSync(recursive: true));
      final first = await writeAcpTranscriptExportFile(
        [1, 2, 3],
        'first.md',
        temporaryDirectory: temp,
      );
      expect(first.existsSync(), isTrue);
      final second = await writeAcpTranscriptExportFile(
        [4],
        'second.md',
        temporaryDirectory: temp,
      );
      expect(first.existsSync(), isFalse);
      expect(second.readAsBytesSync(), [4]);
      expect(second.parent.path, endsWith(kAcpExportFolderName));
    });

    testWidgets('fits a short screen with large text without overflow', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(640, 300)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(640, 300),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: AcpTranscriptExportSheet(
                source: _exportSource(),
                share: (context, markdown, fileName) async {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final share = tester.getRect(
        find.byKey(const ValueKey('acp-export-share')),
      );
      expect(share.bottom, lessThanOrEqualTo(300));
    });

    testWidgets('announces a copy or share failure', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpSheet(
        tester,
        share: (context, markdown, fileName) async =>
            throw PlatformException(code: 'unavailable'),
      );
      await tester.tap(find.byKey(const ValueKey('acp-export-share')));
      await tester.pump();
      expect(
        tester.getSemantics(find.byKey(const ValueKey('acp-export-error'))),
        matchesSemantics(
          isLiveRegion: true,
          label: 'Couldn’t open the share sheet. Copy the Markdown instead.',
        ),
      );
      semantics.dispose();
    });

    testWidgets('explains a share failure', (tester) async {
      await pumpSheet(
        tester,
        share: (context, markdown, fileName) async =>
            throw PlatformException(code: 'unavailable'),
      );
      await tester.tap(find.byKey(const ValueKey('acp-export-share')));
      await tester.pump();
      expect(
        find.text('Couldn’t open the share sheet. Copy the Markdown instead.'),
        findsOneWidget,
      );
    });
  });
}
