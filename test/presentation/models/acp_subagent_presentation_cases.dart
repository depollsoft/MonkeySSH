// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_subagent_presentation.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

AcpSessionState _session(
  AcpTimeline timeline, {
  Map<String, AcpChildActivity> children = const {},
  Map<String, AcpLiveTool> tools = const {},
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
        ),
        p.AcpSessionLink(sessionId: 'bare', isSubagent: true),
        p.AcpSessionLink(
          sessionId: 'evicted',
          title: 'Explore',
          liveState: 'idle',
          isSubagent: true,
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
  });
}
