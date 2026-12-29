// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:fake_async/fake_async.dart';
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
    int size = 8 * _mib,
  }) : super(
         DistantSftpClient(
           InMemorySftpClient()
             ..writeFile('/home/demo/big', Uint8List(size))
             ..writeFile('/home/demo/picture', Uint8List(128 * _kib)),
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
          async.elapse(const Duration(seconds: 25));
          expect(
            server.time(() => server.client.stat('/home/demo')),
            lessThan(const Duration(seconds: 3)),
          );
        });
      });
    }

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
