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
  });
}
