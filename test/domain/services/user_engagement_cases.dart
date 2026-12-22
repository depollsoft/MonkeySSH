// ignore_for_file: public_member_api_docs

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

void registerDomainServicesUserEngagementTests() {
  group('user_engagement', () {
    final monitor = UserEngagementMonitor.instance;
    final binding = TestWidgetsFlutterBinding.ensureInitialized();

    tearDown(() {
      monitor.stop();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    test('settles while untouched and wakes with the first input', () {
      fakeAsync((async) {
        monitor.start();
        expect(monitor.level.value, UserEngagement.interacting);

        async.elapse(UserEngagementMonitor.interactionWindow);
        expect(monitor.level.value, UserEngagement.watching);

        async.elapse(UserEngagementMonitor.watchingWindow);
        expect(monitor.level.value, UserEngagement.idle);
        expect(async.pendingTimers, isEmpty);

        monitor.recordInteraction();
        expect(monitor.level.value, UserEngagement.interacting);
      });
    });

    test('stays interacting while input keeps coming', () {
      fakeAsync((async) {
        monitor.start();
        for (var i = 0; i < 20; i++) {
          async.elapse(const Duration(seconds: 1));
          monitor.recordInteraction();
          expect(monitor.level.value, UserEngagement.interacting);
        }
        // One timer, however many events arrived.
        expect(async.pendingTimers, hasLength(1));
      });
    });

    test('is away while the app is hidden and returns with it', () {
      fakeAsync((async) {
        monitor.start();
        async.elapse(const Duration(minutes: 5));
        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        expect(monitor.level.value, UserEngagement.away);
        expect(async.pendingTimers, isEmpty);

        // Input that arrives late does not bring back a hidden app.
        monitor.recordInteraction();
        expect(monitor.level.value, UserEngagement.away);

        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(monitor.level.value, UserEngagement.interacting);
        monitor.stop();
      });
    });

    test('runs live unless started', () {
      fakeAsync((async) {
        async.elapse(const Duration(hours: 1));
        expect(monitor.level.value, UserEngagement.interacting);
        expect(terminalOutputPace(monitor.level.value), Duration.zero);
        expect(chatOutputPace(monitor.level.value), Duration.zero);
      });
    });

    test('a timer slows with the user, stops while away and catches up', () {
      fakeAsync((async) {
        monitor.start();
        var ticks = 0;
        final timer = EngagementTimer(
          interacting: const Duration(seconds: 1),
          watching: const Duration(seconds: 10),
          idle: const Duration(minutes: 1),
          onTick: () => ticks++,
        );
        int ticksIn(Duration time) {
          final before = ticks;
          async.elapse(time);
          return ticks - before;
        }

        expect(ticksIn(const Duration(milliseconds: 2900)), 2);
        async.elapse(const Duration(seconds: 1));
        expect(monitor.level.value, UserEngagement.watching);
        expect(ticksIn(const Duration(seconds: 50)), 5);
        async.elapse(const Duration(seconds: 20));
        expect(monitor.level.value, UserEngagement.idle);
        expect(ticksIn(const Duration(minutes: 10)), 10);

        // The first touch ticks at once rather than a second later.
        async.elapse(const Duration(seconds: 30));
        final before = ticks;
        monitor.recordInteraction();
        expect(ticks, before + 1);

        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        expect(ticksIn(const Duration(hours: 1)), 0);
        expect(async.pendingTimers, isEmpty);

        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(ticks, before + 2);
        timer.cancel();
        expect(ticksIn(const Duration(minutes: 5)), 0);
        monitor.stop();
        // Ticks fall on shared wall-clock moments.
      }, initialTime: DateTime.utc(2026));
    });

    test('no change of level stretches the time between ticks', () {
      // The ACP bridge drops a writer that is silent for 90 seconds.
      for (var second = 0; second < 60; second += 5) {
        fakeAsync((async) {
          monitor.start();
          async.elapse(const Duration(minutes: 2));
          final ticks = <Duration>[];
          final timer = EngagementTimer(
            interacting: const Duration(seconds: 30),
            watching: const Duration(minutes: 1),
            idle: const Duration(minutes: 1),
            away: const Duration(minutes: 1),
            onTick: () => ticks.add(async.elapsed),
          );
          async.elapse(Duration(minutes: 3, seconds: second));
          binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          async.elapse(const Duration(minutes: 5));
          for (var i = 1; i < ticks.length; i++) {
            final gap = ticks[i] - ticks[i - 1];
            expect(gap, lessThanOrEqualTo(const Duration(seconds: 75)));
            expect(gap, greaterThanOrEqualTo(const Duration(seconds: 15)));
          }
          expect(ticks.length, greaterThanOrEqualTo(7));
          timer.cancel();
          binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          monitor.stop();
        }, initialTime: DateTime.utc(2026));
      }
    });

    test('timers with one interval tick together', () {
      fakeAsync((async) {
        monitor.start();
        async.elapse(const Duration(minutes: 2));
        final ticks = <(String, Duration)>[];
        final started = async.elapsed;
        EngagementTimer start(String name) => EngagementTimer(
          interacting: const Duration(seconds: 1),
          watching: const Duration(seconds: 1),
          idle: const Duration(minutes: 1),
          onTick: () => ticks.add((name, async.elapsed - started)),
        );

        final first = start('first');
        async.elapse(const Duration(seconds: 20));
        final second = start('second');
        async.elapse(const Duration(minutes: 5));
        first.cancel();
        second.cancel();

        final times = {
          for (final (name, _) in ticks)
            name: [
              for (final (other, at) in ticks)
                if (other == name) at,
            ],
        };
        expect(times['second']!.length, greaterThanOrEqualTo(4));
        expect(times['first'], containsAll(times['second']!));
        monitor.stop();
      }, initialTime: DateTime.utc(2026));
    });
  });
}
