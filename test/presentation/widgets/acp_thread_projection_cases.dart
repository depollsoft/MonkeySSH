import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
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

    test('flattens subagent transcripts into split, budgeted children', () {
      final markdown = List.filled(1200, 'A paragraph of response.\n\n').join();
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

      final many = projectAcpThreadWindow([transcript(300)]);
      expect(many.children, hasLength(301));
      expect(many.children.first.keyValue, 'subagent-launch');
      expect(many.children.first.depth, 0);
      expect(many.children.skip(1).map((child) => child.depth).toSet(), {1});
      expect(many.children.map((child) => child.entryIndex).toSet(), {0});
      // Hundreds of descendants share the top-level initial-render budget.
      expect(many.initialVisibleChildren, 48);

      final large = projectAcpThreadWindow([transcript(3, largeTail: true)]);
      final inner = large.children.where((child) => child.depth == 2).toList();
      expect(
        large.children
            .singleWhere((child) => child.keyValue == 'subagent-inner')
            .depth,
        1,
      );
      final segments = inner;
      expect(segments.length, greaterThan(1));
      expect(segments.map((child) => child.markdown).join(), markdown);
      expect(segments.last.isEntryContinuation, isTrue);
      // A nested oversized reply mounts only its final segment.
      expect(large.initialVisibleChildren, 1);
    });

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
  });
}
