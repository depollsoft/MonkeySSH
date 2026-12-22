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

        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(hours: 1));
        expect(monitor.level.value, UserEngagement.watching);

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
      });
    });

    test('nothing on screen waits, touched or not', () {
      for (final level in [
        UserEngagement.interacting,
        UserEngagement.watching,
      ]) {
        Duration pace({required bool hidden, required bool previewed}) =>
            terminalOutputPace(level, hidden: hidden, previewed: previewed);
        expect(chatOutputPace(level), Duration.zero);
        expect(pace(hidden: false, previewed: false), Duration.zero);
        expect(pace(hidden: false, previewed: true), Duration.zero);
        expect(pace(hidden: true, previewed: true), terminalPreviewInterval);
        expect(
          pace(hidden: true, previewed: false),
          greaterThan(terminalPreviewInterval),
        );
      }
    });

    test('leaving the app catches up what the user takes along', () {
      fakeAsync((async) {
        monitor.start();
        async.elapse(const Duration(minutes: 5));
        expect(monitor.level.value, UserEngagement.watching);
        var ticks = 0;
        final timer = EngagementTimer(
          interval: const Duration(seconds: 1),
          untouched: const Duration(minutes: 1),
          onTick: () => ticks++,
        );
        async.elapse(const Duration(seconds: 5));
        ticks = 0;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        expect(ticks, 1);
        timer.cancel();
        monitor.stop();
      }, initialTime: DateTime.utc(2026));
    });

    test('a timer keeps its interval while the app is only watched', () {
      fakeAsync((async) {
        monitor.start();
        final ticks = <Duration>[];
        final timer = EngagementTimer(
          interval: const Duration(seconds: 5),
          onTick: () => ticks.add(async.elapsed),
        );
        async.elapse(const Duration(minutes: 10));
        expect(ticks.length, greaterThanOrEqualTo(119));
        for (var i = 1; i < ticks.length; i++) {
          expect(
            ticks[i] - ticks[i - 1],
            lessThanOrEqualTo(const Duration(seconds: 5)),
          );
        }
        timer.cancel();
        monitor.stop();
      }, initialTime: DateTime.utc(2026, 1, 1, 0, 0, 1));
    });

    test('unseen work slows down, stops while away and catches up', () {
      fakeAsync((async) {
        monitor.start();
        var ticks = 0;
        final timer = EngagementTimer(
          interval: const Duration(seconds: 1),
          untouched: const Duration(minutes: 1),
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
        async.elapse(const Duration(minutes: 1));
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
            interval: const Duration(seconds: 30),
            untouched: const Duration(minutes: 1),
            away: const Duration(minutes: 1),
            onTick: () => ticks.add(async.elapsed),
          );
          async.elapse(Duration(minutes: 3, seconds: second));
          binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          async.elapse(const Duration(minutes: 5));
          for (var i = 1; i < ticks.length; i++) {
            expect(
              ticks[i] - ticks[i - 1],
              lessThanOrEqualTo(const Duration(minutes: 1)),
            );
          }
          expect(ticks.length, inInclusiveRange(7, 10));
          timer.cancel();
          binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          monitor.stop();
        }, initialTime: DateTime.utc(2026));
      }
    });

    test('a timer is never late when the touches end', () {
      for (var second = 0; second < 60; second++) {
        fakeAsync((async) {
          monitor
            ..start()
            ..recordInteraction();
          final ticks = <Duration>[];
          final timer = EngagementTimer(
            interval: const Duration(minutes: 1),
            onTick: () => ticks.add(async.elapsed),
          );
          for (var i = 0; i < 60 + second; i++) {
            async.elapse(const Duration(seconds: 1));
            monitor.recordInteraction();
          }
          async.elapse(const Duration(minutes: 5));
          expect(monitor.level.value, UserEngagement.watching);
          var last = Duration.zero;
          for (final tick in ticks) {
            expect(tick - last, lessThanOrEqualTo(const Duration(minutes: 1)));
            last = tick;
          }
          expect(ticks.length, inInclusiveRange(6, 8));
          timer.cancel();
          monitor.stop();
        }, initialTime: DateTime.utc(2026, 1, 1, 0, 0, 11));
      }
    });

    test('a touch does not start the interval over', () {
      fakeAsync((async) {
        monitor.start();
        async.elapse(const Duration(minutes: 2));
        final ticks = <Duration>[];
        final timer = EngagementTimer(
          interval: const Duration(minutes: 1),
          onTick: () => ticks.add(async.elapsed),
        );
        async.elapse(const Duration(seconds: 59));
        monitor.recordInteraction();
        async.elapse(const Duration(seconds: 1));
        expect(ticks, [const Duration(minutes: 3)]);
        for (var i = 0; i < 60; i++) {
          monitor.recordInteraction();
          async.elapse(const Duration(seconds: 1));
        }
        expect(ticks, [const Duration(minutes: 3), const Duration(minutes: 4)]);
        timer.cancel();
        monitor.stop();
      }, initialTime: DateTime.utc(2026));
    });

    test('timers with one interval tick together', () {
      fakeAsync((async) {
        monitor.start();
        async.elapse(const Duration(minutes: 2));
        final ticks = <(String, Duration)>[];
        final started = async.elapsed;
        EngagementTimer start(String name) => EngagementTimer(
          interval: const Duration(minutes: 1),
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
