// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/sftp_folder_server.dart';

const _roundTrip = SftpFolderServer.roundTrip;
const _timeout = Duration(seconds: 10);

typedef _Outcome = ({List<String>? names, Object? error, Duration took});

List<String> _identities(List<SftpName> names) => [
  for (final name in names) name.identity,
];

/// Runs [listing] to its end on the fake clock.
_Outcome _run(FakeAsync async, Future<List<SftpName>> Function() listing) {
  async.elapse(const Duration(seconds: 1)); // SFTP handshake
  final start = clock.now();
  _Outcome? outcome;
  void end(List<String>? names, Object? error) => outcome = (
    names: names,
    error: error,
    took: clock.now().difference(start),
  );
  listing().then<void>(
    (names) => end(_identities(names), null),
    onError: (Object error) => end(null, error),
  );
  async.elapse(const Duration(minutes: 30));
  return outcome ?? fail('the listing never ended');
}

_Outcome _list(
  FakeAsync async,
  SftpFolderServer server, {
  bool Function()? stillWanted,
}) => _run(
  async,
  () => SftpClient.listdirWithPageTimeout(
    server.sftp,
    '/folder',
    pageTimeout: _timeout,
    stillWanted: stillWanted,
  ),
);

/// What asking for one page after the other returns.
List<String> _oneByOne(FakeAsync async, SftpFolderServer server) =>
    _run(async, () async {
      final pages = await server.sftp.readdir('/folder').toList();
      return [for (final page in pages) ...page];
    }).names!;

void registerDomainServicesSftpListingTests() {
  group('SFTP folder listing', () {
    for (final (count, roundTrips) in [
      (0, 2),
      (100, 2),
      (1000, 3),
      (10000, 6),
    ]) {
      test('takes $roundTrips round trips for $count names', () {
        fakeAsync((async) {
          final server = SftpFolderServer(sftpFolder(count));
          final outcome = _list(async, server);
          expect(outcome.names, _oneByOne(async, server));
          expect(outcome.took, _roundTrip * roundTrips);
          final plain = _run(async, () => server.sftp.listdir('/folder'));
          expect(plain.names, outcome.names);
          expect(plain.took, _roundTrip * roundTrips);
          server.expectNothingLeft(async);
        });
      });
    }

    test('returns what a listing page by page returns, in that order', () {
      for (var seed = 0; seed < 300; seed++) {
        fakeAsync((async) {
          final random = Random(seed);
          final names = sftpFolder(
            [0, 1, 98, random.nextInt(300), random.nextInt(2500)][seed % 5],
          );
          // Names in Latin-1, which decode to the same text, and files that
          // were replaced while the server read the folder.
          for (var i = random.nextInt(4); i > 0; i--) {
            names
              ..insert(random.nextInt(names.length), [97, 0xE0 + i])
              ..insert(random.nextInt(names.length), [97, 0xF0 + i]);
          }
          if (seed.isEven) {
            names.add(names[random.nextInt(names.length)]);
          }
          SftpFolderServer server() {
            final pages = Random(seed);
            final delays = Random(seed);
            return SftpFolderServer(
              names,
              habit: SftpServerHabit
                  .values[seed % (SftpServerHabit.repeats.index + 1)],
              pageSize: () => 1 + pages.nextInt(100),
              detour: seed % 3 == 0
                  ? null
                  : () => Duration(milliseconds: delays.nextInt(300)),
            );
          }

          final expected = _oneByOne(async, server());
          expect(expected, hasLength(names.length));
          final tested = server();
          final reason = 'seed $seed, ${tested.habit}';
          for (var i = 0; i < 2; i++) {
            expect(_list(async, tested).names, expected, reason: reason);
          }
          tested.expectNothingLeft(async);
        });
      }
    });

    test('has the names behind a wrong end', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(10000),
          habit: SftpServerHabit.endsWhenBusy,
        );
        expect(_list(async, server).names, hasLength(10002));
        server.expectNothingLeft(async);
      });
    });

    for (final parallel in [null, true, false]) {
      test('has the names behind an empty batch (parallel: $parallel)', () {
        fakeAsync((async) {
          final server = SftpFolderServer(
            sftpFolder(10000),
            habit: SftpServerHabit.emptyBatch,
            connection: SftpServerTraits()..parallelReaddir = parallel,
          );
          final names = _list(async, server).names;
          expect(names, hasLength(10002 - 100));
          expect(names, _oneByOne(async, server));
          server.expectNothingLeft(async);
        });
      });
    }

    test('has the names behind an empty batch that overtakes the others', () {
      fakeAsync((async) {
        var replies = 0;
        final server =
            SftpFolderServer(
                sftpFolder(10000),
                habit: SftpServerHabit.emptyBatch,
                detour: () => _roundTrip * (++replies == 8 ? 0 : 1),
              )
              // The last of the first eight requests.
              ..emptyBatch = 7;
        expect(_list(async, server).names, hasLength(10002 - 100));
        server.expectNothingLeft(async);
      });
    });

    for (final parallel in [null, false]) {
      test('reports an error behind an empty batch (parallel: $parallel)', () {
        fakeAsync((async) {
          final server = SftpFolderServer(
            sftpFolder(1000),
            habit: SftpServerHabit.failsBehindEmptyBatch,
            connection: SftpServerTraits()..parallelReaddir = parallel,
          );
          expect(_list(async, server).error, isA<SftpStatusError>());
          server.expectNothingLeft(async);
        });
      });
    }

    test('tells names apart that differ in bytes that are not UTF-8', () {
      fakeAsync((async) {
        final server = SftpFolderServer([
          for (var i = 0; i < 1000; i++)
            [97, 0x80 + i % 64, 0xC0 + i ~/ 64, 98],
        ]);
        final outcome = _list(async, server);
        expect(outcome.names!.toSet(), hasLength(1000));
        expect(outcome.took, _roundTrip * 3);
        expect(server.opened, 1);
      });
    });

    for (final habit in [
      SftpServerHabit.refuses,
      SftpServerHabit.drops,
      SftpServerHabit.repeats,
    ]) {
      test('asks one by one for good when the server ${habit.name}', () {
        fakeAsync((async) {
          final connection = SftpServerTraits(
            ping: SftpFolderServer.answerPing,
          );
          final server = SftpFolderServer(
            sftpFolder(1000),
            habit: habit,
            connection: connection,
          );
          final expected = _oneByOne(async, server);
          final first = _list(async, server);
          expect(first.names, expected);
          expect(server.mostAtOnce, greaterThan(1));
          // 13 round trips one by one; only silence takes longer to notice.
          expect(
            first.took,
            habit == SftpServerHabit.drops
                ? _roundTrip * 16 + const Duration(seconds: 1)
                : _roundTrip * 15,
          );

          final again = SftpFolderServer(
            sftpFolder(1000),
            habit: habit,
            connection: connection,
          );
          for (final next in [server, again]) {
            next.mostAtOnce = 0;
            final outcome = _list(async, next);
            expect(outcome.names, expected);
            expect(outcome.took, _roundTrip * 13);
            expect(next.mostAtOnce, 1);
            next.expectNothingLeft(async);
          }
        });
      });
    }

    // The second time, two batches start with the same name.
    for (final (replaced, seenAgainAt) in [(3, 1000), (98, 200)]) {
      test('keeps asking ahead after file $replaced was replaced', () {
        fakeAsync((async) {
          final names = sftpFolder(1000);
          names.insert(seenAgainAt, names[replaced + 2]);
          final server = SftpFolderServer(names);
          final outcome = _list(async, server);
          expect(outcome.names, hasLength(names.length));
          expect(outcome.names, _oneByOne(async, server));
          names.removeAt(seenAgainAt);
          expect(_list(async, server).took, _roundTrip * 3);
          server.expectNothingLeft(async);
        });
      });
    }

    test('bears with repeated batches as long as new names come', () {
      fakeAsync((async) {
        final server = SftpFolderServer([
          for (final name in sftpFolder(150)) ...[name, name],
        ], pageSize: () => 1);
        expect(_list(async, server).names, _oneByOne(async, server));
      });
    });

    test('gives up on a server that starts over instead of ending', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.startsOver,
        );
        for (var i = 0; i < 2; i++) {
          server.readdirs = 0;
          expect(_list(async, server).error, isA<SftpError>());
          expect(server.readdirs, lessThan(200));
        }
        server.expectNothingLeft(async);
      });
    });

    test('reports a folder that cannot be read to the end', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.failsHalfway,
        );
        expect(_list(async, server).error, isA<SftpStatusError>());
        server
          ..expectNothingLeft(async)
          // One bad folder says nothing about the server.
          ..habit = SftpServerHabit.good;
        expect(_list(async, server).took, _roundTrip * 3);
      });
    });

    test('times out ten seconds after the last reply', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.diesHalfway,
        );
        final start = clock.now().add(const Duration(seconds: 1));
        final outcome = _list(async, server);
        expect(outcome.error, isA<TimeoutException>());
        expect(start.add(outcome.took), server.lastReadReply!.add(_timeout));
        server.expectNothingLeft(async);
      });
    });

    test('a lost link does not slow down a server that was fine before', () {
      fakeAsync((async) {
        final server = SftpFolderServer(sftpFolder(1000));
        _list(async, server);
        server.habit = SftpServerHabit.diesHalfway;
        expect(_list(async, server).error, isA<TimeoutException>());
        server.habit = SftpServerHabit.good;
        expect(_list(async, server).took, _roundTrip * 3);
      });
    });

    test('asks ahead again after a lost link', () {
      fakeAsync((async) {
        final server = SftpFolderServer(sftpFolder(1000));
        Timer(const Duration(milliseconds: 1150), () => server.linkLost = true);
        Timer(const Duration(seconds: 30), () => server.linkLost = false);
        expect(_list(async, server).error, isA<TimeoutException>());
        expect(_list(async, server).took, _roundTrip * 3);
      });
    });

    test('asks ahead again when EOF overtakes a lost page', () {
      fakeAsync((async) {
        final server = SftpFolderServer(sftpFolder(300));
        server.detour = () =>
            server.readdirs == 1 ? _roundTrip * 5 : Duration.zero;
        // EOF arrives after the handshake and two trips. Lose the first page
        // and the probes, then recover before the one-by-one retry.
        Timer(const Duration(milliseconds: 1250), () => server.linkLost = true);
        Timer(const Duration(seconds: 4), () => server.linkLost = false);
        expect(_list(async, server).names, hasLength(302));
        expect(server.opened, 2);
        server.mostAtOnce = 0;
        expect(_list(async, server).names, hasLength(302));
        expect(server.mostAtOnce, greaterThan(1));
        server.expectNothingLeft(async);
      });
    });

    test('asks ahead again after a slow link was lost', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          // Slow enough for a ping between two replies.
          pageCost: const Duration(milliseconds: 1200),
        );
        Timer(const Duration(milliseconds: 3700), () => server.linkLost = true);
        Timer(const Duration(seconds: 60), () => server.linkLost = false);
        expect(_list(async, server).error, isA<TimeoutException>());
        server.mostAtOnce = 0;
        expect(_list(async, server).names, hasLength(1002));
        expect(server.mostAtOnce, greaterThan(1));
      });
    });

    test('recovers from a server that hangs when asked ahead', () {
      fakeAsync((async) {
        final connection = SftpServerTraits(ping: SftpFolderServer.answerPing);
        SftpFolderServer server() => SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.hangs,
          connection: connection,
        );
        expect(_list(async, server()).error, isA<TimeoutException>());
        // The file browser opens a new channel after a timeout.
        expect(_list(async, server()).names, hasLength(1002));
      });
    });

    test('has the names when a server hangs behind the end', () {
      fakeAsync((async) {
        for (final list in [
          _list,
          (FakeAsync async, SftpFolderServer server) =>
              _run(async, () => server.sftp.listdir('/folder')),
        ]) {
          final server = SftpFolderServer(
            sftpFolder(1000),
            habit: SftpServerHabit.hangsAtEnd,
          );
          expect(list(async, server).names, hasLength(1002));
          expect(list(async, server).took, _roundTrip * 13);
          server.expectNothingLeft(async);
        }
      });
    });

    test('waits for slow replies of a server that was fine before', () {
      fakeAsync((async) {
        final server = SftpFolderServer(sftpFolder(1000));
        _list(async, server);
        server
          ..opened = 0
          ..closed.clear()
          ..detour = () => const Duration(seconds: 3);
        expect(_list(async, server).names, hasLength(1002));
        expect(server.opened, 1);
        server.detour = null;
        expect(_list(async, server).took, _roundTrip * 3);
      });
    });

    test('needs no timeout to notice requests that were dropped', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.drops,
        );
        final outcome = _run(async, () => server.sftp.listdir('/folder'));
        expect(outcome.names, hasLength(1002));
        server.expectNothingLeft(async);
      });
    });

    test('reads one by one when a failure is all that a server answers', () {
      fakeAsync((async) {
        for (final list in [
          _list,
          (FakeAsync async, SftpFolderServer server) =>
              _run(async, () => server.sftp.listdir('/folder')),
        ]) {
          final server = SftpFolderServer(sftpFolder(1000));
          list(async, server);
          server.habit = SftpServerHabit.failsOneAndDrops;
          expect(list(async, server).names, hasLength(1002));
          expect(list(async, server).took, _roundTrip * 13);
          server.expectNothingLeft(async);
        }
      });
    });

    test('does not open the folder again after it was left', () {
      fakeAsync((async) {
        final server = SftpFolderServer(
          sftpFolder(1000),
          habit: SftpServerHabit.drops,
        );
        final left = clock.now().add(const Duration(milliseconds: 1500));
        final outcome = _list(
          async,
          server,
          stillWanted: () => clock.now().isBefore(left),
        );
        expect(outcome.error, isA<SftpAbortError>());
        expect(server.opened, 1);
        server.expectNothingLeft(async);
      });
    });

    for (final habit in [SftpServerHabit.good, SftpServerHabit.refuses]) {
      test('stops when nobody wants the folder any more (${habit.name})', () {
        fakeAsync((async) {
          final server = SftpFolderServer(sftpFolder(10000), habit: habit);
          _list(async, server);
          server.readdirs = 0;
          final start = clock.now().add(const Duration(seconds: 1));
          final left = start.add(const Duration(milliseconds: 350));
          final outcome = _list(
            async,
            server,
            stillWanted: () => clock.now().isBefore(left),
          );
          expect(outcome.error, isA<SftpAbortError>());
          expect(outcome.took, _roundTrip * 4);
          expect(server.readdirs, lessThan(100));
          server.expectNothingLeft(async);
        });
      });
    }

    for (final parallel in [null, false]) {
      test('reads nothing when the folder is left while it opens '
          '(parallel: $parallel)', () {
        fakeAsync((async) {
          final server = SftpFolderServer(
            sftpFolder(1000),
            connection: SftpServerTraits()..parallelReaddir = parallel,
          );
          final outcome = _list(async, server, stillWanted: () => false);
          expect(outcome.error, isA<SftpAbortError>());
          expect(outcome.took, _roundTrip);
          expect(server.readdirs, 0);
          server.expectNothingLeft(async);
        });
      });
    }

    test(
      'does not ask again after an empty batch when the folder was left',
      () {
        fakeAsync((async) {
          final server = SftpFolderServer(
            sftpFolder(1000),
            habit: SftpServerHabit.emptyBatch,
            connection: SftpServerTraits()..parallelReaddir = false,
          );
          final left = clock.now().add(const Duration(milliseconds: 1250));
          final outcome = _list(
            async,
            server,
            stillWanted: () => clock.now().isBefore(left),
          );
          expect(outcome.error, isA<SftpAbortError>());
          expect(server.readdirs, 2);
          server.expectNothingLeft(async);
        });
      },
    );

    test('fails once when the connection closes, and leaves no late error', () {
      fakeAsync((async) {
        final server = SftpFolderServer(sftpFolder(10000));
        Timer(
          const Duration(milliseconds: 1350),
          () => server.sftp.close().ignore(),
        );
        final outcome = _list(async, server);
        expect(outcome.error, isA<SftpAbortError>());
        expect(outcome.took, const Duration(milliseconds: 350));
        async.elapse(const Duration(minutes: 1));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('keeps few requests waiting for a slow link', () {
      fakeAsync((async) {
        const pageCost = Duration(milliseconds: 100);
        final slow = SftpFolderServer(sftpFolder(10000), pageCost: pageCost);
        final outcome = _list(async, slow);
        expect(slow.mostAtOnce, lessThanOrEqualTo(12));
        // The link never runs dry: opening, 101 pages and the end.
        expect(outcome.took, _roundTrip * 2 + pageCost * 101);

        final fast = SftpFolderServer(sftpFolder(10000));
        _list(async, fast);
        expect(fast.mostAtOnce, greaterThan(40));
      });
    });
  });
}
