import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_virtualization.dart';
import 'package:monkeyssh/presentation/widgets/acp_thread_projection.dart';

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

/// Registers tests from acp_thread_projection_test.dart.
void registerPresentationWidgetsAcpThreadProjectionTests() {
  group('acp_thread_projection', () {
    test('tail projection bounds short history and handles no entries', () {
      final empty = projectAcpThreadWindow([]);
      expect(empty.startEntryIndex, 0);
      expect(empty.children, isEmpty);
      expect(empty.initialVisibleChildren, 0);
      final entries = [
        for (var i = 0; i < 100; i++)
          AcpAssistantMessageEntry(id: '$i', markdown: 'message $i'),
      ];
      final tail = projectAcpThreadWindow(entries);
      expect(tail.startEntryIndex, 52);
      expect(tail.initialVisibleChildren, 48);
      expect(tail.children.map((child) => child.entry), entries.skip(52));
      expect(
        tail.children.map((child) => child.entryIndex),
        List.generate(48, (i) => i + 52),
      );
    });
    test(
      'long plans and expanded summaries use the transcript segment budget',
      () {
        final markdown = List.filled(
          1200,
          'A paragraph of response.\n\n',
        ).join();
        final summary = AcpStatusEntry(
          id: 'summary',
          message: 'Context compacted',
          body: AcpAssistantMessageEntry(id: 'body', markdown: markdown),
        );
        final plan = AcpPlanEntry(
          id: 'plan',
          plan: AcpPlan(markdown: markdown),
        );
        expect(projectAcpThreadWindow([summary]).children, hasLength(1));
        for (final entry in [plan, summary]) {
          final tail = projectAcpThreadWindow(
            [entry],
            expandedActivities: {'summary'},
          );
          final parts = tail.children.where((child) => child.markdown != null);
          expect(tail.initialVisibleChildren, 1);
          expect(parts.length, greaterThan(1));
          expect(parts.map((p) => p.markdown).join(), markdown);
          expect(
            tail.children.map((p) => p.keyValue).toSet(),
            hasLength(tail.children.length),
          );
        }
      },
    );

    test('a short expanded activity keeps its header in the tail', () {
      const summary = AcpStatusEntry(
        id: 'summary',
        message: 'Context compacted',
        body: AcpAssistantMessageEntry(id: 'body', markdown: 'Short'),
      );
      final tail = projectAcpThreadWindow(
        [summary],
        expandedActivities: {'summary'},
      );
      expect(tail.initialVisibleChildren, 2);
    });

    test('oversized assistant tail starts at its last virtual segment', () {
      final markdown = List.filled(1200, 'A paragraph of response.\n\n').join();
      final entry = AcpAssistantMessageEntry(id: 'large', markdown: markdown);
      final tail = projectAcpThreadWindow([
        entry,
        const AcpStatusEntry(id: 'done', message: 'done'),
      ]);
      expect(tail.startEntryIndex, 0);
      expect(tail.initialVisibleChildren, 2);
      final chunks = tail.children
          .where((child) => child.entry.id == 'large')
          .toList();
      expect(chunks.length, greaterThan(1));
      expect(chunks.first.keyValue, 'large');
      expect(chunks.last.keyValue, 'large-markdown-part-${chunks.length - 1}');
      expect(chunks.map((child) => child.markdown).join(), markdown);
      expect(chunks.first.isEntryContinuation, isFalse);
      expect(chunks.last.isEntryContinuation, isTrue);
    });

    test(
      'budgets each subagent as a single row and virtualizes its own window',
      () {
        final markdown = List.filled(
          1200,
          'A paragraph of response.\n\n',
        ).join();
        AcpSubagentTranscriptEntry transcript(
          int count, {
          bool largeTail = false,
        }) => AcpSubagentTranscriptEntry(
          id: 'subagent-launch',
          launchToolCallId: 'launch',
          entries: [
            for (var i = 0; i < count; i++)
              AcpAssistantMessageEntry(
                id: 'nested-$i',
                markdown: 'nested $i',
                parentToolCallId: 'launch',
              ),
            if (largeTail)
              AcpSubagentTranscriptEntry(
                id: 'subagent-inner',
                launchToolCallId: 'inner',
                entries: [
                  AcpAssistantMessageEntry(
                    id: 'inner-large',
                    markdown: markdown,
                    parentToolCallId: 'inner',
                  ),
                ],
              ),
          ],
        );

        final agent = transcript(300, largeTail: true);
        final root = projectAcpThreadWindow([agent]);
        expect(root.children.single.entry, same(agent));
        final inner = agent.entries.last as AcpSubagentTranscriptEntry;
        final window = projectAcpThreadWindow(inner.windowEntries);
        expect(window.children.length, greaterThan(1));
        expect(window.children.map((c) => c.markdown).join(), markdown);
        expect(window.initialVisibleChildren, 1);
      },
    );

    test('user prompt summary normalizes text and attachment-only prompts', () {
      expect(
        acpUserPromptSummary(
          AcpUserPromptEntry(
            id: 'text',
            parts: const [
              AcpTextPart('  first\nline  '),
              AcpTextPart('second'),
            ],
          ),
        ),
        'first line second',
      );
      final hugeSummary = acpUserPromptSummary(
        AcpUserPromptEntry(
          id: 'huge-text',
          parts: [AcpTextPart(List.filled(50000, 'diagnostic').join(' '))],
        ),
      );
      expect(hugeSummary, hasLength(240));
      expect(hugeSummary, endsWith('…'));

      // An emoji at the cut is left out, not cut in half.
      final emojiAtCut = '${'x' * 238}😀 and more';
      for (final part in [
        AcpTextPart(emojiAtCut),
        AcpImagePart(AcpImageContent(bytes: _pngBytes, label: emojiAtCut)),
      ]) {
        expect(
          acpUserPromptSummary(AcpUserPromptEntry(id: 'emoji', parts: [part])),
          '${'x' * 238}…',
        );
      }

      expect(
        acpUserPromptSummary(
          AcpUserPromptEntry(
            id: 'attachments',
            parts: [
              AcpImagePart(AcpImageContent(bytes: _pngBytes, label: 'diagram')),
              const AcpResourcePart(
                AcpResourceRef(uri: 'file:///repo/lib/main.dart'),
              ),
            ],
          ),
        ),
        'diagram · main.dart',
      );
    });

    AcpToolCallEntry toolEntry(
      String id, {
      bool isSubagent = false,
      List<AcpImageContent> images = const [],
      List<AcpAudioClip> audio = const [],
      List<McpUiAttachment> mcpUiAttachments = const [],
    }) => AcpToolCallEntry(
      id: id,
      isSubagent: isSubagent,
      toolCall: AcpToolCall(
        id: id,
        title: 'Tool $id',
        kind: AcpToolKind.read,
        status: AcpToolStatus.completed,
        images: images,
        audio: audio,
        mcpUiAttachments: mcpUiAttachments,
      ),
    );

    test('isGroupableAcpToolCall excludes subagents and rich attachments', () {
      expect(isGroupableAcpToolCall(toolEntry('plain')), isTrue);
      expect(
        isGroupableAcpToolCall(toolEntry('subagent', isSubagent: true)),
        isFalse,
      );
      expect(
        isGroupableAcpToolCall(
          toolEntry('img', images: [AcpImageContent(bytes: _pngBytes)]),
        ),
        isFalse,
      );
      expect(
        isGroupableAcpToolCall(
          toolEntry('aud', audio: const [AcpAudioClip(data: 'AAAA')]),
        ),
        isFalse,
      );
      expect(
        isGroupableAcpToolCall(
          toolEntry(
            'mcp',
            mcpUiAttachments: [
              McpUiAttachment(
                id: 'ui-1',
                resourceUri: 'ui://test/view',
                title: 'Test view',
              ),
            ],
          ),
        ),
        isFalse,
      );
    });

    test('acpToolRunStart walks back to run start and respects splits', () {
      final entries = <AcpTimelineEntry>[
        const AcpStatusEntry(id: 's0', message: 'start'),
        toolEntry('t1'),
        toolEntry('t2'),
        toolEntry('t3'),
        toolEntry('sub', isSubagent: true),
        toolEntry('t5'),
      ];
      expect(acpToolRunStart(entries, -1), -1);
      expect(acpToolRunStart(entries, 6), 6);
      expect(acpToolRunStart(entries, 0), 0);
      expect(acpToolRunStart(entries, 3), 1);
      expect(acpToolRunStart(entries, 3, splitBeforeEntryIndex: 2), 2);
      expect(acpToolRunStart(entries, 4), 4);
      expect(acpToolRunStart(entries, 5), 5);
    });

    test('acpGroupedRunStart and buildAcpThreadChildren group queued prompts '
        'and respect splits', () {
      AcpUserPromptEntry queued(String id) => AcpUserPromptEntry(
        id: id,
        localMessageId: 'local-$id',
        queued: true,
        parts: [AcpTextPart('Queued $id')],
      );

      final entries = <AcpTimelineEntry>[
        AcpUserPromptEntry(id: 'u0', parts: const [AcpTextPart('sent')]),
        const AcpAssistantMessageEntry(id: 'a1', markdown: 'working'),
        queued('q1'),
        queued('q2'),
        queued('q3'),
      ];

      expect(acpGroupedRunStart(entries, 0), 0);
      expect(acpGroupedRunStart(entries, 4), 2);
      expect(acpGroupedRunStart(entries, 4, splitBeforeEntryIndex: 3), 3);

      final children = buildAcpThreadChildren(entries, startEntryIndex: 0);
      expect(children, hasLength(3));
      expect(children[0].isQueuedGroup, isFalse);
      expect(children[2].isQueuedGroup, isTrue);
      expect(children[2].keyValue, 'queued-group-q1');
      expect(children[2].entryIndex, 2);
      expect(children[2].lastEntry.id, 'q3');
      expect(children[2].lastEntryIndex, 4);
      expect(children[2].queuedGroupEntries?.map((e) => e.id), [
        'q1',
        'q2',
        'q3',
      ]);
      expect(children[2].queuedGroupEntryIndices, [2, 3, 4]);
      expect(
        estimateAcpThreadChildCount(entries, startEntryIndex: 0),
        children.length,
      );

      final splitChildren = buildAcpThreadChildren(
        entries,
        startEntryIndex: 0,
        splitBeforeEntryIndex: 3,
      );
      expect(splitChildren, hasLength(4));
      expect(splitChildren[2].queuedGroupEntries?.map((e) => e.id), ['q1']);
      expect(splitChildren[3].queuedGroupEntries?.map((e) => e.id), [
        'q2',
        'q3',
      ]);
      expect(
        estimateAcpThreadChildCount(
          entries,
          startEntryIndex: 0,
          splitBeforeEntryIndex: 3,
        ),
        splitChildren.length,
      );

      final tail = projectAcpThreadWindow(entries);
      expect(tail.children.last.isQueuedGroup, isTrue);
      expect(tail.children.last.queuedGroupEntries, hasLength(3));
    });

    test('queued prompt projection preserves part keys for search and '
        'virtualizes expanded oversized pastes when stack is expanded', () {
      final hugePaste = List.generate(
        180,
        (i) => '2026-12-09T10:00:$i INFO diagnostics line_$i payload',
      ).join('\n');
      expect(hugePaste.length, greaterThan(kAcpTextVirtualChunkChars));

      final q1 = AcpUserPromptEntry(
        id: 'q1',
        localMessageId: 'local-1',
        queued: true,
        parts: [const AcpTextPart('intro'), AcpTextPart(hugePaste)],
      );
      final q2 = AcpUserPromptEntry(
        id: 'q2',
        localMessageId: 'local-2',
        queued: true,
        parts: const [AcpTextPart('follow up')],
      );
      final entries = <AcpTimelineEntry>[q1, q2];

      // Transcript search passes `expandedActivities: null` and must get
      // part- and chunk-specific keys instead of `queued-group-*`.
      final searchChildren = buildAcpThreadChildren(
        [q1],
        startEntryIndex: 0,
        endEntryIndex: 1,
        expandedActivities: null,
      );
      expect(searchChildren.length, greaterThan(2));
      expect(searchChildren.first.isQueuedGroup, isFalse);
      expect(searchChildren.first.keyValue, 'q1');
      expect(searchChildren[1].keyValue, 'q1-user-p1');
      expect(searchChildren.last.keyValue, startsWith('q1-user-p1-'));
      expect(
        acpUserPromptExpansionKeysForChildKey(q1, searchChildren.last.keyValue),
        [acpUserPromptPartExpansionKey('q1', 1)],
      );

      // Collapsed stack stays a single grouped row even if part 1 is expanded.
      final expandedSet = {acpUserPromptPartExpansionKey('q1', 1)};
      final collapsedChildren = buildAcpThreadChildren(
        entries,
        startEntryIndex: 0,
        expandedActivities: expandedSet,
      );
      expect(collapsedChildren, hasLength(1));
      expect(collapsedChildren.single.isQueuedGroup, isTrue);
      expect(
        estimateAcpThreadChildCount(
          entries,
          startEntryIndex: 0,
          expandedActivities: expandedSet,
        ),
        1,
      );

      // Expanded stack with expanded >kAcpTextVirtualChunkChars paste splits
      // into header + bounded chunk segments + sibling items.
      final virtualChildren = buildAcpThreadChildren(
        entries,
        startEntryIndex: 0,
        expandedActivities: expandedSet,
        queuedStackExpanded: true,
      );
      expect(virtualChildren.first.isQueuedStackSegment, isTrue);
      expect(
        virtualChildren.first.queuedStackSegment!.kind,
        AcpQueuedStackSegmentKind.header,
      );
      expect(virtualChildren.first.queuedStackSegment!.paintTop, isTrue);
      expect(virtualChildren.first.queuedStackSegment!.paintBottom, isFalse);
      expect(virtualChildren.first.isFirstChildOfEntry, isTrue);
      expect(virtualChildren.first.isEntryContinuation, isFalse);

      final q1Segments = virtualChildren
          .where(
            (c) =>
                c.queuedStackSegment?.kind == AcpQueuedStackSegmentKind.item &&
                c.entry.id == 'q1',
          )
          .toList();
      expect(q1Segments.length, greaterThan(2));
      expect(q1Segments.first.keyValue, 'q1');
      expect(q1Segments.first.queuedStackSegment!.isFirstSegmentOfItem, isTrue);
      expect(q1Segments.first.queuedStackSegment!.isLastSegmentOfItem, isFalse);
      expect(q1Segments.first.isEntryContinuation, isTrue);
      expect(q1Segments.first.isFirstChildOfEntry, isFalse);
      expect(q1Segments.last.queuedStackSegment!.isLastSegmentOfItem, isTrue);
      expect(q1Segments.last.queuedStackSegment!.paintBottom, isFalse);
      for (final seg in q1Segments.skip(1)) {
        final textPart = seg.userParts!.single as AcpTextPart;
        expect(
          textPart.text.length,
          lessThanOrEqualTo(kAcpTextVirtualChunkChars),
        );
      }

      expect(virtualChildren.last.entry.id, 'q2');
      expect(virtualChildren.last.keyValue, 'q2');
      expect(virtualChildren.last.queuedStackSegment!.paintBottom, isTrue);
      expect(
        virtualChildren.last.queuedStackSegment!.isFirstSegmentOfItem,
        isTrue,
      );
      expect(
        virtualChildren.last.queuedStackSegment!.isLastSegmentOfItem,
        isTrue,
      );
      expect(
        estimateAcpThreadChildCount(
          entries,
          startEntryIndex: 0,
          expandedActivities: expandedSet,
          queuedStackExpanded: true,
        ),
        virtualChildren.length,
      );
    });

    test('buildAcpThreadChildren groups top-level tool runs and splits', () {
      final entries = <AcpTimelineEntry>[
        toolEntry('t0'),
        toolEntry('t1'),
        toolEntry('t2'),
        const AcpAssistantMessageEntry(id: 'm1', markdown: 'between'),
        toolEntry('t4'),
        toolEntry('sub', isSubagent: true),
        toolEntry('t6'),
        toolEntry('t7'),
      ];

      final children = buildAcpThreadChildren(entries, startEntryIndex: 0);
      expect(children, hasLength(5));

      expect(children[0].isToolGroup, isTrue);
      expect(children[0].keyValue, 'tool-group-t0');
      expect(children[0].entryIndex, 0);
      expect(children[0].lastEntry.id, 't2');
      expect(children[0].lastEntryIndex, 2);
      expect(children[0].toolGroupEntries?.map((e) => e.id), [
        't0',
        't1',
        't2',
      ]);
      expect(children[0].toolGroupEntryIndices, [0, 1, 2]);
      expect(
        () => children[0].toolGroupEntries!.add(toolEntry('extra')),
        throwsUnsupportedError,
      );

      expect(children[1].entry.id, 'm1');
      expect(children[1].isToolGroup, isFalse);

      expect(children[2].entry.id, 't4');
      expect(children[2].isToolGroup, isFalse);
      expect(children[2].keyValue, 't4');
      expect(children[2].lastEntry.id, 't4');
      expect(children[2].lastEntryIndex, 4);

      expect(children[3].entry.id, 'sub');
      expect(children[3].isToolGroup, isFalse);

      expect(children[4].isToolGroup, isTrue);
      expect(children[4].keyValue, 'tool-group-t6');
      expect(children[4].entryIndex, 6);
      expect(children[4].lastEntryIndex, 7);

      final splitChildren = buildAcpThreadChildren(
        entries.sublist(0, 3),
        startEntryIndex: 0,
        splitBeforeEntryIndex: 2,
      );
      expect(splitChildren, hasLength(2));
      expect(splitChildren[0].isToolGroup, isTrue);
      expect(splitChildren[0].toolGroupEntries?.map((e) => e.id), ['t0', 't1']);
      expect(splitChildren[1].isToolGroup, isFalse);
      expect(splitChildren[1].keyValue, 't2');

      final splitIntoTwoGroups = buildAcpThreadChildren(
        [toolEntry('a'), toolEntry('b'), toolEntry('c'), toolEntry('d')],
        startEntryIndex: 0,
        splitBeforeEntryIndex: 2,
      );
      expect(splitIntoTwoGroups, hasLength(2));
      expect(splitIntoTwoGroups[0].keyValue, 'tool-group-a');
      expect(splitIntoTwoGroups[1].keyValue, 'tool-group-c');

      final singleSlice = buildAcpThreadChildren(
        [toolEntry('solo')],
        startEntryIndex: 0,
        endEntryIndex: 1,
      );
      expect(singleSlice, hasLength(1));
      expect(singleSlice.single.isToolGroup, isFalse);
      expect(singleSlice.single.keyValue, 'solo');
    });

    test('buildAcpThreadChildren groups nested subagent tool runs', () {
      final entries = <AcpTimelineEntry>[
        const AcpStatusEntry(id: 'before', message: 'before'),
        AcpSubagentTranscriptEntry(
          id: 'subagent',
          launchToolCallId: 'launch',
          entries: [
            toolEntry('n0'),
            toolEntry('n1'),
            const AcpAssistantMessageEntry(id: 'nm', markdown: 'mid'),
            toolEntry('n2'),
            toolEntry('n3', isSubagent: true),
            toolEntry('n4'),
          ],
        ),
      ];

      final agent = entries[1] as AcpSubagentTranscriptEntry;
      final children = buildAcpThreadChildren(
        agent.windowEntries,
        startEntryIndex: 0,
      );
      expect(children, hasLength(5));
      expect(children.first.toolGroupEntries?.map((e) => e.id), ['n0', 'n1']);
      expect(children.first.toolGroupEntryIndices, [0, 1]);
      expect(children.skip(1).map((c) => c.entry.id), ['nm', 'n2', 'n3', 'n4']);
    });

    test('projectAcpThreadWindow budgets tool runs without starving tail', () {
      final entries = <AcpTimelineEntry>[
        const AcpAssistantMessageEntry(id: 'msg-before', markdown: 'hello'),
        for (var i = 0; i < 200; i++) toolEntry('t-$i'),
        const AcpAssistantMessageEntry(id: 'msg-after', markdown: 'world'),
      ];

      final full = projectAcpThreadWindow(entries);
      expect(full.startEntryIndex, 0);
      expect(full.children, hasLength(3));
      expect(full.children[0].entry.id, 'msg-before');
      expect(full.children[1].isToolGroup, isTrue);
      expect(full.children[1].toolGroupEntries, hasLength(200));
      expect(full.children[2].entry.id, 'msg-after');
      expect(full.initialVisibleChildren, 3);

      final split = projectAcpThreadWindow([
        toolEntry('a'),
        toolEntry('b'),
        toolEntry('c'),
        toolEntry('d'),
      ], splitBeforeEntryIndex: 2);
      expect(split.startEntryIndex, 0);
      expect(split.children, hasLength(2));
      expect(split.children[0].keyValue, 'tool-group-a');
      expect(split.children[1].keyValue, 'tool-group-c');
      expect(split.initialVisibleChildren, 2);
    });

    test(
      'estimateAcpThreadChildCount and child boundary helpers match projection',
      () {
        final longMarkdown = List.filled(
          1200,
          'A paragraph of response.\n\n',
        ).join();
        final entries = <AcpTimelineEntry>[
          toolEntry('t0'),
          toolEntry('t1'),
          AcpAssistantMessageEntry(id: 'long', markdown: longMarkdown),
          AcpStatusEntry(
            id: 'compact',
            message: 'Context compacted',
            body: AcpAssistantMessageEntry(id: 'body', markdown: longMarkdown),
          ),
        ];
        expect(
          estimateAcpThreadChildCount(
            entries,
            startEntryIndex: 0,
            endEntryIndex: entries.length,
          ),
          greaterThanOrEqualTo(4),
        );
        expect(
          estimateAcpThreadChildCount(
            entries,
            startEntryIndex: 0,
            endEntryIndex: 2,
          ),
          1,
        );
        expect(
          estimateAcpThreadChildCount(
            entries,
            startEntryIndex: 0,
            endEntryIndex: 2,
            splitBeforeEntryIndex: 1,
          ),
          2,
        );

        final collapsed = buildAcpThreadChildren(entries, startEntryIndex: 3);
        expect(collapsed, hasLength(1));
        expect(collapsed.single.isFirstChildOfEntry, isTrue);
        expect(collapsed.single.isLastChildOfEntry(const {}), isTrue);

        final expanded = buildAcpThreadChildren(
          entries,
          startEntryIndex: 3,
          expandedActivities: const {'compact'},
        );
        expect(expanded.length, greaterThan(2));
        expect(expanded.first.isFirstChildOfEntry, isTrue);
        expect(expanded.first.isLastChildOfEntry(const {'compact'}), isFalse);
        expect(expanded[1].isFirstChildOfEntry, isFalse);
        expect(expanded[1].isLastChildOfEntry(const {'compact'}), isFalse);
        expect(expanded.last.isFirstChildOfEntry, isFalse);
        expect(expanded.last.isLastChildOfEntry(const {'compact'}), isTrue);
      },
    );

    test(
      'large user text keeps stable per-part keys collapsed and expanded',
      () {
        final largePaste = List.generate(
          200,
          (index) => '2026-12-05T18:55:$index DEBUG acp.transport payload',
        ).join('\n');
        final shortMultilinePaste = List.generate(
          24,
          (index) => 'line $index',
        ).join('\n');
        expect(shortMultilinePaste.length, lessThan(kAcpTextVirtualChunkChars));
        expect(shouldCollapseAcpUserText(shortMultilinePaste), isTrue);

        final entries = <AcpTimelineEntry>[
          const AcpAssistantMessageEntry(id: 'before', markdown: 'earlier'),
          AcpUserPromptEntry(
            id: 'prompt-paste',
            parts: [
              const AcpTextPart('Look at these logs:'),
              AcpTextPart(largePaste),
              AcpTextPart(shortMultilinePaste),
            ],
          ),
          const AcpAssistantMessageEntry(
            id: 'after',
            markdown: 'investigating',
          ),
        ];

        final collapsed = buildAcpThreadChildren(
          entries,
          startEntryIndex: 1,
          endEntryIndex: 2,
        );
        expect(collapsed.map((child) => child.keyValue), [
          'prompt-paste',
          'prompt-paste-user-p1',
          'prompt-paste-user-p2',
        ]);
        expect(
          estimateAcpThreadChildCount(
            entries,
            startEntryIndex: 1,
            endEntryIndex: 2,
          ),
          3,
        );

        final window = projectAcpThreadWindow(entries);
        expect(window.startEntryIndex, 0);
        expect(window.initialVisibleChildren, 5);

        final prompt = entries[1] as AcpUserPromptEntry;
        final part1Key = acpUserPromptPartExpansionKey('prompt-paste', 1);
        final part2Key = acpUserPromptPartExpansionKey('prompt-paste', 2);

        // Search keys for non-collapsible part 0 expand nothing; part 2
        // expands only part 2 while keeping its exact child key visible.
        expect(
          acpUserPromptExpansionKeysForChildKey(prompt, 'prompt-paste'),
          isEmpty,
        );
        expect(
          acpUserPromptExpansionKeysForChildKey(prompt, 'prompt-paste-user-p2'),
          [part2Key],
        );

        final onlyPart2Expanded = buildAcpThreadChildren(
          entries,
          startEntryIndex: 1,
          endEntryIndex: 2,
          expandedActivities: {part2Key},
        );
        expect(onlyPart2Expanded.map((child) => child.keyValue), [
          'prompt-paste',
          'prompt-paste-user-p1',
          'prompt-paste-user-p2',
        ]);

        final expanded = buildAcpThreadChildren(
          entries,
          startEntryIndex: 1,
          endEntryIndex: 2,
          expandedActivities: {part1Key, part2Key},
        );
        expect(expanded.length, greaterThan(4));
        expect(expanded.first.keyValue, 'prompt-paste');
        expect(expanded.first.userContinuesPreviousText, isFalse);
        expect(expanded.first.userContinuesIntoNextText, isFalse);

        expect(expanded[1].keyValue, 'prompt-paste-user-p1');
        expect(expanded[1].userContinuesPreviousText, isFalse);
        expect(expanded[1].userContinuesIntoNextText, isTrue);

        expect(expanded[2].keyValue, 'prompt-paste-user-p1-1');
        expect(expanded[2].userContinuesPreviousText, isTrue);

        final part1Last = expanded[expanded.length - 2];
        expect(part1Last.userContinuesPreviousText, isTrue);
        expect(part1Last.userContinuesIntoNextText, isFalse);
        expect(expanded.last.keyValue, 'prompt-paste-user-p2');

        // Search (expandedActivities: null) produces identical child keys.
        final searchable = buildAcpThreadChildren(
          entries,
          startEntryIndex: 1,
          endEntryIndex: 2,
          expandedActivities: null,
        );
        expect(
          searchable.map((child) => child.keyValue),
          expanded.map((child) => child.keyValue),
        );
        expect(
          acpUserPromptExpansionKeysForChildKey(prompt, part1Last.keyValue),
          [part1Key],
        );
      },
    );
  });
}
