import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import 'ssh_exec_queue_crashlytics_cases.dart';

/// Registers tests from ssh_exec_queue_test.dart.
void registerDomainServicesSshExecQueueTests() {
  group('ssh_exec_queue', () {
    group('ssh_exec_queue', () {
      tearDown(resetQueuedSshExecsForTesting);

      for (final (stops, lateResult) in [
        for (final stops in [false, true])
          for (final lateResult in ['never', 'channel', 'error'])
            (stops, lateResult),
      ]) {
        test('${stops ? 'stopped' : 'bounded'} opens release queue slots with '
            'late $lateResult', () async {
          final stop = Completer<void>();
          final openings = [Completer<SSHSession>(), Completer<SSHSession>()];
          final jobs = [
            for (final opening in openings)
              runQueuedSshExec(
                5,
                () => openSshExec(
                  opening.future,
                  stops
                      ? const Duration(minutes: 1)
                      : const Duration(milliseconds: 10),
                  stop: stop.future,
                ),
              ),
          ];
          final errors = [
            for (final job in jobs)
              expectLater(
                job,
                throwsA(
                  stops
                      ? isA<SshExecStoppedException>()
                      : isA<TimeoutException>(),
                ),
              ),
          ];
          final next = runQueuedSshExec(5, () async => 'next');
          expect(activeQueuedSshExecCountForTesting(5), 2);
          expect(pendingQueuedSshExecCountForTesting(5), 1);
          if (stops) stop.complete();
          await Future.wait(errors);
          expect(await next, 'next');
          expect(activeQueuedSshExecCountForTesting(5), 0);
          expect(pendingQueuedSshExecCountForTesting(5), 0);
          final channels = <SSHSession>[];
          for (final opening in openings) {
            if (lateResult == 'channel') {
              final channel = MockSSHSession();
              when(() => channel.channel)
                  .thenReturn(MockUnderlyingSshChannel());
              channels.add(channel);
              opening.complete(channel);
            } else if (lateResult == 'error') {
              opening.completeError(StateError('late failure'));
            }
          }
          if (!stops) stop.complete();
          await pumpEventQueue();
          for (final channel in channels) {
            final underlying = channel.channel;
            verify(underlying.destroy).called(1);
          }
        });
      }

      test('stopping an open channel leaves it to its reader', () async {
        final stop = Completer<void>();
        final channel = MockSSHSession();
        final underlying = MockUnderlyingSshChannel();
        when(() => channel.channel).thenReturn(underlying);
        final opened = await openSshExec(
          Future.value(channel),
          const Duration(minutes: 1),
          stop: stop.future,
        );
        stop.complete();
        await pumpEventQueue();
        expect(opened, same(channel));
        verifyNever(underlying.destroy);
      });

      for (final peerCloses in [true, false]) {
        test('abandoned exec cleanup destroys the channel when the peer '
            '${peerCloses ? 'closes' : 'ignores EOF'}', () async {
          final session = MockSSHSession();
          final channel = MockUnderlyingSshChannel();
          when(() => session.channel).thenReturn(channel);
          when(() => session.done).thenAnswer(
            (_) => peerCloses ? Future.value() : Completer<void>().future,
          );

          await closeAbandonedSshExec(
            session,
            grace: const Duration(milliseconds: 1),
          );

          verify(session.close).called(1);
          verify(channel.destroy).called(1);
        });
      }

      test(
        'a native attachment and short commands share the last server slot',
        () async {
          final existing = Completer<void>();
          final opening = Completer<SSHSession>();
          final closed = Completer<void>();
          final channel = MockSSHSession();
          when(() => channel.done).thenAnswer((_) => closed.future);
          final first = runQueuedSshExec(1, () => existing.future);
          var opens = 0;
          final chat = openNativeChatSshChannel(1, () {
            opens++;
            return opening.future;
          });
          final poll = Completer<void>();
          final background = runQueuedSshExec(1, () => poll.future);
          final probe = runQueuedSshExec(1, () async => 'ready');
          expect(opens, 0);
          existing.complete();
          await first;
          expect(opens, 1);
          opening.complete(channel);
          await chat;
          expect(activeQueuedSshExecCountForTesting(1), 1);
          expect(pendingQueuedSshExecCountForTesting(1), 1);
          expect(
            await runQueuedSshExec(2, () async => 'other host'),
            'other host',
          );
          poll.complete();
          await background;
          expect(await probe, 'ready');
          closed.complete();
          await pumpEventQueue();
          final blocker = Completer<void>();
          final later = runQueuedSshExec(1, () => blocker.future);
          expect(await runQueuedSshExec(1, () async => 'parallel'), 'parallel');
          blocker.complete();
          await later;
        },
      );

      testWidgets(
        'a side channel can open with two native attachments, and releases its own slot',
        (tester) async {
          final ends = List.generate(4, (_) => Completer<void>());
          var opens = 0;
          Future<SSHSession> open() async {
            final end = ends[opens++];
            final channel = MockSSHSession();
            when(() => channel.done).thenAnswer((_) => end.future);
            return channel;
          }

          await openNativeChatSshChannel(1, open);
          await openNativeChatSshChannel(1, open);
          await expectLater(
            openSideChatSshChannel(
              1,
              () async => throw StateError('open failed'),
            ),
            throwsStateError,
          );
          await openSideChatSshChannel(1, open);
          final next = openSideChatSshChannel(1, open);
          await tester.pump();
          expect(opens, 3);
          ends[2].completeError(StateError('connection lost'));
          await tester.pump();
          await next;
          expect(opens, 4);
          for (final i in [0, 1, 3]) {
            ends[i].complete();
          }
          await tester.pump();
        },
      );

      testWidgets('held native channels count until the peer closes them', (
        tester,
      ) async {
        final ends = List.generate(3, (_) => Completer<void>());
        var opens = 0;
        Future<SSHSession> open() async {
          final end = ends[opens++];
          final channel = MockSSHSession();
          when(() => channel.done).thenAnswer((_) => end.future);
          return channel;
        }

        final first = openNativeChatSshChannel(1, open);
        final second = openNativeChatSshChannel(1, open);
        await tester.pump();
        await Future.wait([first, second]);
        // A restored chat and a background preload can stay open for hours.
        // A third SSH attach waits, but the launch probes still have to run.
        final third = openNativeChatSshChannel(1, open);
        final order = <String>[];
        final release = Completer<void>();
        final active = runQueuedSshExec(1, () {
          order.add('active');
          return release.future;
        });
        final discovery = runQueuedSshExec(
          1,
          () async => order.add('discovery'),
          priority: SshExecPriority.low,
        );
        final probe = runQueuedSshExec(1, () async => order.add('probe'));
        await tester.pump();
        expect(opens, 2);
        expect(order, ['active']);
        expect(pendingQueuedSshExecCountForTesting(1), 3);
        release.complete();
        await tester.pump();
        expect(order, ['active', 'probe', 'discovery']);
        await Future.wait([active, probe, discovery]);
        expect(opens, 2);

        ends.first.complete();
        await tester.pump();
        await third;
        expect(opens, 3);
        final expired = expectLater(
          openNativeChatSshChannel(1, open),
          throwsA(isA<TimeoutException>()),
        );
        await tester.pump(const Duration(seconds: 11));
        await expired;
        expect(pendingQueuedSshExecCountForTesting(1), 0);

        ends[1].completeError(StateError('connection lost'));
        ends[2].complete();
        await tester.pump();
        expect(opens, 3);
        expect(await runQueuedSshExec(1, () async => 'ready'), 'ready');
      });

      test('limits normal exec jobs per connection', () async {
        final startedJobs = <int>[];
        final completers = List.generate(5, (_) => Completer<int>());
        final futures = [
          for (var index = 0; index < completers.length; index++)
            runQueuedSshExec(1, () {
              startedJobs.add(index);
              return completers[index].future;
            }),
        ];

        await pumpEventQueue();

        expect(startedJobs, [0, 1]);
        expect(activeQueuedSshExecCountForTesting(1), 2);
        expect(pendingQueuedSshExecCountForTesting(1), 3);

        completers[0].complete(0);
        await pumpEventQueue();

        expect(startedJobs, [0, 1, 2]);
        expect(activeQueuedSshExecCountForTesting(1), 2);
        expect(pendingQueuedSshExecCountForTesting(1), 2);

        for (var index = 1; index < completers.length; index++) {
          completers[index].complete(index);
        }

        expect(await Future.wait(futures), [0, 1, 2, 3, 4]);
      });

      test(
        'keeps low-priority discovery from occupying every exec slot',
        () async {
          final startedJobs = <String>[];
          final lows = List.generate(4, (_) => Completer<String>());
          final normal = Completer<String>();

          final lowFutures = [
            for (var index = 0; index < lows.length; index++)
              runQueuedSshExec(2, () {
                startedJobs.add('low-$index');
                return lows[index].future;
              }, priority: SshExecPriority.low),
          ];

          await pumpEventQueue();

          expect(startedJobs, ['low-0']);
          expect(activeQueuedSshExecCountForTesting(2), 1);
          expect(pendingQueuedSshExecCountForTesting(2), 3);

          final normalFuture = runQueuedSshExec(2, () {
            startedJobs.add('normal');
            return normal.future;
          });

          await pumpEventQueue();

          expect(startedJobs, ['low-0', 'normal']);
          expect(activeQueuedSshExecCountForTesting(2), 2);
          expect(pendingQueuedSshExecCountForTesting(2), 3);

          normal.complete('normal');
          await pumpEventQueue();

          expect(startedJobs, ['low-0', 'normal']);

          lows[0].complete('low-0');
          await pumpEventQueue();

          expect(startedJobs, ['low-0', 'normal', 'low-1']);

          for (var index = 1; index < lows.length; index++) {
            lows[index].complete('low-$index');
          }

          expect(await Future.wait([...lowFutures, normalFuture]), [
            'low-0',
            'low-1',
            'low-2',
            'low-3',
            'normal',
          ]);
        },
      );

      test('a queued job runs in the zone it was submitted from', () async {
        const tag = #submitter;
        final release = Completer<void>();
        final seen = <String, Object?>{};
        Future<void> submit(String name, {Future<void>? hold}) => runZoned(
          () => runQueuedSshExec(9, () async {
            seen[name] = Zone.current[tag];
            await hold;
          }),
          zoneValues: {tag: name},
        );

        // Two jobs fill the connection; the third waits and is started by
        // whichever of them finishes, which must not lend it its own zone.
        final quiet = submit('quiet', hold: release.future);
        final other = submit('other', hold: release.future);
        final queued = submit('queued');
        expect(pendingQueuedSshExecCountForTesting(9), 1);
        release.complete();
        await Future.wait([quiet, other, queued]);

        expect(seen, {'quiet': 'quiet', 'other': 'other', 'queued': 'queued'});
      });

      test(
        'a stale queue finishing after reset keeps its replacement',
        () async {
          final stale = Completer<void>();
          final staleFuture = runQueuedSshExec(4, () => stale.future);
          await pumpEventQueue();
          resetQueuedSshExecsForTesting();

          final blockers = [Completer<void>(), Completer<void>()];
          final active = [
            for (final blocker in blockers)
              runQueuedSshExec(4, () => blocker.future),
          ];
          final queued = runQueuedSshExec(4, () async => 'queued');
          await pumpEventQueue();
          expect(activeQueuedSshExecCountForTesting(4), 2);
          expect(pendingQueuedSshExecCountForTesting(4), 1);

          stale.complete();
          await staleFuture;
          await pumpEventQueue();

          expect(activeQueuedSshExecCountForTesting(4), 2);
          expect(pendingQueuedSshExecCountForTesting(4), 1);

          for (final blocker in blockers) {
            blocker.complete();
          }
          expect(await queued, 'queued');
          await Future.wait(active);
          expect(activeQueuedSshExecCountForTesting(4), 0);
        },
      );
    });
    registerSshExecQueueCrashlyticsTests();
  });
}
