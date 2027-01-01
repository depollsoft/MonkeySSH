// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as ui;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

import '../../support/fake_acp_session_manager.dart';

AcpSessionUpdate _chunk(String kind, String id, String text) =>
    AcpSessionUpdate.fromJson({
      'sessionUpdate': kind,
      'messageId': id,
      'content': {'type': 'text', 'text': text},
    });

/// A message by id, whether delivered or still waiting in the queue.
AcpMessageEntry _message(AcpTimeline timeline, String id) => [
  ...timeline.entries.whereType<AcpMessageEntry>(),
  ...timeline.queuedPrompts,
].firstWhere((entry) => entry.messageId == id);

/// Registers tests for the times the timeline records on messages.
void registerDomainModelsAcpTimelineTimesTests() {
  group('AcpTimelineBuilder message times', () {
    late DateTime now;
    late AcpTimelineBuilder builder;

    setUp(() {
      now = DateTime(2026, 11, 29, 21, 42);
      builder = AcpTimelineBuilder(clock: () => now);
    });

    test('a live message keeps the time its first chunk arrived', () {
      builder.apply(_chunk('agent_message_chunk', 'a1', 'Hello'));
      now = now.add(const Duration(minutes: 3));
      builder
        ..apply(_chunk('agent_message_chunk', 'a1', ' there'))
        ..apply(_chunk('agent_thought_chunk', 't1', 'Thinking'));
      final timeline = builder.snapshot();
      expect(
        _message(timeline, 'a1').startedAt,
        DateTime(2026, 11, 29, 21, 42),
      );
      expect(
        _message(timeline, 't1').startedAt,
        DateTime(2026, 11, 29, 21, 45),
      );
    });

    test('a tool ran as long as on the host, however late the app hears', () {
      builder
        ..apply(
          AcpSessionUpdate.fromJson(const {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'tool',
            'title': 'Run tests',
            'status': 'pending',
          }),
          heldFor: const Duration(seconds: 100),
        )
        ..apply(
          AcpSessionUpdate.fromJson(const {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'tool',
            'status': 'completed',
          }),
          heldFor: const Duration(seconds: 10),
        )
        ..apply(_chunk('agent_message_chunk', 'a1', 'All passed'));
      final timeline = builder.snapshot();
      final tool = timeline.entries.whereType<AcpToolCallEntry>().single;
      expect(tool.startedAt, now.subtract(const Duration(seconds: 100)));
      expect(tool.completedAt, now.subtract(const Duration(seconds: 10)));
      expect(_message(timeline, 'a1').startedAt, now);
    });

    test('replayed history gets no time', () {
      builder
        ..apply(
          _chunk('agent_message_chunk', 'old', 'From history'),
          recordTimestamps: false,
        )
        ..apply(
          _chunk('user_message_chunk', 'u-old', 'An old prompt'),
          recordTimestamps: false,
        );
      final timeline = builder.snapshot();
      expect(_message(timeline, 'old').startedAt, isNull);
      expect(_message(timeline, 'u-old').startedAt, isNull);

      final replay = AcpTimelineBuilder(
        clock: () => now,
        recordTimestamps: false,
      )..apply(_chunk('agent_message_chunk', 'r1', 'Replayed'));
      expect(_message(replay.snapshot(), 'r1').startedAt, isNull);
    });

    test('a prompt keeps the time it was sent through dispatch', () {
      final id = builder.appendLocalUserPrompt(const [
        AcpTextContent('Run the tests'),
      ], queued: true);
      now = now.add(const Duration(minutes: 1));
      builder.markLocalUserPromptDispatched(id, const [
        AcpTextContent('Run the tests'),
      ]);
      expect(
        _message(builder.snapshot(), id).startedAt,
        DateTime(2026, 11, 29, 21, 42),
      );

      // A reload carries the unsent prompt, and its time, into new history.
      final queuedId = builder.appendLocalUserPrompt(const [
        AcpTextContent('Then open a PR'),
      ], queued: true);
      final reloaded = AcpTimelineBuilder(clock: () => now)
        ..retainPendingPromptsFrom(builder, pendingMessageIds: {queuedId});
      expect(
        _message(reloaded.snapshot(), queuedId).startedAt,
        DateTime(2026, 11, 29, 21, 43),
      );
    });

    test('the presentation entries carry the times', () {
      builder
        ..appendLocalUserPrompt(const [AcpTextContent('Hi')])
        ..apply(_chunk('agent_thought_chunk', 't1', 'Thinking'))
        ..apply(_chunk('agent_message_chunk', 'a1', 'Hello'));
      final entries = mapAcpSessionTimeline(
        fakeAcpSession(timeline: builder.snapshot()),
      );
      final time = DateTime(2026, 11, 29, 21, 42);
      expect(entries.whereType<ui.AcpUserPromptEntry>().single.startedAt, time);
      expect(entries.whereType<ui.AcpThoughtEntry>().single.startedAt, time);
      expect(
        entries.whereType<ui.AcpAssistantMessageEntry>().single.startedAt,
        time,
      );
    });
  });
}
