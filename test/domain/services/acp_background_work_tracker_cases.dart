// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_background_work_tracker.dart';

import '../../helpers/acp_background_probe.dart';

/// A timer that runs only when the test fires it.
final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback);

  final Duration delay;
  final void Function() callback;
  var _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

final class _Harness {
  _Harness() {
    tracker = AcpBackgroundWorkTracker(
      clock: () => now,
      onExpired: () => expirations++,
      timer: (delay, callback) {
        final timer = _ManualTimer(delay, callback);
        timers.add(timer);
        return timer;
      },
    );
  }

  late final AcpBackgroundWorkTracker tracker;
  DateTime now = DateTime(2026, 11, 29, 12);
  final timers = <_ManualTimer>[];
  int expirations = 0;

  _ManualTimer? get pending => timers.where((t) => t.isActive).lastOrNull;

  bool feed(
    List<Map<String, Object?>> updates, {
    String? scope,
    bool promptOpen = false,
  }) {
    var changed = false;
    for (final update in updates) {
      changed |= tracker.observe(
        scope: scope,
        sessionId: scope ?? 'root',
        update: AcpSessionUpdate.fromJson(update),
        promptOpen: promptOpen,
      );
    }
    return changed;
  }

  /// Moves the clock to the pending deadline and fires it.
  void elapse(Duration duration) {
    now = now.add(duration);
    pending?.fire();
  }
}

void registerDomainServicesAcpBackgroundWorkTrackerTests() {
  group('AcpBackgroundWorkTracker', () {
    test(
      'a background command runs until its terminal exits without a code',
      () {
        final harness = _Harness();
        final updates = probeBackgroundBash();
        harness.feed(updates.sublist(0, updates.length - 1), promptOpen: true);
        expect(
          harness.tracker.state.commands,
          isEmpty,
          reason: 'the call has not detached yet',
        );

        expect(harness.feed([updates.last], promptOpen: true), isTrue);
        final command = harness.tracker.state.commands['toolu_bg']!;
        expect(command.description, 'Sleep 20s then print a marker');
        expect(command.command, 'sleep 20; echo done');
        expect(command.taskId, 'bk1');
        expect(command.outputPath, probeOutputPath);
        expect(command.sessionId, 'root');

        // The exit arrives after the prompt returned and starts no turn.
        expect(harness.feed([probeBackgroundBashExit()]), isTrue);
        expect(harness.tracker.state.isEmpty, isTrue);
      },
    );

    group('a command shown in a display terminal', () {
      test('runs until the terminal reports an exit status', () {
        final harness = _Harness()
          ..feed(probeDisplayTerminalBackgroundBash(), promptOpen: true);
        final command = harness.tracker.state.commands['toolu_bg']!;
        expect(command.command, 'sleep 8; echo done');
        expect(command.description, 'Wait, then print a marker');

        expect(harness.feed(probeDisplayTerminalExit()), isTrue);
        expect(harness.tracker.state.isEmpty, isTrue);
      });

      test('that exited before its call completed never starts', () {
        final harness = _Harness();
        final updates = probeDisplayTerminalBackgroundBash();
        final completed = updates.indexWhere(
          (update) => update['status'] == 'completed',
        );
        harness
          ..feed(updates.sublist(0, completed), promptOpen: true)
          ..feed(probeDisplayTerminalExit(), promptOpen: true)
          ..feed(updates.sublist(completed), promptOpen: true);
        expect(harness.tracker.state.commands, isEmpty);
      });

      test('ends only in the scope whose terminal exited', () {
        final harness = _Harness()
          ..feed(probeDisplayTerminalBackgroundBash(), promptOpen: true)
          ..feed(
            probeDisplayTerminalBackgroundBash(),
            scope: 'child',
            promptOpen: true,
          );
        expect(harness.tracker.state.commands, hasLength(2));

        harness.feed(probeDisplayTerminalExit(), scope: 'child');
        expect(harness.tracker.state.commands.keys, ['toolu_bg']);
      });

      test('keeps running through a cleared exit or another terminal', () {
        final harness = _Harness()
          ..feed(probeDisplayTerminalBackgroundBash(), promptOpen: true);
        expect(
          harness.feed([
            {
              'sessionUpdate': 'terminal_update',
              'terminalId': 'toolu_bg',
              'exitStatus': null,
            },
            {
              'sessionUpdate': 'terminal_update',
              'terminalId': 'toolu_other',
              'exitStatus': {'exitCode': 0},
            },
          ]),
          isFalse,
        );
        expect(harness.tracker.state.commands.keys, ['toolu_bg']);
      });

      // A call names its terminal in its content, or attaches it with an ACP
      // v2 content chunk.
      final attachments = <String, List<Map<String, Object?>>>{
        'content': [
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-1',
            'name': 'Bash',
            'status': 'pending',
            'kind': 'execute',
            'content': [
              {'type': 'terminal', 'terminalId': 'display-2'},
            ],
            'rawInput': {'command': 'sleep 8', 'run_in_background': true},
          },
        ],
        'content chunk': [
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-1',
            'name': 'Bash',
            'status': 'pending',
            'kind': 'execute',
            'rawInput': {'command': 'sleep 8', 'run_in_background': true},
          },
          {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'call-1',
            'content': {'type': 'terminal', 'terminalId': 'display-2'},
          },
        ],
      };
      for (final MapEntry(key: how, value: attach) in attachments.entries) {
        test('ends only on the terminal its call names in its $how', () {
          Map<String, Object?> exitOf(String terminalId) => {
            'sessionUpdate': 'terminal_update',
            'terminalId': terminalId,
            'exitStatus': <String, Object?>{},
          };
          final harness = _Harness()
            ..feed([
              ...attach,
              {
                'sessionUpdate': 'tool_call_update',
                'toolCallId': 'call-1',
                'status': 'completed',
              },
            ], promptOpen: true);
          expect(harness.tracker.state.commands.keys, ['call-1']);

          expect(harness.feed([exitOf('call-1')]), isFalse);
          expect(harness.tracker.state.commands.keys, ['call-1']);

          expect(harness.feed([exitOf('display-2')]), isTrue);
          expect(harness.tracker.state.commands, isEmpty);
        });
      }

      group('whose terminal exits before the call names it', () {
        const start = <String, Object?>{
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-1',
          'name': 'Bash',
          'status': 'pending',
          'kind': 'execute',
          'rawInput': {'command': 'sleep 8', 'run_in_background': true},
        };
        const complete = <String, Object?>{
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-1',
          'status': 'completed',
        };
        Map<String, Object?> exitStatusOf(Object? exitStatus) => {
          'sessionUpdate': 'terminal_update',
          'terminalId': 'display-2',
          'exitStatus': exitStatus,
        };
        final names = <String, Map<String, Object?>>{
          'content': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-1',
            'content': [
              {'type': 'terminal', 'terminalId': 'display-2'},
            ],
          },
          'content chunk': {
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': 'call-1',
            'content': {'type': 'terminal', 'terminalId': 'display-2'},
          },
        };
        for (final MapEntry(key: how, value: name) in names.entries) {
          test('never starts when its $how names it before completion', () {
            final harness = _Harness()
              ..feed([
                start,
                exitStatusOf(<String, Object?>{}),
                name,
                complete,
              ], promptOpen: true);
            expect(harness.tracker.state.commands, isEmpty);
          });

          test('ends when its $how names it after completion', () {
            final harness = _Harness()
              ..feed([
                start,
                exitStatusOf(<String, Object?>{}),
                complete,
              ], promptOpen: true);
            expect(harness.tracker.state.commands.keys, ['call-1']);

            expect(harness.feed([name]), isTrue);
            expect(harness.tracker.state.commands, isEmpty);
          });
        }

        test('keeps running when the exit was cleared first', () {
          final harness = _Harness()
            ..feed([
              start,
              exitStatusOf(<String, Object?>{}),
              exitStatusOf(null),
              names['content chunk']!,
              complete,
            ], promptOpen: true);
          expect(harness.tracker.state.commands.keys, ['call-1']);
        });
      });
    });

    test('a stop request naming the task ends the command', () {
      final harness = _Harness()
        ..feed(probeBackgroundBash(taskId: 'b5'), promptOpen: true);
      expect(harness.tracker.state.commands, hasLength(1));
      harness.feed(
        probeTaskStop(taskId: 'other', structured: false),
        promptOpen: true,
      );
      expect(harness.tracker.state.commands, hasLength(1));
      harness.feed(
        probeTaskStop(taskId: 'b5', structured: false),
        promptOpen: true,
      );
      expect(harness.tracker.state.commands, isEmpty);
    });

    test('a watch lasts until its timeout, by the injected clock', () {
      final harness = _Harness()..feed(probeMonitor(), promptOpen: true);
      final watch = harness.tracker.state.watches['toolu_mon']!;
      expect(watch.taskId, 'mt1');
      expect(watch.description, 'probe ticks');
      expect(watch.startedAt, harness.now);
      expect(watch.expiresAt, harness.now.add(const Duration(minutes: 1)));
      expect(harness.pending!.delay, const Duration(minutes: 1));

      // A timer that fires early changes nothing.
      harness.elapse(const Duration(seconds: 30));
      expect(harness.tracker.state.watches, hasLength(1));
      expect(harness.expirations, 0);
      harness.elapse(const Duration(seconds: 30));
      expect(harness.tracker.state.watches, isEmpty);
      expect(harness.expirations, 1);
      expect(harness.pending, isNull);
    });

    test('a stop request or a reset ends a watch', () {
      final harness = _Harness()
        ..feed(probeMonitor(), promptOpen: true)
        ..feed(probeTaskStop(taskId: 'mt1'), promptOpen: true);
      expect(harness.tracker.state.watches, isEmpty);

      harness.feed(probeMonitor(id: 'm2', taskId: 'mt2'), promptOpen: true);
      expect(harness.tracker.reset(), isTrue);
      expect(harness.tracker.state.isEmpty, isTrue);
      expect(harness.pending, isNull);
    });

    test('output with no prompt open is a turn until the cycle ends', () {
      final harness = _Harness();
      expect(harness.feed([probeAgentChunk('OK')], promptOpen: true), isFalse);
      expect(harness.tracker.state.agentTurn, isFalse);

      harness.feed([probeUsage(), probeAgentChunk('Monitor event: tick-1')]);
      expect(harness.tracker.state.agentTurn, isTrue);
      harness.feed([probeUsage()]);
      expect(harness.tracker.state.agentTurn, isTrue);
      harness.feed([probeUsage(endsCycle: true)]);
      expect(harness.tracker.state.agentTurn, isFalse);

      harness.feed([probeAgentChunk('again')]);
      expect(harness.tracker.endAgentTurn(), isTrue);
      expect(harness.tracker.state.agentTurn, isFalse);
    });

    test('a quiet unprompted turn ends after the idle timeout', () {
      final harness = _Harness()..feed([probeAgentChunk('tick')]);
      expect(harness.pending!.delay, const Duration(seconds: 8));
      harness.elapse(const Duration(seconds: 8));
      expect(harness.tracker.state.agentTurn, isFalse);
      expect(harness.expirations, 1);

      // A root tool call still running keeps the turn going.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'grep',
          'kind': 'search',
          'status': 'in_progress',
        },
      ]);
      expect(harness.tracker.state.agentTurn, isTrue);
      harness.elapse(const Duration(seconds: 8));
      expect(harness.tracker.state.agentTurn, isTrue);
      harness
        ..feed([
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'grep',
            'status': 'completed',
          },
        ])
        ..elapse(const Duration(seconds: 8));
      expect(harness.tracker.state.agentTurn, isFalse);
    });

    test("a subagent's output is not the root agent's turn", () {
      final harness = _Harness()
        ..feed([
          {
            'sessionUpdate': 'tool_call',
            '_meta': {
              'claudeCode': {
                'toolName': 'Bash',
                'parentToolUseId': 'toolu_agent',
              },
            },
            'toolCallId': 'nested',
            'kind': 'execute',
            'status': 'pending',
          },
        ])
        ..feed([probeAgentChunk('child says hi')], scope: 'child-session');
      expect(harness.tracker.state.agentTurn, isFalse);
    });

    test('updates marked only with subagent: true do not start, hold open, or end root turns', () {
      final harness = _Harness()
        // Neither top-level nor namespaced subagent: true starts a root turn.
        ..feed([
          {
            'sessionUpdate': 'agent_message_chunk',
            '_meta': {'subagent': true},
            'content': {'type': 'text', 'text': 'subagent reply'},
          },
          {
            'sessionUpdate': 'tool_call',
            '_meta': {
              'claudeCode': {'toolName': 'Bash', 'subagent': true},
            },
            'toolCallId': 'sub_tool_1',
            'kind': 'execute',
            'status': 'in_progress',
          },
        ]);
      expect(harness.tracker.state.agentTurn, isFalse);

      // Start a real root unprompted turn, then open an in-progress subagent
      // tool call marked only with subagent: true (no parentToolCallId).
      harness.feed([
        probeAgentChunk('root update'),
        {
          'sessionUpdate': 'tool_call',
          '_meta': {'subagent': true},
          'toolCallId': 'sub_tool_2',
          'kind': 'execute',
          'status': 'in_progress',
        },
        {
          'sessionUpdate': 'tool_call',
          '_meta': {
            'provider': {'subagent': true},
          },
          'toolCallId': 'sub_tool_3',
          'kind': 'search',
          'status': 'in_progress',
        },
      ]);
      expect(harness.tracker.state.agentTurn, isTrue);

      // A subagent usage_update must not prematurely end the root turn.
      harness.feed([
        {
          'sessionUpdate': 'usage_update',
          '_meta': {
            'subagent': true,
            '_claude/origin': {'type': 'assistant'},
          },
          'cost': {'amount': 0.01, 'currency': 'USD'},
        },
      ]);
      expect(harness.tracker.state.agentTurn, isTrue);

      // The in-progress subagent tool calls must not prevent the root turn
      // from expiring once the root agent goes quiet.
      harness.elapse(const Duration(seconds: 8));
      expect(harness.tracker.state.agentTurn, isFalse);
    });

    test('updates an in-progress monitor in place when metadata arrives', () {
      final harness = _Harness()
        ..feed([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'm_live',
            'name': 'Monitor',
            'status': 'in_progress',
          },
        ], promptOpen: true);
      final initial = harness.tracker.state.watches['m_live']!;
      expect(initial.taskId, 'm_live');
      expect(initial.description, isNull);

      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'm_live',
          'rawInput': {'description': 'PR checks', 'timeout_ms': 120000},
          '_meta': {
            'claudeCode': {
              'toolName': 'Monitor',
              'toolResponse': {'taskId': 'mt9', 'timeoutMs': 120000},
            },
          },
          'status': 'completed',
        },
      ], promptOpen: true);
      final updated = harness.tracker.state.watches['m_live']!;
      expect(updated.taskId, 'mt9');
      expect(updated.description, 'PR checks');
      expect(updated.startedAt, initial.startedAt);
      expect(
        updated.expiresAt,
        initial.startedAt.add(const Duration(minutes: 2)),
      );
    });

    test('adoptSnapshot restores live commands and watches with remaining '
        'expiry timers and skips expired items', () {
      final harness = _Harness();
      final started = harness.now.subtract(const Duration(minutes: 2));
      final liveExpiry = harness.now.add(const Duration(minutes: 3));
      final expired = harness.now.subtract(const Duration(seconds: 5));
      final snapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': [
          {
            'sessionId': 'root',
            'toolCallId': 'bg1',
            'title': 'npm run dev',
            'command': 'npm run dev',
            'taskId': 'b1',
          },
          {'sessionId': 'other', 'toolCallId': 'bg_other', 'title': 'ignored'},
        ],
        'watches': [
          {
            'sessionId': 'root',
            'toolCallId': 'mon1',
            'taskId': 'mt1',
            'kind': 'monitor',
            'description': 'Watch CI',
            'startedAtMs': started.millisecondsSinceEpoch,
            'expiresAtMs': liveExpiry.millisecondsSinceEpoch,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'mon_expired',
            'taskId': 'mt_old',
            'kind': 'monitor',
            'startedAtMs': started.millisecondsSinceEpoch,
            'expiresAtMs': expired.millisecondsSinceEpoch,
          },
        ],
      })!;

      final changed = harness.tracker.adoptSnapshot(
        snapshot,
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(changed, isTrue);
      expect(harness.tracker.state.commands.keys, ['bg1']);
      expect(harness.tracker.state.watches.keys, ['mon1']);
      expect(harness.pending!.delay, const Duration(minutes: 3));

      harness.elapse(const Duration(minutes: 3));
      expect(harness.tracker.state.watches, isEmpty);
      expect(harness.expirations, 1);
    });

    test('retracts provisional watches when merged metadata marks them '
        'durable or daemon', () {
      final harness = _Harness()
        ..feed([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'cron_dur',
            'name': 'CronCreate',
            'status': 'in_progress',
          },
        ], promptOpen: true);
      expect(harness.tracker.state.watches, hasLength(1));

      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'cron_dur',
          'rawInput': {'cron': '0 9 * * *', 'prompt': 'Daily', 'durable': true},
          'status': 'completed',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches, isEmpty);
    });

    test('replaceSnapshot reconciles with subsequent live exits and respects '
        'session-scoped stops', () {
      final harness = _Harness();
      final started = harness.now;
      final snapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': [
          {
            'sessionId': 'sess-a',
            'toolCallId': 'bg_a',
            'title': 'dev A',
            'taskId': 'dev',
          },
          {
            'sessionId': 'sess-b',
            'toolCallId': 'bg_b',
            'title': 'dev B',
            'taskId': 'dev',
          },
        ],
        'watches': [
          {
            'sessionId': 'sess-a',
            'toolCallId': 'mon_a',
            'taskId': 'mt1',
            'kind': 'monitor',
            'startedAtMs': started.millisecondsSinceEpoch,
            'expiresAtMs': started
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        ],
      })!;

      harness.tracker.replaceSnapshot(snapshot);
      // Stopping task "dev" in sess-a must only remove sess-a's command.
      harness.tracker.observe(
        scope: 'sess-a',
        sessionId: 'sess-a',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'stop_a',
          'name': 'stop_bash',
          'rawInput': {'shellId': 'dev'},
          'status': 'completed',
        }),
        promptOpen: true,
        sameScope: (other) => other == 'sess-a',
      );
      final projA = harness.tracker.project(
        ownsSession: (id) => id == 'sess-a',
        scopeFor: (id) => id == 'sess-a' ? null : id,
      );
      final projB = harness.tracker.project(
        ownsSession: (id) => id == 'sess-b',
        scopeFor: (id) => id == 'sess-b' ? null : id,
      );
      expect(projA.commands, isEmpty);
      expect(projA.watches.keys, ['mon_a']);
      expect(projB.commands.keys, ['bg_b']);
    });

    test('preserves snapshot-backed watches across sparse status-only and '
        'name-only updates and retracts on failure or disqualification', () {
      final harness = _Harness();
      final started = harness.now;
      final snapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': const <Object?>[],
        'watches': [
          {
            'sessionId': 'root',
            'toolCallId': 'mon_live',
            'taskId': 'mt_real',
            'kind': 'monitor',
            'description': 'Watch deploy',
            'startedAtMs': started.millisecondsSinceEpoch,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'cron_live',
            'taskId': 'cron_real',
            'kind': 'cron',
            'description': 'Session poll',
            'scheduleExpression': '*/5 * * * *',
            'startedAtMs': started.millisecondsSinceEpoch,
            'expiresAtMs': started
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
            'recurring': false,
          },
        ],
      })!;

      harness.tracker.replaceSnapshot(snapshot);

      // Sparse status-only update (no name/input) must keep restored watch.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'mon_live',
          'status': 'completed',
        }),
        promptOpen: true,
      );
      var projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches['mon_live']?.taskId, 'mt_real');
      expect(projected.watches['mon_live']?.description, 'Watch deploy');
      expect(projected.watches['mon_live']?.expiresAt, isNull);

      // Sparse name-only update must not overwrite taskId with toolCallId
      // fallback or invent a default timeout for a persistent watch.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'mon_live',
          'name': 'Monitor',
          'status': 'completed',
        }),
        promptOpen: true,
      );
      // Sparse name-only update on one-shot cron must preserve recurring/expiry.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'cron_live',
          'name': 'CronCreate',
          'status': 'completed',
        }),
        promptOpen: true,
      );
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches['mon_live']?.taskId, 'mt_real');
      expect(projected.watches['mon_live']?.expiresAt, isNull);
      expect(projected.watches['cron_live']?.taskId, 'cron_real');
      expect(projected.watches['cron_live']?.recurring, isFalse);
      expect(
        projected.watches['cron_live']?.expiresAt,
        started.toUtc().add(const Duration(minutes: 5)),
      );

      // Stopping the real task ID still matches the preserved monitor.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'stop_mon',
          'name': 'TaskStop',
          'rawInput': {'task_id': 'mt_real'},
          'status': 'completed',
        }),
        promptOpen: true,
      );
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches.containsKey('mon_live'), isFalse);
      expect(projected.watches.containsKey('cron_live'), isTrue);

      // Disqualifying metadata (durable: true) retracts the restored cron.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'cron_live',
          'rawInput': {'durable': true},
          'status': 'completed',
        }),
        promptOpen: true,
      );
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches, isEmpty);

      // Explicit failure also retracts a snapshot-backed watch.
      harness.tracker.reset();
      harness.tracker.replaceSnapshot(snapshot);
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'mon_live',
          'status': 'failed',
        }),
        promptOpen: true,
      );
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches.containsKey('mon_live'), isFalse);

      // Persistent monitor with timeout_ms stays persistent both locally and
      // when a sparse update after a snapshot carries timeoutMs.
      harness.tracker.reset();
      harness.tracker.replaceSnapshot(snapshot);
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'mon_live',
          'name': 'Monitor',
          '_meta': {
            'claudeCode': {
              'toolResponse': {'timeoutMs': 120000},
            },
          },
          'status': 'completed',
        }),
        promptOpen: true,
      );
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'mon_persist_local',
          'name': 'Monitor',
          'rawInput': {'persistent': true, 'timeout_ms': 120000},
          'status': 'completed',
        }),
        promptOpen: true,
      );
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.watches['mon_live']?.expiresAt, isNull);
      expect(projected.watches['mon_persist_local']?.expiresAt, isNull);
    });

    test('tracks Copilot CLI async shell with auto shellId and clears it on '
        'read_bash shell_exit or nameless stop_bash', () {
      // Start async shell without explicit shellId in rawInput, scoped like
      // `_BridgeAttachment`.
      final harness = _Harness()
        ..feed(
          [
            {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'call_async_1',
              'title': 'sleep 2 && echo ok',
              'kind': 'execute',
              'status': 'pending',
              'rawInput': {
                'command': 'sleep 2 && echo ok',
                'description': 'Sleep and print ok',
                'mode': 'async',
              },
            },
            {
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call_async_1',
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
          ],
          scope: 'root',
          promptOpen: true,
        );
      var projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.commands.keys, ['call_async_1']);
      expect(projected.commands['call_async_1']?.taskId, '0');

      // An older bridge snapshot omitting taskId must not wipe local taskId.
      final olderSnapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': [
          {
            'sessionId': 'root',
            'toolCallId': 'call_async_1',
            'title': 'sleep 2 && echo ok',
            'command': 'sleep 2 && echo ok',
          },
        ],
        'watches': const <Object?>[],
      })!;
      harness.tracker.replaceSnapshot(olderSnapshot);
      projected = harness.tracker.project(
        ownsSession: (id) => id == 'root',
        scopeFor: (id) => id == 'root' ? null : id,
      );
      expect(projected.commands['call_async_1']?.taskId, '0');

      // Detached Copilot services do not enter active background commands.
      harness.feed(
        [
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call_detached_1',
            'title': 'npm run dev',
            'kind': 'execute',
            'status': 'completed',
            'rawInput': {
              'command': 'npm run dev',
              'mode': 'async',
              'detach': true,
            },
            'rawOutput': {
              'content':
                  '<command started in detached background with shellId: 9>',
              'structuredContent': {'shellId': '9'},
            },
          },
        ],
        scope: 'root',
        promptOpen: true,
      );
      expect(harness.tracker.state.commands, hasLength(1));

      // Polling read_bash while still running keeps the command active.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_poll',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': '0', 'delay': 1},
          'rawOutput': {
            'content': '<command with shellId: 0 is still running after 1s>',
            'structuredContent': {'shellId': '0'},
          },
        }),
        promptOpen: true,
      );
      expect(harness.tracker.state.commands, hasLength(1));

      // read_bash reporting shell_exit clears the command.
      harness.tracker.observe(
        scope: 'root',
        sessionId: 'root',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_done',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': '0', 'delay': 5},
          'rawOutput': {
            'content': 'ok\n<shellId: 0 completed with exit code 0>',
            'contents': [
              {'type': 'shell_exit', 'shellId': '0', 'exitCode': 0},
            ],
            'structuredContent': {'shellId': '0'},
          },
        }),
        promptOpen: true,
      );
      expect(harness.tracker.state.commands, isEmpty);

      // Start a second async shell and stop it via nameless stop_bash.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_async_2',
          'title': 'sleep 60',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'command': 'sleep 60', 'mode': 'async'},
          'rawOutput': {
            'content': '<command started in background with shellId: 1>',
            'structuredContent': {'shellId': '1'},
          },
        },
      ], promptOpen: true);
      expect(harness.tracker.state.commands, hasLength(1));

      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_stop_1',
          'title': 'Stopping shell session',
          'kind': 'execute',
          'status': 'completed',
          'rawInput': {'shellId': '1'},
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': '<command with id: 1 stopped>',
              },
            },
          ],
          'rawOutput': {
            'content': '<command with id: 1 stopped>',
            'structuredContent': {'shellId': '1'},
          },
        },
      ], promptOpen: true);
      expect(harness.tracker.state.commands, isEmpty);
    });

    test('legacy bridge snapshots do not reinstate locally excluded commands '
        'or watches and respect session scoping', () {
      final harness = _Harness()
        // 1. Live detached service and durable cron in sess-a are excluded locally.
        ..feed(
          [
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
              'rawOutput': {
                'content':
                    '<command started in detached background with shellId: 9>',
                'structuredContent': {'shellId': '9'},
              },
            },
            {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'cron_dur',
              'title': 'CronCreate',
              'status': 'completed',
              'rawInput': {
                'cron': '0 9 * * *',
                'prompt': 'Daily',
                'durable': true,
              },
            },
          ],
          scope: 'sess-a',
          promptOpen: true,
        );
      expect(harness.tracker.state.commands, isEmpty);
      expect(harness.tracker.state.watches, isEmpty);

      // An older bridge still treats detach=true and durable crons as active
      // and sends a snapshot after the live completion update. Exclusions are
      // scoped to sess-a, so sess-b's items with the same toolCallId stay live.
      final legacySnapshot = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': [
          {
            'sessionId': 'sess-a',
            'toolCallId': 'call_det',
            'title': 'npm run dev',
            'command': 'npm run dev',
          },
          {
            'sessionId': 'sess-b',
            'toolCallId': 'call_det',
            'title': 'sleep 30',
            'command': 'sleep 30',
            'taskId': 'b0',
          },
        ],
        'watches': [
          {
            'sessionId': 'sess-a',
            'toolCallId': 'cron_dur',
            'taskId': 'cron_dur',
            'kind': 'cron',
            'startedAtMs': harness.now.millisecondsSinceEpoch,
            'recurring': true,
          },
          {
            'sessionId': 'sess-b',
            'toolCallId': 'cron_dur',
            'taskId': 'cron_dur',
            'kind': 'cron',
            'startedAtMs': harness.now.millisecondsSinceEpoch,
            'recurring': true,
          },
        ],
      })!;
      harness.tracker.replaceSnapshot(legacySnapshot);
      var projA = harness.tracker.project(
        ownsSession: (id) => id == 'sess-a',
        scopeFor: (id) => id == 'sess-a' ? null : id,
      );
      var projB = harness.tracker.project(
        ownsSession: (id) => id == 'sess-b',
        scopeFor: (id) => id == 'sess-b' ? null : id,
      );
      expect(projA.commands, isEmpty);
      expect(projA.watches, isEmpty);
      expect(projB.commands.keys, ['call_det']);
      expect(projB.watches.keys, ['cron_dur']);

      // 2. A command cleared locally via shell_exit stays excluded when a
      // legacy bridge later re-emits it in a snapshot.
      harness.tracker.observe(
        scope: 'sess-b',
        sessionId: 'sess-b',
        update: AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_read_b0',
          'title': 'Reading shell output',
          'kind': 'read',
          'status': 'completed',
          'rawInput': {'shellId': 'b0', 'delay': 1},
          'rawOutput': {
            'contents': [
              {'type': 'shell_exit', 'shellId': 'b0', 'exitCode': 0},
            ],
            'structuredContent': {'shellId': 'b0'},
          },
        }),
        promptOpen: true,
        sameScope: (other) => other == 'sess-b',
      );
      expect(harness.tracker.state.commands, isEmpty);

      final changed = harness.tracker.replaceSnapshot(legacySnapshot);
      expect(changed, isFalse);
      expect(harness.tracker.state.commands, isEmpty);

      // 3. adoptSnapshot honors the same exclusions until reset().
      expect(
        harness.tracker.adoptSnapshot(
          legacySnapshot,
          ownsSession: (_) => true,
          scopeFor: (id) => id,
        ),
        isFalse,
      );
      expect(harness.tracker.state.commands, isEmpty);

      harness.tracker.reset();
      expect(harness.tracker.replaceSnapshot(legacySnapshot), isTrue);
      projA = harness.tracker.project(
        ownsSession: (id) => id == 'sess-a',
        scopeFor: (id) => id == 'sess-a' ? null : id,
      );
      projB = harness.tracker.project(
        ownsSession: (id) => id == 'sess-b',
        scopeFor: (id) => id == 'sess-b' ? null : id,
      );
      expect(projA.commands.keys, ['call_det']);
      expect(projA.watches.keys, ['cron_dur']);
      expect(projB.commands.keys, ['call_det']);
      expect(projB.watches.keys, ['cron_dur']);
    });

    test('endAgentTurn clears orphaned root tool calls so later unprompted '
        'turns still expire', () {
      final harness = _Harness()
        ..feed([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call_cancelled_mid_flight',
            'title': 'sleep 20',
            'kind': 'execute',
            'status': 'pending',
          },
        ], promptOpen: true);

      // Turn ends (e.g. cancelled) without a terminal tool_call_update.
      harness.tracker.endAgentTurn();

      // A later unprompted update starts an unprompted turn that must expire
      // after the idle timeout rather than staying pinned by the stale call.
      harness.feed([probeAgentChunk('late note')]);
      expect(harness.tracker.state.agentTurn, isTrue);
      harness.elapse(const Duration(seconds: 8));
      expect(harness.tracker.state.agentTurn, isFalse);
    });

    test('tracks Antigravity swarm workers, swarm_wait, run_workflow, and '
        'in-progress schedule lifecycle accurately', () {
      // Failed swarm add (e.g. invalid model) never appears as a live worker.
      final harness = _Harness()
        ..feed([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'add_bad',
            'name': 'swarm',
            'status': 'in_progress',
            'rawInput': {'action': 'add', 'name': 'scout', 'model': 'bad'},
          },
        ], promptOpen: true);
      expect(harness.tracker.state.watches, isEmpty);
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'add_bad',
          'name': 'swarm',
          'status': 'failed',
          'rawInput': {'action': 'add', 'name': 'scout', 'model': 'bad'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches, isEmpty);

      // Successful swarm adds create persistent swarm watches.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_scout',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'scout', 'brief': 'Check'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_w1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'worker-1', 'brief': 'Slice 1'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_w2',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'worker-2', 'brief': 'Slice 2'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_wdocs',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'worker-docs', 'brief': 'Docs'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_mon',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'monitor', 'brief': 'Stall'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches, hasLength(5));
      expect(
        harness.tracker.state.watches['add_scout']?.kind,
        AcpBackgroundWatchKind.swarm,
      );

      // swarm_wait, run_workflow, and agy schedule show while in_progress and
      // clear immediately on completed (without rawOutput).
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'wait_1',
          'name': 'swarm_wait',
          'status': 'in_progress',
          'rawInput': {'since': 1},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'wf_1',
          'name': 'run_workflow',
          'status': 'in_progress',
          'rawInput': {'Description': 'Review PR', 'WaitMsBeforeAsync': 0},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'sched_1',
          'name': 'schedule',
          'status': 'in_progress',
          'rawInput': {'DurationSeconds': 120, 'Prompt': 'Ping'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches, hasLength(8));

      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'wait_1',
          'name': 'swarm_wait',
          'status': 'completed',
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'wf_1',
          'name': 'run_workflow',
          'status': 'completed',
          'rawOutput': 'Task finished cleanly',
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'sched_1',
          'name': 'schedule',
          'status': 'completed',
          'rawOutput': 'Timer fired',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches, hasLength(5));
      expect(harness.tracker.state.watches.containsKey('wait_1'), isFalse);
      expect(harness.tracker.state.watches.containsKey('wf_1'), isFalse);
      expect(harness.tracker.state.watches.containsKey('sched_1'), isFalse);

      // Killing "worker" removes worker-1 and worker-2 while sparing worker-docs.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_group',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'worker'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_scout',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'scout'},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watches.keys,
        unorderedEquals(['add_wdocs', 'add_mon']),
      );

      // Coordinator's bare `[done]` post clears the stall monitor.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'post_done',
          'name': 'post_message',
          'status': 'completed',
          'rawInput': {'text': '[done] Shipped'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.keys, ['add_wdocs']);

      // Grouped spawns (`n: 2` and `tasks: [...]`) track each member
      // individually so killing `review-1` then `review-2` clears the group.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_review_n',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'review', 'n': 2},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_shard',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {
            'action': 'add',
            'name': 'audit',
            'tasks': ['a.dart', 'b.dart'],
          },
        },
      ], promptOpen: true);
      final rev1Key = acpBackgroundWatchKey('add_review_n', memberIndex: 1);
      final rev2Key = acpBackgroundWatchKey('add_review_n', memberIndex: 2);
      final shard1Key = acpBackgroundWatchKey('add_shard', memberIndex: 1);
      final shard2Key = acpBackgroundWatchKey('add_shard', memberIndex: 2);
      expect(
        harness.tracker.state.watches.keys,
        unorderedEquals(['add_wdocs', rev1Key, rev2Key, shard1Key, shard2Key]),
      );

      // Kill review-1 individually; review-2 stays live.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_r1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'review-1'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey(rev1Key), isFalse);
      expect(harness.tracker.state.watches.containsKey(rev2Key), isTrue);

      // A duplicate completed update on add_review_n must not resurrect review-1.
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'add_review_n',
          'name': 'swarm',
          'status': 'completed',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey(rev1Key), isFalse);

      // Kill review-2 individually and kill the `audit` group by base name.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_r2',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'review-2'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_audit',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'audit'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.keys, ['add_wdocs']);

      // Duplicate completed updates carrying original rawInput after final
      // member kill and whole-group kill must not recreate stopped workers.
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'add_review_n',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'review', 'n': 2},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'add_shard',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {
            'action': 'add',
            'name': 'audit',
            'tasks': ['a.dart', 'b.dart'],
          },
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.keys, ['add_wdocs']);
    });

    test('handles snapshot-primed lifecycles, opaque tool IDs, late swarm '
        'metadata, text schedule IDs, and replayed kill calls safely', () {
      final harness = _Harness();
      final startedMs = harness.now.millisecondsSinceEpoch;

      // 1. Snapshot-primed whileRunning watches clear on sparse status-only
      // completed updates, while detached/afterCompletion watches survive.
      final primed = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': const <Object?>[],
        'watches': [
          {
            'sessionId': 'root',
            'toolCallId': 'snap_wait',
            'taskId': 'snap_wait',
            'kind': 'monitor',
            'lifecycle': 'while_running',
            'description': 'Swarm board',
            'startedAtMs': startedMs,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'snap_mon',
            'taskId': 'mon_1',
            'kind': 'monitor',
            'lifecycle': 'detached',
            'description': 'CI logs',
            'startedAtMs': startedMs,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'snap_grp',
            'memberIndex': 1,
            'taskId': 'swarm:slice-1',
            'kind': 'swarm',
            'lifecycle': 'after_completion',
            'description': 'slice-1',
            'startedAtMs': startedMs,
          },
          {
            'sessionId': 'root',
            'toolCallId': 'snap_grp',
            'memberIndex': 2,
            'taskId': 'swarm:slice-2',
            'kind': 'swarm',
            'lifecycle': 'after_completion',
            'description': 'slice-2',
            'startedAtMs': startedMs,
          },
        ],
      })!;
      expect(
        harness.tracker.adoptSnapshot(
          primed,
          ownsSession: (_) => true,
          scopeFor: (_) => null,
        ),
        isTrue,
      );
      expect(harness.tracker.state.watches, hasLength(4));

      // Sparse status-only completion clears snap_wait, keeps snap_mon and snap_grp.
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'snap_wait',
          'status': 'completed',
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'snap_mon',
          'status': 'completed',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey('snap_wait'), isFalse);
      expect(harness.tracker.state.watches.containsKey('snap_mon'), isTrue);
      expect(
        harness.tracker.state.watchForToolCall('snap_grp')?.taskId,
        'swarm:slice-1',
      );

      // Kill one snapshot-primed grouped member, then the rest via group name.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_slice_1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'slice-1'},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watchForToolCall('snap_grp')?.taskId,
        'swarm:slice-2',
      );
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_slice_all',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'slice'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watchForToolCall('snap_grp'), isNull);

      // 2. Opaque tool call IDs ending in `#1` / `#other` never collide with
      // grouped members spawned by call `x`.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'x#1',
          'name': 'Monitor',
          'status': 'completed',
          'rawInput': {'description': 'Independent hash-1'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'x#other',
          'name': 'Monitor',
          'status': 'completed',
          'rawInput': {'description': 'Independent hash-other'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'x',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'alpha', 'n': 2},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey('x#1'), isTrue);
      expect(harness.tracker.state.watches.containsKey('x#other'), isTrue);
      expect(
        harness.tracker.state.watchForToolCall('x')?.kind,
        AcpBackgroundWatchKind.swarm,
      );
      // Updating `x` to failed removes alpha-1/alpha-2 only, never x#1/x#other.
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'x',
          'status': 'failed',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey('x#1'), isTrue);
      expect(harness.tracker.state.watches.containsKey('x#other'), isTrue);
      expect(harness.tracker.state.watchForToolCall('x'), isNull);

      // 3. Late-arriving rawInput after status: completed creates the worker.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'late_input',
          'name': 'swarm',
          'status': 'completed',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watchForToolCall('late_input'), isNull);
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'late_input',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'late'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches['late_input']?.taskId, 'swarm:late');

      // 4. Late group metadata (`n: 2`) on a completed spawn expands to both
      // numbered members and drops the superseded single watch.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'late_group',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'batch'},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watches['late_group']?.taskId,
        'swarm:batch',
      );
      harness.feed([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'late_group',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'batch', 'n': 2},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey('late_group'), isFalse);
      expect(
        harness
            .tracker
            .state
            .watches[acpBackgroundWatchKey('late_group', memberIndex: 1)]
            ?.taskId,
        'swarm:batch-1',
      );
      expect(
        harness
            .tracker
            .state
            .watches[acpBackgroundWatchKey('late_group', memberIndex: 2)]
            ?.taskId,
        'swarm:batch-2',
      );

      // 5. Generic schedule with text-only parenthesized ID survives completed
      // and stops via that ID.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'sched_text',
          'name': 'schedule',
          'status': 'completed',
          'rawInput': {'DurationSeconds': 180, 'Prompt': 'Check'},
          'rawOutput': 'Scheduled job (id: sched_42)',
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches['sched_text']?.taskId, 'sched_42');
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'stop_sched_text',
          'name': 'manage_task',
          'status': 'completed',
          'rawInput': {'Action': 'kill', 'TaskId': 'sched_42'},
        },
      ], promptOpen: true);
      expect(harness.tracker.state.watches.containsKey('sched_text'), isFalse);

      // 6. Replaying an earlier kill or `[done]` call never kills a replacement
      // worker spawned later with the same name.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_scout_1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'scout'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_scout_1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'scout'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_scout_2',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'scout'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'kill_scout_1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'scout'},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watches['add_scout_2']?.taskId,
        'swarm:scout',
      );

      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_mon_1',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'monitor'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'done_1',
          'name': 'post_message',
          'status': 'completed',
          'rawInput': {'text': '[done] round 1'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'add_mon_2',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'monitor'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'done_1',
          'name': 'post_message',
          'status': 'completed',
          'rawInput': {'text': '[done] round 1'},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watches['add_mon_2']?.taskId,
        'swarm:monitor',
      );

      // 7. replaceSnapshot preserves detached schedules/crons across sparse
      // completed updates that omit the original response ID, and preserves
      // grouped member keys cleanly while cleaning up dropped grouped calls.
      final detachedScheduleSnap = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': const <Object?>[],
        'watches': [
          {
            'sessionId': 'sess-1',
            'toolCallId': 'det_sched',
            'taskId': 'agy_timer_1',
            'kind': 'schedule',
            'description': 'Check deploy',
            'startedAtMs': startedMs,
            'expiresAtMs': startedMs + 120000,
          },
          {
            'sessionId': 'sess-1',
            'toolCallId': 'det_cron',
            'taskId': 'agy_cron_1',
            'kind': 'cron',
            'description': 'Poll',
            'scheduleExpression': '*/5 * * * *',
            'startedAtMs': startedMs,
            'recurring': true,
          },
        ],
      })!;
      harness.tracker.replaceSnapshot(detachedScheduleSnap);
      harness.feed(
        [
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'det_sched',
            'name': 'schedule',
            'status': 'completed',
            'rawInput': {'DurationSeconds': 120, 'Prompt': 'Check deploy'},
          },
          {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'det_cron',
            'name': 'schedule',
            'status': 'completed',
            'rawInput': {'CronExpression': '*/5 * * * *', 'Prompt': 'Poll'},
          },
        ],
        scope: 'sess-1',
        promptOpen: true,
      );
      final restoredSchedules = harness.tracker.project(
        ownsSession: (s) => s == 'sess-1',
        scopeFor: (s) => s == 'sess-1' ? null : s,
      );
      expect(restoredSchedules.watches['det_sched']?.taskId, 'agy_timer_1');
      expect(
        restoredSchedules.watches['det_sched']?.lifecycle,
        AcpWatchLifecycle.detached,
      );
      expect(restoredSchedules.watches['det_cron']?.taskId, 'agy_cron_1');
      expect(
        restoredSchedules.watches['det_cron']?.lifecycle,
        AcpWatchLifecycle.detached,
      );

      // 8. A completed single spawn that is explicitly killed cannot be
      // resurrected by a late completed update expanding it to `n: 2`.
      harness.feed([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'killed_then_expanded',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'ephemeral'},
        },
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'kill_ephemeral',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'kill', 'name': 'ephemeral'},
        },
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'killed_then_expanded',
          'name': 'swarm',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'ephemeral', 'n': 2},
        },
      ], promptOpen: true);
      expect(
        harness.tracker.state.watchForToolCall('killed_then_expanded'),
        isNull,
      );

      final groupSnap = AcpBackgroundWorkSnapshot.tryFromJson({
        'commands': const <Object?>[],
        'watches': [
          {
            'sessionId': 'sess-1',
            'toolCallId': 'grp_call',
            'memberIndex': 1,
            'taskId': 'swarm:w-1',
            'kind': 'swarm',
            'lifecycle': 'after_completion',
            'description': 'w-1',
            'startedAtMs': startedMs,
          },
          {
            'sessionId': 'sess-1',
            'toolCallId': 'grp_call',
            'memberIndex': 2,
            'taskId': 'swarm:w-2',
            'kind': 'swarm',
            'lifecycle': 'after_completion',
            'description': 'w-2',
            'startedAtMs': startedMs,
          },
        ],
      })!;
      harness.tracker.replaceSnapshot(groupSnap);
      final projected = harness.tracker.project(
        ownsSession: (s) => s == 'sess-1',
        scopeFor: (s) => s == 'sess-1' ? null : s,
      );
      expect(projected.watches, hasLength(2));
      expect(projected.watchForToolCall('grp_call')?.taskId, 'swarm:w-1');
      // Dropping the group via an empty authoritative snapshot clears state.
      expect(
        harness.tracker.replaceSnapshot(AcpBackgroundWorkSnapshot()),
        isTrue,
      );
      expect(harness.tracker.state.watches, isEmpty);
    });
  });
}
