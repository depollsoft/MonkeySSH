// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_task_board.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';

AcpSessionKey _key({String providerId = 'copilot'}) => AcpSessionKey.of(
  hostId: 1,
  providerId: providerId,
  bridgeId: 'bridge',
  acpSessionId: 'session',
);

AcpSessionState _state({
  required AcpTimeline timeline,
  String providerId = 'copilot',
  String providerLabel = 'Copilot',
  String cwd = '/home',
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  List<AcpPlanEntry> plan = const <AcpPlanEntry>[],
  List<AcpSessionConfigOption> configOptions = const <AcpSessionConfigOption>[],
  AcpModelState? modelState,
  AcpActiveModel? activeModel,
  AcpUsageUpdate? usage,
  AcpTokenUsage? lastTurnUsage,
  AcpSessionError? error,
  AcpSessionError? warning,
  AcpConnectionStatus status = AcpConnectionStatus.ready,
  AcpStopReason? lastStopReason,
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: _key(providerId: providerId),
    providerLabel: providerLabel,
    cwd: cwd,
    status: status,
    createdAt: now,
    lastActivityAt: now,
    promptStatus: promptStatus,
    plan: plan,
    configOptions: configOptions,
    modelState: modelState,
    activeModel: activeModel,
    usage: usage,
    lastTurnUsage: lastTurnUsage,
    error: error,
    warning: warning,
    lastStopReason: lastStopReason,
    timeline: timeline,
  );
}

p.AcpImageContent _mapUserImage(AcpImageContent block) {
  final entries = mapAcpSessionTimeline(
    _state(
      timeline: AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: [block],
          ),
        ],
      ),
    ),
  );
  return ((entries.single as p.AcpUserPromptEntry).parts.single
          as p.AcpImagePart)
      .image;
}

void registerAcpTimelineMapperTests() {
  group('acp_timeline_mapper', () {
    test('a response separates streamed chunks without opening a new turn', () {
      final builder = AcpTimelineBuilder();
      void reply(String text) => builder.apply(
        AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          messageId: 'same-reply',
          content: AcpTextContent(text),
        ),
      );
      reply('Before');
      builder.appendQuestionResponse([
        (question: 'Which store?', answer: 'Postgres', note: 'One cluster'),
      ]);
      reply('After');
      final rows = mapAcpSessionTimeline(_state(timeline: builder.snapshot()));
      expect(rows, hasLength(3));
      expect((rows.first as p.AcpAssistantMessageEntry).markdown, 'Before');
      expect(
        (rows[1] as p.AcpQuestionResponseEntry).displayText,
        'Which store?\nPostgres\nOne cluster',
      );
      expect((rows.last as p.AcpAssistantMessageEntry).markdown, 'After');
      expect(buildAcpConversationPreview(rows), isNot(contains('Postgres')));
    });

    test('a legacy subagent continuation stays with its answer when it omits its parent', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'launch',
            title: 'Worker',
            meta: {'subagent': true},
          ),
        )
        ..apply(
          const AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            messageId: 'nested',
            content: AcpTextContent('Before'),
            meta: {'parentToolCallId': 'launch'},
          ),
        )
        ..appendQuestionResponse([
          (question: 'Which store?', answer: 'Postgres', note: null),
        ], parentToolCallId: 'launch')
        ..apply(
          const AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            messageId: 'nested',
            content: AcpTextContent('After'),
          ),
        );
      final rows = mapAcpSessionTimeline(_state(timeline: builder.snapshot()));
      final worker = rows.single as p.AcpSubagentTranscriptEntry;
      expect(worker.entries, [
        isA<p.AcpAssistantMessageEntry>(),
        isA<p.AcpQuestionResponseEntry>(),
        isA<p.AcpAssistantMessageEntry>(),
      ]);
    });

    test('a subagent answer stays inside its own transcript', () {
      final builder = AcpTimelineBuilder()
        ..appendQuestionResponse([
          (question: 'Which store?', answer: 'Postgres', note: null),
        ], childSessionId: 'worker');
      final rows = mapAcpSessionTimeline(_state(timeline: builder.snapshot()));
      final worker = rows.single as p.AcpSubagentTranscriptEntry;
      expect(worker.entries.single, isA<p.AcpQuestionResponseEntry>());
    });

    test('pending prompts follow live output until dispatch or steer', () {
      final builder = AcpTimelineBuilder();
      void reply(String text) => builder.apply(
        AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          messageId: 'same-reply',
          content: AcpTextContent(text),
        ),
      );
      const next = [AcpTextContent('Next turn')];
      reply('Start');
      final waiting = builder.appendLocalUserPrompt(next, queued: true);
      final steer = builder.appendLocalUserPrompt(const [
        AcpTextContent('Steer'),
      ], queued: true);
      reply(' of reply');
      List<p.AcpTimelineEntry> rows() => mapAcpSessionTimeline(
        _state(
          timeline: builder.snapshot(),
          usage: const AcpUsageUpdate(used: 5, size: 10),
        ),
      );
      expect(rows().map((row) => row.id), ['msg-0', 'usage', waiting, steer]);
      expect(
        (rows().first as p.AcpAssistantMessageEntry).markdown,
        'Start of reply',
      );

      builder.markLocalUserPromptSent(steer);
      reply('After steer');
      expect(rows().map((row) => row.id), [
        'msg-0',
        steer,
        'msg-2',
        'usage',
        waiting,
      ]);
      expect((rows()[1] as p.AcpUserPromptEntry).queued, isFalse);
      expect((rows().last as p.AcpUserPromptEntry).queued, isTrue);

      builder.markLocalUserPromptDispatched(waiting, next);
      reply('Next reply');
      expect(rows().map((row) => row.id), [
        'msg-0',
        steer,
        'msg-2',
        waiting,
        'msg-4',
        'usage',
      ]);
    });

    test(
      'one live terminal represents its tool and plan progress stays separate',
      () {
        final state =
            _state(
              timeline: AcpTimeline(
                entries: [
                  AcpToolCallEntry(
                    toolCallId: 'run',
                    order: 1,
                    title: 'Watch tests',
                    content: [
                      for (var i = 0; i < 8; i++)
                        AcpToolTerminal(terminalId: 'released-$i'),
                      const AcpToolTerminal(terminalId: 'term'),
                    ],
                  ),
                ],
              ),
              plan: [
                AcpPlanEntry.fromJson({
                  'content': 'Review results',
                  'priority': 'medium',
                  'status': 'pending',
                }),
              ],
            ).copyWith(
              liveTools: {
                'run': AcpLiveTool(
                  sessionId: 'session',
                  title: 'Watch tests',
                  status: 'in_progress',
                ),
              },
            );
        final entries = mapAcpSessionTimeline(state);
        const terminal = (
          sessionId: 'session',
          terminalId: 'term',
          command: 'flutter test',
        );
        expect(
          (entries.first as p.AcpToolCallEntry).toolCall.terminalIds,
          isNot(contains('term')),
        );
        expect(
          acpOngoingActivity(state, entries, [
            (sessionId: 'other', terminalId: 'term', command: 'other'),
          ]).map((i) => i.kind),
          contains(AcpActivityKind.tool),
        );
        final items = acpOngoingActivity(state, entries, [terminal]);
        expect(items.map((i) => i.kind), [AcpActivityKind.terminal]);
        expect(acpActivitySummary(items), '1 running');
        expect(
          (items.first.target as AcpActivityTerminalTarget).terminal,
          terminal,
        );
        final board = acpTaskBoard(state, entries);
        expect(board.hasUnfinished, isTrue);
        expect(board.counterLabel, '0/1');
        expect(
          resolveAcpOngoingActivitySummary(
            items: items,
            agents: const [],
            board: board,
          )?.plainText,
          '1 running · 0/1',
        );
        final finished = state.copyWith(liveTools: {});
        expect(acpOngoingActivity(finished, entries, []), isEmpty);
        expect(
          resolveAcpOngoingActivitySummary(
            items: const [],
            agents: const [],
            board: board,
          )?.plainText,
          '0/1 Review results',
        );
        expect(
          resolveAcpOngoingActivitySummary(
            items: const [],
            agents: const [],
            board: board,
            turnActive: false,
          ),
          isNull,
        );
        expect(
          acpOngoingActivity(state.copyWith(attached: false), entries, [
            terminal,
          ]),
          isEmpty,
        );
        expect(
          acpTaskBoard(state.copyWith(attached: false), entries).counterLabel,
          '0/1',
        );
      },
    );

    test('activity rows lead with the reason their tool call gave', () {
      AcpLiveTool live(String title) => AcpLiveTool(
        sessionId: 'session',
        title: title,
        status: 'in_progress',
      );
      final state =
          _state(
            timeline: AcpTimeline(
              entries: [
                AcpToolCallEntry(
                  toolCallId: 'run',
                  order: 1,
                  title: 'flutter test',
                  reason: 'Run the widget tests',
                  content: const [AcpToolTerminal(terminalId: 'term')],
                ),
                AcpToolCallEntry(
                  toolCallId: 'watch',
                  order: 2,
                  title: 'tail -f build.log',
                  content: const [AcpToolTerminal(terminalId: 'log')],
                ),
                AcpToolCallEntry(
                  toolCallId: 'grep',
                  order: 3,
                  title: 'rg -n reason lib',
                  reason: 'Find where reasons render',
                ),
                AcpToolCallEntry(
                  toolCallId: 'push',
                  order: 4,
                  title: 'git push',
                  reason: 'Publish the branch',
                ),
              ],
            ),
          ).copyWith(
            liveTools: {
              'run': live('flutter test'),
              'watch': live('tail -f build.log'),
              'grep': live('rg -n reason lib'),
            },
            pendingPermissions: [
              AcpPendingPermission(
                requestKey: 'req',
                sessionId: 'session',
                toolCallId: 'push',
                options: const [],
                requestedAt: DateTime(2026),
                title: 'git push',
              ),
            ],
          );
      final items = acpOngoingActivity(
        state,
        mapAcpSessionTimeline(state),
        const [
          (sessionId: 'session', terminalId: 'term', command: 'flutter test'),
          (
            sessionId: 'session',
            terminalId: 'log',
            command: 'tail -f build.log',
          ),
        ],
      );
      expect(
        [
          for (final item in items)
            (item.kind, item.title, item.titleIsCommand),
        ],
        [
          (AcpActivityKind.decision, 'Publish the branch', false),
          (AcpActivityKind.tool, 'Find where reasons render', false),
          (AcpActivityKind.terminal, 'Run the widget tests', false),
          // Without a reason the command is the title, set as code.
          (AcpActivityKind.terminal, 'tail -f build.log', true),
        ],
      );
    });

    test('a partial update after eviction restores the target and keeps the tool name', () {
      final builder = AcpTimelineBuilder(
        limits: const AcpTimelineLimits(maxEntries: 1),
      );
      final tool = AcpLiveTool(
        sessionId: 'worker',
        status: 'in_progress',
        title: 'Watch CI',
      );
      final id = acpScopedToolId('worker', 'watch');
      AcpOngoingItem activity() {
        final state = _state(timeline: builder.snapshot())
            .copyWith(liveTools: {id: tool});
        return acpOngoingActivity(
          state,
          mapAcpSessionTimeline(state),
          [],
        ).single;
      }

      builder
        ..apply(
          const AcpToolCallUpdate(toolCallId: 'watch', title: 'Watch CI'),
          childSessionId: 'worker',
        )
        ..apply(const AcpToolCallUpdate(toolCallId: 'other'));
      expect(activity().target, isA<AcpActivityDetailsTarget>());
      builder.apply(
        const AcpToolCallUpdate(
          toolCallId: 'watch',
          status: AcpToolStatus.inProgress,
        ),
        childSessionId: 'worker',
      );
      final restored = activity();
      expect(restored.title, 'Watch CI');
      expect(restored.target, isA<AcpActivityEntryTarget>());
    });

    test(
      'builds previews from only the newest lines in chronological order',
      () {
        final entries = <p.AcpTimelineEntry>[
          for (var index = 0; index < 20; index++)
            p.AcpAssistantMessageEntry(
              id: 'preview-$index',
              markdown: 'message $index',
            ),
        ];

        expect(
          buildAcpConversationPreview(entries, maxLines: 3),
          'Agent: message 17\nAgent: message 18\nAgent: message 19',
        );
      },
    );

    test('memoizes identical immutable session snapshots', () {
      final session = _state(
        timeline: AcpTimeline(
          entries: [
            AcpMessageEntry(
              role: AcpMessageRole.agent,
              order: 0,
              content: const [AcpTextContent('cached')],
            ),
          ],
        ),
      );
      final cache = AcpTimelineMapperCache();

      final first = cache.map(session);
      final second = cache.map(session);
      final afterNavigation = AcpTimelineMapperCache().map(session);

      expect(identical(first, second), isTrue);
      expect(identical(first, afterNavigation), isTrue);
    });

    test('maps ordered user content, assistant markdown, and tool calls', () {
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: const [
              AcpTextContent('hello'),
              AcpResourceLinkContent(name: 'a.txt', uri: 'file:///a.txt'),
            ],
          ),
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 1,
            content: const [AcpTextContent('Hi '), AcpTextContent('there')],
          ),
          AcpToolCallEntry(
            toolCallId: 't1',
            order: 2,
            title: 'Edit file',
            toolKind: AcpToolKind.edit,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: 'lib/a.dart', line: 3)],
            content: const [
              AcpToolDiff(path: 'lib/a.dart', oldText: 'a', newText: 'b'),
              AcpToolContentBlock(
                content: AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
              ),
            ],
          ),
        ],
      );

      final entries = mapAcpSessionTimeline(
        _state(
          timeline: timeline,
          promptStatus: AcpPromptStatus.streaming,
          plan: const [
            AcpPlanEntry(
              content: 'do it',
              priority: AcpPlanPriority.high,
              status: AcpPlanStatus.inProgress,
            ),
          ],
          usage: const AcpUsageUpdate(used: 10, size: 100),
        ),
      );

      final user = entries[0] as p.AcpUserPromptEntry;
      expect(user.parts[0], isA<p.AcpTextPart>());
      expect((user.parts[0] as p.AcpTextPart).text, 'hello');
      expect(user.parts[1], isA<p.AcpResourcePart>());
      expect(
        (user.parts[1] as p.AcpResourcePart).resource.uri,
        'file:///a.txt',
      );

      final assistant = entries[1] as p.AcpAssistantMessageEntry;
      expect(assistant.markdown, 'Hi there');
      // The last agent message is the streaming tail while the turn streams.
      expect(assistant.status, p.AcpStreamStatus.streaming);

      final tool = entries[2] as p.AcpToolCallEntry;
      expect(tool.toolCall.kind, p.AcpToolKind.edit);
      expect(tool.toolCall.status, p.AcpToolStatus.completed);
      expect(tool.toolCall.locations.single.line, 3);
      expect(tool.toolCall.diffs.single.unifiedDiff, contains('-a'));
      expect(tool.toolCall.diffs.single.unifiedDiff, contains('+b'));
      expect(tool.toolCall.images, hasLength(1));
      expect(
        tool.toolCall.images.single.dataUri,
        startsWith('data:image/png;base64,'),
      );

      expect(
        entries.whereType<p.AcpPlanEntry>().single.plan.items.single.status,
        p.AcpPlanItemStatus.inProgress,
      );
      final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
      expect(usage.contextUsedTokens, 10);
      expect(usage.contextWindow, 100);
    });

    test('preserves a reported zero usage update', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          usage: const AcpUsageUpdate(used: 0, size: 0),
        ),
      );

      final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
      expect(usage.contextUsedTokens, 0);
      expect(usage.contextWindow, 0);
      expect(usage.hasData, isTrue);
    });

    test('attaches active model label from configOptions onto AcpUsage', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          usage: const AcpUsageUpdate(used: 667000, size: 872000),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'selected_model',
              name: 'Model',
              category: 'model',
              currentValue: 'claude-opus-4-6',
              options: [
                AcpConfigValue(
                  value: 'claude-opus-4-6',
                  name: 'Claude Opus 4.6',
                ),
              ],
            ),
          ],
        ),
      );

      final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
      expect(usage.modelLabel, 'Claude Opus 4.6');
    });

    test(
      'attaches active model label from legacy modelState onto AcpUsage',
      () {
        final entries = mapAcpSessionTimeline(
          _state(
            timeline: AcpTimeline(),
            usage: const AcpUsageUpdate(used: 12000, size: 200000),
            modelState: const AcpModelState(
              currentModelId: 'gpt-5.4',
              availableModels: [AcpModelInfo(id: 'gpt-5.4', name: 'GPT-5.4')],
            ),
          ),
        );

        final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
        expect(usage.modelLabel, 'GPT-5.4');
      },
    );

    test('labels Copilot CLI auto model as Copilot Fusion on AcpUsage', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          providerId: AcpBuiltinProviderIds.copilotCli,
          providerLabel: 'Copilot CLI',
          usage: const AcpUsageUpdate(used: 50000, size: 200000),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'auto',
              options: [AcpConfigValue(value: 'auto', name: 'auto')],
            ),
          ],
        ),
      );

      final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
      expect(usage.modelLabel, 'Copilot Fusion');
    });

    test('usage shows the model Fusion picked for the current turn', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          providerId: AcpBuiltinProviderIds.copilotCli,
          usage: const AcpUsageUpdate(used: 50000, size: 200000),
          activeModel: const AcpActiveModel(
            id: 'auto',
            label: 'Copilot Fusion',
            routedModel: (id: 'gpt-6-luna', label: 'GPT-6 Luna'),
          ),
        ),
      );

      expect(
        entries.whereType<p.AcpUsageEntry>().single.usage.modelLabel,
        'GPT-6 Luna',
      );
    });

    test('does not emit AcpUsageEntry for a model without usage metrics', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'claude-opus-4-6',
              options: [
                AcpConfigValue(
                  value: 'claude-opus-4-6',
                  name: 'Claude Opus 4.6',
                ),
              ],
            ),
          ],
        ),
      );

      expect(entries.whereType<p.AcpUsageEntry>(), isEmpty);
    });

    test('prefers activeModel over selected configOptions on AcpUsage', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          promptStatus: AcpPromptStatus.streaming,
          usage: const AcpUsageUpdate(used: 120000, size: 1000000),
          activeModel: const AcpActiveModel(
            id: 'claude-opus-4-6',
            label: 'Claude Opus 4.6',
          ),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'claude-sonnet-4-6',
              options: [
                AcpConfigValue(
                  value: 'claude-opus-4-6',
                  name: 'Claude Opus 4.6',
                ),
                AcpConfigValue(
                  value: 'claude-sonnet-4-6',
                  name: 'Claude Sonnet 4.6',
                ),
              ],
            ),
          ],
        ),
      );

      final usage = entries.whereType<p.AcpUsageEntry>().single.usage;
      expect(usage.modelLabel, 'Claude Opus 4.6');
    });

    test('maps domain AcpModelChangeEntry and excludes it from conversation preview', () {
      final changedAt = DateTime(2026, 4, 1, 12);
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(
            entries: [
              AcpMessageEntry(
                role: AcpMessageRole.user,
                order: 0,
                content: const [AcpTextContent('First turn')],
              ),
              AcpMessageEntry(
                role: AcpMessageRole.agent,
                order: 1,
                content: const [AcpTextContent('First reply')],
              ),
              AcpModelChangeEntry(
                order: 2,
                previousModelLabel: 'Claude Opus 4.6',
                modelLabel: 'Claude Sonnet 4.6',
                previousModelId: 'claude-opus-4-6',
                modelId: 'claude-sonnet-4-6',
                changedAt: changedAt,
              ),
              AcpMessageEntry(
                role: AcpMessageRole.user,
                order: 3,
                content: const [AcpTextContent('Second turn')],
              ),
            ],
          ),
        ),
      );

      final change = entries.whereType<p.AcpModelChangeEntry>().single;
      expect(change.id, 'model-change-2');
      expect(change.previousModelLabel, 'Claude Opus 4.6');
      expect(change.modelLabel, 'Claude Sonnet 4.6');
      expect(change.displayText, 'Claude Opus 4.6 → Claude Sonnet 4.6');
      expect(change.changedAt, changedAt);

      final preview = buildAcpConversationPreview(entries);
      expect(preview, contains('First reply'));
      expect(preview, contains('Second turn'));
      expect(preview, isNot(contains('Claude Opus 4.6 → Claude Sonnet 4.6')));
    });

    test(
      'groups Claude parent-linked updates under the launching subagent',
      () {
        final timeline = AcpTimeline(
          entries: [
            AcpToolCallEntry(
              toolCallId: 'agent-launch',
              order: 0,
              title: 'Agent',
              isSubagent: true,
            ),
            AcpMessageEntry(
              role: AcpMessageRole.agent,
              order: 1,
              parentToolCallId: 'agent-launch',
              content: const [AcpTextContent('nested response')],
            ),
            AcpToolCallEntry(
              toolCallId: 'nested-tool',
              order: 2,
              title: 'Read',
              parentToolCallId: 'agent-launch',
            ),
          ],
        );

        final entries = mapAcpSessionTimeline(_state(timeline: timeline));

        final nested = entries.single as p.AcpSubagentTranscriptEntry;
        final launch = nested.owner! as p.AcpToolCallEntry;
        expect(launch.isSubagent, isTrue);
        expect(nested.launchToolCallId, 'agent-launch');
        expect(nested.entries, hasLength(2));
        expect(nested.entries.first, isA<p.AcpAssistantMessageEntry>());
        expect(nested.entries.last, isA<p.AcpToolCallEntry>());
      },
    );

    test('subagent activity prefers running tools, counts siblings, and clears after replay or disconnect', () {
      final builder = AcpTimelineBuilder();
      for (final id in ['queue', 'first', 'second', 'historical']) {
        builder.apply(
          AcpToolCallUpdate(
            toolCallId: id,
            title: id,
            status: AcpToolStatus.inProgress,
          ),
          childSessionId: 'worker',
        );
      }
      final live = {
        for (final id in ['queue', 'first', 'second'])
          acpScopedToolId('worker', id): AcpLiveTool(
            sessionId: 'worker',
            title: id,
            status: id == 'queue' ? 'pending' : 'in_progress',
          ),
        'root': AcpLiveTool(
          sessionId: 'session',
          title: 'Root work',
          status: 'in_progress',
        ),
      };
      final state = _state(timeline: builder.snapshot())
          .copyWith(liveTools: live);
      p.AcpSubagentToolActivity? activity(AcpSessionState state) =>
          mapAcpSessionTimeline(state)
              .whereType<p.AcpSubagentTranscriptEntry>()
              .single
              .toolActivity;
      expect(activity(state)?.call.title, 'first');
      expect(activity(state)?.additionalCount, 2);
      expect(activity(state)?.running, isTrue);
      final queued = state.copyWith(
        liveTools: {
          acpScopedToolId('worker', 'queue'):
              live[acpScopedToolId('worker', 'queue')]!,
        },
      );
      expect(activity(queued)?.call.title, 'queue');
      expect(activity(queued)?.running, isFalse);
      expect(activity(state.copyWith(liveTools: const {})), isNull);
      expect(activity(state.copyWith(attached: false)), isNull);
      expect(
        activity(
          state.copyWith(
            childStates: {
              'worker': (
                title: 'Worker',
                status: 'idle',
                description: null,
                canCancel: false,
                stopping: false,
              ),
            },
          ),
        ),
        isNull,
      );
    });

    test('recovers Pi image blocks retained only in raw tool output', () {
      const imageData = 'aGk=';
      final rawOutput = <String, Object?>{
        'message': 'Rendered image',
        'content': <Object?>[
          <String, Object?>{
            'type': 'image',
            'data': imageData,
            'mimeType': 'image/png',
          },
        ],
      };
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'pi-image',
            order: 0,
            title: 'read',
            status: AcpToolStatus.completed,
            rawOutput: rawOutput,
            content: [
              AcpToolContentBlock(
                content: AcpTextContent(jsonEncode(rawOutput)),
              ),
            ],
          ),
        ],
      );

      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;

      expect(tool.toolCall.images, hasLength(1));
      expect(
        tool.toolCall.images.single.dataUri,
        'data:image/png;base64,$imageData',
      );
      expect(tool.toolCall.rawOutput, 'Rendered image');
      expect(tool.toolCall.rawOutput, isNot(contains(imageData)));
    });

    test('keeps one embedded preview when view returns a data URI twice', () {
      const path = '/tmp/result.png';
      const data = 'data:image/png;base64,aGk=';
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'view',
            order: 0,
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: path)],
            content: const [
              AcpToolContentBlock(
                content: AcpImageContent(data: data, mimeType: 'image/png'),
              ),
            ],
            rawOutput: const {
              'type': 'image',
              'data': data,
              'mimeType': 'image/png',
            },
          ),
        ],
      );
      final entry =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      final image = entry.toolCall.images.single;
      expect(image.dataUri, data);
      expect(image.uri, path);
    });

    test(
      'does not infer image previews from failed, ambiguous, or private reads',
      () {
        const path = '/tmp/result.png';
        final timeline = AcpTimeline(
          entries: [
            for (final (index, (status, locations, content)) in [
              (
                AcpToolStatus.failed,
                const [AcpToolLocation(path: path)],
                const <AcpToolContent>[],
              ),
              (
                AcpToolStatus.completed,
                const [
                  AcpToolLocation(path: path),
                  AcpToolLocation(path: '/tmp/other.png'),
                ],
                const <AcpToolContent>[],
              ),
              (
                AcpToolStatus.completed,
                const [AcpToolLocation(path: 'https://example.org/result.png')],
                const <AcpToolContent>[],
              ),
              (
                AcpToolStatus.completed,
                const [AcpToolLocation(path: path)],
                const [
                  AcpToolContentBlock(
                    content: AcpImageContent(
                      data: 'aGk=',
                      mimeType: 'image/png',
                      annotations: AcpAnnotations(audience: ['assistant']),
                    ),
                  ),
                ],
              ),
            ].indexed)
              AcpToolCallEntry(
                toolCallId: 'read$index',
                order: index,
                status: status,
                toolKind: AcpToolKind.read,
                locations: locations,
                content: content,
              ),
          ],
        );
        for (final entry in mapAcpSessionTimeline(
          _state(timeline: timeline),
        ).whereType<p.AcpToolCallEntry>()) {
          expect(entry.toolCall.images, isEmpty);
        }
      },
    );

    test('trimmed image reads retain their original audience through status updates', () {
      const path = '/tmp/shot.png';
      final data = 'AAAA' * 1024;
      for (final visible in [true, false]) {
        final history =
            AcpTimelineBuilder(
                limits: const AcpTimelineLimits(maxEntryBytes: 1024),
              )
              ..apply(
                AcpToolCallUpdate(
                  toolCallId: 'view',
                  isInitial: true,
                  toolKind: AcpToolKind.read,
                  locations: const [AcpToolLocation(path: path)],
                  content: [
                    AcpToolContentBlock(
                      content: AcpImageContent(
                        data: data,
                        mimeType: 'image/png',
                        annotations: AcpAnnotations(
                          audience: visible
                              ? const ['user']
                              : const ['assistant'],
                        ),
                      ),
                    ),
                  ],
                  // The unannotated raw duplicate must not override typed visibility.
                  rawOutput: visible ? null : {'type': 'image', 'data': data},
                ),
              )
              ..apply(
                const AcpToolCallUpdate(
                  toolCallId: 'view',
                  status: AcpToolStatus.completed,
                ),
              );
        final timeline = history.snapshot();
        expect((timeline.entries.single as AcpToolCallEntry).content, isEmpty);
        List<String?> previews(AcpTimeline timeline) =>
            (mapAcpSessionTimeline(_state(timeline: timeline)).single
                    as p.AcpToolCallEntry)
                .toolCall
                .images
                .map((image) => image.uri)
                .toList();
        expect(previews(timeline), visible ? [path] : isEmpty);
        // ACP content updates replace, rather than append to, the old result.
        history.apply(
          const AcpToolCallUpdate(
            toolCallId: 'view',
            content: [
              AcpToolContentBlock(content: AcpTextContent('No preview')),
            ],
            rawOutput: <String, Object?>{},
          ),
        );
        expect(previews(history.snapshot()), isEmpty);
      }
    });

    test('displays viewed images for Codex view_image resource links across path styles', () {
      const posixPath = '/tmp/screen #1.png';
      const windowsPath = r'C:\Users\demo\shots\capture.jpg';
      const fileUri = 'file:///tmp/photo%201.webp';
      const relativePath = 'shots/ui.png';

      final relativeEntry = AcpToolCallEntry(
        toolCallId: 'view-rel',
        order: 3,
        name: 'view_image',
        title: 'View Image $relativePath',
        toolKind: AcpToolKind.read,
        status: AcpToolStatus.completed,
        locations: const [AcpToolLocation(path: relativePath)],
        rawInput: const {'path': relativePath},
        content: const [
          AcpToolContentBlock(
            content: AcpResourceLinkContent(
              name: relativePath,
              uri: relativePath,
            ),
          ),
        ],
      );
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'view-posix',
            order: 0,
            name: 'view_image',
            title: 'View Image $posixPath',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: posixPath)],
            rawInput: const {'path': posixPath},
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: posixPath,
                  uri: posixPath,
                ),
              ),
            ],
          ),
          AcpToolCallEntry(
            toolCallId: 'view-win',
            order: 1,
            name: 'view_image',
            title: 'View Image $windowsPath',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: windowsPath)],
            rawInput: const {'path': windowsPath},
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: windowsPath,
                  uri: windowsPath,
                ),
              ),
            ],
          ),
          AcpToolCallEntry(
            toolCallId: 'view-file-uri',
            order: 2,
            name: 'view_image',
            title: 'View Image $fileUri',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: fileUri)],
            rawInput: const {'path': fileUri},
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(name: fileUri, uri: fileUri),
              ),
            ],
          ),
          relativeEntry,
        ],
      );

      final mapped = mapAcpSessionTimeline(
        _state(timeline: timeline, cwd: '/workspace/app'),
      ).whereType<p.AcpToolCallEntry>().toList();

      expect(mapped[0].toolCall.images.single.uri, posixPath);
      expect(
        mapped[1].toolCall.images.single.uri,
        'C:/Users/demo/shots/capture.jpg',
      );
      expect(mapped[2].toolCall.images.single.uri, fileUri);
      expect(
        mapped[3].toolCall.images.single.uri,
        '/workspace/app/shots/ui.png',
      );

      // Changing session cwd must not serve a stale cached relative path.
      final remapped =
          mapAcpSessionTimeline(
                _state(
                  timeline: AcpTimeline(entries: [relativeEntry]),
                  cwd: r'C:\Users\demo\repo',
                ),
              ).single
              as p.AcpToolCallEntry;
      expect(
        remapped.toolCall.images.single.uri,
        'C:/Users/demo/repo/shots/ui.png',
      );

      // Preserve trailing whitespace in valid POSIX directory names.
      final spacedCwd =
          mapAcpSessionTimeline(
                _state(
                  timeline: AcpTimeline(entries: [relativeEntry]),
                  cwd: '/workspace/project ',
                ),
              ).single
              as p.AcpToolCallEntry;
      expect(
        spacedCwd.toolCall.images.single.uri,
        '/workspace/project /shots/ui.png',
      );
    });

    test('displays viewed images for explicit view_image tools without resource links and saved imageGeneration links', () {
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'view-no-content',
            order: 0,
            name: 'view_image',
            title: 'View Image /tmp/bare.png',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            rawInput: const {'path': '/tmp/bare.png'},
          ),
          AcpToolCallEntry(
            toolCallId: 'view-title-only',
            order: 1,
            title: 'View Image /tmp/title-only.png',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: '/tmp/title-only.png')],
          ),
          AcpToolCallEntry(
            toolCallId: 'img-gen-replay',
            order: 2,
            title: 'Image generation',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/generated.png',
                  uri: '/tmp/generated.png',
                ),
              ),
            ],
          ),
          AcpToolCallEntry(
            toolCallId: 'img-gen-trimmed-raw',
            order: 3,
            title: 'Image generation',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/generated-trimmed.png',
                  uri: '/tmp/generated-trimmed.png',
                ),
              ),
            ],
            rawOutput: const {
              'content': [
                {'type': 'image', '_truncated': true},
              ],
            },
          ),
          AcpToolCallEntry(
            toolCallId: 'paired-inline-and-link',
            order: 4,
            name: 'view_image',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: '/tmp/paired.png')],
            content: const [
              AcpToolContentBlock(
                content: AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
              ),
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/paired.png',
                  uri: '/tmp/paired.png',
                ),
              ),
            ],
          ),
        ],
      );

      final mapped = mapAcpSessionTimeline(_state(timeline: timeline))
          .whereType<p.AcpToolCallEntry>()
          .toList();

      expect(mapped[0].toolCall.images.single.uri, '/tmp/bare.png');
      expect(mapped[1].toolCall.images.single.uri, '/tmp/title-only.png');
      expect(mapped[2].toolCall.images.single.uri, '/tmp/generated.png');
      expect(
        mapped[3].toolCall.images.single.uri,
        '/tmp/generated-trimmed.png',
      );
      expect(mapped[4].toolCall.images, hasLength(1));
      expect(mapped[4].toolCall.images.single.uri, '/tmp/paired.png');
      expect(
        mapped[4].toolCall.images.single.dataUri,
        'data:image/png;base64,aGk=',
      );

      // Distinct resource links are preserved alongside embedded images and
      // deduplicated against matching image URIs.
      final mixedTimeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'embedded-plus-two-links',
            order: 0,
            name: 'view_image',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpImageContent(data: 'aGk=', mimeType: 'image/png'),
              ),
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/a.png',
                  uri: '/tmp/a.png',
                ),
              ),
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/b.png',
                  uri: '/tmp/b.png',
                ),
              ),
            ],
          ),
          AcpToolCallEntry(
            toolCallId: 'embedded-uri-plus-distinct-and-dup-links',
            order: 1,
            name: 'view_image',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpImageContent(
                  data: 'aGk=',
                  mimeType: 'image/png',
                  uri: '/tmp/a.png',
                ),
              ),
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/a.png',
                  uri: '/tmp/a.png',
                ),
              ),
              AcpToolContentBlock(
                content: AcpResourceLinkContent(
                  name: '/tmp/b.png',
                  uri: '/tmp/b.png',
                ),
              ),
            ],
          ),
        ],
      );
      final mixedMapped = mapAcpSessionTimeline(_state(timeline: mixedTimeline))
          .whereType<p.AcpToolCallEntry>()
          .toList();
      expect(mixedMapped[0].toolCall.images, hasLength(3));
      expect(
        mixedMapped[0].toolCall.images.map((image) => image.uri).toList(),
        [null, '/tmp/a.png', '/tmp/b.png'],
      );
      expect(mixedMapped[1].toolCall.images, hasLength(2));
      expect(
        mixedMapped[1].toolCall.images.map((image) => image.uri).toList(),
        ['/tmp/a.png', '/tmp/b.png'],
      );
    });

    test(
      'rejects unsafe, incomplete, SVG, or assistant-only view_image previews',
      () {
        final timeline = AcpTimeline(
          entries: [
            AcpToolCallEntry(
              toolCallId: 'running-view',
              order: 0,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.inProgress,
              locations: const [AcpToolLocation(path: '/tmp/a.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/a.png',
                    uri: '/tmp/a.png',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'svg-view',
              order: 1,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/vector.svg')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/vector.svg',
                    uri: '/tmp/vector.svg',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'private-link',
              order: 2,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/secret.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/secret.png',
                    uri: '/tmp/secret.png',
                    annotations: AcpAnnotations(audience: ['assistant']),
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'remote-file-host',
              order: 3,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [
                AcpToolLocation(path: 'file://other-host/share/shot.png'),
              ],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: 'shot.png',
                    uri: 'file://other-host/share/shot.png',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'non-image-mime',
              order: 4,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/fake.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/fake.png',
                    uri: '/tmp/fake.png',
                    mimeType: 'text/plain',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'svg-mime-with-png-location',
              order: 5,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/vector.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: '/tmp/vector.png',
                    uri: '/tmp/vector.png',
                    mimeType: 'image/svg+xml',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'private-text-link-with-png-location',
              order: 6,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/secret.png')],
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
            ),
            AcpToolCallEntry(
              toolCallId: 'hidden-raw-image',
              order: 7,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/private.png')],
              rawOutput: const {
                'content': [
                  {
                    'type': 'image',
                    'data': 'aGk=',
                    'mimeType': 'image/png',
                    'annotations': {
                      'audience': ['assistant'],
                    },
                  },
                ],
              },
            ),
            AcpToolCallEntry(
              toolCallId: 'remote-file-host-with-local-location',
              order: 8,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/shot.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: 'shot.png',
                    uri: 'file://other-host/share/shot.png',
                  ),
                ),
              ],
            ),
            AcpToolCallEntry(
              toolCallId: 'hidden-raw-resource-link',
              order: 9,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/secret.png')],
              rawOutput: const {
                'content': [
                  {
                    'type': 'resource_link',
                    'name': '/tmp/secret.png',
                    'uri': '/tmp/secret.png',
                    'annotations': {
                      'audience': ['assistant'],
                    },
                  },
                ],
              },
            ),
            AcpToolCallEntry(
              toolCallId: 'remote-link-with-trimmed-raw-image',
              order: 10,
              name: 'view_image',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: '/tmp/shot.png')],
              content: const [
                AcpToolContentBlock(
                  content: AcpResourceLinkContent(
                    name: 'shot.png',
                    uri: 'file://other-host/share/shot.png',
                  ),
                ),
              ],
              rawOutput: const {
                'content': [
                  {'type': 'image', '_truncated': true},
                ],
              },
            ),
          ],
        );

        for (final entry in mapAcpSessionTimeline(
          _state(timeline: timeline),
        ).whereType<p.AcpToolCallEntry>()) {
          expect(entry.toolCall.images, isEmpty, reason: entry.id);
        }

        // An oversized assistant-only raw resource_link stays restricted even
        // after history bounding trims rawOutput to a truncation marker.
        final paddedNote = 'x' * 2048;
        final trimmedRawPrivate =
            AcpTimelineBuilder(
              limits: const AcpTimelineLimits(maxEntryBytes: 512),
            )..apply(
              AcpToolCallUpdate(
                toolCallId: 'trimmed-raw-private-link',
                isInitial: true,
                name: 'view_image',
                toolKind: AcpToolKind.read,
                status: AcpToolStatus.completed,
                locations: const [AcpToolLocation(path: '/tmp/secret.png')],
                rawOutput: {
                  'content': [
                    {
                      'type': 'resource_link',
                      'name': '/tmp/secret.png',
                      'uri': '/tmp/secret.png',
                      'description': paddedNote,
                      'annotations': {
                        'audience': ['assistant'],
                      },
                    },
                  ],
                },
              ),
            );
        final trimmedEntry =
            mapAcpSessionTimeline(
                  _state(timeline: trimmedRawPrivate.snapshot()),
                ).single
                as p.AcpToolCallEntry;
        expect(trimmedEntry.toolCall.images, isEmpty);
      },
    );

    test('promotes textual unified diff output to a rich diff model', () {
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'diff',
            order: 0,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpTextContent(
                  '--- a/lib/a.dart\n'
                  '+++ b/lib/a.dart\n'
                  '@@ -1 +1 @@\n'
                  '-old\n'
                  '+new',
                ),
              ),
            ],
          ),
        ],
      );

      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      expect(tool.toolCall.diffs.single.path, 'lib/a.dart');
      expect(tool.toolCall.diffs.single.unifiedDiff, contains('+new'));
      expect(tool.toolCall.rawOutput, isNull);
    });

    test('renders a small unified hunk for a one-line edit', () {
      final oldLines = [
        for (var index = 1; index <= 1000; index++) 'line $index',
      ];
      final newLines = [...oldLines]..[500] = 'line 501 changed';
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 't1',
            order: 0,
            content: [
              AcpToolDiff(
                path: 'lib/large.dart',
                oldText: oldLines.join('\n'),
                newText: newLines.join('\n'),
              ),
            ],
          ),
        ],
      );

      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      final diff = tool.toolCall.diffs.single.unifiedDiff;

      expect(diff, contains('@@ -498,7 +498,7 @@'));
      expect(diff, contains('-line 501'));
      expect(diff, contains('+line 501 changed'));
      expect(diff, contains(' line 498'));
      expect(diff, contains(' line 504'));
      expect(diff, isNot(contains(' line 497')));
      expect(diff, isNot(contains(' line 505')));
      expect(diff.split('\n'), hasLength(11));
    });

    test('separates distant edits into minimal unified hunks', () {
      final oldLines = [
        for (var index = 1; index <= 30; index++) 'line $index',
      ];
      final newLines = [...oldLines]
        ..[4] = 'line 5 changed'
        ..[24] = 'line 25 changed';
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 't1',
            order: 0,
            content: [
              AcpToolDiff(
                path: 'lib/two_edits.dart',
                oldText: oldLines.join('\n'),
                newText: newLines.join('\n'),
              ),
            ],
          ),
        ],
      );

      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      final diff = tool.toolCall.diffs.single.unifiedDiff;

      expect(RegExp('^@@ ', multiLine: true).allMatches(diff), hasLength(2));
      expect(diff, contains('@@ -2,7 +2,7 @@'));
      expect(diff, contains('@@ -22,7 +22,7 @@'));
      expect(diff, isNot(contains(' line 15')));
    });

    test('assistant message is complete when the turn is idle', () {
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 0,
            content: const [AcpTextContent('done')],
          ),
        ],
      );
      final entries = mapAcpSessionTimeline(_state(timeline: timeline));
      expect(
        (entries.single as p.AcpAssistantMessageEntry).status,
        p.AcpStreamStatus.complete,
      );
    });

    test('retains malformed encoded data and its URI for widget fallback', () {
      final image = _mapUserImage(
        const AcpImageContent(
          data: 'not-base64!!!',
          mimeType: 'image/png',
          uri: 'file:///pic.png',
        ),
      );
      expect(image.dataUri, 'data:image/png;base64,not-base64!!!');
      expect(image.uri, 'file:///pic.png');
      expect(image.bytes, isNull);
    });

    test('prefers streamed tool content over raw Fabric trace envelopes', () {
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'fabric',
            order: 0,
            status: AcpToolStatus.inProgress,
            content: const [
              AcpToolContentBlock(content: AcpTextContent('matches: 3')),
            ],
            rawOutput: const {
              'calls': [
                {
                  'id': 'internal-call-id',
                  'status': 'completed',
                  'args': {'pattern': 'needle'},
                },
              ],
              'phases': <Object?>[],
            },
          ),
        ],
      );

      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      expect(tool.toolCall.rawOutput, 'matches: 3');
      expect(tool.toolCall.rawOutput, isNot(contains('internal-call-id')));
      expect(tool.toolCall.rawOutput, isNot(contains('phases')));
    });

    test('reuses unchanged mapped entries during streamed tool updates', () {
      final message = AcpMessageEntry(
        role: AcpMessageRole.user,
        order: 0,
        content: const [AcpTextContent('prompt')],
      );
      final runningTool = AcpToolCallEntry(
        toolCallId: 'tool',
        order: 1,
        status: AcpToolStatus.inProgress,
        rawOutput: const {'matches': 1},
      );
      final completedTool = AcpToolCallEntry(
        toolCallId: 'tool',
        order: 1,
        status: AcpToolStatus.completed,
        rawOutput: const {'matches': 2},
      );
      final cache = AcpTimelineMapperCache();

      final first = cache.map(
        _state(timeline: AcpTimeline(entries: [message, runningTool])),
      );
      final second = cache.map(
        _state(timeline: AcpTimeline(entries: [message, completedTool])),
      );

      expect(identical(first.first, second.first), isTrue);
      expect(identical(first.last, second.last), isFalse);
      final mappedTool = (second.last as p.AcpToolCallEntry).toolCall;
      expect(mappedTool.rawOutput, 'matches: 2');
      expect(mappedTool.rawOutputIsStructured, isTrue);
    });

    test('distills batched Fabric progress instead of dumping trace JSON', () {
      final formatted = formatAcpToolPayload({
        'calls': [
          {
            'id': 'internal-call-id',
            'kind': 'tool',
            'label': 'grep',
            'toolName': 'grep',
            'status': 'completed',
            'args': {'pattern': 'needle', 'path': 'lib'},
            'text': '{"pattern":"needle","path":"lib"}',
            'result': {
              'content': [
                {'type': 'text', 'text': '3 matches'},
              ],
            },
          },
        ],
        'phases': <Object?>[],
      });

      expect(formatted.text, contains('tool: grep'));
      expect(formatted.text, contains('status: completed'));
      expect(formatted.text, contains('pattern: needle'));
      expect(formatted.text, contains('result: 3 matches'));
      expect(formatted.text, isNot(contains('internal-call-id')));
      expect(formatted.text, isNot(contains('text:')));
      expect(formatted.text, isNot(contains('phases')));
    });

    test('formats structured tool payloads as YAML-like progress text', () {
      final formatted = formatAcpToolPayload({
        'path': 'lib/main.dart',
        'options': ['recursive', 3, true],
        'message': 'line one\nline two',
        'nested': {'empty': <Object?>[]},
      });

      expect(
        formatted.text,
        '''
path: lib/main.dart
options:
  - recursive
  - 3
  - true
message: |
  line one
  line two
nested:
  empty: []
'''
            .trim(),
      );
    });

    test('decodes JSON-string tool payloads before formatting', () {
      expect(
        formatAcpToolPayload(
          '{"query":"status: open","limit":5,"hidden":false}',
        ).text,
        '''
query: "status: open"
limit: 5
hidden: false
'''
            .trim(),
      );
    });

    test(
      'reports structure consistently with formatted JSON and plain text',
      () {
        for (final (input, text, structured) in [
          ('{"answer":42}', 'answer: 42', true),
          ('[1,true]', '- 1\n- true', true),
          ('{invalid}', '{invalid}', false),
          ('plain output', 'plain output', false),
          ('', null, false),
        ]) {
          expect(formatAcpToolPayload(input), (
            text: text,
            isStructured: structured,
          ));
        }
      },
    );

    test('bounds raw traversal and keeps text after the image limit', () {
      var visited = 0;
      Iterable<Object?> output() sync* {
        for (var index = 0; index < 9; index++) {
          yield {
            'type': 'image',
            'uri': 'file:///$index.png',
            'text': 'hidden',
          };
        }
        yield {'text': 'after images'};
        yield {'stdout': 'after images'};
        for (var index = 0; index < 1000; index++) {
          visited++;
          yield null;
        }
        throw StateError('traversal exceeded node budget');
      }

      final tool =
          mapAcpSessionTimeline(
                _state(
                  timeline: AcpTimeline(
                    entries: [
                      AcpToolCallEntry(
                        toolCallId: 'bounded',
                        order: 0,
                        rawOutput: output(),
                      ),
                    ],
                  ),
                ),
              ).single
              as p.AcpToolCallEntry;
      expect(tool.toolCall.images.map((image) => image.uri), [
        for (var index = 0; index < 8; index++) 'file:///$index.png',
      ]);
      expect(tool.toolCall.rawOutput, 'after images');
      expect(visited, 242);
    });

    test('bounds oversized tool input text', () {
      final huge = 'x' * (kAcpMapperMaxToolTextChars + 100);
      final timeline = AcpTimeline(
        entries: [AcpToolCallEntry(toolCallId: 't', order: 0, rawInput: huge)],
      );
      final tool =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpToolCallEntry;
      expect(tool.toolCall.rawInput!.length, lessThan(huge.length));
      expect(tool.toolCall.rawInput, endsWith('…'));
    });

    test('surfaces a content-free error status entry', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.transport,
            message: 'Connection lost',
          ),
        ),
      );
      final status = entries.whereType<p.AcpStatusEntry>().single;
      expect(status.severity, p.AcpStatusSeverity.error);
      expect(status.message, 'Connection lost');
    });

    test('surfaces replay overflow as a non-fatal warning', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: const AcpTimeline.empty(),
          warning: const AcpSessionError(
            kind: AcpSessionErrorKind.replayOverflow,
            message: 'Some detached history could not be replayed.',
          ),
        ),
      );

      final status = entries.whereType<p.AcpStatusEntry>().single;
      expect(status.severity, p.AcpStatusSeverity.warning);
      expect(status.message, contains('history'));
    });

    test('replay overflow does not hide later stop reasons', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: const AcpTimeline.empty(),
          warning: const AcpSessionError(
            kind: AcpSessionErrorKind.replayOverflow,
            message: 'Some detached history could not be replayed.',
          ),
          lastStopReason: AcpStopReason.maxTokens,
        ),
      );

      final statuses = entries.whereType<p.AcpStatusEntry>().toList();
      expect(statuses, hasLength(2));
      expect(statuses.first.message, contains('history'));
      expect(statuses.last.message, contains('token limit'));
    });

    test('reports a stop reason when the turn is idle', () {
      final entries = mapAcpSessionTimeline(
        _state(
          timeline: AcpTimeline(),
          lastStopReason: AcpStopReason.maxTokens,
        ),
      );
      expect(
        entries.whereType<p.AcpStatusEntry>().single.severity,
        p.AcpStatusSeverity.warning,
      );
    });

    test('embeds a bounded data URI for a URI-less assistant image', () {
      final data = base64.encode(List<int>.filled(16, 2));
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 0,
            content: [
              const AcpTextContent('see: '),
              AcpImageContent(data: data, mimeType: 'image/png'),
            ],
          ),
        ],
      );
      final assistant =
          mapAcpSessionTimeline(_state(timeline: timeline)).single
              as p.AcpAssistantMessageEntry;
      expect(assistant.markdown, startsWith('see: '));
      expect(assistant.markdown, contains('data:image/png;base64,$data'));
    });

    for (final (size, uri) in [
      (16, null),
      (6 * 1024 * 1024, 'attachment://local/large.png'),
      (kAcpAttachmentImageDisplayMaxBytes, 'attachment://local/large.png'),
    ]) {
      test(
        'preserves $size bytes of image data for users, tools, and assistants',
        () {
          final data = base64.encode(List<int>.filled(size, 1));
          final block = AcpImageContent(data: data, mimeType: 'image/png');
          final timeline = AcpTimeline(
            entries: [
              AcpMessageEntry(
                role: AcpMessageRole.user,
                order: 0,
                content: [
                  AcpImageContent(data: data, mimeType: 'image/png', uri: uri),
                ],
              ),
              AcpToolCallEntry(
                toolCallId: 'image',
                order: 1,
                content: [AcpToolContentBlock(content: block)],
              ),
              AcpMessageEntry(
                role: AcpMessageRole.agent,
                order: 2,
                content: [block],
              ),
            ],
          );
          final entries = mapAcpSessionTimeline(_state(timeline: timeline));
          final user = entries[0] as p.AcpUserPromptEntry;
          final tool = entries[1] as p.AcpToolCallEntry;
          final assistant = entries[2] as p.AcpAssistantMessageEntry;
          final dataUri = 'data:image/png;base64,$data';
          final image = (user.parts.single as p.AcpImagePart).image;
          expect(image.dataUri, dataUri);
          expect(image.bytes, isNull);
          expect(image.uri, uri);
          expect(tool.toolCall.images.single.dataUri, dataUri);
          expect(assistant.markdown, '\n\n![image]($dataUri)');
        },
      );
    }

    test('drops oversized image data without a URI and never decodes it', () {
      // A base64 string whose *estimated* decoded size exceeds the inline bound;
      // the mapper must skip it via preflight rather than allocating/decoding.
      final oversized = 'A' * (kAcpAttachmentImageDisplayMaxBytes * 4 ~/ 3 + 8);
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: [AcpImageContent(data: oversized, mimeType: 'image/png')],
          ),
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 1,
            content: [AcpImageContent(data: oversized, mimeType: 'image/png')],
          ),
        ],
      );
      final entries = mapAcpSessionTimeline(_state(timeline: timeline));
      // The user prompt held only an undisplayable image, so it maps to no
      // renderable parts and is omitted.
      expect(entries.whereType<p.AcpUserPromptEntry>(), isEmpty);
      final assistant = entries.whereType<p.AcpAssistantMessageEntry>().single;
      expect(assistant.markdown, isEmpty);
    });

    test('falls back to the URI for an oversized image that has one', () {
      final oversized = 'A' * (kAcpAttachmentImageDisplayMaxBytes * 4 ~/ 3 + 8);
      final image = _mapUserImage(
        AcpImageContent(
          data: oversized,
          mimeType: 'image/png',
          uri: 'file:///big.png',
        ),
      );
      expect(image.uri, 'file:///big.png');
      expect(image.bytes, isNull);
    });
    test('maps audio in prompts, agent messages, and tool calls', () {
      final data = base64.encode(List<int>.filled(48, 3));
      final audio = AcpAudioContent(data: data, mimeType: 'audio/mpeg');
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: [const AcpTextContent('transcribe'), audio],
          ),
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 1,
            content: [const AcpTextContent('Here it is:'), audio],
          ),
          AcpToolCallEntry(
            toolCallId: 'speak',
            order: 2,
            title: 'speak',
            status: AcpToolStatus.completed,
            content: [AcpToolContentBlock(content: audio)],
            rawOutput: {'audio': data},
          ),
          AcpMessageEntry(
            role: AcpMessageRole.thought,
            order: 3,
            content: [audio],
          ),
        ],
      );

      final entries = mapAcpSessionTimeline(_state(timeline: timeline));
      final user = entries[0] as p.AcpUserPromptEntry;
      expect(user.parts.first, isA<p.AcpTextPart>());
      final part = user.parts[1] as p.AcpAudioPart;
      expect(part.clip.data, same(data));
      expect(part.clip.mimeType, 'audio/mpeg');
      expect(part.clip.sizeBytes, 48);
      expect(part.clip.isPlayable, isTrue);

      final assistant = entries[1] as p.AcpAssistantMessageEntry;
      expect(assistant.markdown, 'Here it is:');
      expect(assistant.audio.single.data, same(data));

      final tool = (entries[2] as p.AcpToolCallEntry).toolCall;
      expect(tool.audio.single.data, same(data));
      // Audio-only content never falls back to dumping the raw envelope.
      expect(tool.rawOutput, isNull);

      final thought = entries[3] as p.AcpThoughtEntry;
      expect(thought.markdown, isEmpty);

      expect(
        buildAcpConversationPreview(entries),
        allOf(contains('Agent: Here it is: [audio]'), isNot(contains(data))),
      );
    });

    test('keeps oversized audio as a placeholder and never decodes it', () {
      final oversized = 'A' * (kAcpAttachmentAudioMaxBytes * 4 ~/ 3 + 8);
      final timeline = AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: [AcpAudioContent(data: oversized, mimeType: 'audio/wav')],
          ),
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 1,
            content: const [AcpAudioContent(data: '', mimeType: '')],
          ),
        ],
      );

      final entries = mapAcpSessionTimeline(_state(timeline: timeline));
      final clip =
          ((entries[0] as p.AcpUserPromptEntry).parts.single as p.AcpAudioPart)
              .clip;
      expect(clip.data, isNull);
      expect(clip.isPlayable, isFalse);
      expect(clip.sizeBytes, greaterThan(kAcpAttachmentAudioMaxBytes));
      final empty = (entries[1] as p.AcpAssistantMessageEntry).audio.single;
      expect(empty.isPlayable, isFalse);
      expect(empty.mimeType, isNull);
      expect(empty.sizeBytes, isNull);
    });

    test('AcpDiff.lazy defers unifiedDiff formatting while providing exact line counts', () {
      var formattedUnified = false;
      final diff = p.AcpDiff.lazy(
        path: 'lib/example.dart',
        oldText: 'a\nb\nc\n',
        newText: 'a\nx\ny\nc\n',
        computeUnifiedDiff: () {
          formattedUnified = true;
          return '--- a/lib/example.dart\n+++ b/lib/example.dart\n@@ -1,3 +1,4 @@\n a\n-b\n+x\n+y\n c';
        },
        computeLineCounts: () => countAcpUnifiedDiffLines(
          oldText: 'a\nb\nc\n',
          newText: 'a\nx\ny\nc\n',
        ),
      );

      expect(diff.fastLineCounts, (added: 2, removed: 1));
      expect(formattedUnified, isFalse);

      final text = diff.unifiedDiff;
      expect(formattedUnified, isTrue);
      expect(text, contains('+x'));
    });

    test('countAcpUnifiedDiffLines matches unified diff across edits, creations, deletions, and large replacements', () {
      final cases = <(String?, String, ({int added, int removed}))>[
        (null, 'line1\nline2\nline3', (added: 3, removed: 0)),
        ('line1\nline2', '', (added: 0, removed: 2)),
        ('same\nlines', 'same\nlines', (added: 0, removed: 0)),
        ('a\nb\nc', 'a\nx\ny\nc', (added: 2, removed: 1)),
        ('a\nb', 'a', (added: 0, removed: 1)),
        ('a', 'a\nb', (added: 1, removed: 0)),
        ('a\nb\nc', 'b\nc', (added: 0, removed: 1)),
        ('b\nc', 'a\nb\nc', (added: 1, removed: 0)),
        ('a\nb', 'a\n\nb', (added: 1, removed: 0)),
        ('a\n\nb', 'a\nb', (added: 0, removed: 1)),
        ('a\n', 'a', (added: 0, removed: 1)),
        ('a', 'a\n', (added: 1, removed: 0)),
        ('a\n\nb', 'a\nx\nb', (added: 1, removed: 1)),
        ('a\n\nb', 'a\n\n\nb', (added: 1, removed: 0)),
        ('x\n\na', '\na', (added: 0, removed: 1)),
        ('\n\na', 'x\n\na', (added: 1, removed: 1)),
        // >256 edit distance fallback counts all changed lines.
        (
          List.generate(300, (i) => 'old $i').join('\n'),
          List.generate(310, (i) => 'new $i').join('\n'),
          (added: 310, removed: 300),
        ),
      ];

      for (final (oldText, newText, expected) in cases) {
        expect(
          countAcpUnifiedDiffLines(oldText: oldText, newText: newText),
          equals(expected),
          reason: 'old=${oldText?.length} new=${newText.length}',
        );
      }
    });

    test('maps lastTurnUsage alongside context window usage and turn-only', () {
      const turnUsage = AcpTokenUsage(
        totalTokens: 53000,
        inputTokens: 35000,
        outputTokens: 12000,
        thoughtTokens: 5000,
        cachedReadTokens: 5000,
        cachedWriteTokens: 1000,
      );

      final combined =
          mapAcpSessionTimeline(
                _state(
                  timeline: const AcpTimeline.empty(),
                  usage: const AcpUsageUpdate(
                    used: 53000,
                    size: 200000,
                    extensions: {
                      'cost': {'amount': 0.04, 'currency': 'USD'},
                    },
                  ),
                  lastTurnUsage: turnUsage,
                ),
              ).single
              as p.AcpUsageEntry;
      expect(combined.usage.contextWindow, 200000);
      expect(combined.usage.contextUsedTokens, 53000);
      expect(combined.usage.costAmount, 0.04);
      expect(combined.usage.currency, 'USD');
      expect(combined.usage.turnTotalTokens, 53000);
      expect(combined.usage.inputTokens, 35000);
      expect(combined.usage.outputTokens, 12000);
      expect(combined.usage.thoughtTokens, 5000);
      expect(combined.usage.cachedReadTokens, 5000);
      expect(combined.usage.cachedWriteTokens, 1000);

      final turnOnly =
          mapAcpSessionTimeline(
                _state(
                  timeline: const AcpTimeline.empty(),
                  lastTurnUsage: turnUsage,
                ),
              ).single
              as p.AcpUsageEntry;
      expect(turnOnly.usage.hasData, isTrue);
      expect(turnOnly.usage.hasContextData, isFalse);
      expect(turnOnly.usage.hasTurnUsage, isTrue);
      expect(turnOnly.usage.contextFraction, isNull);
      expect(turnOnly.usage.inputTokens, 35000);
      expect(turnOnly.usage.outputTokens, 12000);

      expect(
        mapAcpSessionTimeline(_state(timeline: const AcpTimeline.empty())),
        isEmpty,
      );
    });
  });
}
