// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/services/acp_copilot_event_bridge.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_subagent_presentation.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

AcpSessionState _session(
  AcpTimeline timeline, {
  Map<String, AcpChildActivity> children = const {},
  Map<String, AcpLiveTool> tools = const {},
  List<AcpPendingPermission> pendingPermissions = const [],
  AcpBackgroundWork? backgroundWork,
}) {
  final now = DateTime(2026);
  return AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: 'claude',
      bridgeId: 'bridge',
      acpSessionId: 'root',
    ),
    providerLabel: 'Claude',
    cwd: '/repo',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    timeline: timeline,
    childStates: children,
    liveTools: tools,
    pendingPermissions: pendingPermissions,
    backgroundWork: backgroundWork ?? AcpBackgroundWork.none,
  );
}

AcpChildActivity _live(
  String status, {
  String? title,
  String? description,
  bool canCancel = true,
  bool stopping = false,
}) => (
  status: status,
  title: title,
  description: description,
  canCancel: canCancel,
  stopping: stopping,
);

AcpTimeline _announced(Map<String, Map<String, Object?>> children) {
  final builder = AcpTimelineBuilder();
  for (final MapEntry(key: id, value: fields) in children.entries) {
    builder.apply(
      AcpActivityUpdate({
        'sessionUpdate': 'subagent_update',
        'sessionId': id,
        ...fields,
      }),
    );
  }
  return builder.snapshot();
}

p.AcpStatusEntry _header(AcpSessionState state, String child) {
  final group = mapAcpSessionTimeline(state)
      .whereType<p.AcpSubagentTranscriptEntry>()
      .firstWhere((entry) => entry.launchToolCallId == acpChildGroup(child));
  return group.owner! as p.AcpStatusEntry;
}

void registerAcpSubagentPresentationTests() {
  group('acp subagent presentation', () {
    test('labels lead with the title, else the description', () {
      expect(acpSubagentLabel('probe subagent', 'general-purpose'), (
        name: 'probe subagent',
        role: 'general-purpose',
        named: true,
      ));
      expect(acpSubagentLabel('Scout', 'Scout'), (
        name: 'Scout',
        role: null,
        named: true,
      ));
      expect(acpSubagentLabel(null, 'general-purpose'), (
        name: 'general-purpose',
        role: null,
        named: true,
      ));
      expect(acpSubagentLabel(' ', null), (
        name: 'Subagent',
        role: null,
        named: false,
      ));
      expect(
        acpSubagentDetail(acpSubagentLabel('a', 'b'), 'Running'),
        'Subagent · b · Running',
      );
      expect(
        acpSubagentDetail(acpSubagentLabel(null, null), 'Running'),
        'Running',
      );
    });

    test('a status entry names the child, its role and Stop state', () {
      final timeline = _announced({
        'both': {'title': 'probe subagent', 'description': 'general-purpose'},
        'role': {'description': 'general-purpose'},
        'bare': {},
      });
      final state = _session(
        timeline,
        children: {
          'both': _live('running', stopping: true),
          'role': _live('running', canCancel: false),
          'bare': _live('idle'),
        },
      );
      final both = _header(state, 'both');
      expect(both.message, 'probe subagent');
      expect(both.detail, 'Working · general-purpose');
      expect(both.stop, p.AcpSubagentStop.stopping);
      final role = _header(state, 'role');
      expect(role.message, 'general-purpose');
      expect(role.detail, 'Working');
      expect(role.stop, p.AcpSubagentStop.unavailable);
      final bare = _header(state, 'bare');
      expect(bare.message, 'Subagent');
      expect(bare.detail, 'Idle');
      expect(bare.stop, p.AcpSubagentStop.unavailable);

      final working = _header(
        state.copyWith(childStates: {'both': _live('requires_action')}),
        'both',
      );
      expect(working.detail, 'Needs input · general-purpose');
      expect(working.stop, p.AcpSubagentStop.available);
    });

    test('activity rows show the description next to Subagent and offer Stop '
        'only when advertised', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'both',
            'title': 'probe subagent',
            'description': 'general-purpose',
          }),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'sleep',
            title: 'sleep 12',
            status: AcpToolStatus.inProgress,
          ),
          childSessionId: 'both',
        );
      final state = _session(
        builder.snapshot(),
        children: {
          'both': _live('running'),
          'role': _live('running', description: 'Explore', canCancel: false),
          'bare': _live('requires_action', stopping: true),
        },
        tools: {
          acpScopedToolId('both', 'sleep'): AcpLiveTool(
            sessionId: 'both',
            status: 'in_progress',
            title: 'sleep 12',
          ),
        },
      );
      final items = acpOngoingActivity(
        state,
        mapAcpSessionTimeline(state),
        const [],
      );
      final rows = {for (final item in items) item.title: item};
      expect(
        rows['probe subagent']?.detail,
        'Subagent · general-purpose · Running',
      );
      expect(rows['probe subagent']?.stop, p.AcpSubagentStop.available);
      expect(rows['probe subagent']?.sessionId, 'both');
      expect(rows['probe subagent']?.target, isA<AcpActivityEntryTarget>());
      expect(rows['Explore']?.detail, 'Subagent · Running');
      expect(rows['Explore']?.stop, p.AcpSubagentStop.unavailable);
      expect(rows['Subagent']?.detail, 'Needs input');
      expect(rows['Subagent']?.stop, p.AcpSubagentStop.stopping);
      // A tool running inside a subagent is owned by its name.
      expect(rows['sleep 12']?.detail, 'probe subagent · Running');
      expect(rows['sleep 12']?.stop, p.AcpSubagentStop.unavailable);

      final single = _session(
        builder.snapshot(),
        children: {'both': _live('running')},
      );
      expect(
        acpActivitySummary(
          acpOngoingActivity(single, mapAcpSessionTimeline(single), const []),
        ),
        'probe subagent is running',
      );
      final stopping = single.copyWith(
        childStates: {'both': _live('running', stopping: true)},
      );
      expect(
        acpActivitySummary(
          acpOngoingActivity(
            stopping,
            mapAcpSessionTimeline(stopping),
            const [],
          ),
        ),
        'probe subagent is stopping',
      );
    });

    test('session content becomes links named by the parent, never by id', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'both',
            'title': 'probe subagent',
            'description': 'general-purpose',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'bare',
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'send',
            'title': 'SendMessage',
            'status': 'completed',
            'content': [
              {'type': 'session', 'sessionId': 'both'},
              {'type': 'session', 'sessionId': 'both'},
              {'type': 'session', 'sessionId': 'bare'},
              {'type': 'session', 'sessionId': 'evicted'},
              {'type': 'session', 'sessionId': 'root'},
              {'type': 'session', 'sessionId': 'stranger'},
              {'type': 'session', 'sessionId': ''},
            ],
          }),
        );
      final state = _session(
        builder.snapshot(),
        children: {
          'both': _live('running'),
          'evicted': _live('idle', description: 'Explore'),
        },
      );
      final tool = mapAcpSessionTimeline(state)
          .whereType<p.AcpToolCallEntry>()
          .single
          .toolCall;
      expect(tool.sessionLinks, const [
        p.AcpSessionLink(
          sessionId: 'both',
          title: 'probe subagent',
          role: 'general-purpose',
          liveState: 'running',
          isSubagent: true,
          agentLabel: 'Claude',
          agentProviderId: 'claude',
        ),
        p.AcpSessionLink(
          sessionId: 'bare',
          isSubagent: true,
          agentLabel: 'Claude',
          agentProviderId: 'claude',
        ),
        p.AcpSessionLink(
          sessionId: 'evicted',
          title: 'Explore',
          liveState: 'idle',
          isSubagent: true,
          agentLabel: 'Claude',
          agentProviderId: 'claude',
        ),
        p.AcpSessionLink(sessionId: 'root', title: 'Main agent'),
        p.AcpSessionLink(sessionId: 'stranger'),
      ]);
      expect(tool.rawOutput, isNull);
    });

    test('a parse keeps session references typed and drops empty ids', () {
      final content = AcpToolCallUpdate.fromJson({
        'sessionUpdate': 'tool_call_update',
        'toolCallId': 't',
        'content': [
          {
            'type': 'session',
            'sessionId': 'child',
            '_meta': {'k': 1},
          },
          {'type': 'session'},
        ],
      }).content!;
      expect(content.first, isA<AcpToolSessionReference>());
      expect((content.first as AcpToolSessionReference).sessionId, 'child');
      expect(content.first.meta, {'k': 1});
      expect(content.last, isA<AcpUnknownToolContent>());
    });

    test('previews prefix child lines with the subagent name', () {
      for (final (fields, prefix) in [
        ({'title': 'probe subagent'}, 'probe subagent · '),
        ({'description': 'Explore'}, 'Explore · '),
        (<String, Object?>{}, 'Subagent · '),
      ]) {
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child',
              ...fields,
            }),
          )
          ..apply(
            const AcpToolCallUpdate(
              toolCallId: 'read',
              title: 'Read notes',
              status: AcpToolStatus.completed,
            ),
            childSessionId: 'child',
          );
        expect(
          buildAcpConversationPreview(
            mapAcpSessionTimeline(_session(builder.snapshot())),
          ),
          contains('${prefix}Tool: Read notes'),
        );
      }
    });

    test('a nested launch after its output still owns it when the outer launch is missing', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(toolCallId: 'read', title: 'Read notes'),
          childSessionId: 'inner',
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Main reply'},
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'inner',
            'title': 'Worker',
          }),
          childSessionId: 'outer',
        );
      final rows = mapAcpSessionTimeline(_session(builder.snapshot()));
      expect(rows, hasLength(2));
      expect(rows.last, isA<p.AcpAssistantMessageEntry>());
      final outer = rows.first as p.AcpSubagentTranscriptEntry;
      expect(
        outer.anchorEntryId,
        acpPresentationEntryId(builder.snapshot().entries.first),
      );
      expect(outer.sessionId, 'outer');
      final worker = outer.entries.single as p.AcpSubagentTranscriptEntry;
      expect(worker.title, 'Worker');
      expect(worker.entries.single, isA<p.AcpToolCallEntry>());
    });

    test('finds a child announcement, including a nested one', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'outer',
            'title': 'Coordinator',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'inner',
            'title': 'Worker',
          }),
          childSessionId: 'outer',
        );
      final entries = mapAcpSessionTimeline(_session(builder.snapshot()));
      final outer = acpSubagentEntryTarget(entries, 'outer')!;
      final inner = acpSubagentEntryTarget(entries, 'inner')!;
      expect(outer.index, 0);
      expect(inner.index, 0);
      final owner = (entries.single as p.AcpSubagentTranscriptEntry).owner!;
      expect(outer.id, owner.id);
      expect(inner.id, isNot(owner.id));
      expect(acpSubagentEntryTarget(entries, 'missing'), isNull);
    });

    test(
      'trimmed subagent launches leave their rows inline as replies stream',
      () {
        final builder = AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntries: 6),
        );
        for (final id in ['audit', 'build']) {
          builder.apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': id,
              'title': id,
            }),
          );
        }
        void chunk(String id, String text, {String? child}) => builder.apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': id,
            'content': {'type': 'text', 'text': text},
          }),
          childSessionId: child,
        );

        // Only the two launch records fall out of the live timeline.
        chunk('start', 'Starting');
        chunk('check', 'Checking', child: 'audit');
        chunk('progress', 'Waiting');
        chunk('compile', 'Compiling', child: 'build');
        chunk('done', 'Checked', child: 'audit');
        void expectReply(String reply) {
          final state = _session(
            builder.snapshot(),
            children: {'audit': _live('idle'), 'build': _live('running')},
          ).copyWith(promptStatus: AcpPromptStatus.streaming);
          final rows = mapAcpSessionTimeline(state);
          expect(rows, [
            isA<p.AcpAssistantMessageEntry>(),
            isA<p.AcpSubagentTranscriptEntry>()
                .having((a) => a.title, 'title', 'audit')
                .having((a) => a.entries, 'entries', hasLength(2)),
            isA<p.AcpAssistantMessageEntry>(),
            isA<p.AcpSubagentTranscriptEntry>().having(
              (a) => a.title,
              'title',
              'build',
            ),
            isA<p.AcpAssistantMessageEntry>()
                .having((m) => m.markdown, 'markdown', reply)
                .having((m) => m.status, 'status', p.AcpStreamStatus.streaming),
          ]);
          expect(acpOngoingSubagents(state, rows).single.title, 'build');
        }

        chunk('reply', 'Here');
        expectReply('Here');
        chunk('reply', ' are the results');
        expectReply('Here are the results');
      },
    );

    test('trimmed subagents keep their names in orphans, switcher, messages '
        'and session links', () {
      final builder =
          AcpTimelineBuilder(limits: const AcpTimelineLimits(maxEntries: 3))
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'trimmed',
                'title': 'Audit auth',
                'description': 'Explore',
              }),
            )
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'agent_message_chunk',
                'messageId': 'child-msg',
                'content': {'type': 'text', 'text': 'Checked routes'},
              }),
              childSessionId: 'trimmed',
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'session_message',
                'messageId': 'handoff',
                'senderSessionId': 'root',
                'recipientSessionId': 'trimmed',
                'content': [
                  {'type': 'text', 'text': 'Check auth'},
                ],
              }),
            )
            ..apply(
              AcpToolCallUpdate.fromJson({
                'sessionUpdate': 'tool_call',
                'toolCallId': 'wait',
                'title': 'Wait',
                'status': 'completed',
                'content': [
                  {'type': 'session', 'sessionId': 'trimmed'},
                ],
              }),
            );
      // Launch record was evicted; state.childStates has only a state-only
      // entry without title/description.
      final state = _session(
        builder.snapshot(),
        children: {'trimmed': _live('idle', canCancel: false)},
      );
      final mapped = mapAcpSessionTimeline(state);
      final orphan = mapped.whereType<p.AcpSubagentTranscriptEntry>().single;
      expect(orphan.title, 'Audit auth');
      expect(orphan.description, 'Explore');
      expect((orphan.owner! as p.AcpStatusEntry).detail, 'Idle · Explore');
      final message = mapped.whereType<p.AcpStatusEntry>().single;
      expect(message.message, 'Main agent → Audit auth');
      final tool = mapped.whereType<p.AcpToolCallEntry>().single.toolCall;
      expect(tool.sessionLinks.single.title, 'Audit auth');
      expect(tool.sessionLinks.single.role, 'Explore');

      // When every child entry is trimmed too, acpSessionSubagents still uses
      // the remembered label from timeline.childLabels.
      final emptyEntriesState = _session(
        AcpTimeline(childLabels: builder.snapshot().childLabels),
        children: {'trimmed': _live('idle', canCancel: false)},
      );
      final retained = acpSessionSubagents(
        emptyEntriesState,
        mapAcpSessionTimeline(emptyEntriesState),
      );
      expect(retained.single.title, 'Audit auth');
      expect(retained.single.description, 'Explore');
    });

    test('subagent transcript entries expose descriptions only when distinct '
        'from the title', () {
      final timeline = _announced({
        'with-summary': {'title': 'Codex', 'description': 'Review calc.py'},
        'same': {'title': 'Scout', 'description': 'Scout'},
        'description-only': {'description': 'Audit auth'},
        'title-only': {'title': 'Codex · Review calc.py'},
        'bare': {},
      });
      final entries = mapAcpSessionTimeline(_session(timeline))
          .whereType<p.AcpSubagentTranscriptEntry>()
          .toList();
      final byId = {for (final entry in entries) entry.sessionId: entry};
      expect(byId['with-summary']?.title, 'Codex');
      expect(byId['with-summary']?.description, 'Review calc.py');
      expect(byId['same']?.title, 'Scout');
      expect(byId['same']?.description, isNull);
      expect(byId['description-only']?.title, 'Audit auth');
      expect(byId['description-only']?.description, isNull);
      expect(byId['title-only']?.title, 'Codex · Review calc.py');
      expect(byId['title-only']?.description, isNull);
      expect(byId['bare']?.title, 'Subagent');
      expect(byId['bare']?.description, isNull);
    });

    test('buildAcpOngoingActivityTree nests tools, decisions, background work, '
        'terminals, and child subagents under their owning agent', () {
      final now = DateTime(2026, 12, 5, 7, 34);
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'claude',
            'title': 'Claude Code',
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'posix',
            'title': 'cd /repo && rg posix',
            'kind': 'execute',
            'status': 'pending',
            'rawInput': {
              'description': 'Locate POSIX helper functions',
              'command': 'cd /repo && rg posix',
            },
          }),
          childSessionId: 'claude',
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'term-call',
            'title': 'flutter test',
            'kind': 'execute',
            'status': 'in_progress',
            'rawInput': {'description': 'Run unit tests'},
            'content': [
              {'type': 'terminal', 'terminalId': 't1'},
            ],
          }),
          childSessionId: 'claude',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'verifier',
            'title': 'Verifier',
          }),
          childSessionId: 'claude',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'codex',
            'title': 'Codex',
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'push',
            'title': 'git push',
            'kind': 'execute',
            'status': 'pending',
            'rawInput': {'description': 'Push branch'},
          }),
          childSessionId: 'codex',
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'legacy-agent',
            'title': 'Legacy worker',
            'kind': 'other',
            'status': 'in_progress',
            '_meta': {
              'claudeCode': {'toolName': 'Agent'},
            },
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'legacy-step',
            'title': 'grep lib/',
            'kind': 'search',
            'status': 'in_progress',
            '_meta': {
              'claudeCode': {'parentToolUseId': 'legacy-agent'},
            },
          }),
        );

      final state = _session(
        builder.snapshot(),
        children: {
          'claude': _live('running'),
          'verifier': _live('running'),
          'codex': _live('requires_action'),
        },
        tools: {
          acpScopedToolId('claude', 'posix'): AcpLiveTool(
            sessionId: 'claude',
            status: 'pending',
            title: 'Locate POSIX helper functions',
          ),
          acpScopedToolId('claude', 'term-call'): AcpLiveTool(
            sessionId: 'claude',
            status: 'in_progress',
            title: 'Run unit tests',
            terminalIds: const ['t1'],
          ),
          'legacy-agent': AcpLiveTool(
            sessionId: 'root',
            status: 'in_progress',
            title: 'Legacy worker',
          ),
          'legacy-step': AcpLiveTool(
            sessionId: 'root',
            status: 'in_progress',
            title: 'grep lib/',
          ),
          'root-tool': AcpLiveTool(
            sessionId: 'root',
            status: 'in_progress',
            title: 'Check git status',
          ),
        },
        pendingPermissions: [
          AcpPendingPermission(
            requestKey: 'req-codex',
            sessionId: 'codex',
            toolCallId: acpScopedToolId('codex', 'push'),
            title: 'git push',
            options: const [],
            requestedAt: now,
          ),
          AcpPendingPermission(
            requestKey: 'req-root',
            sessionId: 'root',
            toolCallId: 'root-perm',
            title: 'Approve deploy',
            options: const [],
            requestedAt: now,
          ),
        ],
        backgroundWork: AcpBackgroundWork(
          watches: {
            acpScopedToolId('verifier', 'watch-1'): AcpLiveBackgroundWatch(
              sessionId: 'verifier',
              taskId: 'mon-1',
              description: 'CI run',
              startedAt: now,
            ),
          },
        ),
      );
      final entries = mapAcpSessionTimeline(state);
      final agents = acpSessionSubagents(state, entries);
      final items = acpOngoingActivity(state, entries, const [
        (sessionId: 'claude', terminalId: 't1', command: 'flutter test'),
      ]);
      final tree = buildAcpOngoingActivityTree(items: items, agents: agents);

      // Root decision stays at top; root work stays outside subagent trees.
      expect(tree.rootDecisions.map((i) => i.title), ['Approve deploy']);
      expect(tree.rootWork.map((i) => i.title), ['Check git status']);

      // Codex has a pending permission so it is promoted ahead of Claude Code.
      expect(tree.agents.map((node) => node.agent.title), [
        'Codex',
        'Claude Code',
        'Legacy worker',
      ]);
      expect(tree.agents[0].needsInput, isTrue);
      expect(tree.agents[0].items.map((i) => (i.title, i.phase)), [
        ('Push branch', AcpActivityPhase.needsInput),
      ]);

      // Claude Code carries its running terminal before its queued tool, plus
      // its nested child subagent Verifier (which carries its own monitor).
      final claudeNode = tree.agents[1];
      expect(claudeNode.items.map((i) => (i.title, i.phase, i.subtitle)), [
        ('Run unit tests', AcpActivityPhase.running, 'flutter test'),
        (
          'Locate POSIX helper functions',
          AcpActivityPhase.queued,
          'cd /repo && rg posix',
        ),
      ]);
      expect(claudeNode.items.last.toolKind, p.AcpToolKind.execute);
      expect(claudeNode.items.last.subtitleIsMono, isTrue);
      expect(claudeNode.subagents.map((n) => n.agent.title), ['Verifier']);
      expect(claudeNode.subagents.single.items.map((i) => i.title), [
        'Watching: CI run',
      ]);

      // Legacy tool-launched subagent nests its parentToolCallId child tool.
      final legacyNode = tree.agents[2];
      expect(legacyNode.items.map((i) => i.title), ['grep lib/']);
    });

    test('links a message to its row in the subagent at the other end', () {
      final builder = AcpTimelineBuilder();
      void message(
        String id,
        Map<String, Object?> fields, {
        String? scope,
        String? text = 'Hi',
      }) => builder.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'session_message',
          'messageId': id,
          ...fields,
          if (text != null)
            'content': [
              {'type': 'text', 'text': text},
            ],
        }),
        childSessionId: scope,
      );
      p.AcpLinkedMessage? link(String text, [String? scope]) {
        final mapped = mapAcpSessionTimeline(_session(builder.snapshot()));
        final entries = scope == null
            ? mapped
            : p
                  .acpSubagents(mapped)
                  .singleWhere((agent) => agent.sessionId == scope)
                  .entries;
        return entries
            .whereType<p.AcpStatusEntry>()
            .singleWhere((entry) => entry.body?.markdown == text)
            .linkedMessage;
      }

      for (final (id, parent) in [('coord', null), ('worker', 'coord')]) {
        builder.apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': id,
            'title': id == 'coord' ? 'Coordinator' : 'Worker',
          }),
          childSessionId: parent,
        );
      }
      const toCoord = {
        'senderSessionId': 'root',
        'recipientSessionId': 'coord',
      };
      const fromCoord = {
        'senderSessionId': 'coord',
        'recipientSessionId': 'root',
      };

      // The link may name a row that has not arrived.
      message('out', {...toCoord, 'recipientMessageId': 'in'}, text: 'Task');
      expect(link('Task'), isNull);
      message('in', toCoord, scope: 'coord', text: 'Task');
      expect(link('Task')!.sessionName, 'Coordinator');
      final coord = p
          .acpSubagents(mapAcpSessionTimeline(_session(builder.snapshot())))
          .singleWhere((agent) => agent.sessionId == 'coord');
      expect(link('Task')!.groupId, coord.launchToolCallId);
      expect(
        coord.windowEntries.map((entry) => entry.id),
        contains(link('Task')!.entryId),
      );

      // An answer links the other way, once a later update says so. Its copy
      // in the subagent points at the main chat, which is a Back away.
      message(
        'answer',
        {...fromCoord, 'recipientMessageId': 'answer-in'},
        scope: 'coord',
        text: 'Done',
      );
      message('answer-in', fromCoord, text: 'Done');
      expect(link('Done'), isNull);
      message('answer-in', {'senderMessageId': 'answer'}, text: null);
      expect(link('Done')!.groupId, coord.launchToolCallId);
      expect(link('Done', 'coord'), isNull);

      // Between a subagent and its own subagent.
      const toWorker = {
        'senderSessionId': 'coord',
        'recipientSessionId': 'worker',
      };
      message('w-in', toWorker, scope: 'worker', text: 'Subtask');
      message(
        'w-out',
        {...toWorker, 'recipientMessageId': 'w-in'},
        scope: 'coord',
        text: 'Subtask',
      );
      expect(link('Subtask', 'coord')!.sessionName, 'Worker');

      // null takes a link back.
      message('answer-in', {'senderMessageId': null}, text: null);
      expect(link('Done'), isNull);
    });

    test('incoming child session_message renders as the first prompt while '
        'keeping outgoing messages and grandchild replies as status entries', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'coord',
            'title': 'Coordinator',
            'description': 'general-purpose',
          }),
        )
        // Parent-side outgoing view stays a status entry in root chat.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'launch-coord',
            'senderSessionId': 'root',
            'recipientSessionId': 'coord',
            'content': [
              {'type': 'text', 'text': 'Audit the router'},
            ],
          }),
        )
        // Child-side incoming view (unlinked first, like Codex) becomes prompt.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'launch-coord',
            'recipientSessionId': 'coord',
            'content': [
              {'type': 'text', 'text': 'Audit the router'},
              {
                'type': 'resource_link',
                'name': 'router.dart',
                'uri': 'file:///repo/lib/app/router.dart',
              },
            ],
          }),
          childSessionId: 'coord',
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Delegating to Worker'},
          }),
          childSessionId: 'coord',
        )
        // Nested grandchild launched by Coordinator.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'worker',
            'title': 'Worker',
          }),
          childSessionId: 'coord',
        )
        // Outgoing message from Coordinator to Worker stays status on coord.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'launch-worker',
            'senderSessionId': 'coord',
            'recipientSessionId': 'worker',
            'content': [
              {'type': 'text', 'text': 'Check auth redirect'},
            ],
          }),
          childSessionId: 'coord',
        )
        // Incoming message on Worker becomes Worker's first prompt.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'launch-worker',
            'senderSessionId': 'coord',
            'recipientSessionId': 'worker',
            'content': [
              {'type': 'text', 'text': 'Check auth redirect'},
            ],
          }),
          childSessionId: 'worker',
        )
        // Outgoing handback from Worker to Coordinator stays status on worker.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'reply-worker',
            'senderSessionId': 'worker',
            'recipientSessionId': 'coord',
            'content': [
              {'type': 'text', 'text': 'Redirect looks safe'},
            ],
          }),
          childSessionId: 'worker',
        )
        // Grandchild reply arriving on Coordinator stays status (not a prompt).
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'reply-worker',
            'senderSessionId': 'worker',
            'recipientSessionId': 'coord',
            'content': [
              {'type': 'text', 'text': 'Redirect looks safe'},
            ],
          }),
          childSessionId: 'coord',
        );

      final mapped = mapAcpSessionTimeline(_session(builder.snapshot()));
      expect(
        mapped.whereType<p.AcpStatusEntry>().single.message,
        'Main agent → Coordinator',
      );

      final coord = mapped.whereType<p.AcpSubagentTranscriptEntry>().single;
      expect(coord.entries.first, isA<p.AcpUserPromptEntry>());
      final coordPrompt = coord.entries.first as p.AcpUserPromptEntry;
      expect(coordPrompt.parts, hasLength(2));
      expect((coordPrompt.parts[0] as p.AcpTextPart).text, 'Audit the router');
      expect(
        (coordPrompt.parts[1] as p.AcpResourcePart).resource.name,
        'router.dart',
      );
      expect(coord.entries.whereType<p.AcpUserPromptEntry>(), hasLength(1));
      expect(
        coord.entries.whereType<p.AcpStatusEntry>().map((e) => e.message),
        ['Coordinator → Worker', 'Worker → Coordinator'],
      );

      final worker = coord.entries
          .whereType<p.AcpSubagentTranscriptEntry>()
          .single;
      expect(worker.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((worker.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'Check auth redirect',
      );
      expect(
        worker.entries.whereType<p.AcpStatusEntry>().single.message,
        'Worker → Coordinator',
      );
    });

    test('falls back to parent outgoing session_message until incoming arrives '
        'without duplicating', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'scout',
            'title': 'Scout',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'out-1',
            'senderSessionId': 'root',
            'recipientSessionId': 'scout',
            'content': [
              {'type': 'text', 'text': 'Inspect reconnect logic'},
            ],
          }),
        );

      final beforeIncoming = mapAcpSessionTimeline(_session(builder.snapshot()))
          .whereType<p.AcpSubagentTranscriptEntry>()
          .single;
      expect(beforeIncoming.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((beforeIncoming.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'Inspect reconnect logic',
      );

      builder.apply(
        AcpActivityUpdate({
          'sessionUpdate': 'session_message',
          'messageId': 'in-1',
          'senderSessionId': 'root',
          'recipientSessionId': 'scout',
          'content': [
            {'type': 'text', 'text': 'Inspect reconnect logic'},
          ],
        }),
        childSessionId: 'scout',
      );
      final afterIncoming = mapAcpSessionTimeline(_session(builder.snapshot()))
          .whereType<p.AcpSubagentTranscriptEntry>()
          .single;
      expect(
        afterIncoming.entries.whereType<p.AcpUserPromptEntry>(),
        hasLength(1),
      );
    });

    test('preserves initial parent outgoing session_message when a different '
        'incoming follow-up arrives before the child replies, without hoisting '
        'later parent outgoing messages', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'scout',
            'title': 'Scout',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'out-initial',
            'senderSessionId': 'root',
            'recipientSessionId': 'scout',
            'content': [
              {'type': 'text', 'text': 'Audit the router'},
            ],
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'in-followup',
            'senderSessionId': 'root',
            'recipientSessionId': 'scout',
            'content': [
              {'type': 'text', 'text': 'Also check deep links'},
            ],
          }),
          childSessionId: 'scout',
        )
        // A child that already received its own initial prompt must not hoist
        // a later parent-outgoing follow-up ahead of it.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child-prompt-first',
            'title': 'Direct Scout',
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': 'Initial child prompt'},
          }),
          childSessionId: 'child-prompt-first',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'late-followup-only',
            'senderSessionId': 'root',
            'recipientSessionId': 'child-prompt-first',
            'content': [
              {'type': 'text', 'text': 'Later steering note'},
            ],
          }),
        )
        // A child with no initial prompt that already started replying must
        // not hoist a later parent-outgoing follow-up above its reply.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'replied-first',
            'title': 'Quiet Worker',
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Already working'},
          }),
          childSessionId: 'replied-first',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'late-steer-after-reply',
            'senderSessionId': 'root',
            'recipientSessionId': 'replied-first',
            'content': [
              {'type': 'text', 'text': 'Also check timeouts'},
            ],
          }),
        );

      final mapped = mapAcpSessionTimeline(_session(builder.snapshot()));
      final byId = {
        for (final agent in mapped.whereType<p.AcpSubagentTranscriptEntry>())
          agent.sessionId: agent,
      };

      final scoutPrompts = byId['scout']!.entries
          .whereType<p.AcpUserPromptEntry>()
          .map((e) => (e.parts.single as p.AcpTextPart).text)
          .toList();
      expect(scoutPrompts, ['Audit the router', 'Also check deep links']);

      final directScoutPrompts = byId['child-prompt-first']!.entries
          .whereType<p.AcpUserPromptEntry>()
          .map((e) => (e.parts.single as p.AcpTextPart).text)
          .toList();
      expect(directScoutPrompts, ['Initial child prompt']);

      final repliedFirst = byId['replied-first']!;
      expect(repliedFirst.entries, hasLength(1));
      expect(repliedFirst.entries.single, isA<p.AcpAssistantMessageEntry>());
    });

    test('synthesizes initial prompts for Copilot, tool-launched, '
        'session-referenced, and direct subagent_update prompts', () {
      final builder = AcpTimelineBuilder()
        // 1. Copilot CLI synthetic child correlated with parent task tool_call.
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'tc-copilot',
            'title': 'Explore widgets',
            'status': 'in_progress',
            'rawInput': {
              'agent_type': 'explore',
              'description': 'Explore widgets',
              'prompt': 'List every subagent widget under lib/',
            },
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'copilot-task:tc-copilot',
            'title': 'Explore Agent',
            'description': 'Explore widgets',
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Found three widgets'},
          }),
          childSessionId: 'copilot-task:tc-copilot',
        )
        // 2. Legacy tool-launched subagent with capital-P Prompt (Antigravity).
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'legacy-launch',
            'title': 'invoke_subagent',
            'status': 'in_progress',
            'rawInput': {
              'Role': 'Codebase Researcher',
              'Prompt': 'Trace every caller of windowEntries',
            },
            '_meta': {'subagent': true},
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Traced four callers'},
            '_meta': {'parentToolCallId': 'legacy-launch'},
          }),
        )
        // 3. Session-referenced launch tool with Codex items array; follow-up
        //    SendMessage on a child without a launch prompt is ignored.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'codex-child',
            'title': 'Reviewer',
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'spawn-codex',
            'title': 'spawn_agent',
            'status': 'completed',
            'rawInput': {
              'items': [
                {'type': 'text', 'text': 'Review calc.py'},
              ],
            },
            'content': [
              {'type': 'session', 'sessionId': 'codex-child'},
            ],
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'send-only-child',
            'title': 'Helper',
          }),
        )
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'send-1',
            'title': 'SendMessage',
            'status': 'completed',
            'rawInput': {'to': 'send-only-child', 'message': 'Follow-up'},
            'content': [
              {'type': 'session', 'sessionId': 'send-only-child'},
            ],
          }),
        )
        // 4. Direct prompt carried on subagent_update.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'direct-child',
            'title': 'Direct Worker',
            'prompt': 'Run targeted unit tests',
          }),
        );

      final firstSnapshot = builder.snapshot();
      final mapped = mapAcpSessionTimeline(_session(firstSnapshot));
      final byId = {
        for (final agent in mapped.whereType<p.AcpSubagentTranscriptEntry>())
          agent.launchToolCallId: agent,
      };

      final copilot = byId[acpChildGroup('copilot-task:tc-copilot')]!;
      expect(copilot.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((copilot.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'List every subagent widget under lib/',
      );
      expect(copilot.entries[1], isA<p.AcpAssistantMessageEntry>());

      final legacy = byId['legacy-launch']!;
      expect(legacy.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((legacy.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'Trace every caller of windowEntries',
      );
      expect(legacy.entries[1], isA<p.AcpAssistantMessageEntry>());

      final codexChild = byId[acpChildGroup('codex-child')]!;
      expect(codexChild.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((codexChild.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'Review calc.py',
      );

      final sendOnly = byId[acpChildGroup('send-only-child')]!;
      expect(sendOnly.entries.whereType<p.AcpUserPromptEntry>(), isEmpty);

      final directChild = byId[acpChildGroup('direct-child')]!;
      expect(directChild.entries.first, isA<p.AcpUserPromptEntry>());
      expect(
        ((directChild.entries.first as p.AcpUserPromptEntry).parts.single
                as p.AcpTextPart)
            .text,
        'Run targeted unit tests',
      );

      // Re-mapping after a streamed chunk preserves fallback prompt identity.
      builder.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': ' and checked tests'},
        }),
        childSessionId: 'copilot-task:tc-copilot',
      );
      final remappedCopilot =
          mapAcpSessionTimeline(
            _session(builder.snapshot()),
          ).whereType<p.AcpSubagentTranscriptEntry>().firstWhere(
            (a) =>
                a.launchToolCallId == acpChildGroup('copilot-task:tc-copilot'),
          );
      expect(
        identical(remappedCopilot.entries.first, copilot.entries.first),
        isTrue,
      );
    });

    test('truncating an oversized subagent_update prompt keeps title and '
        'description intact', () {
      final builder =
          AcpTimelineBuilder(
            limits: const AcpTimelineLimits(maxEntryBytes: 256),
          )..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'big',
              'title': 'Audit auth',
              'description': 'Explore',
              'prompt': 'x' * 2000,
            }),
          );
      final snapshot = builder.snapshot();
      expect(snapshot.overflowed, isTrue);
      final record = snapshot.entries.single as AcpActivityRecord;
      expect(record.fields['title'], 'Audit auth');
      expect(record.fields['description'], 'Explore');
      expect((record.fields['prompt']! as String).length, lessThan(2000));

      // When the limit cannot even fit the truncation marker, drop only the
      // prompt while preserving title and description.
      final tightBuilder =
          AcpTimelineBuilder(limits: const AcpTimelineLimits(maxEntryBytes: 80))
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'tight',
                'title': 'Audit auth',
                'description': 'Explore',
                'prompt': 'x' * 2000,
              }),
            );
      final tightSnapshot = tightBuilder.snapshot();
      expect(tightSnapshot.overflowed, isTrue);
      final tightRecord = tightSnapshot.entries.single as AcpActivityRecord;
      expect(tightRecord.fields['title'], 'Audit auth');
      expect(tightRecord.fields['description'], 'Explore');
      expect(tightRecord.fields.containsKey('prompt'), isFalse);
    });

    test('preserves initial prompt when a follow-up message arrives later and '
        'keeps sibling peer messages as status entries', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'tc-follow',
            'title': 'Audit router',
            'status': 'in_progress',
            'rawInput': {'prompt': 'Check router auth guards'},
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'copilot-task:tc-follow',
            'title': 'Scout',
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Checked initial guards.'},
          }),
          childSessionId: 'copilot-task:tc-follow',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'steer-1',
            'senderSessionId': 'root',
            'recipientSessionId': 'copilot-task:tc-follow',
            'content': [
              {'type': 'text', 'text': 'Also check deep links'},
            ],
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'steer-1',
            'senderSessionId': 'root',
            'recipientSessionId': 'copilot-task:tc-follow',
            'content': [
              {'type': 'text', 'text': 'Also check deep links'},
            ],
          }),
          childSessionId: 'copilot-task:tc-follow',
        )
        // A different incoming follow-up arriving before the child's first
        // reply or tool call must not suppress the rawInput launch prompt.
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'tc-early',
            'title': 'Audit guards',
            'status': 'in_progress',
            'rawInput': {'prompt': 'Check router auth guards'},
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'copilot-task:tc-early',
            'title': 'Early Scout',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'early-steer',
            'senderSessionId': 'root',
            'recipientSessionId': 'copilot-task:tc-early',
            'content': [
              {'type': 'text', 'text': 'Also check deep links'},
            ],
          }),
          childSessionId: 'copilot-task:tc-early',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'peer',
            'title': 'Peer',
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'peer-msg',
            'senderSessionId': 'peer',
            'recipientSessionId': 'copilot-task:tc-follow',
            'content': [
              {'type': 'text', 'text': 'Heads up on route table'},
            ],
          }),
          childSessionId: 'copilot-task:tc-follow',
        )
        // A child without an initial prompt that only gets a later follow-up
        // (both parent-outgoing and child-incoming) does not duplicate it at 0.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'late-only',
            'title': 'Late Worker',
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Started working'},
          }),
          childSessionId: 'late-only',
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'late-out',
            'senderSessionId': 'root',
            'recipientSessionId': 'late-only',
            'content': [
              {'type': 'text', 'text': 'Check edge cases too'},
            ],
          }),
        )
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'session_message',
            'messageId': 'late-in',
            'senderSessionId': 'root',
            'recipientSessionId': 'late-only',
            'content': [
              {'type': 'text', 'text': 'Check edge cases too'},
            ],
          }),
          childSessionId: 'late-only',
        );

      final mapped = mapAcpSessionTimeline(_session(builder.snapshot()));
      final byId = {
        for (final agent in mapped.whereType<p.AcpSubagentTranscriptEntry>())
          agent.sessionId: agent,
      };

      final scout = byId['copilot-task:tc-follow']!;
      final scoutPrompts = scout.entries
          .whereType<p.AcpUserPromptEntry>()
          .map((e) => (e.parts.single as p.AcpTextPart).text)
          .toList();
      expect(scout.entries.first, isA<p.AcpUserPromptEntry>());
      expect(scoutPrompts, [
        'Check router auth guards',
        'Also check deep links',
      ]);
      expect(
        scout.entries.whereType<p.AcpStatusEntry>().single.message,
        'Peer → Scout',
      );

      final earlyScout = byId['copilot-task:tc-early']!;
      final earlyPrompts = earlyScout.entries
          .whereType<p.AcpUserPromptEntry>()
          .map((e) => (e.parts.single as p.AcpTextPart).text)
          .toList();
      expect(earlyPrompts, [
        'Check router auth guards',
        'Also check deep links',
      ]);

      final lateOnly = byId['late-only']!;
      expect(lateOnly.entries.first, isA<p.AcpAssistantMessageEntry>());
      expect(lateOnly.entries.whereType<p.AcpUserPromptEntry>(), hasLength(1));
    });

    test('keeps sibling messages as status entries after child announcement '
        'is evicted while still mapping root prompts', () {
      final builder =
          AcpTimelineBuilder(limits: const AcpTimelineLimits(maxEntries: 3))
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'scout',
                'title': 'Scout',
              }),
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'peer',
                'title': 'Peer',
              }),
            )
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Working'},
              }),
              childSessionId: 'scout',
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'session_message',
                'messageId': 'from-peer',
                'senderSessionId': 'peer',
                'recipientSessionId': 'scout',
                'content': [
                  {'type': 'text', 'text': 'Sibling note'},
                ],
              }),
              childSessionId: 'scout',
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'session_message',
                'messageId': 'from-root',
                'senderSessionId': 'root',
                'recipientSessionId': 'scout',
                'content': [
                  {'type': 'text', 'text': 'Root follow-up'},
                ],
              }),
              childSessionId: 'scout',
            );

      final snapshot = builder.snapshot();
      expect(snapshot.overflowed, isTrue);
      expect(
        snapshot.entries.whereType<AcpActivityRecord>().where(
          (r) => r.kind == 'child',
        ),
        isEmpty,
      );

      final mapped = mapAcpSessionTimeline(_session(snapshot));
      final scout = mapped
          .whereType<p.AcpSubagentTranscriptEntry>()
          .singleWhere((agent) => agent.sessionId == 'scout');
      final prompts = scout.entries
          .whereType<p.AcpUserPromptEntry>()
          .map((e) => (e.parts.single as p.AcpTextPart).text)
          .toList();
      expect(prompts, ['Root follow-up']);
      expect(
        scout.entries.whereType<p.AcpStatusEntry>().single.message,
        'Peer → Scout',
      );
    });

    test('formats subagent runtime text, titles, and agent tools', () {
      expect(
        acpSubagentRuntimeText(agentLabel: 'Codex', modelLabel: 'GPT-5.4'),
        'Codex · GPT-5.4',
      );
      expect(acpSubagentRuntimeText(agentLabel: 'Claude Code'), 'Claude Code');
      expect(acpSubagentRuntimeText(modelLabel: 'Haiku 4.5'), 'Haiku 4.5');
      expect(acpSubagentRuntimeText(agentLabel: '  '), isNull);

      expect(
        acpSubagentDisplayTitle('Codex · Review calc.py', agentLabel: 'Codex'),
        'Review calc.py',
      );
      expect(acpSubagentDisplayTitle('Codex', agentLabel: 'Codex'), 'Codex');
      expect(
        acpSubagentDisplayTitle(
          'Claude Code · Review PR #1141',
          agentLabel: 'Claude',
        ),
        'Claude Code · Review PR #1141',
      );

      expect(
        acpSubagentAgentTool(providerId: AcpBuiltinProviderIds.codex),
        AgentLaunchTool.codex,
      );
      expect(
        acpSubagentAgentTool(agentLabel: 'Claude Code'),
        AgentLaunchTool.claudeCode,
      );
    });

    test('resolves agent and model across native, override, handoff, nested, '
        'and trimmed subagents', () {
      final now = DateTime(2026);
      final builder = AcpTimelineBuilder()
        // 1. Native subagent inheriting parent agent and model.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'native-default',
            'title': 'Check tests',
          }),
        )
        // 2. Native tool-launched subagent overriding model via rawInput.
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'agent-call-1',
            'title': 'Explore auth',
            'status': 'in_progress',
            'rawInput': {
              'description': 'Explore auth',
              'model': 'claude-haiku-4-5',
              'prompt': 'Inspect auth',
            },
            '_meta': {'subagent': true},
          }),
        )
        // 3. Native tool-launched subagent with model: "inherit".
        ..apply(
          AcpToolCallUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'agent-call-inherit',
            'title': 'Inherit model task',
            'status': 'in_progress',
            'rawInput': {'model': 'inherit', 'prompt': 'Use parent model'},
            '_meta': {'subagent': true},
          }),
        )
        // 4. Handed-off Codex subagent with explicit monkeyssh runtime meta.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'handoff-12345678-t1',
            'title': 'Codex · Review calc.py',
            '_meta': {
              'monkeyssh': {
                'agent': 'Codex',
                'agentId': 'codex',
                'providerId': AcpBuiltinProviderIds.codex,
                'model': 'GPT-5.4',
              },
            },
          }),
        )
        // 5. Nested child inside the handed-off Codex subagent inherits
        // Codex + GPT-5.4 instead of the root Claude session.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'codex-nested',
            'title': 'Run unit tests',
          }),
          childSessionId: 'handoff-12345678-t1',
        )
        // 6. Handed-off subagent whose model is not yet known must not
        // inherit the root Claude model.
        ..apply(
          AcpActivityUpdate({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'handoff-12345678-t2',
            'title': 'Pi · Audit docs',
            '_meta': {
              'monkeyssh': {
                'agent': 'Pi',
                'agentId': 'pi',
                'providerId': AcpBuiltinProviderIds.pi,
              },
            },
          }),
        );

      final session = AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: 'bridge',
          acpSessionId: 'root',
        ),
        providerLabel: 'Claude Code',
        cwd: '/repo',
        status: AcpConnectionStatus.ready,
        createdAt: now,
        lastActivityAt: now,
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'claude-opus-4-6',
            options: [
              AcpConfigValue(value: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
              AcpConfigValue(
                value: 'claude-haiku-4-5',
                name: 'Claude Haiku 4.5',
              ),
            ],
          ),
        ],
        timeline: builder.snapshot(),
        childStates: {
          'native-default': _live('running'),
          'handoff-12345678-t1': _live('running'),
          'codex-nested': _live('running'),
          'handoff-12345678-t2': _live('running'),
          'trimmed-handoff': _live('running', title: 'Trimmed worker'),
        },
      );

      final entries = mapAcpSessionTimeline(session);
      final byId = {
        for (final agent in acpSessionSubagents(session, entries))
          agent.sessionId ?? agent.launchToolCallId: agent,
      };

      expect(byId['native-default']?.agentLabel, 'Claude Code');
      expect(byId['native-default']?.modelLabel, 'Claude Opus 4.6');

      expect(byId['agent-call-1']?.agentLabel, 'Claude Code');
      expect(byId['agent-call-1']?.modelLabel, 'Claude Haiku 4.5');

      expect(byId['agent-call-inherit']?.agentLabel, 'Claude Code');
      expect(byId['agent-call-inherit']?.modelLabel, 'Claude Opus 4.6');

      expect(byId['handoff-12345678-t1']?.agentLabel, 'Codex');
      expect(
        byId['handoff-12345678-t1']?.agentProviderId,
        AcpBuiltinProviderIds.codex,
      );
      expect(byId['handoff-12345678-t1']?.modelLabel, 'GPT-5.4');

      expect(byId['codex-nested']?.agentLabel, 'Codex');
      expect(byId['codex-nested']?.modelLabel, 'GPT-5.4');

      expect(byId['handoff-12345678-t2']?.agentLabel, 'Pi');
      expect(byId['handoff-12345678-t2']?.modelLabel, isNull);

      expect(byId['trimmed-handoff']?.agentLabel, 'Claude Code');
      expect(byId['trimmed-handoff']?.modelLabel, 'Claude Opus 4.6');
    });

    test('Copilot subagent.started forwards model onto subagent_update', () {
      final bridge = AcpCopilotEventBridge();
      final result = bridge.handleExtensionNotification(
        const AcpExtensionNotification(
          method: kAcpCopilotSessionEventMethod,
          params: {
            'sessionId': 'root',
            'type': 'subagent.started',
            'data': {
              'toolCallId': 'call-1',
              'agentDisplayName': 'Explore',
              'model': 'claude-haiku-4.5',
            },
          },
          raw: <String, Object?>{},
        ),
      );
      final update =
          result.synthesizedUpdates.single.update as AcpActivityUpdate;
      expect(update.fields['model'], 'claude-haiku-4.5');
    });

    test(
      'explicit model: null clears both childRuntimes and activity fields',
      () {
        final now = DateTime(2026);
        // Case 1: Handoff subagent keeps agent metadata while clearing model.
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'handoff-12345678-t1',
              'title': 'Codex · Review',
              '_meta': {
                'monkeyssh': {
                  'agent': 'Codex',
                  'providerId': AcpBuiltinProviderIds.codex,
                  'model': 'GPT-5.4',
                },
              },
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'handoff-12345678-t1',
              'model': null,
            }),
          )
          // Case 2: Native subagent whose only runtime metadata was `model`.
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'native-clear',
              'title': 'Scout',
              'model': 'claude-haiku-4-5',
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'native-clear',
              'model': null,
            }),
          );

        final snapshot = builder.snapshot();
        expect(snapshot.childRuntimes['handoff-12345678-t1']?.agent, 'Codex');
        expect(snapshot.childRuntimes['handoff-12345678-t1']?.model, isNull);
        expect(snapshot.childRuntimes['native-clear'], isNull);
        final records = {
          for (final entry in snapshot.entries.whereType<AcpActivityRecord>())
            entry.id: entry,
        };
        expect(
          records['handoff-12345678-t1']?.fields.containsKey('model'),
          isFalse,
        );
        expect(records['native-clear']?.fields.containsKey('model'), isFalse);

        final session = AcpSessionState(
          key: AcpSessionKey.of(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: 'bridge',
            acpSessionId: 'root',
          ),
          providerLabel: 'Claude Code',
          cwd: '/repo',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
          modelState: const AcpModelState(
            currentModelId: 'claude-opus-4-6',
            availableModels: [
              AcpModelInfo(id: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
              AcpModelInfo(id: 'claude-haiku-4-5', name: 'Claude Haiku 4.5'),
            ],
          ),
          timeline: snapshot,
        );
        final byId = {
          for (final agent in acpSessionSubagents(
            session,
            mapAcpSessionTimeline(session),
          ))
            agent.sessionId!: agent,
        };
        expect(byId['handoff-12345678-t1']?.agentLabel, 'Codex');
        expect(byId['handoff-12345678-t1']?.modelLabel, isNull);
        // After clearing explicit model, native child falls back to parent.
        expect(byId['native-clear']?.modelLabel, 'Claude Opus 4.6');
      },
    );

    test('trimmed nested subagent retains announcing parent association for runtime resolution', () {
      final now = DateTime(2026);
      final builder =
          AcpTimelineBuilder(limits: const AcpTimelineLimits(maxEntries: 2))
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'handoff-codex-1',
                'title': 'Codex · Audit',
                '_meta': {
                  'monkeyssh': {
                    'agent': 'Codex',
                    'providerId': AcpBuiltinProviderIds.codex,
                    'model': 'GPT-5.4',
                  },
                },
              }),
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'nested-worker',
                'title': 'Nested worker',
              }),
              childSessionId: 'handoff-codex-1',
            )
            // Push enough entries to evict both announcements while leaving a
            // live message inside `nested-worker` and a session reference to it.
            ..apply(
              AcpSessionUpdate.fromJson({
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Inspecting diffs'},
              }),
              childSessionId: 'nested-worker',
            )
            ..apply(
              AcpToolCallUpdate.fromJson({
                'sessionUpdate': 'tool_call',
                'toolCallId': 'ref-nested',
                'title': 'Wait on worker',
                'status': 'completed',
                'content': [
                  {'type': 'session', 'sessionId': 'nested-worker'},
                ],
              }),
            );

      final snapshot = builder.snapshot();
      expect(
        snapshot.childRuntimes['nested-worker']?.parentSessionId,
        'handoff-codex-1',
      );

      final session = AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: 'bridge',
          acpSessionId: 'root',
        ),
        providerLabel: 'Claude Code',
        cwd: '/repo',
        status: AcpConnectionStatus.ready,
        createdAt: now,
        lastActivityAt: now,
        modelState: const AcpModelState(
          currentModelId: 'claude-opus-4-6',
          availableModels: [
            AcpModelInfo(id: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
          ],
        ),
        childStates: {'nested-worker': _live('running')},
        timeline: snapshot,
      );

      final mapped = mapAcpSessionTimeline(session);
      final orphan = mapped
          .whereType<p.AcpSubagentTranscriptEntry>()
          .singleWhere((a) => a.sessionId == 'nested-worker');
      expect(orphan.agentLabel, 'Codex');
      expect(orphan.agentProviderId, AcpBuiltinProviderIds.codex);
      expect(orphan.modelLabel, 'GPT-5.4');

      final link = mapped
          .whereType<p.AcpToolCallEntry>()
          .single
          .toolCall
          .sessionLinks
          .single;
      expect(link.agentLabel, 'Codex');
      expect(link.modelLabel, 'GPT-5.4');

      // Also when every entry is trimmed and only childStates/childRuntimes remain.
      final trimmedOnlySession = session.copyWith(
        timeline: AcpTimeline(
          childLabels: snapshot.childLabels,
          childRuntimes: snapshot.childRuntimes,
        ),
      );
      final retained = acpSessionSubagents(
        trimmedOnlySession,
        mapAcpSessionTimeline(trimmedOnlySession),
      ).singleWhere((a) => a.sessionId == 'nested-worker');
      expect(retained.agentLabel, 'Codex');
      expect(retained.modelLabel, 'GPT-5.4');
    });

    test(
      'launch-tool model override takes precedence over stamped defaultModel',
      () {
        final now = DateTime(2026);
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'launch-haiku',
              'title': 'Agent',
              'status': 'completed',
              'rawInput': {'model': 'claude-haiku-4-5', 'prompt': 'Check fast'},
              'content': [
                {'type': 'session', 'sessionId': 'child-haiku'},
              ],
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child-haiku',
              'title': 'Fast scout',
              '_meta': {
                'monkeyssh': {
                  'agent': 'Claude Code',
                  'providerId': AcpBuiltinProviderIds.claudeAgent,
                  'defaultModel': 'Claude Opus 4.6',
                },
              },
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'launch-inherit',
              'title': 'Agent',
              'status': 'completed',
              'rawInput': {'model': 'inherit', 'prompt': 'Deep dive'},
              'content': [
                {'type': 'session', 'sessionId': 'child-inherit'},
              ],
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child-inherit',
              'title': 'Deep scout',
              '_meta': {
                'monkeyssh': {
                  'agent': 'Claude Code',
                  'providerId': AcpBuiltinProviderIds.claudeAgent,
                  'defaultModel': 'Claude Opus 4.6',
                },
              },
            }),
          );

        final session = AcpSessionState(
          key: AcpSessionKey.of(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: 'bridge-claude',
            acpSessionId: 'claude-root',
          ),
          providerLabel: 'Claude Code',
          cwd: '/repo',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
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
                AcpConfigValue(
                  value: 'claude-haiku-4-5',
                  name: 'Claude Haiku 4.5',
                ),
              ],
            ),
          ],
          timeline: builder.snapshot(),
        );

        final byId = {
          for (final agent in acpSessionSubagents(
            session,
            mapAcpSessionTimeline(session),
          ))
            agent.sessionId!: agent,
        };
        expect(byId['child-haiku']?.agentLabel, 'Claude Code');
        expect(byId['child-haiku']?.modelLabel, 'Claude Haiku 4.5');
        expect(byId['child-inherit']?.agentLabel, 'Claude Code');
        expect(byId['child-inherit']?.modelLabel, 'Claude Opus 4.6');
      },
    );

    test(
      'acpOngoingSubagents keeps active subagents and drops finished handoff, '
      'native, historical, and completed legacy subagents while preserving '
      'them in acpSessionSubagents',
      () {
        final now = DateTime(2026, 12, 13, 22);
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'handoff-12345678-t1',
              'title': 'Codex · Running handoff',
              '_meta': {
                'monkeyssh': {
                  'agent': 'Codex',
                  'agentId': 'codex',
                  'providerId': AcpBuiltinProviderIds.codex,
                },
              },
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'handoff-12345678-t2',
              'title': 'Codex · Finished handoff',
              '_meta': {
                'monkeyssh': {
                  'agent': 'Codex',
                  'agentId': 'codex',
                  'providerId': AcpBuiltinProviderIds.codex,
                },
              },
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'native-needs-input',
              'title': 'Blocked worker',
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'historical-child',
              'title': 'Historical worker',
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'legacy-running',
              'title': 'Legacy active',
              'kind': 'other',
              'status': 'in_progress',
              '_meta': {'subagent': true},
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'legacy-done',
              'title': 'Legacy completed',
              'kind': 'other',
              'status': 'completed',
              '_meta': {'subagent': true},
            }),
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'idle-with-watch',
              'title': 'Idle watcher',
            }),
          );

        final state = _session(
          builder.snapshot(),
          children: {
            'handoff-12345678-t1': _live('running'),
            'handoff-12345678-t2': _live('idle', canCancel: false),
            'native-needs-input': _live('requires_action'),
            'idle-with-watch': _live('idle', canCancel: false),
            'trimmed-running': _live('running'),
            'trimmed-idle': _live('idle', canCancel: false),
          },
          tools: {
            // Stale liveTool on an idle handoff child must not keep it active.
            acpScopedToolId('handoff-12345678-t2', 'stale-tool'): AcpLiveTool(
              sessionId: 'handoff-12345678-t2',
              status: 'in_progress',
              title: 'Stale command',
            ),
            'legacy-running': AcpLiveTool(
              sessionId: 'root',
              status: 'in_progress',
              title: 'Legacy active',
            ),
          },
          backgroundWork: AcpBackgroundWork(
            watches: {
              acpScopedToolId(
                'idle-with-watch',
                'watch-1',
              ): AcpLiveBackgroundWatch(
                sessionId: 'idle-with-watch',
                taskId: 'mon-1',
                description: 'CI run',
                startedAt: now,
              ),
            },
          ),
        );

        final entries = mapAcpSessionTimeline(state);
        final items = acpOngoingActivity(state, entries, const []);
        expect(
          items.map((item) => item.title),
          isNot(contains('Stale command')),
        );

        final allAgents = acpSessionSubagents(state, entries);
        expect(
          allAgents.map((agent) => agent.launchToolCallId),
          containsAll([
            acpChildGroup('handoff-12345678-t1'),
            acpChildGroup('handoff-12345678-t2'),
            acpChildGroup('native-needs-input'),
            acpChildGroup('historical-child'),
            'legacy-running',
            'legacy-done',
            acpChildGroup('idle-with-watch'),
            acpChildGroup('trimmed-running'),
            acpChildGroup('trimmed-idle'),
          ]),
        );

        final ongoing = acpOngoingSubagents(state, entries, items: items);
        expect(ongoing.map((agent) => agent.launchToolCallId), [
          acpChildGroup('handoff-12345678-t1'),
          acpChildGroup('native-needs-input'),
          'legacy-running',
          acpChildGroup('idle-with-watch'),
          acpChildGroup('trimmed-running'),
        ]);

        // Disconnected sessions surface no ongoing subagents.
        final disconnected = state.copyWith(attached: false);
        expect(
          acpOngoingSubagents(
            disconnected,
            mapAcpSessionTimeline(disconnected),
            items: acpOngoingActivity(
              disconnected,
              mapAcpSessionTimeline(disconnected),
              const [],
            ),
          ),
          isEmpty,
        );
      },
    );
  });
}
