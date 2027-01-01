// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/slow_sftp_server.dart';

const _kib = 1024;
const _mib = 1024 * _kib;

/// A server with a file of [size] bytes, for tests on the clock of [_async].
class _Server extends SlowSftpServer {
  _Server(
    this._async, {
    required super.bytesPerSecond,
    super.delay,
    super.downloadsLeaveRoom,
    int size = 8 * _mib,
  }) : super(
         DistantSftpClient(
           InMemorySftpClient()
             ..writeFile('/home/demo/big', Uint8List(size))
             ..writeFile('/home/demo/picture', Uint8List(128 * _kib))
             ..writeFile('/home/demo/empty', Uint8List(0)),
         ),
       );

  final FakeAsync _async;

  Future<int> download(String name) async {
    final file = await client.open('/home/demo/$name');
    return (await file.readBytes()).length;
  }

  Future<void> upload(int size) async {
    final file = await client.createPrivateFile('/home/demo/new');
    await file.writeBytes(Uint8List(size));
  }

  /// How long [request] takes.
  Duration time(Future<void> Function() request) {
    final start = _async.elapsed;
    Duration? took;
    request().then((_) => took = _async.elapsed - start);
    while (took == null && _async.elapsed < const Duration(minutes: 20)) {
      _async.elapse(const Duration(milliseconds: 50));
    }
    return took!;
  }
}

/// Reads parts of a file with [contents] that is a long download already, while
/// the user comes and goes. The server answers with less than was asked for, in
/// any order, refuses some reads, and has less than the caller expects.
///
/// Each read must bring exactly what is there, or an error.
void _readAtRandom(
  Random random,
  Uint8List contents, {
  required String reason,
}) => fakeAsync((async) {
  int between(int least, int most) => least + random.nextInt(most - least + 1);
  final size = between(_mib + 1, contents.length);
  var isUsed = true;
  int? refused;
  final server = _Server(
    async,
    bytesPerSecond: between(100, 8000) * 1000,
    delay: Duration(milliseconds: between(1, 100)),
    downloadsLeaveRoom: () => isUsed,
  );
  final shortReplies = random.nextInt(3) * 0.2;
  server.answersRead = (request) {
    final SftpReadPacket(:requestId, :offset) = request;
    SftpPacket status(int code) =>
        SftpStatusPacket(requestId: requestId, code: code, message: '');
    if (offset >= size) return status(SftpStatusCode.eof);
    var end = min(offset + request.length, size);
    if (refused != null && offset <= refused! && refused! < end) {
      return random.nextBool()
          ? status(SftpStatusCode.failure)
          : SftpDataPacket(requestId, Uint8List(0));
    }
    if (random.nextDouble() < shortReplies) end = between(offset + 1, end);
    return SftpDataPacket(
      requestId,
      Uint8List.sublistView(contents, offset, end),
    );
  };
  if (random.nextBool()) {
    server.holdsBack = () => Duration(milliseconds: random.nextInt(50));
  }
  Timer.periodic(Duration(milliseconds: between(20, 2000)), (_) {
    isUsed = random.nextBool();
  });
  Timer.periodic(Duration(milliseconds: between(500, 9000)), (_) {
    server.worksFor = Duration(milliseconds: random.nextInt(3) * 40);
  });

  late final SftpFile file;
  server.client.open('/home/demo/big').then((opened) => file = opened);
  async.elapse(const Duration(seconds: 1));

  /// Reads up to three parts at the same time.
  void read({bool refuses = false, bool closes = false}) {
    refused = null;
    var pending = 0;
    void part(int offset, int length) {
      final end = min(offset + length, size);
      final expected = offset < end
          ? Uint8List.sublistView(contents, offset, end)
          : Uint8List(0);
      final isRefused = refused != null && offset <= refused! && refused! < end;
      pending++;
      file
          .readBytes(offset: offset, length: length)
          .then<void>(
            (bytes) {
              pending--;
              expect(isRefused, isFalse, reason: reason);
              expect(listEquals(bytes, expected), isTrue, reason: reason);
            },
            onError: (Object error) {
              pending--;
              expect(error, isA<SftpError>(), reason: reason);
              expect(isRefused || closes, isTrue, reason: '$reason: $error');
            },
          );
    }

    if (file.isClosed) return;
    for (var i = random.nextInt(3); i >= 0; i--) {
      final length = between(1, 400 * _kib);
      // Some begin a number of small pieces before the end of the file.
      final offset = random.nextInt(4) == 0
          ? size - between(1, 60) * 8 * _kib
          : random.nextInt(size + 50 * _kib);
      if (refuses) refused ??= offset + random.nextInt(length);
      part(offset, length);
    }
    if (closes) {
      async.elapse(Duration(milliseconds: random.nextInt(1500)));
      file.close().ignore();
    }
    async.elapse(const Duration(minutes: 2));
    expect(pending, 0, reason: reason);
  }

  // It is a long download from here on.
  var warm = 0;
  file.readBytes(length: _mib).then((bytes) => warm = bytes.length);
  async.elapse(const Duration(minutes: 1));
  expect(warm, _mib, reason: reason);
  for (var i = 0; i < 20; i++) {
    read(refuses: random.nextInt(4) == 0);
  }
  read(closes: true);
});

void registerDomainServicesSftpTransferWindowTests() {
  group('file data under way over SFTP', () {
    for (final (what, start) in [
      ('upload', (_Server server) => server.upload(4 * _mib)),
      ('download', (_Server server) => server.download('big')),
    ]) {
      test('lets a small request through soon during a large $what', () {
        fakeAsync((async) {
          final server = _Server(async, bytesPerSecond: 64 * _kib);
          start(server).ignore();
          async.elapse(const Duration(seconds: 30));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(seconds: 4)),
          );
        });
      });
    }

    test('goes on for a moment while no request reaches the server', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        var received = 0;
        server.client
            .open('/home/demo/big')
            .then(
              (file) => file.read().listen((part) => received += part.length),
            );
        async.elapse(const Duration(seconds: 45));
        server.silent = true;
        final before = received;
        async.elapse(const Duration(seconds: 10));
        expect(received - before, 192 * _kib);
      });
    });

    test('does not grow again and again on a link that is only slow', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        server.download('big').ignore();
        async.elapse(const Duration(seconds: 25));
        final waits = [
          for (var i = 0; i < 25; i++)
            server.time(() => server.client.stat('/home/demo')),
        ];
        // It may try once every half a minute, which one or two of them notice.
        const usual = Duration(milliseconds: 3200);
        expect(
          waits.where((wait) => wait > usual),
          hasLength(lessThan(5)),
          reason: '$waits',
        );
      });
    });

    test('does not take empty files for a fast link', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 512 * _kib);
        // Their size is not known before, so each asks for a whole chunk.
        for (var i = 0; i < 16; i++) {
          server.download('empty').ignore();
        }
        async.elapse(const Duration(seconds: 1));
        server.download('big').ignore();
        for (var i = 0; i < 6; i++) {
          async.elapse(const Duration(milliseconds: 500));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(seconds: 2)),
          );
        }
      });
    });

    test('gives a picture its turn during a large download', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        server.download('big').ignore();
        async.elapse(const Duration(seconds: 25));
        expect(
          server.time(() => server.download('picture')),
          lessThan(const Duration(seconds: 15)),
        );
      });
    });

    test('is enough for a fast link to a distant server', () {
      fakeAsync((async) {
        final server = _Server(
          async,
          bytesPerSecond: 8 * _mib,
          delay: const Duration(milliseconds: 250),
          size: 32 * _mib,
        );
        expect(
          server.time(() => server.download('big')),
          lessThan(const Duration(seconds: 8)),
        );
      });
    });

    test('is enough again after the way to the server became longer', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: _mib, size: 24 * _mib);
        Timer(const Duration(seconds: 5), () {
          server.delay = const Duration(milliseconds: 500);
        });
        expect(
          server.time(() => server.download('big')),
          lessThan(const Duration(seconds: 45)),
        );
      });
    });

    group('of a long download', () {
      late bool isUsed;
      setUp(() => isUsed = true);

      /// How long a small request takes during a download from [server], and
      /// how many bytes a second of that arrive meanwhile.
      ({Duration stat, double rate}) during(FakeAsync async, _Server server) {
        var got = 0;
        server.client.open('/home/demo/big').then((file) {
          file.read(onProgress: (bytes) => got = bytes).drain<void>();
        });
        async.elapse(const Duration(seconds: 25));
        final before = got;
        final start = async.elapsed;
        var longest = Duration.zero;
        for (var i = 0; i < 10; i++) {
          final took = server.time(() => server.client.stat('/home/demo'));
          if (took > longest) longest = took;
          async.elapse(const Duration(milliseconds: 2300));
        }
        final seconds = (async.elapsed - start).inMilliseconds / 1000;
        return (stat: longest, rate: (got - before) / seconds);
      }

      for (final (link, bytesPerSecond, delay, size) in [
        ('a slow link', 64 * _kib, 25, 8 * _mib),
        ('a link of 3 Mbit/s', 366 * _kib, 25, 24 * _mib),
        ('a fast link', 2 * _mib, 5, 112 * _mib),
        ('a distant server', _mib, 150, 56 * _mib),
      ]) {
        test('is only what keeps $link busy', () {
          fakeAsync((async) {
            final delays = Duration(milliseconds: delay);
            final (:stat, :rate) = during(
              async,
              _Server(
                async,
                downloadsLeaveRoom: () => isUsed,
                bytesPerSecond: bytesPerSecond,
                delay: delays,
                size: size,
              ),
            );
            expect(
              stat,
              lessThan(delays * 2 + const Duration(milliseconds: 250)),
            );
            expect(rate, greaterThan(bytesPerSecond * 0.95));
          });
        });
      }

      test('keeps any link busy, but no more than that', () {
        for (final kibPerSecond in [64, 128, 256, 500, 1024, 2048]) {
          for (final delay in [5, 25, 42, 75, 150]) {
            fakeAsync((async) {
              final bytesPerSecond = kibPerSecond * _kib;
              final (:stat, :rate) = during(
                async,
                _Server(
                  async,
                  downloadsLeaveRoom: () => isUsed,
                  bytesPerSecond: bytesPerSecond,
                  delay: Duration(milliseconds: delay),
                  size: 60 * bytesPerSecond,
                ),
              );
              final reason = '$kibPerSecond KiB/s, $delay ms each way';
              // A slow link far away would need more than the room.
              final isNear = kibPerSecond > 64 && delay < 150;
              expect(
                rate,
                greaterThan(bytesPerSecond * (isNear ? 0.95 : 0.85)),
                reason: reason,
              );
              // The room is what the link moves in a round trip and 60 ms, and
              // half a piece may be over it.
              final piece = 8000 / kibPerSecond;
              final room = max(2 * piece, 2 * delay + piece + 60);
              expect(
                stat.inMilliseconds,
                lessThan(2 * delay + room * 9 / 8 + 10),
                reason: reason,
              );
            });
          }
        }
      });

      test('is small again soon after the link stood still', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 128 * _kib,
            downloadsLeaveRoom: () => isUsed,
          );
          server.download('big').ignore();
          async.elapse(const Duration(seconds: 20));
          for (var i = 0; i < 40; i++) {
            server.standStill(const Duration(milliseconds: 600));
            async.elapse(const Duration(milliseconds: 700));
          }
          async.elapse(const Duration(seconds: 3));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(milliseconds: 300)),
          );
        });
      });

      test('is small when the link became slower after the last file', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 8 * _mib,
            downloadsLeaveRoom: () => isUsed,
          );
          server
            ..time(() => server.download('big'))
            ..slowDown(128 * _kib);
          async.elapse(const Duration(seconds: 10));
          server.download('big').ignore();
          async.elapse(const Duration(seconds: 12));
          for (var i = 0; i < 10; i++) {
            expect(
              server.time(() => server.client.stat('/home/demo')),
              lessThan(const Duration(milliseconds: 500)),
            );
            async.elapse(const Duration(milliseconds: 500));
          }
        });
      });

      test('goes on beside one small file after the other', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            downloadsLeaveRoom: () => isUsed,
            bytesPerSecond: 256 * _kib,
            size: 32 * _mib,
          );
          var got = 0;
          server.client.open('/home/demo/big').then((file) {
            file.read(onProgress: (bytes) => got = bytes).drain<void>();
          });
          var files = 0;
          var goesOn = true;
          Future<void> next() async {
            while (goesOn) {
              await server.download('picture');
              files++;
            }
          }

          for (var i = 0; i < 4; i++) {
            next().ignore();
          }
          async.elapse(const Duration(seconds: 40));
          final before = got;
          expect(before, greaterThan(_mib));
          async.elapse(const Duration(seconds: 40));
          expect(got - before, greaterThan(_mib));
          expect(files, greaterThan(50));
          // What was measured with other files in front doesn't stay.
          goesOn = false;
          async.elapse(const Duration(seconds: 25));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(milliseconds: 300)),
          );
        });
      });

      // Probe once the file has passed its first MiB, while even the
      // faster of the two transfers is still busy.
      for (final (link, bytesPerSecond, work, probe, stat, limit) in [
        ('a fast', 6 * _mib, 50, 4, 250, 1.05),
        ('a slow', 128 * _kib, 50, 12, 300, 1.05),
        ('a fast', 6 * _mib, 100, 8, 350, 1.05),
        ('a fast', 6 * _mib, 500, 40, 1200, 1.15),
      ]) {
        test(
          'is enough on $link link for a server that needs $work ms for each '
          'request',
          () {
            Duration time({required bool isTouched}) => fakeAsync((async) {
              isUsed = isTouched;
              final server = _Server(
                async,
                bytesPerSecond: bytesPerSecond,
                downloadsLeaveRoom: () => isUsed,
              )..worksFor = Duration(milliseconds: work);
              Duration? latency;
              if (isTouched) {
                Timer(Duration(seconds: probe), () async {
                  final start = async.elapsed;
                  await server.client.stat('/home/demo');
                  latency = async.elapsed - start;
                });
              }
              final elapsed = server.time(() => server.download('big'));
              if (isTouched) {
                expect(latency, isNotNull);
                expect(latency, lessThan(Duration(milliseconds: stat)));
              }
              return elapsed;
            });
            final untouched = time(isTouched: false);
            expect(time(isTouched: true), lessThan(untouched * limit));
          },
        );
      }

      test('is as much as ever once nobody uses the app', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 8 * _mib,
            delay: const Duration(milliseconds: 250),
            size: 32 * _mib,
            downloadsLeaveRoom: () => isUsed,
          );
          Timer(const Duration(seconds: 3), () => isUsed = false);
          expect(
            server.time(() => server.download('big')),
            lessThan(const Duration(seconds: 9)),
          );
        });
      });

      test('a long read shares the limit with a second file', () {
        fakeAsync((async) {
          isUsed = false;
          final server = _Server(
            async,
            bytesPerSecond: 128 * _mib,
            downloadsLeaveRoom: () => isUsed,
          );
          late SftpFile first;
          late SftpFile second;
          server.time(() async {
            first = await server.client.open('/home/demo/big');
            second = await server.client.open('/home/demo/big');
            await first.readBytes();
          });
          var requested = 0;
          server.answersRead = (request) {
            requested += request.length;
            return SftpDataPacket(request.requestId, Uint8List(request.length));
          };
          isUsed = true;
          const chunk = 64 * _kib;
          var finished = 0;
          for (var i = 0; i < 128; i++) {
            second
                .readBytes(offset: i * chunk, length: chunk)
                .then((_) => finished++);
          }
          first.readBytes(length: chunk).then((_) => finished++);
          // All the requests have arrived, but no answer has come back yet.
          async.elapse(const Duration(milliseconds: 35));
          expect(requested, 8 * _mib);
          async.elapse(const Duration(seconds: 2));
          expect(finished, 129);
        });
      });

      test('uses the slower rate when touches stop during the same file', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 4 * _mib,
            downloadsLeaveRoom: () => isUsed,
            size: 32 * _mib,
          );
          server.download('big').ignore();
          async.elapse(const Duration(seconds: 3));
          server.slowDown(128 * _kib);
          async.elapse(const Duration(seconds: 18));
          isUsed = false;
          async.elapse(const Duration(milliseconds: 350));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(seconds: 3)),
          );
        });
      });

      test('is no more than ever once nobody uses the app', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 128 * _kib,
            downloadsLeaveRoom: () => isUsed,
          );
          server.download('big').ignore();
          async.elapse(const Duration(seconds: 40));
          isUsed = false;
          async.elapse(const Duration(seconds: 5));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(seconds: 4)),
          );
        });
      });

      for (final (link, bytesPerSecond, delay, size) in [
        ('a slow link', 128 * _kib, 25, 8 * _mib),
        ('a distant server', _mib, 150, 32 * _mib),
      ]) {
        test('costs $link about a round trip after a single touch', () {
          Duration time({required bool isTouched}) => fakeAsync((async) {
            isUsed = false;
            final server = _Server(
              async,
              bytesPerSecond: bytesPerSecond,
              delay: Duration(milliseconds: delay),
              size: size,
              downloadsLeaveRoom: () => isUsed,
            );
            Timer(const Duration(seconds: 15), () => isUsed = isTouched);
            Timer(const Duration(seconds: 16), () => isUsed = false);
            return server.time(() => server.download('big'));
          });

          expect(
            time(isTouched: true) - time(isTouched: false),
            lessThan(Duration(milliseconds: delay * 2 + 100)),
          );
        });
      }

      test('is enough when the app is used every few seconds', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: _mib,
            delay: const Duration(milliseconds: 150),
            size: 128 * _mib,
            downloadsLeaveRoom: () => isUsed,
          );
          var got = 0;
          server.client.open('/home/demo/big').then((file) {
            file.read(onProgress: (bytes) => got = bytes).drain<void>();
          });
          async.elapse(const Duration(seconds: 10));
          Timer.periodic(
            const Duration(milliseconds: 1100),
            (_) => isUsed = !isUsed,
          );
          final before = got;
          async.elapse(const Duration(seconds: 60));
          expect(got - before, greaterThan(60 * 0.95 * _mib));
        });
      });

      test('comes together right whatever server and user do', () {
        final contents = Uint8List(3 * _mib);
        final bytes = Random(0);
        for (var i = 0; i < contents.length; i++) {
          contents[i] = bytes.nextInt(256);
        }
        for (var seed = 0; seed < 40; seed++) {
          _readAtRandom(Random(seed), contents, reason: 'seed $seed');
        }
      });

      for (final (what, reply, error) in [
        (
          'refused',
          (int id) => SftpStatusPacket(
            requestId: id,
            code: SftpStatusCode.permissionDenied,
            message: '',
          ),
          isA<SftpStatusError>().having(
            (error) => error.code,
            'code',
            SftpStatusCode.permissionDenied,
          ),
        ),
        (
          'answered with nothing',
          (int id) => SftpDataPacket(id, Uint8List(0)),
          isA<SftpError>(),
        ),
      ]) {
        test('reports it when a piece is $what only once', () {
          fakeAsync((async) {
            final server = _Server(
              async,
              bytesPerSecond: 256 * _kib,
              downloadsLeaveRoom: () => isUsed,
            );
            var times = 0;
            server.answersRead = (request) {
              const place = 3 * _mib + 40000;
              final SftpReadPacket(:requestId, :offset, :length) = request;
              final isHere = offset <= place && place < offset + length;
              return isHere && times++ == 0
                  ? reply(requestId)
                  : SftpDataPacket(requestId, Uint8List(length));
            };
            Object? result;
            server.client
                .open('/home/demo/big')
                .then((file) => file.readBytes())
                .then<void>(
                  (bytes) => result = bytes,
                  onError: (Object error) => result = error,
                );
            async.elapse(const Duration(seconds: 60));
            expect(times, 1);
            expect(result, error);
          });
        });
      }

      test('rejects an oversized reply to one piece of a split read', () {
        fakeAsync((async) {
          const length = 64 * _kib;
          final server = _Server(
            async,
            bytesPerSecond: 512 * _kib,
            downloadsLeaveRoom: () => true,
          );
          late final SftpFile file;
          server.time(() async {
            file = await server.client.open('/home/demo/big');
            await file.readBytes(length: 2 * _mib);
          });

          final pieces = <int>[];
          server.answersRead = (request) {
            pieces.add(request.length);
            // The first answer would fill the whole read and hide the
            // failure of the next piece if only the total were checked.
            if (request.offset == 2 * _mib) {
              return SftpDataPacket(request.requestId, Uint8List(length));
            }
            return SftpStatusPacket(
              requestId: request.requestId,
              code: SftpStatusCode.failure,
              message: '',
            );
          };
          Object? result;
          file
              .readBytes(offset: 2 * _mib, length: length)
              .then<void>(
                (bytes) => result = bytes.length,
                onError: (Object error) => result = error,
              );
          async.elapse(const Duration(seconds: 5));
          expect(pieces.length, greaterThan(1));
          expect(pieces.first, lessThan(length));
          expect(
            result,
            isA<SftpError>().having(
              (error) => error.message,
              'message',
              'Received $length bytes for a ${pieces.first}-byte read',
            ),
          );

          server
            ..answersRead = null
            ..time(() async {
              final next = await file.readBytes(
                offset: 3 * _mib,
                length: length,
              );
              expect(next.length, length);
            });
        });
      });

      test('starts once its first MiB has arrived, not once asked for', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 256 * _kib,
            downloadsLeaveRoom: () => isUsed,
          );
          var arrived = 0;
          final cut = <int>[];
          server.answersRead = (request) {
            final SftpReadPacket(:requestId, :length) = request;
            final bytes = min(length, 5000);
            // Whole reads ask for 64 KiB, for what is left of that after some
            // answers, or for as much as an answer brings.
            final isWhole = length == 5000 || (64 * _kib - length) % 5000 == 0;
            if (arrived < _mib && !isWhole) cut.add(length);
            arrived += bytes;
            return SftpDataPacket(requestId, Uint8List(bytes));
          };
          server.download('big').ignore();
          async.elapse(const Duration(seconds: 60));
          expect(arrived, greaterThan(_mib));
          expect(cut, isEmpty);
        });
      });

      test('ends once the server has been silent for the limit', () {
        for (var moment = 0; moment < 10; moment++) {
          fakeAsync((async) {
            const limit = Duration(seconds: 10);
            final server = _Server(
              async,
              bytesPerSecond: 64 * _kib,
              downloadsLeaveRoom: () => isUsed,
            );
            Duration? endedAt;
            SftpClient.withRequestTimeout(
              limit,
              () => server.download('big'),
            ).then<void>(
              (_) {},
              onError: (Object error) {
                expect(error, isA<TimeoutException>());
                endedAt = async.elapsed;
              },
            );
            async.elapse(Duration(seconds: 45, milliseconds: 37 * moment));
            expect(endedAt, isNull);
            server.silent = true;
            final silentAt = async.elapsed;
            async.elapse(limit * 2);
            expect(endedAt! - silentAt, greaterThan(limit * 0.95));
            // The last pieces were still on their way.
            expect(endedAt! - silentAt, lessThan(limit * 1.1));
          });
        }
      });

      test('does not send the rest of an expired split read', () {
        fakeAsync((async) {
          const limit = Duration(seconds: 5);
          const chunk = 256 * _kib;
          final server = _Server(
            async,
            bytesPerSecond: 512 * _kib,
            downloadsLeaveRoom: () => true,
          );
          late final SftpFile file;
          server.time(() async {
            file = await server.client.open('/home/demo/big');
            await file.readBytes(length: 2 * _mib);
          });
          Future<void> transfer(int offset, int length) => file
              .read(offset: offset, length: length, chunkSize: chunk)
              .drain<void>();
          var packets = 0;
          server.forgets = (_) {
            packets++;
            return true;
          };
          // Free enough room at the deadline to cut a queued request
          // several times in the same turn.
          Object? result;
          Duration? ended;
          final start = async.elapsed;
          SftpClient.withRequestTimeout(limit, () {
            transfer(2 * _mib, 64 * _kib).ignore();
            return transfer(3 * _mib, chunk);
          }).then<void>(
            (_) => result = 'success',
            onError: (Object error) {
              result = error;
              ended = async.elapsed - start;
            },
          );
          async.elapse(limit - const Duration(milliseconds: 1));
          final initial = packets;
          expect(result, isNull);
          expect(initial, greaterThan(0));
          async.elapse(limit * 2);
          expect(result, isA<TimeoutException>());
          expect(ended, limit);
          expect(packets, initial);
          server.forgets = null;
          expect(server.time(() => transfer(4 * _mib, _kib)), lessThan(limit));
        });
      });

      test('ends with its file, in the middle of a read', () {
        for (var moment = 0; moment < 10; moment++) {
          fakeAsync((async) {
            final server = _Server(
              async,
              bytesPerSecond: 64 * _kib,
              downloadsLeaveRoom: () => isUsed,
            );
            late final SftpFile file;
            Object? result;
            server.client.open('/home/demo/big').then((opened) async {
              file = opened;
              await opened.readBytes();
            }).ignore();
            async.elapse(const Duration(seconds: 1));
            file
                .readBytes(offset: 4 * _mib)
                .then<void>((_) {}, onError: (Object error) => result = error);
            async.elapse(Duration(seconds: 45, milliseconds: 37 * moment));
            expect(result, isNull);
            final requests = <int>[];
            server.forgets = (packetType) {
              requests.add(packetType);
              return false;
            };
            file.close().ignore();
            async.elapse(const Duration(seconds: 2));
            expect(result, isA<SftpError>());
            expect(requests.last, SftpClosePacket.packetType);
            // Nothing of it takes up room any more.
            expect(
              server.time(() => server.download('picture')),
              lessThan(const Duration(seconds: 4)),
            );
          });
        }
      });
    });

    test('ends as a whole once the server has been silent for the limit', () {
      fakeAsync((async) {
        const limit = Duration(seconds: 10);
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        Object? result;
        Duration? endedAt;
        SftpClient.withRequestTimeout(
          limit,
          () => server.upload(4 * _mib),
        ).then<void>(
          (_) {},
          onError: (Object error) {
            result = error;
            endedAt = async.elapsed;
          },
        );
        async.elapse(const Duration(seconds: 25));
        server.silent = true;
        async.elapse(const Duration(seconds: 1) + limit);
        expect(result, isA<TimeoutException>());
        expect(endedAt, lessThan(const Duration(seconds: 26) + limit));
      });
    });

    test('does not count as in front of a request while it waits', () {
      fakeAsync((async) {
        const limit = Duration(seconds: 10);
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        server.upload(4 * _mib).ignore();
        async.elapse(const Duration(seconds: 25));
        server.forgets = (type) => type == SftpStatPacket.packetType;
        Object? result;
        SftpClient.withRequestTimeout(
          limit,
          () => server.client.stat('/home/demo'),
        ).then<void>((_) {}, onError: (Object error) => result = error);
        async.elapse(const Duration(seconds: 5) + limit);
        expect(result, isA<TimeoutException>());
      });
    });

    test('may wait for the turns of many other files', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 32 * _kib);
        // The last twelve files don't fit into the first window. Each chunk
        // takes the link a second, so a turn takes longer than the limit.
        const count = 16;
        var done = 0;
        Object? failure;
        for (var i = 0; i < count; i++) {
          SftpClient.withRequestTimeout(const Duration(seconds: 10), () async {
            final file = await server.client.createPrivateFile('/home/demo/$i');
            await file.writeBytes(Uint8List(256 * _kib));
          }).then<void>((_) => done++, onError: (Object e) => failure = e);
        }
        async.elapse(const Duration(minutes: 4));
        expect(failure, isNull);
        expect(done, count);
      });
    });

    test('may wait for room behind data in the other direction', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 32 * _kib);
        final files = <SftpFile>[];
        for (var i = 0; i < 3; i++) {
          server.client.open('/home/demo/big').then(files.add);
        }
        async.elapse(const Duration(seconds: 1));
        // This keeps the server busy for half a minute.
        server.upload(4 * _mib).ignore();
        async.flushMicrotasks();
        final results = <Object>[];
        for (final file in files) {
          SftpClient.withRequestTimeout(
            const Duration(seconds: 10),
            () => file.readBytes(length: 512 * _kib),
          ).then<void>(
            (bytes) => results.add(bytes.length),
            onError: results.add,
          );
        }
        async.elapse(const Duration(minutes: 5));
        expect(results, List.filled(3, 512 * _kib));
      });
    });

    test('ignores an answer to data that was not sent yet', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        Object? result;
        server
            .upload(4 * _mib)
            .then<void>(
              (_) => result = 'done',
              onError: (Object error) => result = error,
            );
        async.elapse(const Duration(seconds: 1));
        // The first window takes some 32 of the 64 chunks that are offered.
        for (var id = 50; id < 60; id++) {
          server.confirm(id);
        }
        async.elapse(const Duration(minutes: 2));
        expect(result, 'done');
        expect(server.disk.host.files['/home/demo/new'], hasLength(4 * _mib));
      });
    });

    test('ends at once for a closed file although no answers come', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        late final SftpFile picture;
        server.client
            .open('/home/demo/picture')
            .then((opened) => picture = opened);
        async.elapse(const Duration(seconds: 1));
        server
          ..upload(4 * _mib).ignore()
          ..download('big').ignore();
        async.elapse(const Duration(seconds: 25));
        server.silent = true;
        async.elapse(const Duration(seconds: 5));
        Object? result;
        picture
            .readBytes(length: 128 * _kib)
            .then<void>((_) {}, onError: (Object error) => result = error);
        async.elapse(const Duration(seconds: 5));
        expect(result, isNull);
        picture.close().ignore();
        async.flushMicrotasks();
        expect(result, isA<SftpError>());
      });
    });

    test('gives its room back once a file is closed although no answer to it '
        'ever comes', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib)
          ..forgets = (type) => type == SftpReadPacket.packetType;
        late final SftpFile stuck;
        server.client.open('/home/demo/big').then((opened) {
          stuck = opened;
          // Each starts with half a megabyte, which fills the first window.
          opened.readBytes(length: 4 * _mib).ignore();
          opened.readBytes(length: 4 * _mib, offset: 4 * _mib).ignore();
        });
        async.elapse(const Duration(minutes: 1));
        stuck.close().ignore();
        async.elapse(const Duration(seconds: 1));
        server.forgets = null;
        expect(
          server.time(() => server.download('picture')),
          lessThan(const Duration(seconds: 5)),
        );
      });
    });

    test('is not sent for a file that was closed meanwhile', () {
      fakeAsync((async) {
        final server = _Server(async, bytesPerSecond: 64 * _kib);
        late final SftpFile file;
        server.client
            .createPrivateFile('/home/demo/new')
            .then((opened) => file = opened);
        async.elapse(const Duration(seconds: 1));
        final requests = <int>[];
        server.forgets = (packetType) {
          requests.add(packetType);
          return false;
        };
        Object? result;
        file
            .writeBytes(Uint8List(2 * _mib))
            .then<void>((_) {}, onError: (Object error) => result = error);
        async.flushMicrotasks();
        file.close().ignore();
        async.elapse(const Duration(minutes: 2));
        expect(result, isA<SftpError>());
        // Afterwards the server may use the same handle for another file.
        expect(requests, contains(SftpWritePacket.packetType));
        expect(requests.last, SftpClosePacket.packetType);
      });
    });
  });
}
