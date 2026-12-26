// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

AcpContentChunkUpdate _chunk(String kind, String text, {String? messageId}) =>
    AcpContentChunkUpdate(
      kind: kind,
      content: AcpTextContent(text),
      messageId: messageId,
    );

/// Applies every update in order and returns the final timeline snapshot.
AcpTimeline _run(AcpTimelineBuilder builder, List<AcpSessionUpdate> updates) {
  for (final update in updates) {
    builder.apply(update);
  }
  return builder.snapshot();
}

/// A stream of messages and tool updates for the calls `a` and `b`, in full and
/// as MonkeyMux replays it. Of a run of copies of one card, with no other update
/// for the call between them, its `acp_replay_cards.go` keeps the first and the
/// newest, and only the ID of the call in the others.
({List<AcpJsonMap> full, List<AcpJsonMap> replayed}) _cardStream(
  math.Random random,
) {
  final full = <AcpJsonMap>[];
  final replayed = <AcpJsonMap>[];
  final runs = <String, List<int>>{'a': [], 'b': []};
  AcpJsonMap text(int step) => {'type': 'text', 'text': 'step $step'};
  for (var step = 0; step < 60; step++) {
    final id = random.nextBool() ? 'a' : 'b';
    AcpJsonMap tool(AcpJsonMap fields, [String kind = 'tool_call_update']) => {
      'sessionUpdate': kind,
      'toolCallId': id,
      ...fields,
    };
    final block = {'type': 'content', 'content': text(step)};
    final card = {
      'title': 'Title $step',
      'content': [block],
    };
    final kind = random.nextInt(24);
    final update = switch (kind) {
      0 => tool({
        ...card,
        'kind': 'edit',
        'status': 'in_progress',
      }, 'tool_call'),
      1 => tool({'content': block}, 'tool_call_content_chunk'),
      2 => tool({'status': random.nextBool() ? 'completed' : 'in_progress'}),
      3 => tool({
        'locations': [
          {'path': '/project/$step.txt'},
        ],
      }),
      4 => tool({
        ...card,
        '_meta': {
          'terminal_output': {'terminal_id': 't', 'data': 'line $step'},
        },
      }),
      < 8 => {
        'sessionUpdate': random.nextBool()
            ? 'agent_message_chunk'
            : 'agent_thought_chunk',
        if (random.nextBool()) 'messageId': 'm$step',
        'content': text(step),
      },
      _ => tool(card),
    };
    if (kind < 5) {
      runs[id]!.clear();
    } else if (kind >= 8) {
      final run = runs[id]!;
      if (run.length > 1) replayed[run.last] = tool({});
      run.add(step);
    }
    full.add(update);
    replayed.add(update);
  }
  return (full: full, replayed: replayed);
}

/// Registers tests from acp_timeline_test.dart.
void registerDomainModelsAcpTimelineTests() {
  group('acp_timeline', () {
    test('snapshots carry their builder as a source outside equality', () {
      // Prompts are timed when sent, so both builders share one clock.
      DateTime clock() => DateTime(2026);
      final builder = AcpTimelineBuilder(clock: clock)
        ..appendLocalUserPrompt(const [AcpTextContent('hi')]);
      final first = builder.snapshot();
      final second = builder.snapshot();
      expect(first.source, isNotNull);
      expect(identical(first.source, second.source), isTrue);
      final other = AcpTimelineBuilder(clock: clock)
        ..appendLocalUserPrompt(const [AcpTextContent('hi')]);
      expect(identical(other.snapshot().source, first.source), isFalse);
      expect(other.snapshot(), first);
      final prompt = first.entries.single as AcpMessageEntry;
      expect(prompt.isLocalPrompt, isTrue);
      expect(
        AcpMessageEntry(
          role: AcpMessageRole.user,
          order: 0,
          messageId: 'agent-echo',
        ).isLocalPrompt,
        isFalse,
      );
    });

    test('a replay without superseded card copies ends the same', () {
      // All the timeline holds, and the paths that decide on permissions.
      List<Object?> ending(List<AcpJsonMap> updates, AcpTimelineLimits limits) {
        final tracker = AcpToolCallPathTracker();
        final builder = AcpTimelineBuilder(
          limits: limits,
          clock: () => DateTime(2026),
        );
        for (final json in updates) {
          final update = AcpSessionUpdate.fromJson(json);
          builder.apply(update);
          if (update is AcpToolCallUpdate) tracker.observe('s', update);
          if (update is AcpToolCallContentChunkUpdate) {
            tracker.observeContentChunk('s', update);
          }
        }
        return [
          builder.record()!.toJson(),
          for (final id in ['a', 'b'])
            if (tracker.lookup('s', id) case final state?)
              [state.toolKind, state.changedPaths, state.pathsUnknown],
        ];
      }

      var emptied = 0;
      for (var seed = 0; seed < 200; seed++) {
        final random = math.Random(seed);
        final (:full, :replayed) = _cardStream(random);
        // What the device got before it left, it got in full.
        final left = random.nextInt(30);
        final received = [...full.take(left), ...replayed.skip(left)];
        emptied += received.where((update) => update.length == 2).length;
        // Four entries make the timeline drop a call and begin it again.
        final limits = AcpTimelineLimits(maxEntries: seed.isEven ? 2000 : 4);
        expect(
          ending(received, limits),
          ending(full, limits),
          reason: 'seed $seed',
        );
      }
      expect(emptied, greaterThan(1000));
    });

    test(
      'compaction chunks, replacement and clearing keep the original position',
      () {
        final builder = AcpTimelineBuilder();
        void apply(String kind, Map<String, Object?> patch) => builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': kind,
            'compactionId': 'c',
            ...patch,
          }),
        );
        apply('compaction_update', {'status': 'in_progress'});
        builder.apply(_chunk('user_message_chunk', 'Next request'));
        apply('compaction_summary_chunk', {
          'content': {'type': 'text', 'text': 'Draft'},
        });
        AcpActivityRecord record() =>
            builder.snapshot().entries.first as AcpActivityRecord;
        expect((record().body.content.single as AcpTextContent).text, 'Draft');
        apply('compaction_update', {
          'status': 'completed',
          'summary': [
            {'type': 'text', 'text': 'Final summary'},
          ],
        });
        expect(record().fields['status'], 'completed');
        expect(
          (record().body.content.single as AcpTextContent).text,
          'Final summary',
        );
        apply('compaction_update', {'summary': null});
        expect(record().body.content, isEmpty);
        expect(builder.snapshot().entries, hasLength(2));
      },
    );

    test(
      'legacy child checklists replace in place without touching the root plan',
      () {
        final builder = AcpTimelineBuilder();
        void apply(String status, [String? session]) => builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'plan',
            'entries': [
              {'content': 'Review', 'status': status, 'priority': 'high'},
            ],
          }),
          childSessionId: session,
        );
        apply('pending');
        apply('pending', 'worker');
        apply('completed', 'worker');
        final entry = builder.snapshot().entries.single as AcpActivityRecord;
        expect(entry.scope, 'worker');
        expect(entry.fields['entries'], [
          {'content': 'Review', 'status': 'completed', 'priority': 'high'},
        ]);
      },
    );

    test('identified plans replace and remove within their own session', () {
      final builder = AcpTimelineBuilder();
      void plan(String id, String text, {String? child}) => builder.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'plan_update',
          'plan': {'planId': id, 'type': 'markdown', 'content': text},
        }),
        childSessionId: child,
      );
      plan('a', 'First');
      plan('b', 'Second');
      plan('a', 'Child', child: 'scout');
      plan('a', 'Updated');
      final before = builder
          .snapshot()
          .entries
          .whereType<AcpActivityRecord>()
          .toList();
      expect(
        before.map((p) => (p.body.content.single as AcpTextContent).text),
        ['Updated', 'Second', 'Child'],
      );
      builder.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'plan_removed',
          'planId': 'a',
        }),
      );
      final after = builder.snapshot().entries.whereType<AcpActivityRecord>();
      expect(after.map((p) => (p.scope, p.id)), [(null, 'b'), ('scout', 'a')]);
    });

    group('AcpTimelineBuilder content grouping', () {
      test('groups chunks with the same message id into one entry', () {
        final timeline = _run(AcpTimelineBuilder(), [
          _chunk('agent_message_chunk', 'Hello ', messageId: 'm1'),
          _chunk('agent_message_chunk', 'world', messageId: 'm1'),
        ]);
        expect(timeline.entries, hasLength(1));
        final entry = timeline.entries.single as AcpMessageEntry;
        expect(entry.role, AcpMessageRole.agent);
        // Plain streamed text coalesces into one block rather than one per chunk.
        expect((entry.content.single as AcpTextContent).text, 'Hello world');
      });

      test(
        'keeps separate blocks across update or block metadata boundaries',
        () {
          final timeline = _run(AcpTimelineBuilder(), [
            _chunk('agent_message_chunk', 'a', messageId: 'm1'),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent('b'),
              messageId: 'm1',
              meta: {'variant': 'update'},
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent('c'),
              messageId: 'm1',
              meta: {'variant': 'update'},
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent('d', meta: {'variant': 'content'}),
              messageId: 'm1',
              meta: {'variant': 'update'},
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent(
                'e',
                annotations: AcpAnnotations(audience: ['assistant']),
              ),
              messageId: 'm1',
              meta: {'variant': 'update'},
            ),
          ]);
          final entry = timeline.entries.single as AcpMessageEntry;
          expect(entry.content.map((block) => (block as AcpTextContent).text), [
            'a',
            'bc',
            'd',
            'e',
          ]);
        },
      );

      test('separates different roles and message ids', () {
        final timeline = _run(AcpTimelineBuilder(), [
          _chunk('user_message_chunk', 'hi', messageId: 'u1'),
          _chunk('agent_message_chunk', 'reply', messageId: 'a1'),
          _chunk('agent_thought_chunk', 'hmm', messageId: 't1'),
        ]);
        expect(timeline.entries, hasLength(3));
        expect(timeline.entries.map((e) => (e as AcpMessageEntry).role), [
          AcpMessageRole.user,
          AcpMessageRole.agent,
          AcpMessageRole.thought,
        ]);
      });

      test('appends unlabeled chunks to the open same-role message', () {
        final timeline = _run(AcpTimelineBuilder(), [
          _chunk('agent_message_chunk', 'a'),
          _chunk('agent_message_chunk', 'b'),
        ]);
        expect(timeline.entries, hasLength(1));
        expect(
          ((timeline.entries.single as AcpMessageEntry).content.single
                  as AcpTextContent)
              .text,
          'ab',
        );
      });

      test('separates anonymous subagent and top-level chunks', () {
        final timeline = _run(AcpTimelineBuilder(), [
          const AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            content: AcpTextContent('nested'),
            meta: {
              'claudeCode': {'parentToolUseId': 'agent-launch'},
            },
          ),
          _chunk('agent_message_chunk', 'top-level'),
        ]);

        final messages = timeline.entries.cast<AcpMessageEntry>();
        expect(messages.map((entry) => entry.parentToolCallId), [
          'agent-launch',
          null,
        ]);
        expect(
          messages.map(
            (entry) => (entry.content.single as AcpTextContent).text,
          ),
          ['nested', 'top-level'],
        );
      });

      test('keeps a Claude subagent continuation nested across a steer', () {
        final builder = AcpTimelineBuilder()
          ..apply(
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              messageId: 'child-reply',
              content: AcpTextContent('Before'),
              meta: {
                'claudeCode': {'parentToolUseId': 'launch'},
              },
            ),
          );
        final steer = builder.appendLocalUserPrompt(const [
          AcpTextContent('Adjust'),
        ], queued: true);
        builder.markLocalUserPromptSent(steer);
        final timeline = builder.apply(
          _chunk('agent_message_chunk', ' after', messageId: 'child-reply'),
        )!;
        final messages = timeline.entries.cast<AcpMessageEntry>();
        expect(messages.map((entry) => entry.messageId), [
          'child-reply',
          steer,
        ]);
        expect(messages.first.parentToolCallId, 'launch');
        expect(
          messages.first.content
              .cast<AcpTextContent>()
              .map((block) => block.text)
              .join(),
          'Before after',
        );
      });

      test('resumes an earlier message id after an interruption', () {
        final timeline = _run(AcpTimelineBuilder(), [
          _chunk('agent_message_chunk', 'a', messageId: 'm1'),
          const AcpToolCallUpdate(
            toolCallId: 't1',
            isInitial: true,
            title: 'Read',
          ),
          _chunk('agent_message_chunk', 'b', messageId: 'm1'),
        ]);
        expect(timeline.entries, hasLength(2));
        final message = timeline.entries.whereType<AcpMessageEntry>().single;
        // Resuming after an interruption appends a fresh block.
        expect(message.content.map((block) => (block as AcpTextContent).text), [
          'a',
          'b',
        ]);
      });
    });

    group('AcpTimelineBuilder local user prompts', () {
      test('trimming old replies preserves waiting prompts', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntries: 2),
        );
        const followUp = [AcpTextContent('Follow up')];
        final id = builder.appendLocalUserPrompt(followUp, queued: true);
        for (var i = 0; i < 4; i++) {
          builder.apply(
            _chunk('agent_message_chunk', 'Reply $i', messageId: 'reply-$i'),
          );
        }
        final waiting = builder.snapshot();
        expect(waiting.overflowed, isTrue);
        expect(waiting.queuedPrompts.single.messageId, id);
        final sent = builder.markLocalUserPromptDispatched(id, followUp);
        expect(sent.queuedPrompts, isEmpty);
        expect(
          sent.entries.cast<AcpMessageEntry>().map((entry) => entry.messageId),
          ['reply-3', id],
        );
      });

      test('history replacement retains queued prompt IDs and dispatch', () {
        final previous = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('sent')]);
        final queuedId = previous.appendLocalUserPrompt(const [
          AcpTextContent('queued'),
        ], queued: true);
        final replacement = AcpTimelineBuilder()
          ..apply(_chunk('user_message_chunk', 'sent'))
          ..apply(_chunk('agent_message_chunk', 'reply'))
          ..retainPendingPromptsFrom(previous, pendingMessageIds: {queuedId});
        final entries = replacement.snapshot().entries.cast<AcpMessageEntry>();
        expect(
          entries.map((entry) => (entry.content.single as AcpTextContent).text),
          ['sent', 'reply'],
        );
        expect(replacement.snapshot().queuedPrompts.single.messageId, queuedId);
        replacement
          ..markLocalUserPromptDispatched(queuedId, const [
            AcpTextContent('queued'),
          ])
          ..apply(_chunk('user_message_chunk', 'queued'))
          ..apply(_chunk('agent_message_chunk', 'next reply'));
        expect(replacement.snapshot().entries, hasLength(4));
        final nextId = replacement.appendLocalUserPrompt(const [
          AcpTextContent('next'),
        ]);
        expect(nextId, isNot(queuedId));
        replacement.removeLocalUserPrompt(nextId);
        expect(replacement.snapshot().entries, hasLength(4));
      });

      test('history retention keeps only prompts still awaiting delivery', () {
        final previous = AcpTimelineBuilder();
        final pendingId = previous.appendLocalUserPrompt(const [
          AcpTextContent('pending while detached'),
        ], queued: true);
        previous.appendLocalUserPrompt(const [
          AcpTextContent('no longer pending'),
        ], queued: true);
        final replacement = AcpTimelineBuilder()
          ..retainPendingPromptsFrom(previous, pendingMessageIds: {pendingId});
        final retained = replacement.snapshot().queuedPrompts.single;
        expect(retained.messageId, pendingId);
        expect(
          (retained.content.single as AcpTextContent).text,
          'pending while detached',
        );
        expect(
          replacement.removeLocalUserPrompt(pendingId).queuedPrompts,
          isEmpty,
        );
      });

      test('replaceQueuedUserPrompt updates content in-place and keeps FIFO '
          'order', () {
        final builder = AcpTimelineBuilder();
        final firstId = builder.appendLocalUserPrompt(const [
          AcpTextContent('first'),
        ], queued: true);
        final secondId = builder.appendLocalUserPrompt(const [
          AcpTextContent('second'),
        ], queued: true);

        final updated = builder.replaceQueuedUserPrompt(firstId, const [
          AcpTextContent('first edited'),
        ]);
        expect(updated, isNotNull);
        expect(updated!.queuedPrompts.map((entry) => entry.messageId), [
          firstId,
          secondId,
        ]);
        expect(
          (updated.queuedPrompts.first.content.single as AcpTextContent).text,
          'first edited',
        );
        expect(updated.queuedPrompts.first.queued, isTrue);

        // Once dispatched, replacing returns null.
        builder.markLocalUserPromptDispatched(firstId, const [
          AcpTextContent('first edited'),
        ]);
        expect(
          builder.replaceQueuedUserPrompt(firstId, const [
            AcpTextContent('too late'),
          ]),
          isNull,
        );
        expect(
          builder.replaceQueuedUserPrompt('missing', const [
            AcpTextContent('nope'),
          ]),
          isNull,
        );
      });

      group('workspace prompt replay', () {
        const inputId = 'monkeymux-input-bridge-0';
        AcpContentChunkUpdate prompt(String id, [String text = 'do it']) =>
            _chunk('user_message_chunk', text, messageId: id);
        AcpMessageUpdate upsert(String text) => AcpMessageUpdate(
          kind: 'user_message',
          messageId: 'provider',
          hasContent: true,
          content: [AcpTextContent(text)],
        );
        AcpTimelineBuilder replay() =>
            AcpTimelineBuilder()
              ..apply(prompt(inputId), recordTimestamps: false);

        test('adopts the live ID and edits the same row', () {
          final builder = replay()
            ..apply(upsert('do it'))
            ..apply(upsert('updated'));
          final entry = builder.snapshot().entries.single as AcpMessageEntry;
          expect(entry.order, 0);
          expect(entry.messageId, 'provider');
          expect((entry.content.single as AcpTextContent).text, 'updated');
        });

        test('matches a split echo only once it is complete', () {
          final builder = replay()..apply(prompt('provider', 'do'));
          expect(builder.snapshot().entries, hasLength(2));
          builder.apply(
            const AcpContentChunkUpdate(
              kind: 'user_message_chunk',
              content: AcpTextContent(' it'),
              messageId: 'provider',
              meta: {'part': 2},
            ),
          );
          final entry = builder.snapshot().entries.single as AcpMessageEntry;
          expect(entry.messageId, 'provider');
          expect(
            entry.content.cast<AcpTextContent>().map((c) => c.text).join(),
            'do it',
          );
        });

        test('matches a full upsert completing an existing live message', () {
          for (final initial in [
            prompt('provider', 'do'),
            upsert('do'),
            const AcpMessageUpdate(
              kind: 'user_message',
              messageId: 'provider',
              hasContent: true,
            ),
          ]) {
            final builder = replay()
              ..apply(initial)
              ..apply(upsert('do it'));
            final entry = builder.snapshot().entries.single as AcpMessageEntry;
            expect(entry.messageId, 'provider');
            expect(entry.order, 0);
          }
        });

        test('matches long text across different replay and live splits', () {
          final text = 'abc' * 2000;
          final builder = AcpTimelineBuilder()
            ..apply(
              prompt(inputId, text.substring(0, 3000)),
              recordTimestamps: false,
            )
            ..apply(
              prompt(inputId, text.substring(3000)),
              recordTimestamps: false,
            )
            ..apply(prompt('provider', text.substring(0, 4000)))
            ..apply(prompt('provider', text.substring(4000)));
          final entry = builder.snapshot().entries.single as AcpMessageEntry;
          expect(entry.messageId, 'provider');
          expect(entry.streamedSize, text.length);
        });

        test('a partial echo cannot replace a shorter provisional prompt', () {
          final builder = AcpTimelineBuilder()
            ..apply(prompt(inputId, 'hello world'), recordTimestamps: false)
            ..apply(
              prompt('monkeymux-input-bridge-1', 'hello'),
              recordTimestamps: false,
            )
            ..apply(prompt('provider', 'hello'))
            ..apply(prompt('provider', ' world'));
          final messages = builder.snapshot().entries.cast<AcpMessageEntry>();
          expect(
            messages.map((m) => (m.content.single as AcpTextContent).text),
            ['hello world', 'hello'],
          );
          expect(messages.first.messageId, 'provider');
        });

        test('the reply settles an echo of the shorter prompt', () {
          final builder = AcpTimelineBuilder()
            ..apply(prompt(inputId, 'hello world'), recordTimestamps: false)
            ..apply(
              prompt('monkeymux-input-bridge-1', 'hello'),
              recordTimestamps: false,
            )
            ..apply(prompt('provider', 'hello'))
            ..apply(_chunk('agent_message_chunk', 'reply', messageId: 'reply'));
          final messages = builder.snapshot().entries.cast<AcpMessageEntry>();
          expect(messages.map((m) => m.messageId), [
            inputId,
            'provider',
            'reply',
          ]);
        });

        test('one live ID can only replace one provisional prompt', () {
          for (final first in ['do it', 'earlier']) {
            final builder = AcpTimelineBuilder()
              ..apply(prompt(inputId, first), recordTimestamps: false)
              ..apply(
                prompt('monkeymux-input-bridge-1'),
                recordTimestamps: false,
              )
              ..apply(prompt('provider'))
              ..apply(upsert(first));
            final messages = builder.snapshot().entries.cast<AcpMessageEntry>();
            expect(messages.map((m) => m.messageId), [inputId, 'provider']);
          }
        });

        test('keeps identical historical and subsequent live prompts', () {
          final builder = replay()
            ..apply(prompt('history'), recordTimestamps: false)
            ..apply(prompt('first'))
            ..apply(prompt('second'));
          expect(builder.snapshot().entries, hasLength(4));
        });

        test('child continuations without parent metadata do not settle a root echo', () {
          const parent = {'parentToolUseId': 'launch'};
          for (final continuation in <AcpSessionUpdate>[
            _chunk('agent_message_chunk', 'continued', messageId: 'child'),
            const AcpMessageUpdate(
              kind: 'agent_message',
              messageId: 'child',
              hasContent: true,
              content: [AcpTextContent('updated')],
            ),
            const AcpToolCallUpdate(toolCallId: 'tool'),
          ]) {
            final builder = AcpTimelineBuilder()
              ..apply(prompt(inputId, 'hello world'), recordTimestamps: false)
              ..apply(
                prompt('monkeymux-input-bridge-1', 'hello'),
                recordTimestamps: false,
              )
              ..apply(
                const AcpContentChunkUpdate(
                  kind: 'agent_message_chunk',
                  messageId: 'child',
                  content: AcpTextContent('started'),
                  meta: parent,
                ),
              )
              ..apply(
                const AcpToolCallUpdate(
                  isInitial: true,
                  toolCallId: 'tool',
                  meta: parent,
                ),
              )
              ..apply(prompt('provider', 'hello'))
              ..apply(continuation)
              ..apply(prompt('provider', ' world'));
            final prompts = builder
                .snapshot()
                .entries
                .whereType<AcpMessageEntry>()
                .where((m) => m.role == AcpMessageRole.user);
            expect(prompts.map((m) => m.messageId), [
              'provider',
              'monkeymux-input-bridge-1',
            ]);
          }
        });

        test('only a root idle ends replay matching', () {
          const idle = AcpStateUpdate(state: AcpSessionExecutionState.idle);
          final ended = replay()
            ..apply(idle)
            ..apply(prompt('next'));
          expect(ended.snapshot().entries, hasLength(2));
          final active = replay()
            ..apply(idle, childSessionId: 'other')
            ..apply(prompt('provider'));
          expect(active.snapshot().entries, hasLength(1));
        });

        test('interleaved child output keeps its own stream open', () {
          final builder = replay()
            ..apply(prompt('child'), childSessionId: 'other')
            ..apply(prompt('provider', 'do'))
            ..apply(
              _chunk('agent_message_chunk', 'still'),
              childSessionId: 'other',
            )
            ..apply(prompt('provider', ' it'))
            ..apply(
              _chunk('agent_message_chunk', ' here'),
              childSessionId: 'other',
            );
          final messages = builder.snapshot().entries.cast<AcpMessageEntry>();
          expect(messages.map((m) => m.messageId), ['provider', 'child', null]);
          expect(
            (messages.last.content.single as AcpTextContent).text,
            'still here',
          );
        });

        test('keeps child prompts and repeats after a reply', () {
          final builder = replay()
            ..apply(prompt('child'), childSessionId: 'other')
            ..apply(_chunk('agent_message_chunk', 'done'))
            ..apply(prompt('later'));
          expect(builder.snapshot().entries, hasLength(4));
        });
      });

      test('shows a local prompt and suppresses the provider echo', () {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('hello')])
          ..apply(
            _chunk('user_message_chunk', 'hello', messageId: 'remote-user'),
          )
          ..apply(
            _chunk('agent_message_chunk', 'hi', messageId: 'remote-agent'),
          );

        final timeline = builder.snapshot();
        expect(timeline.entries, hasLength(2));
        final user = timeline.entries.first as AcpMessageEntry;
        expect(user.role, AcpMessageRole.user);
        expect((user.content.single as AcpTextContent).text, 'hello');
        expect(
          (timeline.entries.last as AcpMessageEntry).role,
          AcpMessageRole.agent,
        );
      });

      test(
        'does not suppress unrelated user updates after non-echoed turns',
        () {
          final builder = AcpTimelineBuilder(
            limits: const AcpTimelineLimits(maxEntries: 500),
          );
          for (var turn = 0; turn < 600; turn++) {
            builder
              ..appendLocalUserPrompt([AcpTextContent('prompt-$turn')])
              ..apply(_chunk('agent_message_chunk', 'reply-$turn'));
          }
          builder.apply(_chunk('user_message_chunk', 'another client'));

          final timeline = builder.snapshot();
          expect(timeline.overflowed, isTrue);
          final last = timeline.entries.last as AcpMessageEntry;
          expect(last.role, AcpMessageRole.user);
          expect(
            (last.content.single as AcpTextContent).text,
            'another client',
          );
        },
      );

      test(
        'matches original and steered prompt echoes with a shared prefix',
        () {
          const first = 'Implement X';
          const second = 'Implement X but use Y';
          final builder = AcpTimelineBuilder()
            ..appendLocalUserPrompt(const [AcpTextContent(first)]);
          const content = [AcpTextContent(second)];
          final id = builder.appendLocalUserPrompt(content, queued: true);
          builder
            ..expectSteerEcho(id, content)
            ..markLocalUserPromptSent(id)
            ..apply(_chunk('user_message_chunk', first))
            ..apply(_chunk('agent_message_chunk', 'working'))
            ..apply(_chunk('user_message_chunk', second));
          expect(
            builder.snapshot().entries.whereType<AcpMessageEntry>().where(
              (e) => e.role == AcpMessageRole.user,
            ),
            hasLength(2),
          );
        },
      );

      test('keeps a split steer echo ambiguous across agent output', () {
        const prefix = 'Implement X';
        const suffix = ' but use Y';
        const original = [AcpTextContent(prefix)];
        const steer = [AcpTextContent(prefix + suffix)];
        final builder = AcpTimelineBuilder()..appendLocalUserPrompt(original);
        final id = builder.appendLocalUserPrompt(steer, queued: true);
        builder
          ..expectSteerEcho(id, steer)
          ..markLocalUserPromptSent(id)
          ..apply(_chunk('user_message_chunk', prefix))
          ..apply(_chunk('agent_message_chunk', 'working'))
          ..apply(_chunk('user_message_chunk', suffix))
          ..apply(_chunk('user_message_chunk', prefix))
          ..apply(_chunk('user_message_chunk', 'from another client'));
        final users = builder
            .snapshot()
            .entries
            .whereType<AcpMessageEntry>()
            .where((entry) => entry.role == AcpMessageRole.user)
            .map((entry) => (entry.content.single as AcpTextContent).text);
        expect(users, [prefix, prefix + suffix, 'from another client']);
      });

      test('matches an oversized steer and interleaved attachment echoes', () {
        final large =
            'x' * (const AcpTimelineLimits().maxEntryBytes + 100 * 1024);
        const image = AcpImageContent(data: 'AQ==', mimeType: 'image/png');
        final blocks = [
          AcpTextContent(large),
          image,
          const AcpTextContent('after image'),
        ];
        final builder = AcpTimelineBuilder();
        final id = builder.appendLocalUserPrompt(blocks, queued: true);
        expect(
          builder.snapshot().queuedPrompts.single.droppedSize,
          greaterThan(0),
        );
        builder
          ..expectSteerEcho(id, blocks)
          ..markLocalUserPromptSent(id)
          ..apply(_chunk('agent_message_chunk', 'working'))
          ..apply(_chunk('user_message_chunk', large))
          ..apply(_chunk('agent_message_chunk', 'still working'))
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'content': image.toJson(),
            }),
          )
          ..apply(_chunk('user_message_chunk', 'after '))
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 't1',
              'title': 'Check',
            }),
          )
          ..apply(_chunk('user_message_chunk', 'image'))
          ..apply(_chunk('user_message_chunk', 'something else'));
        expect(
          builder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .where((e) => e.role == AcpMessageRole.user)
              .map((e) => e.messageId),
          [id, null],
        );
      });

      test('suppresses queued prompt echoes only after dispatch', () {
        final builder = AcpTimelineBuilder();
        final first = builder.appendLocalUserPrompt(const [
          AcpTextContent('one'),
        ]);
        final second = builder.appendLocalUserPrompt(const [
          AcpTextContent('two'),
        ], queued: true);
        builder
          ..apply(_chunk('user_message_chunk', 'one', messageId: 'remote-one'))
          ..apply(_chunk('agent_message_chunk', 'reply'))
          ..apply(_chunk('user_message_chunk', 'unrelated', messageId: 'other'))
          ..markLocalUserPromptDispatched(second, const [AcpTextContent('two')])
          ..apply(_chunk('user_message_chunk', 'two', messageId: 'remote-two'));

        expect(
          builder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.role == AcpMessageRole.user)
              .map((entry) => entry.messageId),
          [first, 'other', second],
        );
      });

      test('a dispatched queued prompt does not extend the previous reply', () {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('one')]);
        final second = builder.appendLocalUserPrompt(const [
          AcpTextContent('two'),
        ], queued: true);
        builder
          // The first turn's late unlabelled tail reopens a reply.
          ..apply(_chunk('agent_message_chunk', 'first reply'))
          ..markLocalUserPromptDispatched(second, const [AcpTextContent('two')])
          ..apply(_chunk('agent_message_chunk', 'second reply'));

        expect(
          builder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.role == AcpMessageRole.agent)
              .map((entry) => (entry.content.single as AcpTextContent).text),
          ['first reply', 'second reply'],
        );
      });

      test('rolls back only the failed optimistic prompt', () {
        final builder = AcpTimelineBuilder()
          ..apply(
            _chunk('agent_message_chunk', 'earlier', messageId: 'agent-1'),
          );
        final localId = builder.appendLocalUserPrompt(const [
          AcpTextContent('retry me'),
        ]);

        final timeline = builder.removeLocalUserPrompt(localId);

        expect(timeline.entries, hasLength(1));
        expect(
          ((timeline.entries.single as AcpMessageEntry).content.single
                  as AcpTextContent)
              .text,
          'earlier',
        );
      });
    });

    group('AcpTimelineBuilder tool merging', () {
      test('merges tool_call and tool_call_update by id', () {
        final timeline = _run(AcpTimelineBuilder(), [
          const AcpToolCallUpdate(
            toolCallId: 't1',
            isInitial: true,
            title: 'Read file',
            status: AcpToolStatus.pending,
          ),
          const AcpToolCallUpdate(
            toolCallId: 't1',
            status: AcpToolStatus.completed,
          ),
        ]);
        expect(timeline.entries, hasLength(1));
        final entry = timeline.entries.single as AcpToolCallEntry;
        expect(entry.title, 'Read file');
        expect(entry.status, AcpToolStatus.completed);
      });

      test('keeps distinct tool calls separate and preserves order', () {
        final timeline = _run(AcpTimelineBuilder(), [
          const AcpToolCallUpdate(toolCallId: 't1', isInitial: true),
          const AcpToolCallUpdate(toolCallId: 't2', isInitial: true),
        ]);
        expect(timeline.entries, hasLength(2));
        expect(
          timeline.entries.map((e) => (e as AcpToolCallEntry).toolCallId),
          ['t1', 't2'],
        );
      });

      test(
        'preserves Claude subagent launch and parent transcript metadata',
        () {
          final timeline = _run(AcpTimelineBuilder(), [
            const AcpToolCallUpdate(
              toolCallId: 'agent-launch',
              isInitial: true,
              title: 'Agent',
              meta: <String, Object?>{
                'claudeCode': <String, Object?>{'subagent': true},
              },
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              messageId: 'nested-message',
              content: AcpTextContent('nested reply'),
              meta: <String, Object?>{
                'claudeCode': <String, Object?>{
                  'parentToolUseId': 'agent-launch',
                },
              },
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              messageId: 'nested-message',
              content: AcpTextContent(' continued'),
            ),
            const AcpToolCallUpdate(
              toolCallId: 'nested-tool',
              isInitial: true,
              title: 'Read',
              meta: <String, Object?>{
                'claudeCode': <String, Object?>{
                  'parentToolUseId': 'agent-launch',
                },
              },
            ),
          ]);

          final launch = timeline.entries[0] as AcpToolCallEntry;
          final message = timeline.entries[1] as AcpMessageEntry;
          final nestedTool = timeline.entries[2] as AcpToolCallEntry;
          expect(launch.isSubagent, isTrue);
          expect(message.parentToolCallId, 'agent-launch');
          // The second chunk carries different update meta, so it stays its own
          // block rather than coalescing into the first.
          expect(
            message.content.map((block) => (block as AcpTextContent).text),
            ['nested reply', ' continued'],
          );
          expect(nestedTool.parentToolCallId, 'agent-launch');
        },
      );

      test(
        'preserves generic provider subagent, parent, and tool metadata',
        () {
          final timeline = _run(AcpTimelineBuilder(), [
            const AcpToolCallUpdate(
              toolCallId: 'sub-launch',
              isInitial: true,
              title: 'Delegate',
              meta: <String, Object?>{
                'customAgent': <String, Object?>{
                  'subagent': true,
                  'toolName': 'DelegateTask',
                  'description': 'Run review worker',
                  'toolResponse': <String, Object?>{
                    'backgroundTaskId': 'bg-42',
                    'status': 'async_launched',
                  },
                },
              },
            ),
            const AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              messageId: 'custom-child-msg',
              content: AcpTextContent('worker reply'),
              meta: <String, Object?>{
                'customAgent': <String, Object?>{
                  'parentToolCallId': 'sub-launch',
                },
              },
            ),
          ]);

          final launch = timeline.entries[0] as AcpToolCallEntry;
          final message = timeline.entries[1] as AcpMessageEntry;
          expect(launch.isSubagent, isTrue);
          expect(launch.meta['customAgent'], isA<Map<String, Object?>>());
          final providerMeta =
              launch.meta['customAgent']! as Map<String, Object?>;
          expect(providerMeta['toolName'], 'DelegateTask');
          expect(providerMeta['description'], 'Run review worker');
          expect(providerMeta['toolResponse'], isA<Map<String, Object?>>());
          expect(message.parentToolCallId, 'sub-launch');
        },
      );

      test('ignores empty tool-call ids', () {
        final timeline = _run(AcpTimelineBuilder(), [
          const AcpToolCallUpdate(toolCallId: '', isInitial: true),
        ]);
        expect(timeline.entries, isEmpty);
      });
    });

    group('AcpTimelineBuilder session-scoped updates', () {
      test('interleaved unnamed replies keep one message per session across eviction', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntries: 3),
        );
        void send(String text, [String? child]) {
          builder.apply(
            _chunk('agent_message_chunk', text),
            childSessionId: child,
          );
        }

        send('evicted', 'old');
        send('ro');
        send('ch', 'child');
        send('other', 'sibling');
        send('ot');
        send('ild', 'child');
        final entries = builder.snapshot().entries.whereType<AcpMessageEntry>();
        expect(entries.map((e) => (e.content.single as AcpTextContent).text), [
          'root',
          'child',
          'other',
        ]);
        builder.apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child',
            'state': {'state': 'idle'},
          }),
        );
        send('next turn', 'child');
        final next = builder.snapshot().entries.last as AcpMessageEntry;
        expect((next.content.single as AcpTextContent).text, 'next turn');
      });

      test('does not affect the timeline', () {
        final builder = AcpTimelineBuilder();
        expect(builder.apply(const AcpPlanUpdate()), isNull);
        expect(builder.apply(const AcpUsageUpdate(used: 1, size: 2)), isNull);
        expect(builder.apply(const AcpAvailableCommandsUpdate()), isNull);
      });
    });

    group('AcpTimelineBuilder bounded memory', () {
      test('a long tool-heavy chat keeps its first prompt', () {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('the first prompt')]);
        for (var index = 0; index < 1500; index++) {
          builder.apply(
            AcpToolCallUpdate(toolCallId: 'tool-$index', isInitial: true),
            createSnapshot: false,
          );
        }
        final timeline = builder.snapshot();
        expect(timeline.entries, hasLength(1501));
        expect(timeline.entries.first, isA<AcpMessageEntry>());
        expect(timeline.overflowed, isFalse);
      });

      test('drops the oldest entries once maxEntries is exceeded', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntries: 3),
        );
        AcpTimeline? last;
        for (var i = 0; i < 5; i++) {
          last = builder.apply(
            _chunk('agent_message_chunk', 'msg$i', messageId: 'm$i'),
          );
        }
        expect(last!.entries, hasLength(3));
        expect(last.overflowed, isTrue);
        // The most recent entries are preserved; oldest are gone.
        final texts = last.entries
            .map(
              (e) => ((e as AcpMessageEntry).content.single as AcpTextContent)
                  .text,
            )
            .toList();
        expect(texts, ['msg2', 'msg3', 'msg4']);
      });

      test('retains child labels across eviction and skips duplicate rows', () {
        final builder =
            AcpTimelineBuilder(limits: const AcpTimelineLimits(maxEntries: 2))
              ..apply(
                AcpActivityUpdate({
                  'sessionUpdate': 'subagent_update',
                  'sessionId': 'child-1',
                  'title': 'Audit auth',
                  'description': 'Explore',
                }),
              )
              ..apply(_chunk('agent_message_chunk', 'm1', messageId: 'm1'))
              ..apply(_chunk('agent_message_chunk', 'm2', messageId: 'm2'));
        // Launch record was evicted, but its label survives in childLabels.
        expect(
          builder.snapshot().entries.whereType<AcpActivityRecord>(),
          isEmpty,
        );
        expect(builder.snapshot().childLabels['child-1'], (
          title: 'Audit auth',
          description: 'Explore',
        ));

        // A state-only patch after eviction keeps the remembered label and
        // does not append a nameless record at the end of the timeline.
        builder.apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child-1',
            'state': {'state': 'idle'},
          }),
        );
        expect(
          builder.snapshot().entries.whereType<AcpActivityRecord>(),
          isEmpty,
        );
        expect(builder.snapshot().childLabels['child-1'], (
          title: 'Audit auth',
          description: 'Explore',
        ));

        // An explicit rename or null clear updates the remembered label.
        builder.apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child-1',
            'title': 'Audit auth v2',
            'description': null,
          }),
        );
        expect(builder.snapshot().childLabels['child-1'], (
          title: 'Audit auth v2',
          description: null,
        ));
      });

      test('truncates a single oversized text chunk', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntryBytes: 16),
        );
        final timeline = _run(builder, [
          _chunk('agent_message_chunk', 'x' * 1000, messageId: 'm1'),
        ]);
        expect(timeline.overflowed, isTrue);
        final entry = timeline.entries.single as AcpMessageEntry;
        final text = (entry.content.single as AcpTextContent).text;
        expect(text.length, lessThan(1000));
        expect(text, contains('truncated'));
      });

      test(
        'keeps a safe pasted image instead of replacing it with a marker',
        () {
          final builder = AcpTimelineBuilder(
            limits: const AcpTimelineLimits(
              maxEntryBytes: 512,
              maxRetainedImageBytes: 2 * 1024 * 1024,
              maxTotalBytes: 8 * 1024 * 1024,
            ),
          );
          final image = AcpImageContent(
            data: 'A' * (1024 * 1024),
            mimeType: 'image/png',
          );

          builder.appendLocalUserPrompt([image]);
          final timeline = builder.snapshot();
          final entry = timeline.entries.single as AcpMessageEntry;

          expect(entry.content.single, same(image));
          expect(timeline.overflowed, isFalse);
        },
      );

      test('keeps a bounded audio clip alongside an image', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            // Room for both blocks' metadata, but not for either payload.
            maxEntryBytes: 2048,
            maxRetainedImageBytes: 1024 * 1024,
            maxRetainedAudioBytes: 1024 * 1024,
            maxTotalBytes: 8 * 1024 * 1024,
          ),
        );
        final image = AcpImageContent(
          data: 'A' * (512 * 1024),
          mimeType: 'image/png',
        );
        final audio = AcpAudioContent(
          data: 'A' * (512 * 1024),
          mimeType: 'audio/mpeg',
        );

        builder.appendLocalUserPrompt([image, audio]);
        final timeline = builder.snapshot();
        final content = (timeline.entries.single as AcpMessageEntry).content;

        expect(content[0], same(image));
        expect(content[1], same(audio));
        expect(timeline.overflowed, isFalse);
        expect(
          approximateContentBlockBytes(audio),
          inInclusiveRange(512 * 1024, 512 * 1024 + 1024),
        );
      });

      test('bounds and counts an oversized tool name', () {
        final builder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(
                maxEntryBytes: 512,
                maxTotalBytes: 8192,
              ),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'tool-1',
                isInitial: true,
                title: 'Run',
                name: 'n' * 100000,
              ),
            );
        final tool = builder.snapshot().entries.single as AcpToolCallEntry;
        expect(tool.name!.length, lessThanOrEqualTo(128));
        expect(approximateTimelineEntryBytes(tool), lessThanOrEqualTo(512));
      });

      test('omits audio above the dedicated audio budget', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 32,
            maxRetainedAudioBytes: 64,
            maxTotalBytes: 8192,
          ),
        );

        final timeline =
            (builder..appendLocalUserPrompt([
                  AcpAudioContent(data: 'A' * 1024, mimeType: 'audio/mpeg'),
                ]))
                .snapshot();
        final content = (timeline.entries.single as AcpMessageEntry).content;

        expect(content.single, isA<AcpTextContent>());
        expect((content.single as AcpTextContent).text, contains('omitted'));
        expect(timeline.overflowed, isTrue);
      });

      test('compacts oversized embedded blobs in place without dropping prompt text', () {
        for (final videoFirst in [false, true]) {
          final builder = AcpTimelineBuilder(
            limits: const AcpTimelineLimits(
              maxEntryBytes: 2048,
              maxTotalBytes: 64 * 1024,
            ),
          );
          const prompt = AcpTextContent(
            '/doit something is wrong that causes this flickering',
          );
          final diagnostics = AcpTextContent('diag line\n' * 40);
          final videoBlob = AcpResourceContent(
            resource: AcpBlobResource(
              uri: 'attachment://local/flicker.mp4',
              mimeType: 'video/mp4',
              blob: 'A' * 16384,
            ),
          );

          builder.appendLocalUserPrompt(
            videoFirst
                ? [prompt, videoBlob, diagnostics]
                : [prompt, diagnostics, videoBlob],
          );
          final timeline = builder.snapshot();
          final content = (timeline.entries.single as AcpMessageEntry).content;

          expect(timeline.overflowed, isTrue);
          expect(content, hasLength(3));
          expect((content[0] as AcpTextContent).text, prompt.text);
          final compacted =
              (content[videoFirst ? 1 : 2] as AcpResourceContent).resource
                  as AcpBlobResource;
          expect(compacted.uri, 'attachment://local/flicker.mp4');
          expect(compacted.mimeType, 'video/mp4');
          expect(compacted.blob, isEmpty);
          expect(
            (content[videoFirst ? 2 : 1] as AcpTextContent).text,
            diagnostics.text,
          );
        }
      });

      test('compacts multiple oversized blobs and text resources while keeping user text', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 2048,
            maxTotalBytes: 64 * 1024,
          ),
        );
        const prompt = AcpTextContent('inspect both attachments');
        final blobA = AcpResourceContent(
          resource: AcpBlobResource(
            uri: 'attachment://local/a.mp4',
            mimeType: 'video/mp4',
            blob: 'A' * 16384,
          ),
        );
        final blobB = AcpResourceContent(
          resource: AcpBlobResource(
            uri: 'attachment://local/b.mp4',
            mimeType: 'video/mp4',
            blob: 'B' * 16384,
          ),
        );
        final largeTextResource = AcpResourceContent(
          resource: AcpTextResource(
            uri: 'attachment://local/huge.log',
            mimeType: 'text/plain',
            text: 'x' * 16384,
          ),
        );

        builder.appendLocalUserPrompt([
          prompt,
          blobA,
          blobB,
          largeTextResource,
        ]);
        final timeline = builder.snapshot();
        final entry = timeline.entries.single as AcpMessageEntry;

        expect(timeline.overflowed, isTrue);
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(2048));
        expect((entry.content[0] as AcpTextContent).text, prompt.text);
        final resA =
            (entry.content[1] as AcpResourceContent).resource
                as AcpBlobResource;
        final resB =
            (entry.content[2] as AcpResourceContent).resource
                as AcpBlobResource;
        final resLog =
            (entry.content[3] as AcpResourceContent).resource
                as AcpTextResource;
        expect(resA.uri, 'attachment://local/a.mp4');
        expect(resA.blob, isEmpty);
        expect(resB.uri, 'attachment://local/b.mp4');
        expect(resB.blob, isEmpty);
        expect(resLog.uri, 'attachment://local/huge.log');
        expect(resLog.text.length, lessThan(2048));
      });

      test('measures JSON-encoded bytes when truncating an oversized text resource', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 256,
            maxTotalBytes: 8192,
          ),
        );
        final textResource = AcpResourceContent(
          resource: AcpTextResource(
            uri: 'attachment://local/escaped.txt',
            mimeType: 'text/plain',
            text: '"line\\1"\n' * 100,
          ),
        );

        final timeline = (builder..appendLocalUserPrompt([textResource]))
            .snapshot();
        final entry = timeline.entries.single as AcpMessageEntry;
        final compacted =
            (entry.content.single as AcpResourceContent).resource
                as AcpTextResource;

        expect(timeline.overflowed, isTrue);
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(256));
        expect(compacted.uri, 'attachment://local/escaped.txt');
        expect(compacted.text, contains('truncated'));
      });

      test('preserves assistant-only audience restriction when compacting resources', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 512,
            maxTotalBytes: 8192,
          ),
        );
        const assistantOnly = AcpAnnotations(audience: ['assistant']);
        final hiddenText = AcpResourceContent(
          resource: AcpTextResource(
            uri: 'internal://context/secret.txt',
            mimeType: 'text/plain',
            text: 'internal context ' * 200,
          ),
          annotations: assistantOnly,
        );
        final hiddenBlob = AcpResourceContent(
          resource: AcpBlobResource(
            uri: 'internal://context/blob.bin',
            mimeType: 'application/octet-stream',
            blob: 'A' * 4096,
          ),
          annotations: assistantOnly,
        );

        final timeline =
            (builder..appendLocalUserPrompt([
                  const AcpTextContent('visible prompt'),
                  hiddenText,
                  hiddenBlob,
                ]))
                .snapshot();
        final entry = timeline.entries.single as AcpMessageEntry;

        expect(timeline.overflowed, isTrue);
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(512));
        expect((entry.content[0] as AcpTextContent).text, 'visible prompt');
        expect(entry.content[1].annotations?.audience, ['assistant']);
        expect(entry.content[2].annotations?.audience, ['assistant']);
      });

      test('omits over-budget audio in place without dropping prompt text', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 512,
            maxRetainedAudioBytes: 64,
            maxTotalBytes: 8192,
          ),
        );

        final timeline =
            (builder..appendLocalUserPrompt([
                  const AcpTextContent('transcribe this clip'),
                  AcpAudioContent(data: 'A' * 4096, mimeType: 'audio/mpeg'),
                ]))
                .snapshot();
        final content = (timeline.entries.single as AcpMessageEntry).content;

        expect(timeline.overflowed, isTrue);
        expect(content, hasLength(2));
        expect((content[0] as AcpTextContent).text, 'transcribe this clip');
        expect((content[1] as AcpTextContent).text, contains('omitted'));
      });

      test('keeps an image while bounding accompanying pasted text', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 512,
            maxRetainedImageBytes: 2048,
            maxTotalBytes: 8192,
          ),
        );
        final image = AcpImageContent(data: 'A' * 1024, mimeType: 'image/png');

        builder.appendLocalUserPrompt([image, AcpTextContent('x' * 1000)]);
        final timeline = builder.snapshot();
        final content = (timeline.entries.single as AcpMessageEntry).content;

        expect(content.whereType<AcpImageContent>().single, same(image));
        expect(
          content.whereType<AcpTextContent>().single.text,
          contains('truncated'),
        );
      });

      for (final field in ['annotations', 'meta', 'extensions']) {
        for (final image in [true, false]) {
          test('bounds ${image ? 'image' : 'text'} $field', () {
            final large = {'payload': 'x' * 4096};
            final meta = field == 'meta' ? large : <String, Object?>{};
            final extensions = field == 'extensions'
                ? large
                : <String, Object?>{};
            final annotations = field != 'annotations'
                ? null
                : image
                ? AcpAnnotations(extensions: large)
                : AcpAnnotations(meta: large);
            final content = image
                ? AcpImageContent(
                    data: 'AAAA',
                    mimeType: 'image/png',
                    annotations: annotations,
                    meta: meta,
                    extensions: extensions,
                  )
                : AcpTextContent(
                    'short',
                    annotations: annotations,
                    meta: meta,
                    extensions: extensions,
                  );
            if (image) {
              expect(approximateContentBlockBytes(content), greaterThan(4096));
            }
            final builder = AcpTimelineBuilder(
              limits: const AcpTimelineLimits(maxEntryBytes: 512),
            )..appendLocalUserPrompt([content]);
            final entry = _expectBounded(builder) as AcpMessageEntry;
            if (!image) {
              final text = entry.content.single as AcpTextContent;
              expect(text.text, 'short');
              expect(text.annotations, isNull);
              expect(text.meta, isEmpty);
              expect(text.extensions, isEmpty);
            }
          });
        }
      }

      for (final field in ['meta', 'extensions']) {
        for (final kind in ['content', 'diff', 'terminal']) {
          test('bounds tool $kind wrapper $field', () {
            final large = {'payload': 'x' * 4096};
            final meta = field == 'meta' ? large : <String, Object?>{};
            final extensions = field == 'extensions'
                ? large
                : <String, Object?>{};
            final content = switch (kind) {
              'diff' => AcpToolDiff(
                path: '/file',
                newText: 'x',
                meta: meta,
                extensions: extensions,
              ),
              'terminal' => AcpToolTerminal(
                terminalId: 't1',
                meta: meta,
                extensions: extensions,
              ),
              _ => AcpToolContentBlock(
                content: const AcpTextContent('short'),
                meta: meta,
                extensions: extensions,
              ),
            };
            final builder =
                AcpTimelineBuilder(
                  limits: const AcpTimelineLimits(maxEntryBytes: 512),
                )..apply(
                  AcpToolCallUpdate(
                    toolCallId: 'tool',
                    isInitial: true,
                    content: [content],
                  ),
                );
            _expectBounded(builder);
          });
        }
      }

      test('bounds a single image message to the total budget', () {
        final builder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(
                maxEntryBytes: 8192,
                maxTotalBytes: 512,
              ),
            )..appendLocalUserPrompt([
              AcpImageContent(data: 'A' * 4096, mimeType: 'image/png'),
            ]);
        _expectBounded(builder);
      });

      test('retained image metadata counts toward the total budget', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 2048,
            maxTotalBytes: 4096,
          ),
        );
        for (var index = 0; index < 10; index++) {
          builder.appendLocalUserPrompt([
            AcpImageContent(
              data: 'AAAA',
              mimeType: 'image/png',
              meta: {'payload': '$index${'x' * 1024}'},
            ),
          ]);
        }
        final timeline = builder.snapshot();
        expect(
          timeline.entries.fold<int>(
            0,
            (sum, entry) => sum + approximateTimelineEntryBytes(entry),
          ),
          lessThanOrEqualTo(4096),
        );
      });

      test('still omits an image above the dedicated media budget', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntryBytes: 32,
            maxRetainedImageBytes: 64,
            maxTotalBytes: 8192,
          ),
        );

        final timeline =
            (builder..appendLocalUserPrompt([
                  AcpImageContent(data: 'A' * 1024, mimeType: 'image/png'),
                ]))
                .snapshot();
        final content = (timeline.entries.single as AcpMessageEntry).content;

        expect(content.single, isA<AcpTextContent>());
        expect((content.single as AcpTextContent).text, contains('omitted'));
        expect(timeline.overflowed, isTrue);
      });

      test('bounds a single message entry even when thousands of small chunks '
          'share the same message id', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntries: 1000,
            maxEntryBytes: 2048,
            maxTotalBytes: 1 << 30,
          ),
        );
        AcpTimeline? last;
        for (var i = 0; i < 5000; i++) {
          last = builder.apply(
            _chunk('agent_message_chunk', 'chunk-$i ', messageId: 'm1'),
          );
        }
        // Still exactly one entry: every chunk shared the same message id, so
        // nothing should ever split into a second timeline entry.
        expect(last!.entries, hasLength(1));
        expect(last.overflowed, isTrue);
        final entry = last.entries.single as AcpMessageEntry;
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(2048));
        // The most recent chunks are preserved; the earliest are dropped.
        final joined = entry.content
            .whereType<AcpTextContent>()
            .map((c) => c.text)
            .join();
        expect(joined, contains('chunk-4999'));
        expect(joined, isNot(contains('chunk-0 ')));
      });

      test('keeps a near-limit 4000-chunk replay below the ANR budget', () {
        final builder = AcpTimelineBuilder();
        final elapsed = Stopwatch()..start();

        for (var index = 0; index < 4000; index++) {
          builder.apply(
            _chunk(
              'agent_message_chunk',
              '${'x' * 200}$index',
              messageId: 'large-replay',
            ),
          );
        }

        expect(builder.snapshot().entries, hasLength(1));
        expect(
          elapsed.elapsed,
          lessThan(const Duration(seconds: 5)),
          reason:
              'immutable historical blocks must not be JSON-encoded again for '
              'every later append on the UI isolate',
        );
      });

      test('a single accumulating message entry never grows the whole timeline '
          'past its total byte budget', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntries: 1000,
            maxEntryBytes: 512,
            maxTotalBytes: 1024,
          ),
        );
        AcpTimeline? last;
        for (var i = 0; i < 2000; i++) {
          last = builder.apply(
            _chunk('agent_message_chunk', 'x' * 10, messageId: 'm1'),
          );
        }
        expect(last!.entries, hasLength(1));
        expect(last.overflowed, isTrue);
        // The single entry's own cap keeps the whole timeline well within
        // its total budget too.
        final total = last.entries.fold<int>(
          0,
          (sum, entry) => sum + approximateTimelineEntryBytes(entry),
        );
        expect(total, lessThanOrEqualTo(1024));
      });

      test('drops oldest entries once the total byte budget is exceeded', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxEntries: 1000,
            maxTotalBytes: 200,
            maxEntryBytes: 1000,
          ),
        );
        AcpTimeline? last;
        for (var i = 0; i < 20; i++) {
          last = builder.apply(
            _chunk('agent_message_chunk', 'x' * 40, messageId: 'm$i'),
          );
        }
        expect(last!.overflowed, isTrue);
        expect(last.entries.length, lessThan(20));
      });

      test('truncates an oversized merged tool-call payload', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntryBytes: 32),
        );
        final timeline = _run(builder, [
          AcpToolCallUpdate(
            toolCallId: 't1',
            isInitial: true,
            title: 'Read',
            rawOutput: 'y' * 1000,
          ),
        ]);
        expect(timeline.overflowed, isTrue);
        final entry = timeline.entries.single as AcpToolCallEntry;
        expect(entry.title, 'Read');
        expect(entry.rawOutput, isNot('y' * 1000));
      });

      test('keeps terminal and diff content when only rawOutput overflows', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntryBytes: 4096),
        );
        final timeline = _run(builder, [
          const AcpToolCallUpdate(
            toolCallId: 't1',
            isInitial: true,
            title: 'Run',
            content: [
              AcpToolContentBlock(content: AcpTextContent('ran')),
              AcpToolTerminal(terminalId: 'term-1'),
              AcpToolDiff(path: '/a.dart', oldText: 'x', newText: 'y'),
            ],
          ),
          AcpToolCallUpdate(
            toolCallId: 't1',
            rawOutput: '${'y' * (1024 * 1024)}TAIL-MARKER',
          ),
        ]);
        expect(timeline.overflowed, isTrue);
        final entry = timeline.entries.single as AcpToolCallEntry;
        expect(entry.rawOutput, isA<String>());
        expect(entry.rawOutput! as String, endsWith('TAIL-MARKER'));
        expect(entry.content.map((c) => c.runtimeType), [
          AcpToolContentBlock,
          AcpToolTerminal,
          AcpToolDiff,
        ]);
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(4096));
      });

      test('preserves structured keys and tails when large map rawOutput overflows', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntryBytes: 2048),
        );
        final timeline = _run(builder, [
          AcpToolCallUpdate(
            toolCallId: 't-structured',
            isInitial: true,
            title: 'Run tests',
            rawInput: {
              'command': 'flutter test',
              'cwd': '/repo',
              'extra': 'a' * 4096,
            },
            rawOutput: {
              'exitCode': 1,
              'stderr': 'FAIL: assertion error',
              'stdout': '${'x' * 8192}\nEND-OF-OUTPUT',
            },
          ),
        ]);
        expect(timeline.overflowed, isTrue);
        final entry = timeline.entries.single as AcpToolCallEntry;
        expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(2048));
        final input = entry.rawInput! as Map<String, Object?>;
        expect(input['command'], 'flutter test');
        expect(input['cwd'], '/repo');
        final output = entry.rawOutput! as Map<String, Object?>;
        expect(output['exitCode'], 1);
        expect(output['stderr'], 'FAIL: assertion error');
        expect(output['stdout'], isA<String>());
        expect(output['stdout']! as String, endsWith('END-OF-OUTPUT'));
        expect(output['_truncated'], isTrue);
      });

      for (final field in ['path', 'meta', 'extensions', 'title', 'total']) {
        test('bounds oversized tool $field and preserves update identity', () {
          final large = '😀' * (field == 'total' ? 150 : 1024 * 1024);
          final titleOnly = field == 'title' || field == 'total';
          const smallLocation = AcpToolLocation(path: '/keep.dart', line: 7);
          final location = AcpToolLocation(
            path: field == 'path' ? large : '/large.dart',
            meta: field == 'meta' ? {'payload': large} : const {},
            extensions: field == 'extensions' ? {'payload': large} : const {},
          );
          final builder =
              AcpTimelineBuilder(
                limits: const AcpTimelineLimits(
                  maxEntryBytes: 1024,
                  maxTotalBytes: 512,
                ),
              )..apply(
                AcpToolCallUpdate(
                  toolCallId: 'bounded',
                  isInitial: true,
                  title: titleOnly ? large : 'Read',
                  status: AcpToolStatus.inProgress,
                  locations: [if (!titleOnly) location, smallLocation],
                ),
              );
          final snapshot = builder.snapshot();
          final entry = snapshot.entries.single as AcpToolCallEntry;
          expect(snapshot.overflowed, isTrue);
          expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(512));
          expect(entry.locations, [smallLocation]);
          expect(entry.title, titleOnly ? '😀' * 64 : 'Read');
          builder.apply(
            const AcpToolCallUpdate(
              toolCallId: 'bounded',
              status: AcpToolStatus.completed,
            ),
          );
          final merged = builder.snapshot().entries.single as AcpToolCallEntry;
          expect(merged.toolCallId, 'bounded');
          expect(merged.order, entry.order);
          expect(merged.status, AcpToolStatus.completed);
          expect(merged.locations, [smallLocation]);
        });
      }

      test('never drops below one entry even when it alone exceeds the '
          'total byte budget', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(
            maxTotalBytes: 1,
            maxEntryBytes: 1 << 30,
          ),
        );
        final timeline = _run(builder, [
          _chunk('agent_message_chunk', 'single entry', messageId: 'm1'),
        ]);
        expect(timeline.entries, hasLength(1));
      });

      test('keeps unaffected timelines free of overflow state', () {
        final timeline = _run(AcpTimelineBuilder(), [
          _chunk('agent_message_chunk', 'small', messageId: 'm1'),
        ]);
        expect(timeline.overflowed, isFalse);
      });

      test('incremental coalesced text byte estimates match exact JSON UTF-8 length', () {
        final builder = AcpTimelineBuilder();
        const chunks = [
          'hello "world" \\ slash\n',
          'tab\tctrl\x07 and café ',
          'emoji 🚀 and CJK 漢字',
        ];
        AcpTimeline? timeline;
        for (final text in chunks) {
          timeline = builder.apply(_chunk('agent_message_chunk', text));
        }
        final entry = timeline!.entries.single as AcpMessageEntry;
        final block = entry.content.single as AcpTextContent;
        expect(block.text, chunks.join());
        expect(
          approximateContentBlockBytes(block),
          utf8.encode(jsonEncode(block.toJson())).length,
        );
      });
    });

    group('defensive lists', () {
      test('timeline entries are defensively copied and unmodifiable', () {
        final content = <AcpContentBlock>[const AcpTextContent('a')];
        final entry = AcpMessageEntry(
          role: AcpMessageRole.agent,
          order: 0,
          content: content,
        );
        content.clear();
        expect(entry.content, hasLength(1));
        expect(entry.content.clear, throwsUnsupportedError);
      });

      test(
        'AcpTimeline copies the caller list and exposes an immutable view',
        () {
          final entries = <AcpTimelineEntry>[
            AcpMessageEntry(role: AcpMessageRole.user, order: 0),
          ];
          final timeline = AcpTimeline(entries: entries);
          entries.clear();
          expect(timeline.entries, hasLength(1));
          expect(timeline.entries.clear, throwsUnsupportedError);
        },
      );
    });

    group('live tool streaming metadata and timestamps', () {
      test('accumulates _meta.terminal_output chunks without overwriting and retains info/exit', () {
        var now = DateTime.utc(2026, 1, 1, 12);
        final builder = AcpTimelineBuilder(clock: () => now)
          ..apply(
            const AcpToolCallUpdate(
              toolCallId: 'cmd-1',
              isInitial: true,
              title: 'Run tests',
              toolKind: AcpToolKind.execute,
              status: AcpToolStatus.inProgress,
              meta: {
                'terminal_info': {
                  'terminal_id': 'term-42',
                  'cwd': '/workspace/app',
                },
              },
            ),
          );

        now = now.add(const Duration(milliseconds: 250));
        builder.apply(
          const AcpToolCallUpdate(
            toolCallId: 'cmd-1',
            status: AcpToolStatus.inProgress,
            meta: {
              'terminal_output': {'terminal_id': 'term-42', 'data': 'line 1\n'},
            },
          ),
        );

        now = now.add(const Duration(milliseconds: 400));
        builder.apply(
          const AcpToolCallUpdate(
            toolCallId: 'cmd-1',
            status: AcpToolStatus.inProgress,
            meta: {
              'terminal_output': {'terminal_id': 'term-42', 'data': 'line 2\n'},
            },
          ),
        );

        now = now.add(const Duration(seconds: 2));
        final timeline = builder.apply(
          const AcpToolCallUpdate(
            toolCallId: 'cmd-1',
            status: AcpToolStatus.completed,
            meta: {
              'terminal_exit': {
                'terminal_id': 'term-42',
                'exit_code': 0,
                'signal': 'NONE',
              },
            },
          ),
        )!;

        final entry = timeline.entries.single as AcpToolCallEntry;
        expect(entry.streamedTerminalId, 'term-42');
        expect(entry.streamedTerminalCwd, '/workspace/app');
        expect(entry.streamedTerminalOutput, 'line 1\nline 2\n');
        expect(entry.streamedTerminalOutputTruncated, isFalse);
        expect(entry.streamedTerminalExitCode, 0);
        expect(entry.streamedTerminalSignal, 'NONE');
        expect(entry.hasLiveOutput, isTrue);
        expect(entry.streamUpdateCount, 4);
        expect(entry.meta.containsKey('terminal_output'), isFalse);
        expect(entry.startedAt, DateTime.utc(2026, 1, 1, 12));
        expect(entry.updatedAt, now);
        expect(entry.completedAt, now);
      });

      test('clips oversized _meta.terminal_output to the bounded tail without splitting surrogates', () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxTotalBytes: 1024 * 1024),
        );
        final chunk1 = '🚀' * (kAcpToolStreamedOutputMaxChars ~/ 2);
        const tail = '\nDONE-TAIL';
        builder
          ..apply(
            AcpToolCallUpdate(
              toolCallId: 'cmd-big',
              isInitial: true,
              status: AcpToolStatus.inProgress,
              meta: {
                'terminal_output': {'terminal_id': 't1', 'data': chunk1},
              },
            ),
          )
          ..apply(
            const AcpToolCallUpdate(
              toolCallId: 'cmd-big',
              status: AcpToolStatus.inProgress,
              meta: {
                'terminal_output': {'terminal_id': 't1', 'data': tail},
              },
            ),
          );

        final entry = builder.snapshot().entries.single as AcpToolCallEntry;
        expect(entry.streamedTerminalOutputTruncated, isTrue);
        final output = entry.streamedTerminalOutput!;
        expect(
          output.length,
          lessThanOrEqualTo(kAcpToolStreamedOutputMaxChars),
        );
        expect(output, endsWith(tail));
        // Valid UTF-16: first code unit must not be an unpaired low surrogate.
        final firstUnit = output.codeUnitAt(0);
        expect(firstUnit >= 0xDC00 && firstUnit <= 0xDFFF, isFalse);
      });

      test('omits live timestamps during history replay and for single-frame completed calls', () {
        final clockTime = DateTime.utc(2026, 2, 1, 8, 30);
        final replayBuilder =
            AcpTimelineBuilder(clock: () => clockTime, recordTimestamps: false)
              ..apply(
                const AcpToolCallUpdate(
                  toolCallId: 'replayed',
                  isInitial: true,
                  status: AcpToolStatus.inProgress,
                ),
              )
              ..apply(
                const AcpToolCallUpdate(
                  toolCallId: 'replayed',
                  status: AcpToolStatus.completed,
                ),
              );
        final replayed =
            replayBuilder.snapshot().entries.single as AcpToolCallEntry;
        expect(replayed.startedAt, isNull);
        expect(replayed.updatedAt, isNull);
        expect(replayed.completedAt, isNull);

        // A live tool that arrives already completed in a single frame should
        // not fabricate a fake 0.0s duration.
        final liveBuilder = AcpTimelineBuilder(clock: () => clockTime)
          ..apply(
            const AcpToolCallUpdate(
              toolCallId: 'single-frame',
              isInitial: true,
              status: AcpToolStatus.completed,
            ),
          );
        final singleFrame =
            liveBuilder.snapshot().entries.single as AcpToolCallEntry;
        expect(singleFrame.startedAt, isNull);
        expect(singleFrame.completedAt, isNull);
        expect(singleFrame.updatedAt, clockTime);
      });

      test('parses, merges, and bounds top-level tool call reason fields', () {
        final fromReason = AcpToolCallUpdate.fromJson(const {
          'toolCallId': 'r1',
          'title': 'Run tests',
          'reason': '  Verify auth middleware changes  ',
        }, isInitial: true);
        expect(fromReason.reason, 'Verify auth middleware changes');

        final fromJustification = AcpToolCallUpdate.fromJson(const {
          'toolCallId': 'r2',
          'justification': 'Install missing test dependency',
        });
        expect(fromJustification.reason, 'Install missing test dependency');

        final fromExplanation = AcpToolCallUpdate.fromJson(const {
          'toolCallId': 'r3',
          'explanation': 'Inspect failing layout assertion',
        });
        expect(fromExplanation.reason, 'Inspect failing layout assertion');

        final fromDescription = AcpToolCallUpdate.fromJson(const {
          'toolCallId': 'r4',
          'description': 'Check repository status',
        });
        expect(fromDescription.reason, 'Check repository status');

        final builder = AcpTimelineBuilder()
          ..apply(fromReason)
          ..apply(
            const AcpToolCallUpdate(
              toolCallId: 'r1',
              status: AcpToolStatus.completed,
            ),
          );
        final merged = builder.snapshot().entries.single as AcpToolCallEntry;
        expect(merged.reason, 'Verify auth middleware changes');

        // Oversized reason is bounded when timeline entry limits trigger.
        final boundedBuilder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(maxEntryBytes: 512),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'r-big',
                isInitial: true,
                title: 'Run',
                reason: 'x' * 2000,
              ),
            );
        final bounded = _expectBounded(boundedBuilder) as AcpToolCallEntry;
        expect(bounded.reason, isNotNull);
        expect(bounded.reason!.length, lessThan(2000));
      });

      test('omits oversized streamed terminal cwd, signal, and id instead of exceeding entry limits', () {
        // A 1 MiB provider-controlled cwd must not survive the default 512 KiB
        // entry limit.
        const defaultLimits = AcpTimelineLimits();
        final bigCwdBuilder = AcpTimelineBuilder()
          ..apply(
            AcpToolCallUpdate(
              toolCallId: 'cmd-huge-cwd',
              isInitial: true,
              title: 'Run shell',
              meta: {
                'terminal_info': {
                  'terminal_id': 'term-1',
                  'cwd': '/${'a' * (1024 * 1024)}',
                },
              },
            ),
          );
        final bigCwdTimeline = bigCwdBuilder.snapshot();
        expect(bigCwdTimeline.overflowed, isTrue);
        final bigCwdEntry = bigCwdTimeline.entries.single as AcpToolCallEntry;
        expect(bigCwdEntry.streamedTerminalCwd, isNull);
        expect(bigCwdEntry.streamedTerminalId, 'term-1');
        expect(
          approximateTimelineEntryBytes(bigCwdEntry),
          lessThanOrEqualTo(defaultLimits.maxEntryBytes),
        );

        // Oversized signal and cwd under a tight synthetic budget are omitted
        // while valid short metadata fitting the remaining budget is kept.
        final tightBuilder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(
                maxEntryBytes: 512,
                maxTotalBytes: 512,
              ),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'cmd-tight',
                isInitial: true,
                title: 'Run',
                meta: {
                  'terminal_info': {
                    'terminal_id': 't' * 600,
                    'cwd': '/${'b' * 600}',
                  },
                  'terminal_exit': {'signal': 'S' * 600, 'exit_code': 137},
                },
              ),
            );
        final tightEntry = _expectBounded(tightBuilder) as AcpToolCallEntry;
        expect(tightEntry.streamedTerminalId, isNull);
        expect(tightEntry.streamedTerminalCwd, isNull);
        expect(tightEntry.streamedTerminalSignal, isNull);
        expect(tightEntry.streamedTerminalExitCode, 137);

        // Normal-sized cwd and signal that fit the remaining budget survive
        // when only rawOutput triggers entry bounding.
        final fitBuilder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(maxEntryBytes: 512),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'cmd-fit',
                isInitial: true,
                title: 'Run',
                rawOutput: 'x' * 2048,
                meta: const {
                  'terminal_info': {
                    'terminal_id': 'term-ok',
                    'cwd': '/workspace/app',
                  },
                  'terminal_exit': {'signal': 'SIGTERM'},
                },
              ),
            );
        final fitEntry = _expectBounded(fitBuilder) as AcpToolCallEntry;
        expect(fitEntry.streamedTerminalId, 'term-ok');
        expect(fitEntry.streamedTerminalCwd, '/workspace/app');
        expect(fitEntry.streamedTerminalSignal, 'SIGTERM');
      });
    });

    group('ACP v2 updates and plan file support', () {
      test('handles plan_update type file with uri cleanly', () {
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'plan_update',
              'plan': {
                'type': 'file',
                'planId': 'plan-file-1',
                'uri': 'file:///workspace/docs/plan.md',
              },
            }),
          );
        final record = builder.snapshot().entries.single as AcpActivityRecord;
        expect(record.kind, 'plan');
        expect(record.id, 'plan-file-1');
        expect(record.fields['type'], 'file');
        expect(record.fields['uri'], 'file:///workspace/docs/plan.md');
        expect(record.fields['path'], '/workspace/docs/plan.md');
        expect(
          (record.body.content.single as AcpTextContent).text,
          'Plan file: file:///workspace/docs/plan.md',
        );
      });

      test(
        'editing a message before an answer leaves the next chunk after it',
        () {
          final builder = AcpTimelineBuilder()
            ..apply(_chunk('agent_message_chunk', 'Draft', messageId: 'm'))
            ..appendQuestionResponse([
              (question: 'Continue?', answer: 'Yes', note: null),
            ])
            ..apply(
              const AcpMessageUpdate(
                kind: 'agent_message',
                messageId: 'm',
                hasContent: true,
                content: [AcpTextContent('Edited')],
              ),
            )
            ..apply(_chunk('agent_message_chunk', 'After', messageId: 'm'));
          expect(builder.snapshot().entries, [
            isA<AcpMessageEntry>(),
            isA<AcpQuestionResponseEntry>(),
            isA<AcpMessageEntry>(),
          ]);
        },
      );

      for (final clear in [false, true]) {
        test(
          'a whole message ${clear ? 'clears' : 'replaces'} all response-separated segments',
          () {
            final builder = AcpTimelineBuilder();
            for (final text in ['Before', 'Middle', 'After']) {
              if (text != 'Before') {
                builder.appendQuestionResponse([
                  (question: 'Continue?', answer: 'Yes', note: null),
                ]);
              }
              builder.apply(
                _chunk('agent_message_chunk', text, messageId: 'm'),
              );
            }
            const update = {'sessionUpdate': 'agent_message', 'messageId': 'm'};
            builder.apply(AcpSessionUpdate.fromJson(update));
            expect(
              builder.snapshot().entries.whereType<AcpMessageEntry>(),
              hasLength(3),
            );

            builder.apply(
              AcpSessionUpdate.fromJson({
                ...update,
                'content': clear
                    ? null
                    : [
                        {'type': 'text', 'text': 'BeforeMiddleAfter'},
                      ],
              }),
            );
            final entries = builder.snapshot().entries;
            expect(entries.whereType<AcpQuestionResponseEntry>(), hasLength(2));
            final message = entries.whereType<AcpMessageEntry>().single;
            expect(
              message.content.map((block) => (block as AcpTextContent).text),
              clear ? isEmpty : ['BeforeMiddleAfter'],
            );
            builder.apply(_chunk('agent_message_chunk', '!', messageId: 'm'));
            expect(
              builder.snapshot().entries.whereType<AcpMessageEntry>(),
              hasLength(1),
            );
          },
        );
      }

      test('applies v2 whole-message upserts keyed by (role, messageId) with 3-state semantics', () {
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_thought',
              'messageId': 'shared-id',
              'content': [
                {'type': 'text', 'text': 'Reasoning'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message',
              'messageId': 'shared-id',
              'content': [
                {'type': 'text', 'text': 'Draft'},
              ],
            }),
          )
          // Omitted content leaves existing content unchanged.
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message',
              'messageId': 'shared-id',
            }),
          );
        var entries = builder.snapshot().entries.cast<AcpMessageEntry>();
        expect(entries, hasLength(2));
        expect(entries.first.role, AcpMessageRole.thought);
        expect((entries.last.content.single as AcpTextContent).text, 'Draft');

        // Concrete list replaces content in place.
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message',
            'messageId': 'shared-id',
            'content': [
              {'type': 'text', 'text': 'Final answer'},
            ],
          }),
        );
        entries = builder.snapshot().entries.cast<AcpMessageEntry>();
        expect(
          (entries.last.content.single as AcpTextContent).text,
          'Final answer',
        );

        // Explicit null clears content while keeping order.
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message',
            'messageId': 'shared-id',
            'content': null,
          }),
        );
        entries = builder.snapshot().entries.cast<AcpMessageEntry>();
        expect(entries, hasLength(2));
        expect(entries.last.content, isEmpty);
      });

      test('applies v2 tool_call_content_chunk and terminal_update/terminal_output_chunk with split UTF-8', () {
        final builder = AcpTimelineBuilder();
        // Emoji "😀" is 4 UTF-8 bytes: [0xF0, 0x9F, 0x98, 0x80].
        final emojiBytes = utf8.encode('Hi 😀\n');
        final firstHalf = base64Encode(emojiBytes.sublist(0, 5));
        final secondHalf = base64Encode(emojiBytes.sublist(5));

        // Terminal updates arrive before the tool call references it.
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_update',
              'terminalId': 'term_1',
              'command': 'cargo test',
              'cwd': '/workspace',
              'size': {'cols': 120, 'rows': 40},
              'capabilities': {'cancel': <String, Object?>{}},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_output_chunk',
              'terminalId': 'term_1',
              'data': firstHalf,
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_output_chunk',
              'terminalId': 'term_1',
              'data': secondHalf,
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call_1',
              'title': 'Run tests',
              'kind': 'execute',
              'status': 'in_progress',
              'capabilities': {'cancel': <String, Object?>{}},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_content_chunk',
              'toolCallId': 'call_1',
              'content': {'type': 'terminal', 'terminalId': 'term_1'},
            }),
          );

        var timeline = builder.snapshot();
        var tool = timeline.entries.single as AcpToolCallEntry;
        expect(tool.canCancel, isTrue);
        expect(tool.content.single, isA<AcpToolTerminal>());
        expect(tool.streamedTerminalId, 'term_1');
        expect(tool.streamedTerminalCwd, '/workspace');
        expect(tool.streamedTerminalOutput, 'Hi 😀\n');
        expect(timeline.terminals['term_1']?.command, 'cargo test');
        expect(timeline.terminals['term_1']?.canCancel, isTrue);

        // Full snapshot replacement + exitStatus updates both terminal & tool.
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'terminal_update',
            'terminalId': 'term_1',
            'output': {'data': base64Encode(utf8.encode('done\n'))},
            'exitStatus': {'exitCode': 0},
            'capabilities': {'cancel': null},
          }),
        );
        timeline = builder.snapshot();
        tool = timeline.entries.single as AcpToolCallEntry;
        expect(tool.streamedTerminalOutput, 'done\n');
        expect(tool.streamedTerminalExitCode, 0);
        expect(timeline.terminals['term_1']?.canCancel, isFalse);
        expect(timeline.terminals['term_1']?.exitStatus?.exitCode, 0);
      });

      test('appendToolContent preserves restricted image classification after history budget trims the image', () {
        final largeImageData = base64Encode(List<int>.filled(4096, 65));
        final builder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(
                maxEntryBytes: 512,
                maxRetainedImageBytes: 256,
                maxTotalBytes: 2048,
              ),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'tool-restricted-img',
                isInitial: true,
                title: 'Inspect',
                rawOutput: const {'note': 'sensitive'},
                content: [
                  AcpToolContentBlock(
                    content: AcpImageContent(
                      data: largeImageData,
                      mimeType: 'image/png',
                      annotations: const AcpAnnotations(
                        audience: ['assistant'],
                      ),
                    ),
                  ),
                ],
              ),
            );

        final afterInitial =
            builder.snapshot().entries.single as AcpToolCallEntry;
        // Budget trimmed the oversized image, while keeping restricted status.
        expect(afterInitial.content, isEmpty);
        expect(afterInitial.imageResults, AcpToolImageResults.restricted);

        // Appending a subsequent text chunk must NOT downgrade restricted -> none.
        builder.apply(
          const AcpToolCallContentChunkUpdate(
            toolCallId: 'tool-restricted-img',
            content: AcpToolContentBlock(content: AcpTextContent('done')),
          ),
        );
        final afterAppend =
            builder.snapshot().entries.single as AcpToolCallEntry;
        expect(afterAppend.imageResults, AcpToolImageResults.restricted);
        expect(afterAppend.content, hasLength(1));

        // Direct appendToolContent transitions: single + visible image -> multiple,
        // none + restricted image -> restricted.
        final singleTrimmed = AcpToolCallEntry(
          toolCallId: 't2',
          order: 0,
          imageResults: AcpToolImageResults.single,
        );
        final withText = singleTrimmed.appendToolContent(
          const AcpToolContentBlock(content: AcpTextContent('caption')),
        );
        expect(withText.imageResults, AcpToolImageResults.single);
        final withSecondImage = withText.appendToolContent(
          const AcpToolContentBlock(
            content: AcpImageContent(data: 'AA==', mimeType: 'image/png'),
          ),
        );
        expect(withSecondImage.imageResults, AcpToolImageResults.multiple);
        final withRestricted = withSecondImage.appendToolContent(
          const AcpToolContentBlock(
            content: AcpImageContent(
              data: 'AA==',
              mimeType: 'image/png',
              annotations: AcpAnnotations(audience: ['assistant']),
            ),
          ),
        );
        expect(withRestricted.imageResults, AcpToolImageResults.restricted);
      });

      test('tracks image resource links and respects audience restrictions', () {
        final visibleLink = AcpToolCallEntry(
          toolCallId: 'view-img-1',
          order: 0,
          content: const [
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/shot.png',
                uri: '/tmp/shot.png',
              ),
            ),
          ],
        );
        expect(visibleLink.imageResults, AcpToolImageResults.single);

        final svgLink = AcpToolCallEntry(
          toolCallId: 'view-svg',
          order: 1,
          content: const [
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/logo.svg',
                uri: '/tmp/logo.svg',
              ),
            ),
          ],
        );
        expect(svgLink.imageResults, AcpToolImageResults.none);

        final privateLink = AcpToolCallEntry(
          toolCallId: 'view-private-img',
          order: 2,
          content: const [
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/secret.png',
                uri: '/tmp/secret.png',
                annotations: AcpAnnotations(audience: ['assistant']),
              ),
            ),
          ],
        );
        expect(privateLink.imageResults, AcpToolImageResults.restricted);

        // An embedded image accompanied by a resource link stays single.
        final paired = AcpToolCallEntry(
          toolCallId: 'paired-img',
          order: 3,
          content: const [
            AcpToolContentBlock(
              content: AcpImageContent(data: 'AA==', mimeType: 'image/png'),
            ),
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/shot.png',
                uri: '/tmp/shot.png',
              ),
            ),
          ],
        );
        expect(paired.imageResults, AcpToolImageResults.single);

        // Appending a resource link after an embedded image also stays single.
        final appendedLink =
            AcpToolCallEntry(
              toolCallId: 'append-link',
              order: 4,
              content: const [
                AcpToolContentBlock(
                  content: AcpImageContent(data: 'AA==', mimeType: 'image/png'),
                ),
              ],
            ).appendToolContent(
              const AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/shot.png',
                  uri: '/tmp/shot.png',
                ),
              ),
            );
        expect(appendedLink.imageResults, AcpToolImageResults.single);

        // Appending an embedded image after its resource link also stays single.
        final appendedImage =
            AcpToolCallEntry(
              toolCallId: 'append-image',
              order: 5,
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/shot.png',
                    uri: '/tmp/shot.png',
                  ),
                ),
              ],
            ).appendToolContent(
              const AcpToolContentBlock(
                content: AcpImageContent(data: 'AA==', mimeType: 'image/png'),
              ),
            );
        expect(appendedImage.imageResults, AcpToolImageResults.single);
        // A second embedded image or second link transitions the pair to multiple.
        expect(
          appendedImage
              .appendToolContent(
                const AcpToolContentBlock(
                  content: AcpImageContent(data: 'BB==', mimeType: 'image/png'),
                ),
              )
              .imageResults,
          AcpToolImageResults.multiple,
        );
        expect(
          appendedImage
              .appendToolContent(
                const AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/other.png',
                    uri: '/tmp/other.png',
                  ),
                ),
              )
              .imageResults,
          AcpToolImageResults.multiple,
        );

        // Appending a resource link after an embedded image was trimmed stays single.
        final largeImageData = base64Encode(List<int>.filled(4096, 65));
        final trimmedBuilder =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(
                maxEntryBytes: 512,
                maxRetainedImageBytes: 256,
                maxTotalBytes: 2048,
              ),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'trimmed-pair',
                isInitial: true,
                content: [
                  AcpToolContentBlock(
                    content: AcpImageContent(
                      data: largeImageData,
                      mimeType: 'image/png',
                    ),
                  ),
                ],
              ),
            );
        expect(
          (trimmedBuilder.snapshot().entries.single as AcpToolCallEntry)
              .content,
          isEmpty,
        );
        trimmedBuilder.apply(
          const AcpToolCallContentChunkUpdate(
            toolCallId: 'trimmed-pair',
            content: AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/shot.png',
                uri: '/tmp/shot.png',
              ),
            ),
          ),
        );
        expect(
          (trimmedBuilder.snapshot().entries.single as AcpToolCallEntry)
              .imageResults,
          AcpToolImageResults.single,
        );

        // An assistant-only resource link marked text/plain is still restricted.
        final privateTextLink = AcpToolCallEntry(
          toolCallId: 'private-text-link',
          order: 6,
          content: const [
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: '/tmp/secret.png',
                uri: '/tmp/secret.png',
                mimeType: 'text/plain',
                annotations: AcpAnnotations(audience: ['assistant']),
              ),
            ),
          ],
        );
        expect(privateTextLink.imageResults, AcpToolImageResults.restricted);

        // Non-local resource links do not count as same-host single images.
        final remoteHostLink = AcpToolCallEntry(
          toolCallId: 'remote-host-link',
          order: 7,
          content: const [
            AcpToolContentBlock(
              content: AcpResourceLinkContent(
                name: 'shot.png',
                uri: 'file://other-host/share/shot.png',
              ),
            ),
          ],
        );
        expect(remoteHostLink.imageResults, AcpToolImageResults.none);
      });

      test('shows the prompts that wait in a queue kept elsewhere, in that '
          "queue's order, until another client sends them", () {
        const a = 'monkeyssh-user-q-a';
        const b = 'monkeyssh-user-q-b';
        final builder = AcpTimelineBuilder();
        final mine = builder.appendLocalUserPrompt(const [
          AcpTextContent('mine'),
        ], queued: true);
        builder
          ..adoptQueuedUserPrompt(a, const [AcpTextContent('a')])
          ..adoptQueuedUserPrompt(b, const [AcpTextContent('b')]);
        List<String?> waiting() => [
          for (final entry in builder.snapshot().queuedPrompts) entry.messageId,
        ];
        expect(waiting(), [mine, a, b]);
        // They wait like this client's own, with the same controls.
        expect(
          builder.snapshot().queuedPrompts.every(
            (entry) => entry.queued && entry.isLocalPrompt,
          ),
          isTrue,
        );
        expect(builder.snapshot().entries, isEmpty);

        // An order that leaves one out, and names one that does not wait.
        builder.reorderQueuedUserPrompts([b, 'gone', mine]);
        expect(waiting(), [b, mine, a]);

        expect(
          builder.markPeerUserPromptSent(b, const [AcpTextContent('b')]),
          isTrue,
        );
        expect(
          builder.markPeerUserPromptSent(b, const [AcpTextContent('b')]),
          isFalse,
        );
        expect(waiting(), [mine, a]);
        final sent = builder.snapshot().entries.single as AcpMessageEntry;
        expect(sent.messageId, b);
        expect(sent.queued, isFalse);

        // The agent's echo of it, which names it, is that entry.
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message',
            'messageId': 'remote-b',
            'content': [
              {'type': 'text', 'text': 'b'},
            ],
          }),
        );
        expect(builder.snapshot().entries, hasLength(1));
      });

      test('promotes a queued prompt to the front and deduplicates v2 user_message steer echoes', () {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('first')]);
        final u2 = builder.appendLocalUserPrompt(const [
          AcpTextContent('second'),
        ], queued: true);
        final u3 = builder.appendLocalUserPrompt(const [
          AcpTextContent('third'),
        ], queued: true);

        expect(builder.promoteQueuedUserPrompt(u2), isNull);
        expect(builder.promoteQueuedUserPrompt('missing'), isNull);

        final promoted = builder.promoteQueuedUserPrompt(u3);
        expect(promoted, isNotNull);
        expect(promoted!.queuedPrompts.map((entry) => entry.messageId), [
          u3,
          u2,
        ]);

        // Concurrent v2 steer registers an echo expectation while Turn 1's
        // pending echo may still be open. When a live user_message echo
        // arrives before the acknowledgement, the queued prompt moves into the
        // timeline at the echo's position (above any subsequent reply), binds
        // its remote messageId so pre-ACK content: null and replacement
        // upserts update it in place without duplicating, and a later
        // markLocalUserPromptSent is a no-op.
        builder
          ..expectSteerEcho(u3, const [AcpTextContent('third')])
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-u3',
              'content': [
                {'type': 'text', 'text': 'third'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message',
              'messageId': 'srv-a3',
              'content': [
                {'type': 'text', 'text': 'reply to third'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-u3',
              'content': null,
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-u3',
              'content': [
                {'type': 'text', 'text': 'third (edited)'},
              ],
            }),
          )
          ..markLocalUserPromptSent(u3);
        final snapshot = builder.snapshot();
        expect(snapshot.queuedPrompts.map((entry) => entry.messageId), [u2]);
        final messages = snapshot.entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.content.isEmpty
                    ? ''
                    : (entry.content.single as AcpTextContent).text,
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.user, 'first'),
          (AcpMessageRole.user, 'third (edited)'),
          (AcpMessageRole.agent, 'reply to third'),
        ]);

        // Restoring a promoted prompt puts it back in queue order cleanly.
        final restored = builder.restoreQueuedUserPrompt(
          u3,
          queueOrder: [u3, u2],
        );
        expect(restored, isNotNull);
        expect(restored!.queuedPrompts.map((entry) => entry.messageId), [
          u3,
          u2,
        ]);
        expect(
          restored.entries
              .whereType<AcpMessageEntry>()
              .where((entry) => entry.role == AcpMessageRole.user)
              .map((entry) => (entry.content.single as AcpTextContent).text),
          ['first'],
        );
      });

      test('disambiguates identical prompts when partial chunk arrives after steering starts', () {
        final builder = AcpTimelineBuilder();
        final original = builder.appendLocalUserPrompt(const [
          AcpTextContent('hello world'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('hello world'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('hello world')])
          ..apply(_chunk('user_message_chunk', 'hello ', messageId: 'srv-1'));

        // Partial chunk is still ambiguous; steered prompt stays queued.
        expect(builder.snapshot().queuedPrompts.map((e) => e.messageId), [
          steered,
        ]);

        // A full echo for srv-2 must bind to the steered prompt and preserve
        // original's pending srv-1 chunk progress rather than overwriting
        // original on a pre-ACK edit for srv-2.
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'hello world'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'edited steer'},
              ],
            }),
          )
          ..apply(_chunk('user_message_chunk', 'world', messageId: 'srv-1'))
          ..markLocalUserPromptSent(steered);

        final snapshot = builder.snapshot();
        expect(snapshot.queuedPrompts, isEmpty);
        expect(
          snapshot.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'hello world'), (steered, 'edited steer')],
        );
      });

      test('uses prompt ACK correlation to disambiguate pending chunk and full echoes', () {
        final builder = AcpTimelineBuilder();
        final original = builder.appendLocalUserPrompt(const [
          AcpTextContent('hello world'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('hello world'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('hello world')])
          ..apply(_chunk('user_message_chunk', 'hello ', messageId: 'srv-1'))
          // Reversed identity: original's ACK proves srv-2 belongs to original,
          // so the in-flight srv-1 partial chunk commits to steered.
          ..correlatePromptRemoteMessageId(original, 'srv-2')
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'hello world'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'edited original'},
              ],
            }),
          )
          ..apply(_chunk('user_message_chunk', 'world', messageId: 'srv-1'))
          ..markLocalUserPromptSent(steered);

        final snapshot = builder.snapshot();
        expect(snapshot.queuedPrompts, isEmpty);
        expect(
          snapshot.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'edited original'), (steered, 'hello world')],
        );
      });

      test('promotes queued prompt on chunked steer echo above reply without duplicating on upsert or ACK', () {
        final builder = AcpTimelineBuilder();
        final first = builder.appendLocalUserPrompt(const [
          AcpTextContent('first'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('follow up'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('follow up')])
          ..apply(_chunk('user_message_chunk', 'follow ', messageId: 'srv-2'))
          ..apply(_chunk('user_message_chunk', 'up', messageId: 'srv-2'));

        // Chunked echo must already promote the queued prompt before the reply
        // or ACK arrives.
        expect(builder.snapshot().queuedPrompts, isEmpty);

        builder
          ..apply(
            _chunk(
              'agent_message_chunk',
              'reply before ack',
              messageId: 'srv-a2',
            ),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'follow up (edited)'},
              ],
            }),
          )
          ..markLocalUserPromptSent(steered);

        final snapshot = builder.snapshot();
        expect(snapshot.queuedPrompts, isEmpty);
        expect(
          snapshot.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.role,
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [
            (AcpMessageRole.user, first, 'first'),
            (AcpMessageRole.user, steered, 'follow up (edited)'),
            (AcpMessageRole.agent, 'srv-a2', 'reply before ack'),
          ],
        );
      });

      test('reconciles reversed pre-ACK full echoes and edits when original ACKs first', () {
        final builder = AcpTimelineBuilder();
        final original = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('same prompt')])
          // Steer's full echo (srv-2) arrives first and speculatively binds to
          // original, then a pre-ACK edit on srv-2 overwrites original, then
          // original's full echo (srv-1) arrives and speculatively binds to
          // steered.
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'same prompt'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'steered (edited pre-ack)'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': 'same prompt'},
              ],
            }),
          );

        final repaired = builder.correlatePromptRemoteMessageId(
          original,
          'srv-1',
        );
        expect(repaired, isNotNull);
        expect(builder.localUserMessageIdForEchoedRemoteId('srv-1'), original);
        expect(builder.localUserMessageIdForEchoedRemoteId('srv-2'), steered);
        expect(
          repaired!.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'same prompt'), (steered, 'steered (edited pre-ack)')],
        );

        // Steer ACK confirms the already-repaired binding without changing
        // visible entries; subsequent edits target the right prompts.
        expect(
          builder.correlatePromptRemoteMessageId(steered, 'srv-2'),
          isNull,
        );
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': 'original (edited post-ack)'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'steered (edited post-ack)'},
              ],
            }),
          );

        expect(
          builder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [
            (original, 'original (edited post-ack)'),
            (steered, 'steered (edited post-ack)'),
          ],
        );
      });

      test('reconciles reversed pre-ACK full echoes and edits when steer ACKs first', () {
        final builder = AcpTimelineBuilder();
        final original = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('same prompt')])
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'same prompt'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'steered (edited pre-ack)'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': 'same prompt'},
              ],
            }),
          );

        final repaired = builder.correlatePromptRemoteMessageId(
          steered,
          'srv-2',
        );
        expect(repaired, isNotNull);
        expect(builder.localUserMessageIdForEchoedRemoteId('srv-1'), original);
        expect(builder.localUserMessageIdForEchoedRemoteId('srv-2'), steered);
        expect(
          repaired!.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'same prompt'), (steered, 'steered (edited pre-ack)')],
        );
      });

      test('reconciles single reversed pre-ACK full echo and edit before original echoes', () {
        final builder = AcpTimelineBuilder();
        final original = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ]);
        final steered = builder.appendLocalUserPrompt(const [
          AcpTextContent('same prompt'),
        ], queued: true);
        builder
          ..expectSteerEcho(steered, const [AcpTextContent('same prompt')])
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'same prompt'},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-2',
              'content': [
                {'type': 'text', 'text': 'steered (edited pre-ack)'},
              ],
            }),
          );

        // Original ACKs as srv-1 before srv-1 has echoed: original is restored,
        // steered adopts srv-2 and its edit, and srv-1's later echo is
        // suppressed cleanly instead of duplicating original.
        final repaired = builder.correlatePromptRemoteMessageId(
          original,
          'srv-1',
        );
        expect(repaired, isNotNull);
        expect(repaired!.queuedPrompts, isEmpty);
        expect(
          repaired.entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'same prompt'), (steered, 'steered (edited pre-ack)')],
        );

        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message',
            'messageId': 'srv-1',
            'content': [
              {'type': 'text', 'text': 'same prompt'},
            ],
          }),
        );
        expect(
          builder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .map(
                (entry) => (
                  entry.messageId,
                  entry.content
                      .whereType<AcpTextContent>()
                      .map((b) => b.text)
                      .join(),
                ),
              )
              .toList(),
          [(original, 'same prompt'), (steered, 'steered (edited pre-ack)')],
        );
      });

      test('releases echo reconciliation payloads once authoritative while preserving deduplication and edits', () {
        final builder = AcpTimelineBuilder();
        final largePrompt = 'x' * 4096;
        final localId = builder.appendLocalUserPrompt([
          AcpTextContent(largePrompt),
        ]);
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': largePrompt},
              ],
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-1',
              'content': [
                {'type': 'text', 'text': '$largePrompt (edited pre-ack)'},
              ],
            }),
          );
        expect(builder.debugRetainedEchoCacheBytes, greaterThan(4096));

        builder.correlatePromptRemoteMessageId(localId, 'srv-1');
        expect(builder.debugRetainedEchoCacheBytes, 0);
        expect(builder.localUserMessageIdForEchoedRemoteId('srv-1'), localId);

        // Post-ACK edits still target the correlated local entry without
        // retaining reconciliation payloads.
        builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message',
            'messageId': 'srv-1',
            'content': [
              {'type': 'text', 'text': 'post-ack edit'},
            ],
          }),
        );
        expect(builder.debugRetainedEchoCacheBytes, 0);
        final messages = builder
            .snapshot()
            .entries
            .whereType<AcpMessageEntry>()
            .toList();
        expect(messages, hasLength(1));
        expect(messages.single.messageId, localId);
        expect(
          messages.single.content
              .whereType<AcpTextContent>()
              .map((b) => b.text)
              .join(),
          'post-ack edit',
        );
      });

      test('bounds speculative and displaced echo reconciliation cache bytes to maxTotalBytes', () {
        const limits = AcpTimelineLimits(
          maxEntryBytes: 256,
          maxTotalBytes: 2048,
        );
        final builder = AcpTimelineBuilder(limits: limits);
        final ids = <String>[];
        for (var i = 0; i < 8; i++) {
          final text = 'prompt-$i-${'a' * 600}';
          final localId = builder.appendLocalUserPrompt([AcpTextContent(text)]);
          ids.add(localId);
          builder
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'user_message',
                'messageId': 'srv-$i',
                'content': [
                  {'type': 'text', 'text': text},
                ],
              }),
            )
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'user_message',
                'messageId': 'srv-$i',
                'content': [
                  {'type': 'text', 'text': 'edited-$i-${'b' * 600}'},
                ],
              }),
            );
          expect(
            builder.debugRetainedEchoCacheBytes,
            lessThanOrEqualTo(limits.maxTotalBytes),
          );
        }
        // ID deduplication mappings survive even after older reconciliation
        // payloads are shed to stay within the budget.
        for (var i = 0; i < ids.length; i++) {
          expect(builder.localUserMessageIdForEchoedRemoteId('srv-$i'), ids[i]);
        }

        // Displacing a large speculative echo into `_displacedEchoes` also
        // stays bounded by `maxTotalBytes`.
        final displacedBuilder = AcpTimelineBuilder(limits: limits);
        final first = displacedBuilder.appendLocalUserPrompt([
          AcpTextContent('d' * 600),
        ]);
        displacedBuilder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-wrong',
              'content': [
                {'type': 'text', 'text': 'd' * 600},
              ],
            }),
          )
          ..correlatePromptRemoteMessageId(first, 'srv-real')
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message',
              'messageId': 'srv-wrong',
              'content': [
                {'type': 'text', 'text': 'e' * 3000},
              ],
            }),
          );
        expect(
          displacedBuilder.debugRetainedEchoCacheBytes,
          lessThanOrEqualTo(limits.maxTotalBytes),
        );
      });

      test('preserves recent replies fitting the byte budget when evicting an identical prompt with a partial ambiguous echo', () {
        final promptText = 'repeat-${'p' * 260}';
        final reply1Text = 'reply-1-${'r' * 160}';
        final reply2Text = 'reply-2-${'s' * 160}';
        final reply3Text = 'reply-3-${'t' * 110}';

        final promptBytes = approximateTimelineEntryBytes(
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            messageId: 'local-user-1',
            content: [AcpTextContent(promptText)],
          ),
        );
        final reply1Bytes = approximateTimelineEntryBytes(
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 1,
            messageId: 'reply-1',
            content: [AcpTextContent(reply1Text)],
          ),
        );
        final reply2Bytes = approximateTimelineEntryBytes(
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 2,
            messageId: 'reply-2',
            content: [AcpTextContent(reply2Text)],
          ),
        );
        final reply3Bytes = approximateTimelineEntryBytes(
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 3,
            messageId: 'reply-3',
            content: [AcpTextContent(reply3Text)],
          ),
        );

        // Budget fits both identical prompts in `_promptEchoes`, fits
        // (original + reply1 + reply2), and fits (reply2 + reply3 + steer),
        // but NOT (original + reply1 + reply2 + reply3) and NOT
        // (original + reply3 + steer) if original's bytes were not subtracted
        // before recursive limit enforcement.
        final maxTotalBytes = promptBytes + reply1Bytes + reply2Bytes + 16;
        expect(promptBytes * 2, lessThanOrEqualTo(maxTotalBytes));
        expect(
          promptBytes + reply1Bytes + reply2Bytes + reply3Bytes,
          greaterThan(maxTotalBytes),
        );
        expect(
          reply2Bytes + reply3Bytes + promptBytes,
          lessThanOrEqualTo(maxTotalBytes),
        );
        expect(reply3Bytes + promptBytes * 2, greaterThan(maxTotalBytes));

        final builder = AcpTimelineBuilder(
          limits: AcpTimelineLimits(
            maxEntryBytes: 1024,
            maxTotalBytes: maxTotalBytes,
          ),
        );
        final originalId = builder.appendLocalUserPrompt([
          AcpTextContent(promptText),
        ]);
        final steeredId = builder.appendLocalUserPrompt([
          AcpTextContent(promptText),
        ], queued: true);
        builder
          ..expectSteerEcho(steeredId, [AcpTextContent(promptText)])
          // Partial chunk matches both original and steered prompts, leaving
          // both in `_ambiguousEchoes`.
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'srv-partial',
              'content': {'type': 'text', 'text': 'repeat-'},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'reply-1',
              'content': {'type': 'text', 'text': reply1Text},
            }),
          )
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'reply-2',
              'content': {'type': 'text', 'text': reply2Text},
            }),
          );
        expect(builder.snapshot().queuedPrompts.map((e) => e.messageId), [
          steeredId,
        ]);

        // Appending reply-3 exceeds the byte budget, evicting originalId and
        // committing steeredId from `_ambiguousEchoes`. With originalId's
        // bytes subtracted before echo cleanup, only reply-1 is evicted and
        // both reply-2 and reply-3 survive alongside steeredId.
        builder
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'reply-3',
              'content': {'type': 'text', 'text': reply3Text},
            }),
          )
          // Finishing the partial echo suppresses cleanly without duplicating.
          ..apply(
            AcpSessionUpdate.fromJson({
              'sessionUpdate': 'user_message_chunk',
              'messageId': 'srv-partial',
              'content': {'type': 'text', 'text': 'p' * 260},
            }),
          );

        final snapshot = builder.snapshot();
        expect(snapshot.overflowed, isTrue);
        expect(snapshot.queuedPrompts, isEmpty);
        final messages = snapshot.entries
            .whereType<AcpMessageEntry>()
            .map(
              (entry) => (
                entry.role,
                entry.messageId,
                entry.content
                    .whereType<AcpTextContent>()
                    .map((b) => b.text)
                    .join(),
              ),
            )
            .toList();
        expect(messages, [
          (AcpMessageRole.agent, 'reply-2', reply2Text),
          (AcpMessageRole.agent, 'reply-3', reply3Text),
          (AcpMessageRole.user, steeredId, promptText),
        ]);
        expect(originalId, isNot(steeredId));
        final retainedBytes = snapshot.entries.fold<int>(
          0,
          (sum, entry) => sum + approximateTimelineEntryBytes(entry),
        );
        expect(retainedBytes, lessThanOrEqualTo(maxTotalBytes));
      });
    });

    group('an entry that goes on in another timeline', () {
      Map<String, Object?> message(String text, {bool whole = false}) => {
        'sessionUpdate': whole ? 'agent_message' : 'agent_message_chunk',
        'messageId': 'message',
        'content': whole
            ? [
                {'type': 'text', 'text': text},
              ]
            : {'type': 'text', 'text': text},
      };
      Map<String, Object?> tool(Map<String, Object?> fields) => {
        'sessionUpdate': 'tool_call_update',
        'toolCallId': 'tool',
        ...fields,
      };
      Map<String, Object?> textContent(String text) => {
        'type': 'content',
        'content': {'type': 'text', 'text': text},
      };
      Map<String, Object?> chunk(String text) => {
        'sessionUpdate': 'tool_call_content_chunk',
        'toolCallId': 'tool',
        'content': textContent(text),
      };
      Map<String, Object?> output(String data) => tool({
        '_meta': {
          'terminal_output': {'terminal_id': 'terminal', 'data': data},
        },
      });

      String textOf(AcpMessageEntry entry) => entry.content
          .map((block) => block is AcpTextContent ? block.text : '<other>')
          .join();
      Object describe(AcpTimelineEntry entry) => switch (entry) {
        AcpMessageEntry() => textOf(entry),
        AcpToolCallEntry() => {
          'title': entry.title,
          'kind': entry.toolKind,
          'status': entry.status,
          'content': [
            for (final item in entry.content)
              if (item is AcpToolContentBlock)
                (item.content as AcpTextContent).text,
          ],
          'locations': [for (final location in entry.locations) location.path],
          'input': entry.rawInput,
          'output': entry.rawOutput,
          'terminal': entry.streamedTerminalOutput,
          'exit': entry.streamedTerminalExitCode,
          'canCancel': entry.canCancel,
        },
        AcpActivityRecord() => (
          entry.fields['title'],
          entry.fields['status'],
          textOf(entry.body),
        ),
        _ => entry,
      };
      AcpTimelineEntry entryOf(Iterable<Map<String, Object?>> updates) {
        final builder = AcpTimelineBuilder();
        for (final update in updates) {
          builder.apply(AcpSessionUpdate.fromJson(update));
        }
        return builder.snapshot().entries.single;
      }

      for (final (what, updates) in [
        (
          'a message in chunks',
          [
            message('I look at '),
            message('the first file, '),
            message('then at the second one, '),
            message('and the the the third'),
            message(' the.'),
          ],
        ),
        (
          'a message that the agent replaces',
          [
            message('A draft of '),
            message('the answer'),
            message('The answer', whole: true),
            message(' and more'),
          ],
        ),
        (
          'a tool call',
          [
            tool({
              'sessionUpdate': 'tool_call',
              'title': 'Build',
              'kind': 'execute',
              'status': 'pending',
              'capabilities': {'cancel': <String, Object?>{}},
              'rawInput': {'command': 'make'},
              'locations': [
                {'path': '/repo/Makefile'},
              ],
              'content': [textContent('Asked')],
            }),
            tool({'status': 'in_progress'}),
            tool({
              'content': [textContent('Building')],
            }),
            tool({'status': 'completed', 'rawOutput': 'Built'}),
            tool({'title': 'Build it', 'content': <Object?>[]}),
          ],
        ),
        (
          'a tool call that can no longer be stopped',
          [
            tool({
              'sessionUpdate': 'tool_call',
              'title': 'Wait',
              'capabilities': {'cancel': <String, Object?>{}},
            }),
            tool({'status': 'in_progress'}),
            tool({'capabilities': null}),
            chunk('Done'),
            tool({'status': 'completed'}),
          ],
        ),
        (
          'a tool call with its results in chunks',
          [
            tool({'sessionUpdate': 'tool_call', 'title': 'Search'}),
            chunk('one'),
            chunk('two'),
            chunk('three'),
            tool({'status': 'completed'}),
          ],
        ),
        (
          'a tool call with its output in chunks',
          [
            tool({'sessionUpdate': 'tool_call', 'title': 'Test'}),
            output('00:01 passed\n'),
            output('00:02 passed\n'),
            output('00:02 failed\n'),
            tool({
              'status': 'failed',
              '_meta': {
                'terminal_exit': {'terminal_id': 'terminal', 'exit_code': 1},
              },
            }),
          ],
        ),
        (
          'a summary in chunks',
          [
            {
              'sessionUpdate': 'compaction_update',
              'compactionId': 'compaction',
              'title': 'Compacting',
              'status': 'in_progress',
            },
            for (final text in ['The user asked ', 'for a build', ' twice.'])
              {
                'sessionUpdate': 'compaction_summary_chunk',
                'compactionId': 'compaction',
                'content': {'type': 'text', 'text': text},
              },
            {
              'sessionUpdate': 'compaction_update',
              'compactionId': 'compaction',
              'status': 'completed',
            },
          ],
        ),
      ]) {
        test('is all there: $what', () {
          final whole = entryOf(updates);
          for (var through = 1; through <= updates.length; through++) {
            final here = entryOf(updates.take(through));
            for (var since = 0; since <= through; since++) {
              if (since == updates.length) continue;
              final later = entryOf(updates.skip(since));
              final joined = switch ((here, later)) {
                (final AcpMessageEntry a, final AcpMessageEntry b) =>
                  a.continuedBy(b),
                (final AcpToolCallEntry a, final AcpToolCallEntry b) =>
                  a.continuedBy(b),
                (final AcpActivityRecord a, final AcpActivityRecord b) =>
                  a.continuedBy(b),
                _ => fail('Not the same entry'),
              };
              expect(
                describe(joined),
                describe(whole),
                reason: 'the first $through and those from $since on',
              );
              expect(joined.order, later.order);
            }
          }
        });
      }

      for (final (what, updates) in [
        (
          'output in chunks',
          [
            {'command': 'make', 'cwd': '/repo'},
            {'data': 'one\n'},
            {'data': 'two\n'},
            {'data': 'three\n'},
            {
              'exitStatus': {'exitCode': 0},
            },
          ],
        ),
        (
          'output that the agent replaces',
          [
            {'command': 'top'},
            {'data': 'first screen'},
            {'output': 'second'},
            {'data': ' screen'},
          ],
        ),
      ]) {
        test('has all of a terminal: $what', () {
          AcpDisplayTerminal terminalOf(Iterable<Map<String, Object?>> parts) {
            final builder = AcpTimelineBuilder();
            for (final part in parts) {
              final data = part['data'] as String?;
              final output = part['output'] as String?;
              builder.apply(
                AcpSessionUpdate.fromJson({
                  'sessionUpdate': data == null
                      ? 'terminal_update'
                      : 'terminal_output_chunk',
                  'terminalId': 'terminal',
                  ...part,
                  if (data != null) 'data': base64.encode(utf8.encode(data)),
                  if (output != null)
                    'output': {'data': base64.encode(utf8.encode(output))},
                }),
              );
            }
            return builder.snapshot().terminals.values.single;
          }

          final whole = terminalOf(updates);
          for (var through = 1; through <= updates.length; through++) {
            for (var since = 0; since <= through; since++) {
              if (since == updates.length) continue;
              expect(
                terminalOf(updates.take(through))
                    .continuedBy(terminalOf(updates.skip(since))),
                whole,
                reason: 'the first $through and those from $since on',
              );
            }
          }
        });
      }

      group('has every character of a terminal', () {
        // Characters of one to four bytes, none of them twice in a row. One is
        // what a broken character reads as.
        const text =
            'ab\u20AC \u{1F600}\u00E9 c\u2500\uFFFDd, some more \u{1F680}, '
            'then on.';
        final bytes = utf8.encode(text);

        AcpDisplayTerminal terminalOf(
          Iterable<List<int>> chunks, {
          bool exits = false,
        }) {
          final builder = AcpTimelineBuilder();
          for (final chunk in chunks) {
            builder.apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'terminal_output_chunk',
                'terminalId': 'terminal',
                'data': base64.encode(chunk),
              }),
            );
          }
          if (exits) {
            builder.apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'terminal_update',
                'terminalId': 'terminal',
                'exitStatus': {'exitCode': 0},
              }),
            );
          }
          return builder.snapshot().terminals.values.single;
        }

        test('when it was cut inside one', () {
          for (var cut = 1; cut < bytes.length; cut++) {
            final here = terminalOf([bytes.sublist(0, cut)]);
            for (final chunks in [
              [bytes.sublist(cut)],
              [
                for (final byte in bytes.skip(cut)) [byte],
              ],
            ]) {
              final joined = here.continuedBy(terminalOf(chunks));
              expect(joined.output, text, reason: 'cut at $cut');
              expect(joined.pendingBytes, isEmpty);
              expect(joined.strayBytes, isEmpty);
            }
          }
        });

        test('when each part has only a few bytes', () {
          // Each character once: one of them says little of a repeat. The bytes
          // of one repeat themselves.
          const text =
              'a\u20ACb\u{1F600}\uFFFD\u00E9\u2500c\u{1F680}d\u{1F7E0}';
          final bytes = utf8.encode(text);
          for (final size in [1, 2, 3]) {
            final parts = [
              for (var start = 0; start < bytes.length; start += size)
                terminalOf([bytes.skip(start).take(size).toList()]),
            ];
            for (final joined in [
              parts.reduce((here, later) => here.continuedBy(later)),
              parts.reversed.reduce((later, here) => here.continuedBy(later)),
            ]) {
              expect(joined.output, text, reason: 'parts of $size');
              expect(joined.pendingBytes, isEmpty);
              expect(joined.strayBytes, isEmpty);
            }
          }
        });

        test('when parts of one character overlap', () {
          final emoji = utf8.encode('\u{1F600} x');
          for (var from = 1; from < 4; from++) {
            for (var laterFrom = from; laterFrom < 4; laterFrom++) {
              final joined = terminalOf([emoji.sublist(from, 4)])
                  .continuedBy(terminalOf([emoji.sublist(laterFrom)]));
              // They follow each other if that can be one character.
              if (4 - from + 4 - laterFrom <= 3) continue;
              expect(joined, terminalOf([emoji.sublist(from)]));
              expect(
                terminalOf([emoji.sublist(0, from)]).continuedBy(joined).output,
                '\u{1F600} x',
                reason: 'from $from and $laterFrom',
              );
            }
          }
        });

        test('when both parts have the middle of one', () {
          final emoji = utf8.encode('\u{1F600} x');
          for (final (to, laterFrom) in [(2, 1), (3, 1), (3, 2)]) {
            expect(
              terminalOf([emoji.sublist(0, to)])
                  .continuedBy(terminalOf([emoji.sublist(laterFrom)]))
                  .output,
              '\u{1F600} x',
              reason: 'to $to and from $laterFrom',
            );
          }
          // Here with what comes after it, or what comes before the next one.
          expect(
            terminalOf([emoji.sublist(2, 5)])
                .continuedBy(terminalOf([emoji.sublist(3)])),
            terminalOf([emoji.sublist(2)]),
          );
          final both = [...emoji.skip(3), 0xE2, 0x94, 0x80];
          expect(
            terminalOf([both.take(4).toList()]).continuedBy(terminalOf([both])),
            terminalOf([both]),
          );
          final start = terminalOf([
            [0x80, 0xE2],
          ]);
          expect(start.continuedBy(start), start);
        });

        test('when the first part is only a part of one', () {
          final emoji = utf8.encode('\u{1F600}');
          // The later part has the same bytes again.
          final since = [...utf8.encode(' then \u{1F600}')];
          for (final (from, to, laterFrom) in [(0, 2, 1), (1, 3, 1)]) {
            expect(
              terminalOf([emoji.sublist(from, to)])
                  .continuedBy(terminalOf([emoji.sublist(laterFrom), since])),
              terminalOf([emoji.sublist(from), since]),
              reason: '$from to $to and from $laterFrom',
            );
          }
        });

        test('when the later part is only the start of one', () {
          final emoji = utf8.encode('\u{1F600}');
          // It starts with the same bytes.
          final here = utf8.encode('\u{1F680} on ');
          final later = terminalOf([emoji.sublist(0, 2)]);
          for (final since in [0, 1, 2, 3]) {
            final joined = terminalOf([
              [...here, ...emoji.take(since)],
            ]).continuedBy(later);
            final had = math.max(since, 2);
            expect(joined.pendingBytes, emoji.sublist(0, had));
            expect(
              joined.continuedBy(terminalOf([emoji.sublist(had)])).output,
              '\u{1F680} on \u{1F600}',
              reason: 'after $since bytes of it',
            );
          }
        });

        test('when the later part starts inside one that reads as broken', () {
          final part = utf8.encode('\uFFFD on');
          final joined = terminalOf([
            part,
          ]).continuedBy(terminalOf([part.sublist(1), utf8.encode(' and on')]));
          expect(joined, terminalOf([part, utf8.encode(' and on')]));
        });

        test('that goes on after what a later part has', () {
          final emoji = utf8.encode('\u{1F600}');
          final here = terminalOf([utf8.encode(text), emoji.sublist(0, 2)]);
          for (final part in [bytes.sublist(0, 8), bytes.sublist(12, 40)]) {
            final joined = here.continuedBy(terminalOf([part]));
            expect(joined, here);
            expect(
              joined.continuedBy(terminalOf([emoji.sublist(2)])).output,
              '$text\u{1F600}',
            );
          }
        });

        test('and shows one that was unfinished when the command ended', () {
          final here = terminalOf([
            [0x61, 0xF0],
          ]);
          for (final chunks in [
            <List<int>>[],
            [
              [0x98, 0x80],
            ],
          ]) {
            final joined = here.continuedBy(terminalOf(chunks, exits: true));
            expect(joined.output, 'a\uFFFD');
            expect(joined.pendingBytes, isEmpty);
            expect(joined.exitStatus?.exitCode, 0);
          }
          // Something can still come after that.
          final builder = AcpTimelineBuilder()
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'terminal_update',
                'terminalId': 'terminal',
                'exitStatus': {'exitCode': 0},
              }),
            )
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'terminal_output_chunk',
                'terminalId': 'terminal',
                'data': base64.encode([0x62, 0xF0]),
              }),
            );
          expect(
            here
                .continuedBy(builder.snapshot().terminals.values.single)
                .pendingBytes,
            [0xF0],
          );
        });

        test('also of a line of few characters', () {
          // Many bytes, which few characters have by chance.
          final line = utf8.encode('\u2500' * 12);
          final here = terminalOf([utf8.encode('a'), line, utf8.encode('b')]);
          expect(
            here.continuedBy(terminalOf([line])).output,
            'a${'\u2500' * 12}b${'\u2500' * 12}',
          );
          expect(
            terminalOf([line.sublist(0, 20)])
                .continuedBy(terminalOf([line.sublist(20)]))
                .output,
            '\u2500' * 12,
          );
        });

        test('once, when both parts have some of it', () {
          for (var from = 0; from < 12; from++) {
            for (var laterFrom = 0; laterFrom < 12; laterFrom++) {
              final later = terminalOf([bytes.sublist(laterFrom)]);
              final all = from < laterFrom
                  ? terminalOf([bytes.sublist(from)])
                  : later;
              // Also up to the inside of the last long character.
              for (var to = bytes.length - 14; to <= bytes.length; to++) {
                expect(
                  terminalOf([bytes.sublist(from, to)]).continuedBy(later),
                  all,
                  reason: '$from to $to and from $laterFrom',
                );
              }
            }
          }
        });

        test('also when a part between says nothing of the output', () {
          final builder = AcpTimelineBuilder()
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'terminal_update',
                'terminalId': 'terminal',
                'cwd': '/repo',
              }),
            );
          final between = builder.snapshot().terminals.values.single;
          for (var cut = 1; cut < bytes.length; cut++) {
            final here = terminalOf([bytes.sublist(0, cut)]);
            final later = terminalOf([bytes.sublist(cut)]);
            final joined = here.continuedBy(between).continuedBy(later);
            expect((joined.output, joined.cwd), (text, '/repo'));
            expect(
              here.continuedBy(between.continuedBy(later)).output,
              text,
              reason: 'cut at $cut',
            );
          }
        });

        test('that is left of a long output', () {
          final here = terminalOf([
            [0x98, 0x80, ...utf8.encode('x' * 40000)],
          ]);
          final joined = here.continuedBy(
            terminalOf([utf8.encode('y' * 40000)]),
          );
          expect(joined.outputTruncated, isTrue);
          expect(joined.strayBytes, isEmpty);
          // With nothing new it stays as it was.
          expect(
            joined.continuedBy(terminalOf([utf8.encode('y' * 100)])),
            joined,
          );
          // Also when only the later part was too long, and the other has
          // nothing to show.
          expect(
            terminalOf([
              [0xF0],
            ]).continuedBy(terminalOf([utf8.encode('x' * 70000)])),
            isA<AcpDisplayTerminal>().having(
              (terminal) => terminal.outputTruncated,
              'outputTruncated',
              isTrue,
            ),
          );
        });

        test('and nothing before output that lost its start', () {
          // One less than fits, as the cut was inside a character.
          final later = terminalOf([
            utf8.encode('\u{1F600}\u{1F600}${'x' * 65535}'),
          ]);
          expect(later.output, 'x' * 65535);
          expect(
            terminalOf([
              [0xF0],
            ]).continuedBy(later),
            later,
          );
          expect(terminalOf([utf8.encode('a')]).continuedBy(later), later);
          expect(terminalOf([utf8.encode('ax')]).continuedBy(later), later);
        });

        test('and shows what is left of one whose start is not here', () {
          final emoji = utf8.encode('\u{1F600}');
          final later = terminalOf([
            [...emoji.skip(2), ...utf8.encode(' on')],
          ]);
          expect(later.output, '\uFFFD\uFFFD on');
          expect(later.strayBytes, emoji.sublist(2));
          // It reads as in one part, also when another character ended there.
          for (final before in [
            utf8.encode('a'),
            [0x61, 0xC3],
            [0x61, 0xF0],
          ]) {
            expect(
              terminalOf([before]).continuedBy(later).output,
              terminalOf([
                [...before, ...emoji.skip(2), ...utf8.encode(' on')],
              ]).output,
            );
          }
        });
      });

      test('cannot be stopped again after too much output for one entry', () {
        AcpToolCallEntry toolOf(Map<String, Object?> fields) {
          final builder = AcpTimelineBuilder(
            limits: const AcpTimelineLimits(maxEntryBytes: 512),
          )..apply(AcpSessionUpdate.fromJson(tool(fields)));
          return builder.snapshot().entries.single as AcpToolCallEntry;
        }

        final here = toolOf({
          'title': 'Build',
          'capabilities': {'cancel': <String, Object?>{}},
        });
        final later = toolOf({'rawOutput': 'x' * 2000, 'capabilities': null});
        expect(later.rawOutput.toString().length, lessThan(2000));
        expect(here.canCancel, isTrue);
        expect(here.continuedBy(later).canCancel, isFalse);
      });

      test('joins a text that repeats itself where most of it meets', () {
        final updates = [
          message('ab'),
          message('a' * 20),
          message('${'a' * 30}c'),
        ];
        final joined = (entryOf(updates.take(2)) as AcpMessageEntry)
            .continuedBy(entryOf(updates.skip(1)) as AcpMessageEntry);
        expect(textOf(joined), 'ab${'a' * 50}c');
      });

      test('keeps attachments once', () {
        final here = AcpMessageEntry(
          role: AcpMessageRole.agent,
          order: 1,
          content: const [
            AcpTextContent('Before '),
            AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
            AcpTextContent('after'),
          ],
        );
        final joined = here.continuedBy(
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 9,
            content: const [
              AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
              AcpTextContent('after'),
              AcpTextContent(' all'),
              AcpImageContent(data: 'aG8=', mimeType: 'image/png'),
            ],
          ),
        );
        expect(textOf(joined), 'Before <other>after all<other>');
        expect(joined.order, 9);
      });
    });
  });
}

AcpTimelineEntry _expectBounded(AcpTimelineBuilder builder) {
  final timeline = builder.snapshot();
  expect(timeline.overflowed, isTrue);
  final entry = timeline.entries.single;
  expect(approximateTimelineEntryBytes(entry), lessThanOrEqualTo(512));
  return entry;
}
