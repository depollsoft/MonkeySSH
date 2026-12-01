// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

import '../../helpers/acp_background_probe.dart';

AcpToolCallEntry _apply(
  AcpTimelineBuilder builder,
  List<Map<String, Object?>> updates,
) {
  AcpTimeline? timeline;
  for (final update in updates) {
    timeline = builder.apply(AcpSessionUpdate.fromJson(update));
  }
  return timeline!.entries.whereType<AcpToolCallEntry>().last;
}

AcpBackgroundToolView _view(List<Map<String, Object?>> updates) {
  var view = const AcpBackgroundToolView();
  for (final update in updates) {
    view = view.merge(AcpSessionUpdate.fromJson(update) as AcpToolCallUpdate);
  }
  return view;
}

void registerDomainModelsAcpBackgroundWorkTests() {
  group('acp background work', () {
    test('a detached Bash call is a background command until its null-code '
        'terminal exit', () {
      final builder = AcpTimelineBuilder();
      final running = _apply(builder, probeBackgroundBash());

      final facts = acpBackgroundCommandFacts(running)!;
      expect(facts.taskId, 'bk1');
      expect(facts.outputPath, probeOutputPath);
      expect(facts.description, 'Sleep 20s then print a marker');
      expect(facts.command, 'sleep 20; echo done');
      expect(facts.exited, isFalse);
      expect(acpToolTerminalExited(running), isFalse);

      final ended = _apply(builder, [probeBackgroundBashExit()]);
      expect(ended.streamedTerminalExitCode, isNull);
      expect(ended.streamedTerminalSignal, isNull);
      expect(acpToolTerminalExited(ended), isTrue);
      expect(acpBackgroundCommandFacts(ended)!.exited, isTrue);
    });

    test('the result text alone marks a backgrounded command', () {
      final view = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'b',
          'kind': 'execute',
          'rawInput': {'command': 'npm run watch'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'b',
          'status': 'completed',
          'rawOutput':
              'Command running in background with ID: w9. Output is being '
              'written to: /srv/out/w9.output',
        },
      ]);
      final facts = view.backgroundCommand!;
      expect(facts.taskId, 'w9');
      expect(facts.outputPath, '/srv/out/w9.output');
    });

    test('foreground commands and background subagents are not commands', () {
      final foreground = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'f',
          'kind': 'execute',
          'rawInput': {'command': 'ls'},
          'status': 'completed',
        },
      ]);
      expect(foreground.backgroundCommand, isNull);

      // Printing the announcement is not detaching.
      final printed = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'cat',
          'kind': 'execute',
          'rawInput': {'command': 'cat notes.txt'},
          'status': 'completed',
          'rawOutput':
              'notes\nCommand running in background with ID: x1. Output '
              'is being written to: /tmp/x1.output',
        },
      ]);
      expect(printed.backgroundCommand, isNull);

      final subagent = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'a',
          'name': 'Agent',
          'kind': 'think',
          'rawInput': {
            'subagent_type': 'general-purpose',
            'run_in_background': true,
            'prompt': 'Do a thing',
          },
          'status': 'completed',
        },
      ]);
      expect(subagent.backgroundCommand, isNull);
    });

    test('a Monitor result names its task and window', () {
      final structured = _view(probeMonitor()).watch!;
      expect(structured.taskId, 'mt1');
      expect(structured.description, 'probe ticks');
      expect(structured.timeout, const Duration(minutes: 1));
      expect(structured.persistent, isFalse);
      expect(_view(probeMonitor()).backgroundCommand, isNull);

      // A merged timeline entry keeps no structured result, so the text
      // carries the task id.
      final entry = _apply(
        AcpTimelineBuilder(),
        probeMonitor(structured: false),
      );
      final fromText = AcpBackgroundToolView.fromEntry(entry).watch!;
      expect(fromText.taskId, 'mt1');
      expect(fromText.timeout, const Duration(minutes: 1));
    });

    test('a stop result names the task it ended; reading a task does not', () {
      expect(_view(probeTaskStop(structured: false)).stoppedTaskId, 'bk1');
      expect(_view(probeTaskStop(taskId: 'x2')).stoppedTaskId, 'x2');
      final read = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'r',
          'name': 'TaskOutput',
          'rawInput': {'task_id': 'bk1'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'r',
          'status': 'completed',
          'rawOutput': '{"task_id":"bk1","status":"running"}',
        },
      ]);
      expect(read.stoppedTaskId, isNull);
    });

    test('chunks after a prompt response start a new message', () {
      final builder = AcpTimelineBuilder()
        ..apply(AcpSessionUpdate.fromJson(probeAgentChunk('OK')))
        ..closeOpenMessage();
      final timeline = builder.apply(
        AcpSessionUpdate.fromJson(probeAgentChunk('Monitor event: tick-1')),
      )!;
      final messages = timeline.entries.whereType<AcpMessageEntry>().toList();
      expect(messages, hasLength(2));
      expect(
        (messages.last.content.single as AcpTextContent).text,
        'Monitor event: tick-1',
      );

      // Without the boundary the chunks run together.
      final joined = AcpTimelineBuilder()
        ..apply(AcpSessionUpdate.fromJson(probeAgentChunk('OK')));
      expect(
        joined
            .apply(AcpSessionUpdate.fromJson(probeAgentChunk('Monitor')))!
            .entries
            .whereType<AcpMessageEntry>(),
        hasLength(1),
      );
    });
  });
}
