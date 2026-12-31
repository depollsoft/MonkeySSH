// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as d;
import 'package:monkeyssh/domain/models/acp_updates.dart' as d;
import 'package:monkeyssh/presentation/controllers/acp_unread_tracker.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_unread.dart';

import '../../support/fake_acp_session_manager.dart';

d.AcpMessageEntry _user(int order, String text) => d.AcpMessageEntry(
  role: d.AcpMessageRole.user,
  order: order,
  content: [AcpTextContent(text)],
);

d.AcpMessageEntry _agent(int order, String text, {String? parent}) =>
    d.AcpMessageEntry(
      role: d.AcpMessageRole.agent,
      order: order,
      parentToolCallId: parent,
      content: [AcpTextContent(text)],
    );

d.AcpToolCallEntry _tool(
  int order,
  String id, {
  d.AcpToolKind kind = d.AcpToolKind.read,
  d.AcpToolStatus status = d.AcpToolStatus.completed,
  List<String> diffPaths = const [],
  String? parent,
  bool subagent = false,
}) => d.AcpToolCallEntry(
  toolCallId: id,
  order: order,
  title: 'Tool $id',
  toolKind: kind,
  status: status,
  parentToolCallId: parent,
  isSubagent: subagent,
  content: [
    for (final path in diffPaths) d.AcpToolDiff(path: path, newText: 'new'),
  ],
);

d.AcpTimeline _timeline(
  List<d.AcpTimelineEntry> entries, {
  Object? source,
  Set<(Object?, int)> endOf = const {},
  bool overflowed = false,
}) => d.AcpTimeline(
  entries: entries,
  source: source,
  endOf: endOf,
  overflowed: overflowed,
);

AcpUnreadState? _unread(
  AcpLastSeenMarker? marker,
  d.AcpTimeline timeline, {
  Set<String> pending = const <String>{},
  bool error = false,
}) => computeAcpUnreadState(
  marker: marker,
  timeline: timeline,
  entries: mapAcpSessionTimeline(fakeAcpSession(timeline: timeline)),
  pendingRequestIds: pending,
  sessionErrorFingerprint: error ? 1 : null,
);

void registerAcpUnreadTests() {
  group('computeAcpUnreadState', () {
    final source = Object();
    final seen = [_user(0, 'Fix the build'), _agent(1, 'Looking.')];

    test('without a marker there is no divider', () {
      expect(_unread(null, _timeline(seen, source: source)), isNull);
    });

    test('counts each file of a change that covers several', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      d.AcpToolCallEntry call(int order, List<String> paths) =>
          d.AcpToolCallEntry(
            toolCallId: 'call-$order',
            order: order,
            toolKind: d.AcpToolKind.edit,
            status: d.AcpToolStatus.completed,
            content: [
              d.AcpToolDiff(
                path: paths.first,
                newText: '',
                changes: [
                  for (final path in paths)
                    d.AcpDiffChange(operation: 'modify', path: path),
                ],
              ),
            ],
          );
      final timeline = _timeline([
        ...seen,
        call(2, ['a.dart', 'b.dart']),
        call(3, ['b.dart', 'c.dart']),
      ], source: source);
      expect(_unread(marker, timeline)!.digest!.reportedFileChanges, 3);
    });

    test('marks the first new entry and digests what arrived', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline([
        ...seen,
        _tool(2, 'a', kind: d.AcpToolKind.edit, diffPaths: ['lib/a.dart']),
        _tool(
          3,
          'b',
          kind: d.AcpToolKind.edit,
          diffPaths: ['lib/a.dart', 'lib/b.dart'],
        ),
        _tool(
          4,
          'c',
          kind: d.AcpToolKind.execute,
          status: d.AcpToolStatus.failed,
        ),
        _agent(5, 'Done, but tests fail.'),
      ], source: source);
      final state = _unread(marker, timeline, pending: {'r1'}, error: true)!;
      expect(state.dividerEntryIndex, 2);
      expect(state.earlierHistoryUnavailable, isFalse);
      final digest = state.digest!;
      expect(digest.replies, 1);
      expect(digest.toolCalls, {AcpToolKind.edit: 2, AcpToolKind.execute: 1});
      expect(digest.reportedFileChanges, 2);
      expect(digest.pendingRequests, 1);
      expect(digest.sessionError, isTrue);
      expect(digest.failedToolCalls, 1);
      // A failed tool call is part of the agent's work, not an error that
      // needs the user; only the session error is called one.
      expect(
        digest.summary,
        '1 request waiting · 1 error · 1 reply · 3 tool calls (2 edit, 1 run), '
        '1 failed · 2 reported file changes',
      );
      expect(
        digest.summaryWith(toolKinds: false),
        '1 request waiting · 1 error · 1 reply · 3 tool calls, 1 failed · '
        '2 reported file changes',
      );
    });

    test('tells when a prompt was sent from this device since the marker', () {
      final builder = d.AcpTimelineBuilder()
        ..appendLocalUserPrompt(const [AcpTextContent('first')]);
      final marker = AcpLastSeenMarker.of(builder.snapshot())!;
      expect(acpPromptSentSince(marker, builder.snapshot()), isFalse);
      builder.appendLocalUserPrompt(const [AcpTextContent('and now this')]);
      expect(acpPromptSentSince(marker, builder.snapshot()), isTrue);
      // In a rebuilt timeline every local prompt is newer than the marker.
      final rebuilt = d.AcpTimelineBuilder()
        ..appendLocalUserPrompt(const [AcpTextContent('after reload')]);
      expect(acpPromptSentSince(marker, rebuilt.snapshot()), isTrue);
    });

    test('losing only the last seen entry to trimming loses nothing', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline([_agent(2, 'Next')], source: source);
      final state = _unread(marker, timeline)!;
      expect(state.earlierHistoryUnavailable, isFalse);
      expect(state.digest!.partial, isFalse);
    });

    test('a short or empty remembered prefix never guesses', () {
      final rebuilt = _timeline([
        _user(0, 'Run the tests'),
        _agent(1, 'Let me check.'),
        _tool(2, 'a'),
        _agent(3, 'Let me fix that.'),
        _tool(4, 'b'),
        _agent(5, 'Let me run them again.'),
      ], source: Object());
      final short = AcpLastSeenMarker.of(
        _timeline([_user(0, 'Run'), _agent(1, 'Let me')], source: source),
      );
      final state = _unread(short, rebuilt)!;
      expect(state.earlierHistoryUnavailable, isTrue);
      expect(state.digest, isNull);

      final empty = AcpLastSeenMarker.of(
        _timeline([
          _user(0, 'Run'),
          d.AcpMessageEntry(role: d.AcpMessageRole.user, order: 1),
        ], source: source),
      );
      expect(_unread(empty, rebuilt)!.digest, isNull);
    });

    test('of several long matches the nearest to the old position wins', () {
      const repeated = 'Running the full test suite again now.';
      final marker = AcpLastSeenMarker.of(
        _timeline([
          _agent(0, repeated),
          _tool(1, 'x'),
          _agent(2, repeated),
        ], source: source),
      );
      final rebuilt = _timeline([
        _agent(0, repeated),
        _tool(1, 'x'),
        _agent(2, repeated),
        _tool(3, 'y'),
        _agent(4, repeated),
      ], source: Object());
      final state = _unread(marker, rebuilt)!;
      // Remembered as the second such reply, so entries after it are new.
      expect(state.dividerEntryIndex, 3);
    });

    test('reports tools that finished or failed while the user was away', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([
          ...seen,
          _tool(
            2,
            'build',
            kind: d.AcpToolKind.execute,
            status: d.AcpToolStatus.inProgress,
          ),
          _tool(
            3,
            'edit',
            kind: d.AcpToolKind.edit,
            status: d.AcpToolStatus.pending,
          ),
        ], source: source),
      );
      final timeline = _timeline([
        ...seen,
        _tool(
          2,
          'build',
          kind: d.AcpToolKind.execute,
          status: d.AcpToolStatus.failed,
        ),
        _tool(3, 'edit', kind: d.AcpToolKind.edit, diffPaths: ['lib/a.dart']),
      ], source: source);
      final state = _unread(marker, timeline)!;
      expect(state.dividerEntryIndex, 2);
      expect(state.digest!.failedToolCalls, 1);
      expect(state.digest!.sessionError, isFalse);
      expect(state.digest!.reportedFileChanges, 1);
      expect(state.digest!.toolCallCount, 2);
    });

    test('counts reply turns, not message pieces or subagent chatter', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline([
        ...seen,
        _agent(2, 'Starting.'),
        _tool(3, 'read'),
        _agent(4, 'Found it.'),
        _tool(5, 'helper', kind: d.AcpToolKind.other, subagent: true),
        _agent(6, 'sub one', parent: 'helper'),
        _agent(7, 'sub two', parent: 'helper'),
        _agent(8, 'Done.'),
        _user(9, 'Thanks, one more'),
        _agent(10, 'Sure.'),
      ], source: source);
      expect(_unread(marker, timeline)!.digest!.replies, 2);
    });

    test('says "at least" only for counts taken from the timeline', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline(
        [_agent(7, 'Later reply')],
        source: source,
        overflowed: true,
      );
      expect(
        _unread(marker, timeline, pending: {'r1'})!.digest!.summary,
        '1 request waiting · at least 1 reply',
      );
    });

    test('an error already showing when the user left is not news', () {
      final marker = AcpLastSeenMarker.of(
        _timeline(seen, source: source),
        sessionErrorFingerprint: 1,
      );
      final timeline = _timeline([...seen, _agent(2, 'More')], source: source);
      expect(
        _unread(marker, timeline, error: true)!.digest!.sessionError,
        isFalse,
      );
    });

    test(
      'an error that replaced the one showing when the user left is news',
      () {
        AcpSessionState failing(String message) =>
            fakeAcpSession(timeline: _timeline(seen, source: source)).copyWith(
              error: AcpSessionError(
                kind: AcpSessionErrorKind.unknown,
                message: message,
              ),
            );
        final before = failing('first');
        final marker = AcpLastSeenMarker.of(
          before.timeline,
          sessionErrorFingerprint: acpSessionErrorFingerprint(before),
        )!;
        final same = acpSessionErrorFingerprint(failing('first'));
        final replaced = acpSessionErrorFingerprint(failing('second'));
        expect(
          acpChangedSince(
            marker,
            before.timeline,
            sessionErrorFingerprint: same,
          ),
          isFalse,
        );
        expect(
          acpChangedSince(
            marker,
            before.timeline,
            sessionErrorFingerprint: replaced,
          ),
          isTrue,
        );
        final state = computeAcpUnreadState(
          marker: marker,
          timeline: before.timeline,
          entries: mapAcpSessionTimeline(before),
          sessionErrorFingerprint: replaced,
        );
        expect(state?.digest?.sessionError, isTrue);
      },
    );

    test('a failed edit is not a reported file change', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline([
        ...seen,
        _tool(
          2,
          'edit',
          kind: d.AcpToolKind.edit,
          status: d.AcpToolStatus.failed,
          diffPaths: ['lib/a.dart'],
        ),
      ], source: source);
      expect(_unread(marker, timeline)!.digest!.reportedFileChanges, 0);
    });

    test(
      'a trimmed marker puts the divider at the top with minimum counts',
      () {
        final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
        final timeline = _timeline(
          [_agent(7, 'Later reply'), _tool(8, 'z')],
          source: source,
          overflowed: true,
        );
        final state = _unread(marker, timeline)!;
        expect(state.dividerEntryIndex, 0);
        expect(state.earlierHistoryUnavailable, isTrue);
        expect(state.digest!.partial, isTrue);
        expect(
          state.digest!.summary,
          'at least 1 reply · 1 tool call (1 read)',
        );
      },
    );

    test('a rebuilt timeline finds the last seen tool call by identifier', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([...seen, _tool(2, 'tool-x')], source: source),
      );
      // A reload numbers entries afresh and may drop local prompts.
      final rebuilt = _timeline([
        _agent(0, 'Looking.'),
        _tool(1, 'tool-x'),
        _agent(2, 'New since then'),
      ], source: Object());
      final state = _unread(marker, rebuilt)!;
      expect(state.dividerEntryIndex, 2);
      expect(state.digest!.replies, 1);
    });

    test('a rebuilt timeline finds a grown message by its start', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([_user(0, 'Go'), _agent(1, 'Partial answ')], source: source),
      );
      final rebuilt = _timeline([
        _user(0, 'Go'),
        _agent(1, 'Partial answer that kept streaming'),
        _tool(2, 'later'),
      ], source: Object());
      final state = _unread(marker, rebuilt)!;
      // The message kept streaming after the user left, so it is unread too.
      expect(state.dividerEntryIndex, 1);
      expect(state.earlierHistoryUnavailable, isFalse);
      expect(state.digest!.replies, 1);
      expect(state.digest!.toolCallCount, 1);
    });

    test('falls back when a rebuilt timeline lacks the last seen entry', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([...seen, _tool(2, 'gone')], source: source),
      );
      final rebuilt = _timeline([
        _agent(0, 'Only the tail was replayed'),
      ], source: Object());
      final state = _unread(marker, rebuilt)!;
      expect(state.dividerEntryIndex, 0);
      expect(state.earlierHistoryUnavailable, isTrue);
      expect(state.digest, isNull);
      // A request or error known from the session state still shows.
      final waiting = _unread(marker, rebuilt, pending: {'r1'}, error: true)!;
      expect(waiting.dividerEntryIndex, 0);
      expect(waiting.earlierHistoryUnavailable, isTrue);
      expect(waiting.digest!.summary, '1 request waiting · 1 error');
    });

    test('all of the end that came after a long absence is unread', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final end = [
        _user(0, 'Go on'),
        _agent(1, 'Done'),
        _tool(2, 'new', status: d.AcpToolStatus.failed),
        _agent(3, 'Failed'),
      ];
      final state = _unread(
        marker,
        _timeline(end, source: Object(), endOf: {(source, 0), (Object(), 0)}),
      )!;
      expect(state.dividerEntryIndex, 0);
      expect(state.earlierHistoryUnavailable, isFalse);
      expect(
        state.digest!.summary,
        'at least 1 reply · 1 tool call (1 read), 1 failed',
      );
      // Not all of it if the last seen message is there.
      final some = _unread(
        marker,
        _timeline(
          [_agent(0, 'Looking.'), _agent(1, 'Done')],
          source: Object(),
          endOf: {(source, 0)},
        ),
      )!;
      expect(some.dividerEntryIndex, 1);
      expect(some.earlierHistoryUnavailable, isFalse);
      // Nothing is known if it took the place of another copy.
      // Or of one that was rewound after the user had seen it.
      for (final other in [(Object(), 0), (source, 1)]) {
        final unknown = _unread(
          marker,
          _timeline(end, source: Object(), endOf: {other}),
        )!;
        expect(unknown.digest, isNull);
      }
    });

    for (final kind in ['compaction', 'message']) {
      test('additional $kind content at the same order is unread', () {
        d.AcpTimeline activity(String text) => _timeline([
          ...seen,
          d.AcpActivityRecord(
            order: 2,
            kind: kind,
            id: 'x',
            scope: null,
            fields: const {},
            body: _agent(2, text),
          ),
        ], source: source);
        final before = activity('First');
        final marker = AcpLastSeenMarker.of(before)!;
        expect(acpChangedSince(marker, before), isFalse);
        final after = activity('First and second');
        expect(acpChangedSince(marker, after), isTrue);
        expect(_unread(marker, after)!.dividerEntryIndex, 2);
      });
    }

    test('same-size and shorter activity replacements are unread', () {
      final builder = d.AcpTimelineBuilder();
      void update(String text) => builder.apply(
        d.AcpSessionUpdate.fromJson({
          'sessionUpdate': 'compaction_update',
          'compactionId': 'c',
          'summary': [
            {'type': 'text', 'text': text},
          ],
        }),
      );
      update('Notes');
      final marker = AcpLastSeenMarker.of(builder.snapshot())!;
      update('Notes');
      expect(acpChangedSince(marker, builder.snapshot()), isFalse);
      for (final text in ['Other', 'Tiny']) {
        update(text);
        expect(acpChangedSince(marker, builder.snapshot()), isTrue);
        expect(_unread(marker, builder.snapshot())!.dividerEntryIndex, 0);
      }
    });

    test('a reply that kept streaming while away is unread', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([...seen, _agent(2, 'Still')], source: source),
      )!;
      final grown = _timeline([
        ...seen,
        _agent(2, 'Still writing, and now done.'),
      ], source: source);
      expect(acpChangedSince(marker, grown), isTrue);
      final state = _unread(marker, grown)!;
      expect(state.dividerEntryIndex, 2);
      expect(state.digest!.replies, 1);
      // The same text is not news.
      final same = _timeline([...seen, _agent(2, 'Still')], source: source);
      expect(acpChangedSince(marker, same), isFalse);
      expect(_unread(marker, same), isNull);
    });

    test('your own subagent answer does not create unread activity', () {
      final builder = d.AcpTimelineBuilder()
        ..apply(
          const d.AcpToolCallUpdate(
            toolCallId: 'select',
            title: 'Which store?',
            status: d.AcpToolStatus.completed,
          ),
          childSessionId: 'worker',
        );
      final marker = AcpLastSeenMarker.of(builder.snapshot())!;
      builder.appendQuestionResponse([
        (question: 'Which store?', answer: 'Postgres', note: null),
      ], childSessionId: 'worker');
      final after = builder.snapshot();
      expect(_unread(marker, after), isNull);
      expect(acpChangedSince(marker, after), isFalse);
      builder.apply(
        const d.AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          content: AcpTextContent('Done'),
        ),
        childSessionId: 'worker',
      );
      expect(_unread(marker, builder.snapshot()), isNotNull);
    });

    test('an answer can position a newly active summary without counting as unread', () {
      final group = d.acpChildGroup('worker');
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final answered = [
        ...seen,
        d.AcpQuestionResponseEntry(
          order: 2,
          sentAt: DateTime(2026),
          answers: const [(question: 'Where?', answer: 'Here', note: null)],
          parentToolCallId: group,
        ),
      ];
      expect(_unread(marker, _timeline(answered, source: source)), isNull);
      final timeline = _timeline([
        ...answered,
        _agent(3, 'Understood', parent: group),
        _agent(4, 'Reply'),
      ], source: source);
      expect(_unread(marker, timeline)!.dividerEntryIndex, 2);
    });

    test('the divider follows a subagent when history restores its launch', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final tail = [
        ...seen,
        _agent(4, 'Child', parent: 'worker'),
        _agent(5, 'Reply'),
      ];
      final timeline = _timeline(tail, source: source);
      final state = _unread(marker, timeline)!;
      final live = mapAcpSessionTimeline(fakeAcpSession(timeline: timeline));
      expect(state.dividerEntryIndex, 2);
      for (final nested in [false, true]) {
        final shown = mapAcpSessionTimeline(
          fakeAcpSession(
            timeline: _timeline([
              _user(-3, 'Earlier'),
              if (nested) _tool(-2, 'outer', subagent: true),
              _tool(
                -1,
                'worker',
                parent: nested ? 'outer' : null,
                subagent: true,
              ),
              ...tail,
            ], source: source),
          ),
        );
        expect(state.dividerIndexIn(live, shown), 1);
      }
      expect(state.dividerIndexIn(live, const []), isNull);
    });

    test('new work in a previously read subagent yields to a new reply', () {
      final group = d.acpChildGroup('worker');
      final before = [
        _agent(1, 'Earlier work', parent: group),
        _agent(2, 'Last seen'),
      ];
      final marker = AcpLastSeenMarker.of(_timeline(before, source: source));
      final continued = [...before, _tool(3, 'check', parent: group)];
      final childOnly = _unread(marker, _timeline(continued, source: source))!;
      expect(childOnly.dividerEntryIndex, 0);
      final withReply = _unread(
        marker,
        _timeline([...continued, _agent(4, 'New reply')], source: source),
      )!;
      expect(withReply.dividerEntryIndex, 2);
      expect(withReply.digest!.replies, 1);
      expect(withReply.digest!.toolCallCount, 1);
    });

    test('a subagent summary is new only when its first update is new', () {
      final group = d.acpChildGroup('worker');
      final last = _agent(2, 'Last seen');
      final marker = AcpLastSeenMarker.of(
        _timeline([_agent(1, 'Start', parent: group), last], source: source),
      );
      final timeline = _timeline([
        _agent(1, 'Start and finish', parent: group),
        last,
        _agent(3, 'First update', parent: d.acpChildGroup('another')),
        _agent(4, 'New reply'),
      ], source: source);
      expect(_unread(marker, timeline)!.dividerEntryIndex, 2);
    });

    test('counts nested subagent work and marks its block', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([
          ...seen,
          _tool(2, 'launch', kind: d.AcpToolKind.other, subagent: true),
        ], source: source),
      );
      final timeline = _timeline([
        ...seen,
        _tool(2, 'launch', kind: d.AcpToolKind.other, subagent: true),
        _agent(3, 'nested reply', parent: 'launch'),
        _tool(4, 'nested-tool', parent: 'launch'),
      ], source: source);
      final entries = mapAcpSessionTimeline(fakeAcpSession(timeline: timeline));
      final state = _unread(marker, timeline)!;
      expect(
        entries[state.dividerEntryIndex!],
        isA<AcpSubagentTranscriptEntry>(),
      );
      // Subagent messages are not reply turns; its tool call still counts.
      expect(state.digest!.replies, 0);
      expect(state.digest!.toolCallCount, 1);
    });

    test('says new activity when nothing countable arrived', () {
      final marker = AcpLastSeenMarker.of(_timeline(seen, source: source));
      final timeline = _timeline([
        ...seen,
        d.AcpMessageEntry(
          role: d.AcpMessageRole.thought,
          order: 2,
          content: const [AcpTextContent('thinking')],
        ),
      ], source: source);
      expect(_unread(marker, timeline)!.digest!.summary, 'new activity');
    });
  });

  group('AcpLastSeenRegistry', () {
    test('keeps an earlier marker when the timeline is empty', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      registry.record(key, _timeline([_agent(0, 'hi')], source: Object()));
      final marker = registry.markerFor(key);
      expect(marker, isNotNull);
      registry.record(key, const d.AcpTimeline.empty());
      expect(registry.markerFor(key), same(marker));
    });

    test('keys sessions without their bridge', () {
      final registry = AcpLastSeenRegistry()
        ..record(
          fakeAcpKey(bridgeId: 'old-bridge'),
          _timeline([_agent(0, 'hi')], source: Object()),
        );
      expect(registry.markerFor(fakeAcpKey(bridgeId: 'new-bridge')), isNotNull);
      expect(registry.markerFor(fakeAcpKey(acpSessionId: 'other')), isNull);
    });

    test('forgets the oldest sessions beyond its bound', () {
      final registry = AcpLastSeenRegistry();
      for (var i = 0; i <= AcpLastSeenRegistry.maxSessions; i++) {
        registry.record(
          fakeAcpKey(acpSessionId: 'session-$i'),
          _timeline([_agent(0, 'hi')], source: Object()),
        );
      }
      expect(registry.markerFor(fakeAcpKey(acpSessionId: 'session-0')), isNull);
      expect(
        registry.markerFor(
          fakeAcpKey(
            acpSessionId: 'session-${AcpLastSeenRegistry.maxSessions}',
          ),
        ),
        isNotNull,
      );
    });
  });

  group('AcpUnreadVisit', () {
    test('compares with where the user left and memoises per snapshot', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final source = Object();
      final before = fakeAcpSession(
        timeline: _timeline([_user(0, 'Go')], source: source),
      );
      AcpUnreadVisit(registry)
        ..begin(key)
        ..end(key, acpSeenSnapshot(before, null, followingTail: true));

      final after = before.copyWith(
        timeline: _timeline([
          _user(0, 'Go'),
          _agent(1, 'Back with results'),
        ], source: source),
      );
      final entries = mapAcpSessionTimeline(after);
      final visit = AcpUnreadVisit(registry)..begin(key);
      final state = visit.evaluate(after, entries);
      expect(state?.dividerEntryIndex, 1);
      expect(identical(visit.evaluate(after, entries), state), isTrue);

      visit.jumpToDivider();
      expect(visit.jumpSerial, 1);
      expect(visit.digestDismissed, isTrue);
      // A new visit never resets the serial, so it is never replayed.
      visit.begin(key);
      expect(visit.jumpSerial, 1);
      expect(visit.digestDismissed, isFalse);

      final pending = after.copyWith(
        error: const AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'boom',
        ),
      );
      expect(visit.evaluate(pending, entries)?.digest?.sessionError, isTrue);
    });

    test(
      'stays caught up after a prompt even once it is trimmed or replayed',
      () {
        final registry = AcpLastSeenRegistry();
        final key = fakeAcpKey();
        final builder = d.AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('first')]);
        final leaving = fakeAcpSession(timeline: builder.snapshot());
        registry.record(key, leaving.timeline);
        final visit = AcpUnreadVisit(registry)..begin(key);

        builder.appendLocalUserPrompt(const [AcpTextContent('my follow-up')]);
        final sent = leaving.copyWith(timeline: builder.snapshot());
        expect(visit.evaluate(sent, mapAcpSessionTimeline(sent)), isNull);

        // The follow-up is gone (trimmed, or replayed without its local id),
        // and replies to it arrive: they are not news.
        final rebuilt = leaving.copyWith(
          timeline: _timeline([
            _user(0, 'first'),
            _user(1, 'my follow-up'),
            _agent(2, 'Reply to the follow-up'),
          ], source: Object()),
        );
        expect(visit.evaluate(rebuilt, mapAcpSessionTimeline(rebuilt)), isNull);
      },
    );

    test('a short absence keeps the visit; a long one starts a new one', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final source = Object();
      AcpSessionState session(int replies) => fakeAcpSession(
        timeline: _timeline([
          _user(0, 'Go'),
          for (var i = 1; i <= replies; i++) _agent(i, 'Reply $i'),
        ], source: source),
      );
      registry.record(key, session(0).timeline);
      final visit = AcpUnreadVisit(registry)..begin(key);
      final one = session(1);
      expect(visit.evaluate(one, mapAcpSessionTimeline(one)), isNotNull);

      final two = session(2);
      AcpSeenSnapshot? seen(AcpSessionState s) =>
          acpSeenSnapshot(s, null, followingTail: true);
      visit
        ..depart(seen(one))
        ..arrive(key, left: false, current: seen(two));
      expect(visit.evaluate(one, mapAcpSessionTimeline(one)), isNotNull);

      // Long enough, but nothing arrived (an elicitation sheet, a picker):
      // the visit and its divider carry on.
      visit
        ..depart(seen(one))
        ..arrive(key, left: true, current: seen(one));
      expect(
        visit.evaluate(one, mapAcpSessionTimeline(one))?.dividerEntryIndex,
        1,
      );

      // Long enough, and a reply arrived meanwhile: a new visit starts.
      visit
        ..depart(seen(one))
        ..arrive(key, left: true, current: seen(two));
      expect(visit.evaluate(one, mapAcpSessionTimeline(one)), isNull);
      expect(
        visit.evaluate(two, mapAcpSessionTimeline(two))?.dividerEntryIndex,
        2,
      );
    });

    test('a request swapped for another while away starts a new visit', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final timeline = _timeline([_user(0, 'Go')], source: Object());
      AcpSessionState waitingOn(String requestKey) =>
          fakeAcpSession(timeline: timeline).copyWith(
            pendingPermissions: [
              AcpPendingPermission(
                requestKey: requestKey,
                sessionId: 's',
                toolCallId: 't-$requestKey',
                options: const [],
                requestedAt: DateTime.utc(2026),
              ),
            ],
          );
      final before = waitingOn('1');
      final after = waitingOn('2');
      registry.record(
        key,
        timeline,
        pendingRequestIds: acpPendingRequestIds(before),
      );
      final visit = AcpUnreadVisit(registry)..begin(key);
      expect(visit.evaluate(before, mapAcpSessionTimeline(before)), isNull);

      // The first request was answered elsewhere and a second one arrived:
      // the count is unchanged, but it is news.
      visit
        ..depart(acpSeenSnapshot(before, null, followingTail: true))
        ..arrive(
          key,
          left: true,
          current: acpSeenSnapshot(after, null, followingTail: true),
        );
      expect(
        visit.evaluate(after, mapAcpSessionTimeline(after))?.digest?.summary,
        '1 request waiting',
      );
    });

    test('ending while away keeps what was seen at departure', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final source = Object();
      final seenSession = fakeAcpSession(
        timeline: _timeline([_user(0, 'Go')], source: source),
      );
      final later = fakeAcpSession(
        timeline: _timeline([
          _user(0, 'Go'),
          _agent(1, 'Arrived while covered'),
        ], source: source),
      );
      AcpUnreadVisit(registry)
        ..begin(key)
        ..depart(acpSeenSnapshot(seenSession, null, followingTail: true))
        ..end(key, acpSeenSnapshot(later, null, followingTail: true));
      expect(registry.markerFor(key)!.order, 0);
    });

    test('a chat scrolled up has seen only what was on screen', () {
      final source = Object();
      final session = fakeAcpSession(
        timeline: _timeline([
          _user(0, 'Go'),
          _agent(1, 'One'),
          _agent(2, 'Two'),
          _agent(3, 'Three'),
        ], source: source),
      );
      final entries = mapAcpSessionTimeline(session);
      final following = acpSeenSnapshot(session, entries, followingTail: true);
      expect(following!.upToOrder, isNull);
      final scrolledUp = acpSeenSnapshot(
        session,
        entries,
        followingTail: false,
        lastVisibleEntryIndex: 1,
      );
      expect(scrolledUp!.upToOrder, 1);
    });

    test(
      'a prompt sent before scrolling up and leaving is not "sent since"',
      () {
        final registry = AcpLastSeenRegistry();
        final key = fakeAcpKey();
        final builder = d.AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('Look at the logs')])
          ..apply(
            const d.AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              content: AcpTextContent('They show a timeout.'),
            ),
          )
          ..appendLocalUserPrompt(const [AcpTextContent('Now fix the tests')]);
        final leaving = fakeAcpSession(timeline: builder.snapshot());
        // Scrolled up to the agent's first reply, above the user's own prompt.
        final entries = mapAcpSessionTimeline(leaving);
        registry.record(
          key,
          leaving.timeline,
          upToOrder: acpSeenSnapshot(
            leaving,
            entries,
            followingTail: false,
            lastVisibleEntryIndex: 1,
          )!.upToOrder,
        );
        builder.apply(
          const d.AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            messageId: 'reply-2',
            content: AcpTextContent('Fixed them.'),
          ),
        );
        final back = leaving.copyWith(timeline: builder.snapshot());
        final state = AcpUnreadVisit(registry)..begin(key);
        expect(
          state.evaluate(back, mapAcpSessionTimeline(back))?.digest?.replies,
          1,
        );
      },
    );

    test('nested subagent output already on screen stays read', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final source = Object();
      final session = fakeAcpSession(
        plan: const [
          d.AcpPlanEntry(
            content: 'Ship it',
            priority: d.AcpPlanPriority.high,
            status: d.AcpPlanStatus.pending,
          ),
        ],
        timeline: _timeline([
          _user(0, 'Go'),
          _tool(1, 'helper', kind: d.AcpToolKind.other, subagent: true),
          _agent(2, 'Parent reply'),
          _agent(3, 'Nested reply', parent: 'helper'),
        ], source: source),
      );
      final entries = mapAcpSessionTimeline(session);
      // Rendered: prompt, helper, its nested transcript, the parent reply,
      // then the plan, which is below the screen.
      final replyIndex = entries.indexWhere(
        (entry) =>
            entry is AcpAssistantMessageEntry &&
            entry.markdown == 'Parent reply',
      );
      expect(entries.last, isA<AcpPlanEntry>());
      final seen = acpSeenSnapshot(
        session,
        entries,
        followingTail: false,
        lastVisibleEntryIndex: replyIndex,
      )!;
      registry.record(key, seen.timeline, upToOrder: seen.upToOrder);
      final visit = AcpUnreadVisit(registry)..begin(key);
      expect(visit.evaluate(session, entries), isNull);
    });

    test('a request or error with no timeline row still gets a digest', () {
      final source = Object();
      final timeline = _timeline([
        _user(0, 'Go'),
        _agent(1, 'Ok'),
      ], source: source);
      final marker = AcpLastSeenMarker.of(timeline);
      final state = _unread(marker, timeline, pending: {'r1'})!;
      expect(state.dividerEntryIndex, isNull);
      expect(state.digest!.summary, '1 request waiting');
      expect(
        _unread(marker, timeline, error: true)!.digest!.summary,
        '1 error',
      );
      // Requests already waiting when the user left are not news.
      final waiting = AcpLastSeenMarker.of(timeline, pendingRequestIds: {'r1'});
      expect(_unread(waiting, timeline, pending: {'r1'}), isNull);
    });

    test('a request answered while away and a new one in its place is '
        'news', () {
      final source = Object();
      final timeline = _timeline([
        _user(0, 'Go'),
        _agent(1, 'Ok'),
      ], source: source);
      final marker = AcpLastSeenMarker.of(timeline, pendingRequestIds: {'r1'})!;
      expect(
        acpChangedSince(marker, timeline, pendingRequestIds: {'r2'}),
        isTrue,
      );
      expect(
        _unread(marker, timeline, pending: {'r2'})?.digest?.summary,
        '1 request waiting',
      );
      // Answering a request without a new one is not news.
      expect(acpChangedSince(marker, timeline), isFalse);
      expect(_unread(marker, timeline), isNull);
    });

    test('a request or error still gets a digest while the timeline is '
        'empty', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([_user(0, 'Go'), _agent(1, 'Ok')], source: Object()),
      );
      // A reload that has not replayed anything yet.
      final empty = _timeline(const [], source: Object());
      final state = _unread(marker, empty, pending: {'r1'}, error: true)!;
      expect(state.dividerEntryIndex, isNull);
      expect(state.digest!.summary, '1 request waiting · 1 error');
      expect(_unread(marker, empty), isNull);
    });

    test('a tool cancelled while away counts as finished', () {
      final source = Object();
      final marker = AcpLastSeenMarker.of(
        _timeline([
          _user(0, 'Go'),
          _tool(1, 'run', status: d.AcpToolStatus.inProgress),
        ], source: source),
      );
      final timeline = _timeline([
        _user(0, 'Go'),
        _tool(1, 'run', status: d.AcpToolStatus.cancelled),
      ], source: source);
      expect(_unread(marker, timeline)?.digest?.toolCallCount, 1);
    });

    test('a short whole prompt like "continue" is found by position', () {
      final marker = AcpLastSeenMarker.of(
        _timeline([
          _user(0, 'continue'),
          _agent(1, 'Working.'),
          _user(2, 'continue'),
        ], source: Object()),
      );
      final rebuilt = _timeline([
        _user(0, 'continue'),
        _agent(1, 'Working.'),
        _user(2, 'continue'),
        _agent(3, 'Done.'),
        _user(4, 'continue'),
      ], source: Object());
      final state = _unread(marker, rebuilt)!;
      expect(state.earlierHistoryUnavailable, isFalse);
      expect(state.dividerEntryIndex, 3);
    });

    test('a short agent reply is never matched by its whole text', () {
      // The last seen "Okay" was still streaming and replays as "Okay,
      // done". An earlier, finished "Okay" must not take its place.
      final marker = AcpLastSeenMarker.of(
        _timeline([
          _user(0, 'Go'),
          _agent(1, 'Okay'),
          _user(2, 'And the docs?'),
          _agent(3, 'Okay'),
        ], source: Object()),
      )!;
      expect(marker.textIsWhole, isFalse);
      final rebuilt = _timeline([
        _user(0, 'Go'),
        _agent(1, 'Okay'),
        _user(2, 'And the docs?'),
        _agent(3, 'Okay, the docs are updated.'),
      ], source: Object());
      expect(marker.relocateIn(rebuilt.entries), isNull);
      final state = _unread(marker, rebuilt)!;
      expect(state.earlierHistoryUnavailable, isTrue);
      expect(state.digest, isNull);
    });

    test('a reply at the size cap that keeps streaming still grows', () {
      final builder = d.AcpTimelineBuilder(
        limits: const d.AcpTimelineLimits(maxEntryBytes: 8 * 1024),
      )..appendLocalUserPrompt(const [AcpTextContent('Go')]);
      void stream(int chunks) {
        for (var i = 0; i < chunks; i++) {
          builder.apply(
            d.AcpContentChunkUpdate(
              kind: 'agent_message_chunk',
              messageId: 'reply',
              content: AcpTextContent('${'x' * 511}\n'),
            ),
          );
        }
      }

      stream(40);
      final leaving = builder.snapshot();
      final marker = AcpLastSeenMarker.of(leaving)!;
      stream(40);
      final back = builder.snapshot();
      final before = leaving.entries.last as d.AcpMessageEntry;
      final after = back.entries.last as d.AcpMessageEntry;
      // The retained text is capped, so it alone no longer shows the growth.
      expect(d.acpContentSize(after.content), d.acpContentSize(before.content));
      expect(after.streamedSize, greaterThan(before.streamedSize));
      expect(acpChangedSince(marker, back), isTrue);
      expect(_unread(marker, back)?.digest?.replies, 1);
    });

    test(
      'a model-change entry as last-seen marker falls back cleanly on reload',
      () {
        final marker = AcpLastSeenMarker.of(
          _timeline([
            _user(0, 'First'),
            _agent(1, 'Done.'),
            const d.AcpModelChangeEntry(
              order: 2,
              previousModelLabel: 'Claude Opus 4.6',
              modelLabel: 'Claude Sonnet 4.6',
            ),
          ], source: Object()),
        )!;
        final rebuilt = _timeline([
          _user(0, 'First'),
          _agent(1, 'Done.'),
          _user(2, 'Second'),
          _agent(3, 'Next reply.'),
        ], source: Object());

        expect(marker.relocateIn(rebuilt.entries), isNull);
        final state = _unread(marker, rebuilt)!;
        expect(state.earlierHistoryUnavailable, isTrue);
        expect(state.digest, isNull);
      },
    );
  });

  group('acpSeenSnapshot', () {
    test('a visible subagent summary advances the parent read boundary', () {
      final session = fakeAcpSession(
        timeline: _timeline([
          _user(0, 'Go'),
          _tool(1, 'helper', kind: d.AcpToolKind.other, subagent: true),
          _agent(2, 'Nested reply', parent: 'helper'),
          _tool(3, 'nested-run', kind: d.AcpToolKind.execute, parent: 'helper'),
          _agent(4, 'Parent reply'),
          _agent(5, 'Another reply'),
        ], source: Object()),
      );
      final entries = mapAcpSessionTimeline(session);
      final blockIndex = entries.indexWhere(
        (entry) => entry is AcpSubagentTranscriptEntry,
      );
      final block = entries[blockIndex] as AcpSubagentTranscriptEntry;
      int? seenUpTo(String rowId) => acpSeenSnapshot(
        session,
        entries,
        followingTail: false,
        lastVisibleEntryIndex: blockIndex,
        lastVisibleRowId: rowId,
      )!.upToOrder;

      expect(seenUpTo(block.id), 3);
      expect(
        acpSeenSnapshot(
          session,
          entries,
          followingTail: false,
          lastVisibleEntryIndex: entries.length - 1,
          lastVisibleRowId: entries.last.id,
        )!.upToOrder,
        5,
      );
    });

    test('an entry with no row does not stop the read boundary', () {
      final session = fakeAcpSession(
        timeline: _timeline([
          _user(0, 'Go'),
          _agent(1, 'One'),
          _user(2, ''),
          _agent(3, 'Three'),
          _agent(4, 'Four'),
          _agent(5, 'Five'),
        ], source: Object()),
      );
      final entries = mapAcpSessionTimeline(session);
      expect(entries.map((entry) => entry.id), isNot(contains('msg-2')));
      final four = entries.indexWhere((entry) => entry.id == 'msg-4');
      final seen = acpSeenSnapshot(
        session,
        entries,
        followingTail: false,
        lastVisibleEntryIndex: four,
        lastVisibleRowId: 'msg-4',
      )!;
      expect(seen.upToOrder, 4);
    });
  });

  group('returning from the background', () {
    var now = DateTime(2026, 10, 15, 12);
    setUp(() {
      now = DateTime(2026, 10, 15, 12);
      acpChatPresenceClock = () => now;
    });
    tearDown(() => acpChatPresenceClock = DateTime.now);

    final source = Object();
    AcpSessionState session({required bool replied, bool toolDone = false}) =>
        fakeAcpSession(
          timeline: _timeline([
            _user(0, 'Run the full test suite'),
            _tool(
              1,
              'tests',
              kind: d.AcpToolKind.execute,
              status: toolDone
                  ? d.AcpToolStatus.failed
                  : d.AcpToolStatus.inProgress,
            ),
            if (replied) _agent(2, 'Two tests fail.'),
          ], source: source),
        );
    AcpSeenSnapshot? seen(AcpSessionState s) =>
        acpSeenSnapshot(s, null, followingTail: true);

    test('what a suspended app receives after it is shown is unread', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final leaving = session(replied: false);
      // No marker yet, as for the first visit in this app run.
      // The app was suspended, so nothing changed by the time it is shown.
      final visit = AcpUnreadVisit(registry)
        ..begin(key)
        ..depart(seen(leaving))
        ..arrive(key, left: true, hidden: true, current: seen(leaving));
      expect(visit.evaluate(leaving, mapAcpSessionTimeline(leaving)), isNull);

      now = now.add(const Duration(seconds: 2));
      final back = session(replied: true, toolDone: true);
      final state = visit.evaluate(back, mapAcpSessionTimeline(back))!;
      // Above the reply; the test run that failed meanwhile is counted too.
      expect(state.dividerEntryIndex, 2);
      expect(state.digest!.replies, 1);
      expect(state.digest!.toolCallCount, 1);
    });

    test('a change long after coming back is not from the absence', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final leaving = session(replied: false);
      final visit = AcpUnreadVisit(registry)
        ..begin(key)
        ..depart(seen(leaving))
        ..arrive(key, left: true, hidden: true, current: seen(leaving));
      now = now.add(kAcpChatCatchUpWindow + const Duration(seconds: 1));
      final later = session(replied: true, toolDone: true);
      expect(visit.evaluate(later, mapAcpSessionTimeline(later)), isNull);
    });

    test('a page over the chat that changed nothing keeps the visit', () {
      final registry = AcpLastSeenRegistry();
      final key = fakeAcpKey();
      final leaving = session(replied: false);
      // Covered, not hidden: the app kept running, so nothing changing
      // while away is known for sure.
      final visit = AcpUnreadVisit(registry)
        ..begin(key)
        ..depart(seen(leaving))
        ..arrive(key, left: true, current: seen(leaving));
      final later = session(replied: true, toolDone: true);
      expect(visit.evaluate(later, mapAcpSessionTimeline(later)), isNull);
    });
  });
}
