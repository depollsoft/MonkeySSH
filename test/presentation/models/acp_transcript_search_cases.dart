// ignore_for_file: public_member_api_docs

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/controllers/acp_transcript_search_controller.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_search.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_virtualization.dart';

List<AcpTimelineEntry> _transcript() => [
  AcpUserPromptEntry(
    id: 'user-1',
    parts: const [
      AcpTextPart('Why does the Widget fail?'),
      AcpResourcePart(AcpResourceRef(uri: '/repo/widget_spec.md')),
    ],
  ),
  const AcpThoughtEntry(id: 'thought-1', markdown: 'Check the widget tree'),
  AcpToolCallEntry(
    id: 'tool-1',
    toolCall: AcpToolCall(
      id: 't1',
      title: 'Run flutter test',
      status: AcpToolStatus.failed,
      rawInput: 'flutter test test/widget_test.dart',
      rawOutput: 'Expected: widget found',
      diffs: const [
        AcpDiff(
          path: 'lib/main.dart',
          unifiedDiff: '--- a/lib/main.dart\n+++ b/lib/main.dart\n+widget',
        ),
      ],
    ),
  ),
  const AcpAssistantMessageEntry(
    id: 'agent-1',
    markdown: 'The widget is missing. ![shot](data:image/png;base64,d2lkZ2V0d2lkZ2V0)',
  ),
  AcpPlanEntry(
    id: 'plan',
    plan: AcpPlan(items: const [AcpPlanItem(title: 'Fix the widget')]),
  ),
  const AcpStatusEntry(id: 'status-stop', message: 'Widget turn ended'),
];

void registerAcpTranscriptSearchTests() {
  group('searchAcpTranscript', () {
    test('finds every content type, case-insensitively, in order', () {
      final result = searchAcpTranscript(_transcript(), 'WIDGET');
      final sources = result.matches.map((match) => match.source).toList();
      expect(sources.first, AcpTranscriptMatchSource.user);
      expect(sources.toSet(), containsAll(AcpTranscriptMatchSource.values));
      expect(result.capped, isFalse);
      // Matches never come from the inline image payload.
      final agentMatches = result.matches.where(
        (match) => match.source == AcpTranscriptMatchSource.agent,
      );
      expect(agentMatches, hasLength(1));
    });

    test('names the entry and thread child holding each match', () {
      final result = searchAcpTranscript(_transcript(), 'flutter test');
      expect(result.matches, hasLength(2));
      for (final match in result.matches) {
        expect(match.entryIndex, 2);
        expect(match.entryId, 'tool-1');
        expect(match.childKey, 'tool-1');
      }
    });

    test('builds a snippet around the match', () {
      final match = searchAcpTranscript(
        _transcript(),
        'missing',
      ).matches.single;
      expect(match.snippet.match, 'missing');
      expect(match.snippet.before, 'The widget is ');
      expect(match.snippet.after, startsWith('. '));
    });

    test('targets the virtual segment of a long reply', () {
      final long = [
        for (var i = 0; i < 400; i++) 'Paragraph $i of filler text.\n\n',
        'needle at the end',
      ].join();
      final entries = [AcpAssistantMessageEntry(id: 'long', markdown: long)];
      final match = searchAcpTranscript(entries, 'needle').matches.single;
      final segments = splitAcpMarkdownForVirtualizationIncremental(long)
          .chunks;
      expect(segments.length, greaterThan(1));
      expect(match.childKey, 'long-markdown-part-${segments.length - 1}');
    });

    test('searches nested subagent output under its top-level entry', () {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool-launch',
          isSubagent: true,
          toolCall: AcpToolCall(id: 'launch', title: 'Launch helper'),
        ),
        AcpSubagentTranscriptEntry(
          id: 'subagent-launch',
          launchToolCallId: 'launch',
          entries: const [
            AcpAssistantMessageEntry(
              id: 'nested',
              markdown: 'nested answer',
              parentToolCallId: 'launch',
            ),
          ],
        ),
      ];
      final match = searchAcpTranscript(entries, 'answer').matches.single;
      expect(match.entryIndex, 1);
      expect(match.entryId, 'nested');
      expect(match.childKey, 'nested');
    });

    test('re-reads a rebuilt subagent transcript only where it changed', () {
      const nested = AcpAssistantMessageEntry(
        id: 'nested',
        markdown: 'nested answer',
        parentToolCallId: 'launch',
      );
      final launch = AcpToolCallEntry(
        id: 'tool-launch',
        isSubagent: true,
        toolCall: AcpToolCall(id: 'launch', title: 'Launch helper'),
      );
      // The mapper builds a new subagent wrapper on every refresh around the
      // same nested entries.
      List<AcpTimelineEntry> mapped() => [
        launch,
        AcpSubagentTranscriptEntry(
          id: 'subagent-launch',
          launchToolCallId: 'launch',
          entries: const [nested],
        ),
      ];
      final index = AcpTranscriptSearchIndex();
      expect(index.search(mapped(), 'answer').matches, hasLength(1));
      final built = index.debugEntryTextBuilds;
      expect(index.search(mapped(), 'answer').matches, hasLength(1));
      expect(index.debugEntryTextBuilds, built);
    });

    test('caps the number of matches', () {
      final entries = [
        AcpAssistantMessageEntry(id: 'many', markdown: 'a' * 50),
      ];
      final result = searchAcpTranscript(entries, 'a', maxMatches: 10);
      expect(result.matches, hasLength(10));
      expect(result.capped, isTrue);
    });

    test('searches tool call subject and command presentation output', () {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool-stream',
          toolCall: AcpToolCall(
            id: 'cmd-1',
            title: 'Run shell',
            subject: 'cargo test --workspace',
            presentation: const AcpCommandToolPresentation(
              command: 'cargo test --workspace',
              streamedOutput: 'compiling alpha_crate\n',
              stderr: 'warning: beta_unused',
            ),
          ),
        ),
      ];
      expect(searchAcpTranscript(entries, 'alpha_crate').matches, hasLength(1));
      expect(searchAcpTranscript(entries, 'beta_unused').matches, hasLength(1));
      expect(searchAcpTranscript(entries, 'cargo test').matches, hasLength(1));
    });

    test(
      'deduplicates identical rawOutput and command presentation fields',
      () {
        final entries = <AcpTimelineEntry>[
          AcpToolCallEntry(
            id: 'tool-dedupe',
            toolCall: AcpToolCall(
              id: 'cmd-dedupe',
              title: 'Run tests',
              subject: 'dart test',
              rawOutput: 'unique_marker_42\n',
              presentation: const AcpCommandToolPresentation(
                command: 'dart test',
                streamedOutput: 'unique_marker_42\n',
                stdout: 'unique_marker_42',
              ),
            ),
          ),
        ];
        expect(
          searchAcpTranscript(entries, 'unique_marker_42').matches,
          hasLength(1),
        );
        expect(searchAcpTranscript(entries, 'dart test').matches, hasLength(1));
      },
    );

    test('finds a phrase split across virtual segments', () {
      final entries = [
        AcpUserPromptEntry(
          id: 'long-prompt',
          parts: [AcpTextPart('${'x' * 2043} foo bar')],
        ),
      ];
      final match = searchAcpTranscript(entries, 'foo bar').matches.single;
      expect(match.childKey, 'long-prompt');
      expect(match.snippet.match, 'foo bar');
    });

    test('keeps the newest matches when there are too many', () {
      final entries = [
        for (var i = 0; i < 1500; i++)
          AcpAssistantMessageEntry(id: 'reply-$i', markdown: 'error $i'),
      ];
      final result = searchAcpTranscript(entries, 'error');
      expect(result.capped, isTrue);
      expect(result.matches, hasLength(kAcpTranscriptSearchMaxMatches));
      expect(result.matches.last.entryId, 'reply-1499');
      expect(result.matches.first.entryIndex, 1500 - 999);
    });

    test('skips inline payloads in tool output', () {
      final entries = [
        AcpToolCallEntry(
          id: 'tool',
          toolCall: AcpToolCall(
            id: 'tool',
            title: 'Screenshot',
            rawOutput: 'saved data:image/png;base64,QUJDREVGR0hJSktMTU5P',
          ),
        ),
      ];
      expect(searchAcpTranscript(entries, 'hijk').matches, isEmpty);
      expect(searchAcpTranscript(entries, 'saved').matches, hasLength(1));
    });

    test('skips wrapped payloads in short replies, reasoning and tools', () {
      final entries = [
        const AcpAssistantMessageEntry(
          id: 'reply',
          markdown:
              'See ![diagram](data:image/\npng;base64,iVBORw0KGgoAAAA) and '
              '![chart](data:image/png;base64,QUJD\nREVGRw==) here.',
        ),
        const AcpThoughtEntry(
          id: 'thought',
          markdown: 'Pasted data:image/png;base64,SElKSw\n  TE1OTw==\nnext',
        ),
        AcpToolCallEntry(
          id: 'tool',
          toolCall: AcpToolCall(
            id: 'tool',
            title: 'Screenshot',
            rawOutput: 'saved data:image/png;base64,UVJTVA\nVVZXWA==',
          ),
        ),
      ];
      for (final query in ['iVBORw0K', 'REVGRw', 'TE1OTw', 'VVZXWA']) {
        expect(
          searchAcpTranscript(entries, query).matches,
          isEmpty,
          reason: query,
        );
      }
      final here = searchAcpTranscript(entries, 'here').matches.single;
      expect(here.snippet.before, isNot(contains('iVBOR')));
      expect(searchAcpTranscript(entries, 'next').matches, hasLength(1));
      expect(searchAcpTranscript(entries, 'saved').matches, hasLength(1));
    });

    test('matches letters whose lower case is longer', () {
      final entries = [
        const AcpAssistantMessageEntry(
          id: 'a',
          markdown: 'Flights to İSTANBUL and Ankara',
        ),
      ];
      final istanbul = searchAcpTranscript(entries, 'İstanbul').matches.single;
      expect(istanbul.snippet.match, 'İSTANBUL');
      expect(istanbul.snippet.after, ' and Ankara');
      final ankara = searchAcpTranscript(entries, 'ankara').matches.single;
      expect(ankara.snippet.match, 'Ankara');
    });

    test('keeps only the newest occurrences inside one entry', () {
      final entries = [
        AcpAssistantMessageEntry(id: 'many', markdown: 'a' * 50),
      ];
      final result = searchAcpTranscript(entries, 'a', maxMatches: 10);
      expect(result.capped, isTrue);
      expect(result.matches.map((match) => match.start), [
        for (var i = 40; i < 50; i++) i,
      ]);
    });

    test('a long code block split for display has no phantom fences', () {
      final markdown = '```text\n${'line of code\n' * 1500}```\n';
      expect(
        splitAcpMarkdownForVirtualizationIncremental(markdown).chunks.length,
        greaterThan(1),
      );
      final entries = [
        AcpAssistantMessageEntry(id: 'code', markdown: markdown),
      ];
      final result = searchAcpTranscript(entries, '```');
      expect(result.matches, hasLength(2));
      expect(result.matches.first.childKey, 'code');
      expect(result.matches.last.childKey, startsWith('code-markdown-part-'));
    });

    test('indexes only original prompt fences across virtual segments', () {
      final line = 'x' * 1100;
      final entries = [
        AcpUserPromptEntry(
          id: 'prompt',
          parts: [
            const AcpTextPart('Review this'),
            AcpTextPart('```text\n$line\n$line\n```'),
          ],
        ),
      ];
      final matches = searchAcpTranscript(entries, '```').matches;
      expect(matches.map((match) => match.childKey), [
        'prompt-user-p1',
        'prompt-user-p1-1',
      ]);
      expect(matches.last.start, 'Review this```text\n$line\n$line\n'.length);
    });

    test('ignores blank queries', () {
      expect(searchAcpTranscript(_transcript(), '   ').matches, isEmpty);
    });

    test('searches tool call reasons', () {
      final entries = <AcpTimelineEntry>[
        AcpToolCallEntry(
          id: 'tool-reason',
          toolCall: AcpToolCall(
            id: 'tool-reason',
            title: 'Run tests',
            subject: 'flutter test',
            reason: 'Verify OAuth PKCE refresh handling',
            status: AcpToolStatus.completed,
          ),
        ),
      ];
      final result = searchAcpTranscript(entries, 'pkce refresh');
      expect(result.matches, hasLength(1));
      expect(result.matches.single.source, AcpTranscriptMatchSource.tool);
      expect(result.matches.single.entryId, 'tool-reason');
    });
  });

  group('AcpTranscriptSearchController', () {
    test('debounces typing and starts at the newest match', () {
      fakeAsync((async) {
        final controller = AcpTranscriptSearchController()
          ..updateEntries(_transcript())
          ..open()
          ..setQuery('widget');
        expect(controller.result.matches, isEmpty);
        expect(controller.isSettled, isFalse);
        async.elapse(const Duration(milliseconds: 200));
        final count = controller.result.matches.length;
        expect(count, greaterThan(3));
        expect(controller.activeIndex, count - 1);
        expect(controller.focus?.entryId, 'status-stop');
        controller.dispose();
      });
    });

    test('steps older and newer, wrapping, with a new serial each time', () {
      fakeAsync((async) {
        final controller = AcpTranscriptSearchController()
          ..updateEntries(_transcript())
          ..open()
          ..setQuery('widget');
        async.elapse(const Duration(milliseconds: 200));
        final count = controller.result.matches.length;
        final serial = controller.focus!.serial;
        controller.previous();
        expect(controller.activeIndex, count - 2);
        expect(controller.focus!.serial, greaterThan(serial));
        controller
          ..next()
          ..next();
        expect(controller.activeIndex, 0);
        controller.dispose();
      });
    });

    test('keeps the active match without scrolling as output streams', () {
      fakeAsync((async) {
        final entries = _transcript();
        final controller = AcpTranscriptSearchController()
          ..updateEntries(entries)
          ..open()
          ..setQuery('flutter test');
        async.elapse(const Duration(milliseconds: 200));
        controller.previous();
        final focus = controller.focus!;
        controller.updateEntries([
          ...entries,
          const AcpAssistantMessageEntry(id: 'more', markdown: 'streamed'),
        ]);
        async.elapse(const Duration(seconds: 1));
        expect(controller.focus!.childKey, focus.childKey);
        expect(controller.focus!.serial, focus.serial);
        controller.dispose();
      });
    });

    test('Return steps while output streams in', () {
      fakeAsync((async) {
        final entries = _transcript();
        final controller = AcpTranscriptSearchController()
          ..updateEntries(entries)
          ..open()
          ..setQuery('widget');
        async.elapse(const Duration(milliseconds: 200));
        final newest = controller.activeIndex!;
        controller.updateEntries([
          ...entries,
          const AcpAssistantMessageEntry(id: 'more', markdown: 'streaming'),
        ]);
        expect(controller.isSettled, isTrue);
        controller.previous();
        expect(controller.activeIndex, newest - 1);
        async.elapse(const Duration(seconds: 1));
        controller.dispose();
      });
    });

    test('stepping right after typing lands on the newest match first', () {
      fakeAsync((async) {
        final controller = AcpTranscriptSearchController()
          ..updateEntries(_transcript())
          ..open()
          ..setQuery('widget');
        async.elapse(const Duration(milliseconds: 50));
        controller.previous();
        expect(controller.activeIndex, controller.result.matches.length - 1);
        controller.dispose();
      });
    });

    test('closing forgets the query and its matches', () {
      fakeAsync((async) {
        final controller = AcpTranscriptSearchController()
          ..updateEntries(_transcript())
          ..open()
          ..setQuery('widget');
        async.elapse(const Duration(milliseconds: 200));
        controller.close();
        expect(controller.isOpen, isFalse);
        expect(controller.query, isEmpty);
        expect(controller.result.matches, isEmpty);
        expect(controller.focus, isNull);
        controller.dispose();
      });
    });

    test('a new search counts its field as focused until it reports', () {
      final controller = AcpTranscriptSearchController()..open();
      expect(controller.fieldFocusPending, isTrue);
      // Even a failed focus request ends the wait.
      controller.fieldFocused = false;
      expect(controller.fieldFocusPending, isFalse);
      expect(controller.fieldFocused, isFalse);

      // Opening it again only asks for focus; nothing is pending.
      controller.open();
      expect(controller.fieldFocusPending, isFalse);
      controller
        ..close()
        ..open();
      expect(controller.fieldFocusPending, isTrue);
      controller.fieldFocused = true;
      expect(controller.fieldFocusPending, isFalse);
      controller.dispose();
    });
  });
}
