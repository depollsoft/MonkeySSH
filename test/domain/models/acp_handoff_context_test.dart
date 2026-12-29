import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

void main() {
  group('acpLeadingSlashCommand', () {
    test('detects leading slash commands and ignores plain text', () {
      expect(acpLeadingSlashCommand(const [AcpTextContent('/clear')]), 'clear');
      expect(
        acpLeadingSlashCommand(const [AcpTextContent('  /RESET now')]),
        'reset',
      );
      expect(
        acpLeadingSlashCommand(const [AcpTextContent('/help topic')]),
        'help',
      );
      expect(
        acpLeadingSlashCommand(const [AcpTextContent('/usr/local/bin/tool')]),
        isNull,
      );
      expect(
        acpLeadingSlashCommand(const [AcpTextContent('Please run /clear')]),
        isNull,
      );
      expect(acpLeadingSlashCommand(const []), isNull);
    });
  });

  group('buildAcpHandoffContext and parseAcpHandoffContextBlocks', () {
    test('returns null for an empty timeline with no previous handoff', () {
      final result = buildAcpHandoffContext(
        timeline: const AcpTimeline.empty(),
        sourceAgentLabel: 'Claude Code',
      );
      expect(result, isNull);
    });

    test(
      'carries previousHandoff forward unchanged when timeline is empty',
      () {
        const prior = AcpPendingHandoffContext(
          sourceAgentLabel: 'Claude Code',
          sourceModelLabel: 'Sonnet',
          note: 'existing note',
        );
        final result = buildAcpHandoffContext(
          timeline: const AcpTimeline.empty(),
          sourceAgentLabel: 'Codex',
          previousHandoff: prior,
        );
        expect(result, same(prior));
      },
    );

    test('captures messages, commands, changed files, and plan in order', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'u1',
            'content': {'type': 'text', 'text': 'Fix the failing test'},
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_thought_chunk',
            'messageId': 't1',
            'content': {'type': 'text', 'text': 'Internal reasoning'},
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'exec-1',
            'kind': 'execute',
            'status': 'completed',
            'rawInput': {'command': 'dart test'},
            'rawOutput': {'stdout': '1 test failed', 'exit_code': 1},
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'edit-1',
            'kind': 'edit',
            'status': 'completed',
            'locations': [
              {'path': 'lib/parser.dart'},
            ],
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'a1',
            'content': {'type': 'text', 'text': 'Patched lib/parser.dart.'},
          }),
        );

      final handoff = buildAcpHandoffContext(
        timeline: builder.snapshot(),
        sourceAgentLabel: 'Claude Code',
        sourceModelLabel: 'Opus 4.6',
        plan: const [
          AcpPlanEntry(
            content: 'Re-run full test suite',
            priority: AcpPlanPriority.medium,
            status: AcpPlanStatus.pending,
          ),
        ],
      )!;

      expect(handoff.sourceDisplayLabel, 'Claude Code · Opus 4.6');
      expect(handoff.note, startsWith(kAcpHandoffContextHeaderPrefix));
      expect(handoff.note, endsWith(kAcpHandoffContextFooter));
      expect(handoff.note, contains('Fix the failing test'));
      expect(handoff.note, isNot(contains('Internal reasoning')));
      expect(handoff.note, contains('Command: dart test'));
      expect(handoff.note, contains('Exit code: 1'));
      expect(handoff.note, contains('1 test failed'));
      expect(handoff.note, contains('lib/parser.dart'));
      expect(handoff.note, contains('Patched lib/parser.dart.'));
      expect(handoff.note, contains('- [pending] Re-run full test suite'));

      // Round-trips cleanly through parseAcpHandoffContextBlocks for both
      // separate blocks and merged single text blocks.
      final parsedSeparate = parseAcpHandoffContextBlocks([
        AcpTextContent(handoff.note),
        const AcpTextContent('Now verify edge cases'),
      ])!;
      expect(parsedSeparate.sourceLabel, 'Claude Code · Opus 4.6');
      expect(parsedSeparate.contextBody, contains('Fix the failing test'));
      expect(parsedSeparate.userBlocks.map((b) => b.toJson()).toList(), [
        const AcpTextContent('Now verify edge cases').toJson(),
      ]);

      final parsedMerged = parseAcpHandoffContextBlocks([
        AcpTextContent('${handoff.note}\n\nNow verify edge cases'),
      ])!;
      expect(parsedMerged.sourceLabel, 'Claude Code · Opus 4.6');
      expect(parsedMerged.userBlocks.map((b) => b.toJson()).toList(), [
        const AcpTextContent('Now verify edge cases').toJson(),
      ]);

      // Preserves non-text blocks such as images after the handoff prefix.
      final parsedImage = parseAcpHandoffContextBlocks([
        AcpTextContent(handoff.note),
        const AcpImageContent(data: 'AAAA', mimeType: 'image/png'),
      ])!;
      expect(parsedImage.userBlocks, hasLength(1));
      expect(parsedImage.userBlocks.single, isA<AcpImageContent>());
    });

    test(
      'multi-hop handoff unwraps earlier context without nesting markers',
      () {
        final firstTimeline = AcpTimelineBuilder()
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u1',
              'content': {'type': 'text', 'text': 'Step one from user'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a1',
              'content': {'type': 'text', 'text': 'Claude finished step one.'},
            }),
          );
        final hop1 = buildAcpHandoffContext(
          timeline: firstTimeline.snapshot(),
          sourceAgentLabel: 'Claude Code',
        )!;

        final secondTimeline = AcpTimelineBuilder()
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u2',
              'content': {
                'type': 'text',
                'text': '${hop1.note}\n\nStep two with Codex',
              },
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a2',
              'content': {'type': 'text', 'text': 'Codex finished step two.'},
            }),
          );
        final hop2 = buildAcpHandoffContext(
          timeline: secondTimeline.snapshot(),
          sourceAgentLabel: 'Codex',
        )!;

        // Exactly one opening header and one closing footer.
        expect(kAcpHandoffContextHeaderPrefix.allMatches(hop2.note).length, 1);
        expect(kAcpHandoffContextFooter.allMatches(hop2.note).length, 1);
        expect(hop2.note, contains('Step one from user'));
        expect(hop2.note, contains('Step two with Codex'));
        expect(hop2.note, contains('Codex finished step two.'));

        final parsed = parseAcpHandoffContextBlocks([
          AcpTextContent(hop2.note),
          const AcpTextContent('Step three with Copilot'),
        ])!;
        expect(parsed.sourceLabel, 'Codex');
        expect(parsed.userBlocks, [
          const AcpTextContent('Step three with Copilot'),
        ]);
      },
    );

    test('omits older middle items first when over budget', () {
      final builder = AcpTimelineBuilder();
      for (var i = 1; i <= 6; i++) {
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u$i',
              'content': {
                'type': 'text',
                'text': 'User message $i ${'x' * 120}',
              },
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a$i',
              'content': {
                'type': 'text',
                'text': 'Agent reply $i ${'y' * 120}',
              },
            }),
          );
      }

      final handoff = buildAcpHandoffContext(
        timeline: builder.snapshot(),
        sourceAgentLabel: 'Claude Code',
        budgetBytes: 1200,
      )!;

      expect(handoff.note, contains('[Left out '));
      // Keeps first user message, last user message, and last agent reply.
      expect(handoff.note, contains('User message 1'));
      expect(handoff.note, contains('User message 6'));
      expect(handoff.note, contains('Agent reply 6'));
      expect(handoff.note, isNot(contains('User message 3')));
    });

    test('says where messages are missing, however little it has room for', () {
      AcpTimeline timeline(List<String> prompts) {
        final builder = AcpTimelineBuilder();
        for (final (index, text) in prompts.indexed) {
          builder.apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u$index',
              'content': {'type': 'text', 'text': text},
            }),
          );
        }
        return builder.snapshot();
      }

      List<String> itemsOf(AcpTimeline timeline, {int budgetBytes = 1200}) => [
        for (final item in acpHandoffTranscript(
          parseAcpHandoffContextBlocks([
            AcpTextContent(
              buildAcpHandoffContext(
                timeline: timeline,
                sourceAgentLabel: 'Claude Code',
                missingBefore: timeline.entries[1].order,
                budgetBytes: budgetBytes,
              )!.note,
            ),
          ])!,
        ).items)
          if (item.who == 'User') item.body else item.who,
      ];

      expect(itemsOf(timeline(['One', 'Two', 'Three'])), [
        'One',
        'Missing messages',
        'Two',
        'Three',
      ]);
      expect(
        itemsOf(timeline(['One', for (var i = 0; i < 50; i++) 'x' * 100])),
        containsAllInOrder(['One', 'Missing messages', 'x' * 100]),
      );
      // The latest message is shortened when it has no room.
      expect(itemsOf(timeline(['y' * 2000, 'x' * 2000])), [
        'Missing messages',
        startsWith('x' * 300),
      ]);
      // The next agent hands it on.
      final next = AcpTimelineBuilder();
      for (final (index, text) in [
        '${buildAcpHandoffContext(timeline: timeline(['One', 'Two']), sourceAgentLabel: 'Claude Code', missingBefore: timeline(['One', 'Two']).entries[1].order)!.note}\n\nThree',
        for (var i = 0; i < 50; i++) 'x' * 100,
      ].indexed) {
        next.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'n$index',
            'content': {'type': 'text', 'text': text},
          }),
        );
      }
      expect(
        buildAcpHandoffContext(
          timeline: next.snapshot(),
          sourceAgentLabel: 'Codex',
          budgetBytes: 1200,
        )!.note,
        allOf(contains('Missing messages'), contains('One'), contains('Left')),
      );
      // Nothing from before is missing in a chat that started over.
      expect(itemsOf(timeline(['One', 'Two', '/clear', 'Three'])), ['Three']);

      final empty = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_thought_chunk',
            'content': {'type': 'text', 'text': 'Hm'},
          }),
        );
      expect(
        buildAcpHandoffContext(
          timeline: empty.snapshot(),
          sourceAgentLabel: 'Claude Code',
          missingBefore: 0,
        ),
        isNull,
      );
    });

    test('keeps a shortened message within the limit', () {
      final builder = AcpTimelineBuilder();
      for (final (id, kind, text) in [
        ('u', 'user_message_chunk', 'é' * 35 * 1024),
        ('a', 'agent_message_chunk', '🙂é.' * 10 * 1024),
      ]) {
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': kind,
            'messageId': id,
            'content': {'type': 'text', 'text': text},
          }),
        );
      }
      final timeline = builder.snapshot();
      for (final missingBefore in [null, timeline.entries.first.order]) {
        String? note(int budgetBytes) => buildAcpHandoffContext(
          timeline: timeline,
          sourceAgentLabel: 'Claude Code',
          missingBefore: missingBefore,
          budgetBytes: budgetBytes,
        )?.note;

        expect(note(100), isNull);
        for (final budget in [
          for (var i = 300; i < 1000; i += 7) i,
          kAcpHandoffContextBudgetBytes,
        ]) {
          final bytes = utf8.encode(note(budget) ?? '').length;
          expect(bytes, lessThanOrEqualTo(budget));
          if (budget == kAcpHandoffContextBudgetBytes) {
            expect(bytes, greaterThan(budget - 32));
          }
        }
        expect(note(1000), contains('characters left out'));
      }
    });

    test('flattens large prior handoffs into separately budgeted items on multi-hop switch', () {
      final firstTimeline = AcpTimelineBuilder();
      for (var i = 1; i <= 5; i++) {
        firstTimeline
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u$i',
              'content': {
                'type': 'text',
                'text': 'Earlier user turn $i ${'a' * 140}',
              },
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a$i',
              'content': {
                'type': 'text',
                'text': 'Earlier agent reply $i ${'b' * 140}',
              },
            }),
          );
      }
      final hop1 = buildAcpHandoffContext(
        timeline: firstTimeline.snapshot(),
        sourceAgentLabel: 'Claude Code',
      )!;

      final secondTimeline = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'u6',
            'content': {
              'type': 'text',
              'text': '${hop1.note}\n\nLatest follow-up in Codex',
            },
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'a6',
            'content': {'type': 'text', 'text': 'Codex latest answer'},
          }),
        );

      // Tighter than the full prior summary + new turn, but large enough to
      // keep earlier turns once flattened into individually budgeted items.
      final hop2 = buildAcpHandoffContext(
        timeline: secondTimeline.snapshot(),
        sourceAgentLabel: 'Codex',
        budgetBytes: 1500,
      )!;

      expect(hop2.note, contains('Earlier user turn 1'));
      expect(hop2.note, contains('Latest follow-up in Codex'));
      expect(hop2.note, contains('Codex latest answer'));
      expect(hop2.note, isNot(contains('Earlier user turn 2')));
    });

    test('preserves previousHandoff ahead of non-empty timeline entries such as /help', () {
      final firstTimeline = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'u1',
            'content': {'type': 'text', 'text': 'Original task from chat A'},
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'a1',
            'content': {'type': 'text', 'text': 'Agent A findings'},
          }),
        );
      final hop1 = buildAcpHandoffContext(
        timeline: firstTimeline.snapshot(),
        sourceAgentLabel: 'Claude Code',
      )!;

      final secondTimeline = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'messageId': 'u2',
            'content': {'type': 'text', 'text': '/help'},
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'a2',
            'content': {'type': 'text', 'text': 'Available commands: /help'},
          }),
        );

      final hop2 = buildAcpHandoffContext(
        timeline: secondTimeline.snapshot(),
        sourceAgentLabel: 'Codex',
        previousHandoff: hop1,
      )!;

      expect(hop2.note, contains('Original task from chat A'));
      expect(hop2.note, contains('Agent A findings'));
      expect(hop2.note, contains('/help'));
      expect(kAcpHandoffContextHeaderPrefix.allMatches(hop2.note).length, 1);
    });

    test(
      'respects /clear, /new, /reset and explicit resetAfterOrder boundaries',
      () {
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u1',
              'content': {'type': 'text', 'text': 'Secret old topic'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a1',
              'content': {'type': 'text', 'text': 'Old answer'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u2',
              'content': {'type': 'text', 'text': '/clear'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a2',
              'content': {'type': 'text', 'text': 'Conversation cleared.'},
            }),
          );

        final clearedTimeline = builder.snapshot();
        final clearAckOrder = clearedTimeline.entries.last.order;

        // Switching right after /clear produces no carried context, even if an
        // old plan or previousHandoff is passed.
        expect(
          buildAcpHandoffContext(
            timeline: clearedTimeline,
            sourceAgentLabel: 'Claude Code',
            plan: const [
              AcpPlanEntry(
                content: 'Stale pre-clear step',
                priority: AcpPlanPriority.medium,
                status: AcpPlanStatus.pending,
              ),
            ],
            previousHandoff: const AcpPendingHandoffContext(
              sourceAgentLabel: 'Codex',
              note: 'Stale pending note',
            ),
          ),
          isNull,
        );
        expect(
          buildAcpHandoffContext(
            timeline: clearedTimeline,
            sourceAgentLabel: 'Claude Code',
            resetAfterOrder: clearAckOrder,
          ),
          isNull,
        );

        // New turns after /clear are summarized without resurrecting pre-clear
        // messages or the /clear acknowledgement.
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'u3',
              'content': {'type': 'text', 'text': 'Fresh topic after clear'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'a3',
              'content': {'type': 'text', 'text': 'Working on fresh topic.'},
            }),
          );

        final afterClear = buildAcpHandoffContext(
          timeline: builder.snapshot(),
          sourceAgentLabel: 'Claude Code',
          resetAfterOrder: clearAckOrder,
        )!;
        expect(afterClear.note, contains('Fresh topic after clear'));
        expect(afterClear.note, contains('Working on fresh topic.'));
        expect(afterClear.note, isNot(contains('Secret old topic')));
        expect(afterClear.note, isNot(contains('Conversation cleared.')));
      },
    );

    test(
      'distinguishes failed and cancelled file edits from confirmed changes',
      () {
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'edit-failed',
              'kind': 'edit',
              'status': 'failed',
              'locations': [
                {'path': 'lib/unmodified.dart'},
              ],
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'edit-ok',
              'kind': 'edit',
              'status': 'completed',
              'locations': [
                {'path': 'lib/saved.dart'},
              ],
            }),
          );

        final handoff = buildAcpHandoffContext(
          timeline: builder.snapshot(),
          sourceAgentLabel: 'Claude Code',
        )!;

        expect(
          handoff.note,
          contains(
            'Claude Code attempted file changes:\nStatus: failed\nlib/unmodified.dart',
          ),
        );
        expect(
          handoff.note,
          contains('Claude Code changed files:\nlib/saved.dart'),
        );
      },
    );
  });
}
