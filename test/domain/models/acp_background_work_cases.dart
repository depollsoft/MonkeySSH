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

    test('recognizes Monitor fallback id, ScheduleWakeup, CronCreate, '
        'Workflow, Antigravity schedule, and Copilot async bash', () {
      final monitorFallback = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_mon_fb',
          'name': 'Monitor',
          'rawInput': {'description': 'deploy logs', 'timeout_ms': 90000},
          'status': 'completed',
          'rawOutput': 'Started watching',
        },
      ]).watch!;
      expect(monitorFallback.kind, AcpBackgroundWatchKind.monitor);
      expect(monitorFallback.taskId, 'call_mon_fb');
      expect(monitorFallback.description, 'deploy logs');
      expect(monitorFallback.timeout, const Duration(seconds: 90));

      final wakeup = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_wake',
          'name': 'ScheduleWakeup',
          'rawInput': {'delaySeconds': 180, 'reason': 'Check CI status'},
          'status': 'completed',
        },
      ]).watch!;
      expect(wakeup.kind, AcpBackgroundWatchKind.schedule);
      expect(wakeup.taskId, 'call_wake');
      expect(wakeup.description, 'Check CI status');
      expect(wakeup.timeout, const Duration(minutes: 3));

      final cron = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_cron',
          'name': 'CronCreate',
          'rawInput': {
            'cron': '*/5 * * * *',
            'prompt': 'Check PR comments',
            'recurring': true,
          },
          'status': 'completed',
          'rawOutput': '{"id":"job42"}',
        },
      ]).watch!;
      expect(cron.kind, AcpBackgroundWatchKind.cron);
      expect(cron.taskId, 'job42');
      expect(cron.scheduleExpression, '*/5 * * * *');
      expect(cron.recurring, isTrue);
      expect(cron.persistent, isTrue);

      final durableCron = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_durable',
          'name': 'CronCreate',
          'rawInput': {'cron': '0 9 * * *', 'prompt': 'Daily', 'durable': true},
          'status': 'completed',
        },
      ]).watch;
      expect(durableCron, isNull);

      final agyTimer = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_agy',
          'name': 'schedule',
          'rawInput': {'DurationSeconds': 120, 'Prompt': 'Verify rollout'},
          'status': 'completed',
          'rawOutput': '{"TaskId":"t99"}',
        },
      ]).watch!;
      expect(agyTimer.kind, AcpBackgroundWatchKind.schedule);
      expect(agyTimer.taskId, 't99');
      expect(agyTimer.timeout, const Duration(minutes: 2));

      final agyDaemon = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_daemon',
          'name': 'schedule',
          'rawInput': {
            'CronExpression': '*/10 * * * *',
            'Prompt': 'Standing',
            'IsDaemon': true,
          },
          'status': 'completed',
        },
      ]).watch;
      expect(agyDaemon, isNull);

      final workflow = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_wf',
          'name': 'Workflow',
          'rawInput': {'description': 'Run review pipeline'},
          'status': 'completed',
        },
      ]).watch!;
      expect(workflow.kind, AcpBackgroundWatchKind.workflow);
      expect(workflow.persistent, isTrue);

      final copilotAsync = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_bash',
          'name': 'bash',
          'kind': 'execute',
          'rawInput': {
            'command': 'npm test',
            'mode': 'async',
            'shellId': 'sh7',
          },
          'status': 'completed',
        },
      ]).backgroundCommand!;
      expect(copilotAsync.taskId, 'sh7');
      expect(copilotAsync.command, 'npm test');

      expect(
        _view([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'stop1',
            'name': 'CronDelete',
            'rawInput': {'id': 'job42'},
            'status': 'completed',
          },
        ]).stoppedTaskId,
        'job42',
      );
      expect(
        _view([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'stop2',
            'name': 'stop_bash',
            'rawInput': {'shellId': 'sh7'},
            'status': 'completed',
          },
        ]).stoppedTaskId,
        'sh7',
      );
      expect(
        _view([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'stop3',
            'name': 'manage_task',
            'rawInput': {'Action': 'kill', 'TaskId': 't99'},
            'status': 'completed',
          },
        ]).stoppedTaskId,
        't99',
      );
    });

    test('parses bridge-primed background work snapshots', () {
      final started = DateTime.utc(2026, 12, 4, 12);
      final expires = started.add(const Duration(minutes: 5));
      final snapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': [
          {
            'sessionId': 'root',
            'toolCallId': 'toolu_bg',
            'title': 'npm run dev',
            'description': 'Dev server',
            'command': 'npm run dev',
            'taskId': 'bk1',
            'outputPath': '/tmp/bk1.output',
          },
        ],
        'watches': [
          {
            'sessionId': 'root',
            'toolCallId': 'toolu_mon',
            'taskId': 'mt1',
            'kind': 'monitor',
            'description': 'CI checks',
            'startedAtMs': started.millisecondsSinceEpoch,
            'expiresAtMs': expires.millisecondsSinceEpoch,
          },
        ],
      })!;
      expect(snapshot.commands, hasLength(1));
      expect(snapshot.commands.single.toolCallId, 'toolu_bg');
      expect(snapshot.commands.single.command.taskId, 'bk1');
      expect(snapshot.watches, hasLength(1));
      expect(
        snapshot.watches.single.watch.kind,
        AcpBackgroundWatchKind.monitor,
      );
      expect(snapshot.watches.single.watch.startedAt, started);
      expect(snapshot.watches.single.watch.expiresAt, expires);
    });

    test('handles title-only monitors, unknown-expiry one-shot crons, and '
        'object-valued rawOutput', () {
      final titleOnly = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_title_mon',
          'title': 'Monitor: logs',
          'status': 'completed',
        },
      ]).watch!;
      expect(titleOnly.kind, AcpBackgroundWatchKind.monitor);
      expect(titleOnly.taskId, 'call_title_mon');

      final oneShotCron = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_once',
          'name': 'CronCreate',
          'rawInput': {
            'cron': '0 18 * * *',
            'prompt': 'Evening check',
            'recurring': false,
          },
          'status': 'completed',
          'rawOutput': {'id': 'job99'},
        },
      ]).watch!;
      expect(oneShotCron.kind, AcpBackgroundWatchKind.cron);
      expect(oneShotCron.taskId, 'job99');
      expect(oneShotCron.recurring, isFalse);
      expect(oneShotCron.timeout, isNull);
      expect(oneShotCron.persistent, isTrue);

      final objStop = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_del',
          'name': 'CronDelete',
          'status': 'completed',
          'rawOutput': {'id': 'job99'},
        },
      ]);
      expect(objStop.stoppedTaskId, 'job99');
    });

    test('reads background metadata from any provider _meta namespace', () {
      final view = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_custom_bg',
          'status': 'completed',
          'rawInput': {
            'command': 'sleep 30',
            'description': 'Custom background job',
            'run_in_background': true,
          },
          '_meta': {
            'customAgent': {
              'toolName': 'Bash',
              'toolResponse': {
                'backgroundTaskId': 'custom-bg-1',
                'outputFile': '/tmp/custom-bg-1.log',
              },
            },
          },
        },
      ]);
      final command = view.backgroundCommand!;
      expect(command.taskId, 'custom-bg-1');
      expect(command.outputPath, '/tmp/custom-bg-1.log');
      expect(command.command, 'sleep 30');
    });

    test('parses Copilot CLI nameless async shell start, exit, and stop '
        'payloads without spoofing from command stdout', () {
      // Auto-generated shellId lives in rawOutput.structuredContent and text.
      final autoIdStart = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_async_0',
          'title': 'sleep 60',
          'kind': 'execute',
          'status': 'pending',
          'rawInput': {'command': 'sleep 60', 'mode': 'async'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call_async_0',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command started in background with shellId: 0>',
              },
            },
          ],
          'rawOutput': {
            'content': '<command started in background with shellId: 0>',
            'structuredContent': {'shellId': '0'},
          },
        },
      ]).backgroundCommand!;
      expect(autoIdStart.taskId, '0');
      expect(autoIdStart.command, 'sleep 60');
      expect(autoIdStart.exited, isFalse);

      // Detached long-lived commands outlive the turn and emit no idle exit,
      // so they must not enter active background command tracking.
      final detachedFlag = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_det',
          'title': 'npm run dev',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {
            'command': 'npm run dev',
            'mode': 'async',
            'detach': true,
          },
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command started in detached background with shellId: det_1>',
              },
            },
          ],
          'rawOutput': {
            'content':
                '<command started in detached background with shellId: det_1>',
            'structuredContent': {'shellId': 'det_1'},
          },
        },
      ]);
      expect(detachedFlag.backgroundCommand, isNull);

      final detachedTextOnly = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_det_text',
          'title': 'npm run dev',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'command': 'npm run dev', 'mode': 'async'},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command started in detached background with shellId: det_2>',
              },
            },
          ],
        },
      ]);
      expect(detachedTextOnly.backgroundCommand, isNull);

      // read_bash while still running must not report exit or stop.
      final stillRunning = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_running',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': '0', 'delay': 1},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text':
                    'tick1\n<command with shellId: 0 is still running after 1 '
                    'seconds. Use read_bash to continue waiting for output.>',
              },
            },
          ],
          'rawOutput': {
            'content':
                'tick1\n<command with shellId: 0 is still running after 1 '
                'seconds.>',
            'structuredContent': {'shellId': '0'},
          },
        },
      ]);
      expect(stillRunning.stoppedTaskId, isNull);
      expect(stillRunning.exitedCommandTaskIds, isEmpty);

      // read_bash with large output (>4096 chars) still detects shell_exit via
      // structured contents and tail text.
      final hugeOutput =
          '${'x' * 5000}\n<shellId: big_bg completed with exit code 0>';
      final exitedStructured = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_done',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': 'big_bg', 'delay': 5},
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': hugeOutput},
            },
          ],
          'rawOutput': {
            'content': hugeOutput,
            'contents': [
              {'type': 'shell_exit', 'shellId': 'big_bg', 'exitCode': 0},
            ],
            'structuredContent': {'shellId': 'big_bg'},
          },
        },
      ]);
      expect(exitedStructured.exited, isTrue);
      expect(exitedStructured.exitedCommandTaskIds, ['big_bg']);

      // Tail-only fallback works even when rawOutput.contents is omitted.
      final exitedTailOnly = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_tail',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': 'det_1', 'delay': 0},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text':
                    '${'y' * 5000}\n<detached command with shellId: det_1 '
                    'completed with exit code 0>',
              },
            },
          ],
        },
      ]);
      expect(exitedTailOnly.exitedCommandTaskIds, ['det_1']);

      // Nameless Copilot stop_bash and stop_powershell clear by shellId.
      final namelessStop = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_stop_0',
          'title': 'Stopping shell session',
          'kind': 'execute',
          'status': 'pending',
          'rawInput': {'shellId': '0'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call_stop_0',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command with id: 0 stopped>',
              },
            },
          ],
          'rawOutput': {
            'content': '<command with id: 0 stopped>',
            'structuredContent': {'shellId': '0'},
          },
        },
      ]);
      expect(namelessStop.backgroundCommand, isNull);
      expect(namelessStop.stoppedTaskId, '0');

      final namelessPsStop = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_stop_ps',
          'title': 'Stopping PowerShell session',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'shellId': 'ps1'},
        },
      ]);
      expect(namelessPsStop.stoppedTaskId, 'ps1');

      // Failed read_bash reporting unknown shellId clears that shell.
      final missingShell = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_missing',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'failed',
          'rawInput': {'shellId': 'gone_bg', 'delay': 5},
          'rawOutput': {
            'message':
                'shellId: gone_bg not found or was never created.\n\n'
                '<no active shell sessions>',
            'code': 'failure',
          },
        },
      ]);
      expect(missingShell.exitedCommandTaskIds, ['gone_bg']);

      // list_bash reports already-completed shells, including IDs ending in `-`.
      final listBash = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_list',
          'title': 'list_bash',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': <String, Object?>{},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text':
                    'Active shell sessions:\n'
                    '  shellId: done_bg, pid: 123, mode: async, '
                    'status: completed (exit code: 0), elapsed: 4s\n'
                    '  shellId: job-, pid: 125, mode: async, '
                    'status: completed (exit code: 0), elapsed: 1s\n'
                    '  shellId: live_bg, pid: 124, mode: async, '
                    'status: running, elapsed: 2s',
              },
            },
          ],
        },
      ]);
      expect(listBash.exitedCommandTaskIds, ['done_bg', 'job-']);

      // list_bash with 50 completed shells exceeds the 4096-char head limit;
      // completed IDs must be extracted before truncation in both merge() and
      // fromEntry().
      final manyCompletedRows = [
        'Active shell sessions:',
        for (var i = 0; i < 50; i++)
          '  shellId: done_$i, pid: ${200 + i}, mode: async, status: completed (exit code: 0), elapsed: 1s',
        '  shellId: still_live, pid: 300, mode: async, status: running',
      ].join('\n');
      expect(manyCompletedRows.length, greaterThan(4096));
      final listUpdates = <Map<String, Object?>>[
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_list_many',
          'title': 'Listing shell sessions',
          'kind': 'read',
          'status': 'pending',
          'rawInput': <String, Object?>{},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call_list_many',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': manyCompletedRows},
            },
          ],
        },
      ];
      final expectedManyIds = [for (var i = 0; i < 50; i++) 'done_$i'];
      final listMany = _view(listUpdates);
      expect(listMany.exitedCommandTaskIds, expectedManyIds);
      final listManyEntry = _apply(AcpTimelineBuilder(), listUpdates);
      expect(
        AcpBackgroundToolView.fromEntry(listManyEntry).exitedCommandTaskIds,
        expectedManyIds,
      );

      // Foreground execute stdout starting with Copilot's background-start
      // marker without an async flag must not create a phantom background
      // command, even when no exit metadata is present.
      final spoofedBackgroundStart = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_echo_start',
          'title': 'echo fake start',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {
            'command': "echo '<command started in background with shellId: 0>'",
          },
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command started in background with shellId: 0>',
              },
            },
          ],
          'rawOutput': {
            'content': '<command started in background with shellId: 0>',
            'structuredContent': {'shellId': '0'},
          },
        },
      ]);
      expect(spoofedBackgroundStart.backgroundCommand, isNull);

      // Async execute with mode: "async" still accepts the start-marker text
      // fallback when structuredContent is omitted.
      final asyncTextFallback = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_async_text_only',
          'title': 'sleep 30',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'command': 'sleep 30', 'mode': 'async'},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command started in background with shellId: 7>',
              },
            },
          ],
        },
      ]).backgroundCommand!;
      expect(asyncTextFallback.taskId, '7');

      // Command stdout echoing stop/exit text cannot spoof clearing a shell.
      final spoofedEcho = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_echo',
          'title': 'echo fake',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'command': "echo '<command with id: 0 stopped>'"},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text':
                    '<command with id: 0 stopped>\n'
                    '<shellId: 0 completed with exit code 0>',
              },
            },
          ],
        },
      ]);
      expect(spoofedEcho.stoppedTaskId, isNull);
      expect(spoofedEcho.exitedCommandTaskIds, isEmpty);

      // read_bash stdout starting with a stop marker while still running must
      // not clear the live shell.
      final readWithStopStdout = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_spoof_stop',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': '0', 'delay': 1},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text':
                    '<command with id: 0 stopped>\n'
                    '<command with shellId: 0 is still running after 1 seconds.>',
              },
            },
          ],
          'rawOutput': {
            'content':
                '<command with id: 0 stopped>\n'
                '<command with shellId: 0 is still running after 1 seconds.>',
            'structuredContent': {'shellId': '0'},
          },
        },
      ]);
      expect(readWithStopStdout.stoppedTaskId, isNull);
      expect(readWithStopStdout.exitedCommandTaskIds, isEmpty);

      // Non-shell file reads ending with an exit marker must not clear a shell.
      final transcriptRead = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_view_log',
          'title': 'Reading transcript.log',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'path': '/tmp/transcript.log'},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': 'done\n<shellId: 0 completed with exit code 0>',
              },
            },
          ],
        },
      ]);
      expect(transcriptRead.stoppedTaskId, isNull);
      expect(transcriptRead.exitedCommandTaskIds, isEmpty);

      // read_bash for shell 1 whose stdout ends with shell 0's exit marker
      // must not clear shell 0.
      final mismatchedReadTail = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_mismatch',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': '1', 'delay': 0},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<shellId: 0 completed with exit code 0>',
              },
            },
          ],
        },
      ]);
      expect(mismatchedReadTail.exitedCommandTaskIds, isEmpty);
    });

    test('recognizes Antigravity swarm workers, swarm_wait, run_workflow, '
        'in-progress schedule lifecycle, and swarm stop/done signals', () {
      // Single swarm worker add.
      final scout = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_add',
          'name': 'swarm',
          'kind': 'other',
          'title': 'Run swarm',
          'status': 'completed',
          'rawInput': {
            'action': 'add',
            'name': 'scout',
            'brief': 'Check parser tests',
          },
        },
      ]).watch!;
      expect(scout.kind, AcpBackgroundWatchKind.swarm);
      expect(scout.taskId, 'swarm:scout');
      expect(scout.description, 'scout');
      expect(scout.persistent, isTrue);
      expect(scout.lifecycle, AcpWatchLifecycle.afterCompletion);

      // Sharded swarm worker group (`tasks`) expands into numbered members.
      final sharded = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_shard',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {
            'action': 'add',
            'name': 'review',
            'brief': 'Review slice',
            'tasks': ['a.dart', 'b.dart', 'c.dart'],
          },
        },
      ]).watches;
      expect(sharded, hasLength(3));
      expect(sharded.map((w) => w.taskId), [
        'swarm:review-1',
        'swarm:review-2',
        'swarm:review-3',
      ]);
      expect(sharded.map((w) => w.description), [
        'review-1',
        'review-2',
        'review-3',
      ]);
      expect(sharded.map((w) => w.memberIndex), [1, 2, 3]);

      // Oversized groups are capped to protect other live watches.
      final hugeGroup = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_huge',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'pool', 'n': 30},
        },
      ]).watches;
      expect(hugeGroup, hasLength(16));
      expect(hugeGroup.last.memberIndex, 16);
      expect(hugeGroup.last.taskId, 'swarm:pool-16');

      // Homogeneous copies (`n`) likewise expand into numbered members.
      final copies = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_copies',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {
            'action': 'add',
            'name': 'worker',
            'brief': 'Check slice',
            'n': 2,
          },
        },
      ]).watches;
      expect(copies.map((w) => w.taskId), ['swarm:worker-1', 'swarm:worker-2']);

      // Non-add swarm actions (models, status, title) do not create watches.
      final statusCall = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_status',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'status'},
        },
      ]);
      expect(statusCall.watch, isNull);
      expect(statusCall.stoppedTaskId, isNull);

      // swarm(action: kill) produces a namespaced swarm task id.
      final killScout = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_kill',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'scout'},
        },
      ]);
      expect(killScout.stoppedTaskId, 'swarm:scout');

      // Coordinator's bare `[done]` post quiets the swarm monitor, while a
      // worker's `@coordinator [done]` post does not.
      final coordinatorDone = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_done',
          'name': 'post_message',
          'status': 'completed',
          'rawInput': {'text': '[done] All tests pass'},
        },
      ]);
      expect(coordinatorDone.stoppedTaskId, 'swarm:monitor');
      final workerDone = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_worker_done',
          'name': 'post_message',
          'status': 'completed',
          'rawInput': {'text': '@coordinator [done] finished slice'},
        },
      ]);
      expect(workerDone.stoppedTaskId, isNull);

      // swarm_wait is a running-only passive watch.
      final wait = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_wait',
          'name': 'swarm_wait',
          'status': 'in_progress',
          'rawInput': {'since': 4, 'mentions_only': false},
        },
      ]).watch!;
      expect(wait.kind, AcpBackgroundWatchKind.monitor);
      expect(wait.description, 'Swarm board updates');
      expect(wait.lifecycle, AcpWatchLifecycle.whileRunning);

      // Antigravity run_workflow stays running-only even when output prose
      // contains phrases like "Task finished".
      final wf = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_wf',
          'name': 'run_workflow',
          'status': 'completed',
          'rawInput': {
            'Description': 'Fan out code review',
            'Script': 'result = 42',
            'WaitMsBeforeAsync': 0,
          },
          'rawOutput': 'Task finished with result 42',
        },
      ]).watch!;
      expect(wf.kind, AcpBackgroundWatchKind.workflow);
      expect(wf.description, 'Fan out code review');
      expect(wf.lifecycle, AcpWatchLifecycle.whileRunning);

      // Antigravity schedule stays running-only even when completion prose
      // contains "Timer fired" without a structured or explicit ID.
      final agySchedule = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_sched',
          'name': 'schedule',
          'status': 'completed',
          'rawInput': {'DurationSeconds': 120, 'Prompt': 'Check CI'},
          'rawOutput': 'Timer fired',
        },
      ]).watch!;
      expect(agySchedule.kind, AcpBackgroundWatchKind.schedule);
      expect(agySchedule.lifecycle, AcpWatchLifecycle.whileRunning);
      expect(agySchedule.timeout, const Duration(seconds: 120));

      // A generic schedule that acknowledges an explicit text-only job ID
      // (parenthesized or labeled) stays detached under that job ID.
      final textAckSchedule = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_sched_ack',
          'name': 'schedule',
          'status': 'completed',
          'rawInput': {'DurationSeconds': 120, 'Prompt': 'Check CI'},
          'rawOutput': 'Scheduled wakeup (id: sched_42)',
        },
      ]).watch!;
      expect(textAckSchedule.kind, AcpBackgroundWatchKind.schedule);
      expect(textAckSchedule.taskId, 'sched_42');
      expect(textAckSchedule.lifecycle, AcpWatchLifecycle.detached);

      final textAckCron = _view([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_cron_ack',
          'name': 'schedule',
          'status': 'completed',
          'rawInput': {'CronExpression': '*/5 * * * *', 'Prompt': 'Poll'},
          'rawOutput': 'Cron job: cron_55',
        },
      ]).watch!;
      expect(textAckCron.kind, AcpBackgroundWatchKind.cron);
      expect(textAckCron.taskId, 'cron_55');
      expect(textAckCron.lifecycle, AcpWatchLifecycle.detached);

      // Grouped watch keys never collide with literal `#<n>` tool call IDs.
      final groupedKey = acpBackgroundWatchKey('call_x', memberIndex: 1);
      expect(groupedKey, isNot('call_x#1'));
      expect(acpBackgroundWatchToolCallId(groupedKey), 'call_x');
      expect(acpBackgroundWatchToolCallId('call_x#1'), 'call_x#1');
      expect(acpBackgroundWatchToolCallId('call_x#other'), 'call_x#other');

      // Bridge snapshot parses swarm kind, lifecycle, and memberIndex cleanly.
      final snap = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': const <Object?>[],
        'watches': [
          {
            'sessionId': 'root',
            'toolCallId': 'call_swarm_add',
            'memberIndex': 2,
            'taskId': 'swarm:scout-2',
            'kind': 'swarm',
            'lifecycle': 'after_completion',
            'description': 'scout-2',
            'startedAtMs': 1764850000000,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'call_wait',
            'taskId': 'call_wait',
            'kind': 'monitor',
            'lifecycle': 'while_running',
            'description': 'Swarm board',
            'startedAtMs': 1764850000000,
          },
        ],
      })!;
      expect(snap.watches, hasLength(2));
      expect(snap.watches.first.watch.kind, AcpBackgroundWatchKind.swarm);
      expect(
        snap.watches.first.watch.lifecycle,
        AcpWatchLifecycle.afterCompletion,
      );
      expect(snap.watches.first.watch.memberIndex, 2);
      expect(snap.watches.first.watch.description, 'scout-2');
      expect(snap.watches.last.watch.lifecycle, AcpWatchLifecycle.whileRunning);
      expect(snap.watches.last.watch.memberIndex, isNull);
    });
  });
}
