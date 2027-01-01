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

    for (final freesRoom in [false, true]) {
      test('a confirmed close counts as progress for queued reads '
          'only when it frees room (frees room: $freesRoom)', () {
        fakeAsync((async) {
          final server = _Server(
            async,
            bytesPerSecond: 8 * _mib,
            delay: const Duration(milliseconds: 50),
          );
          late final SftpFile stuck;
          late final SftpFile picture;
          late final SftpFile idle;
          server.client.open('/home/demo/big').then((f) => stuck = f);
          server.client.open('/home/demo/picture').then((f) => picture = f);
          server.client.open('/home/demo/empty').then((f) => idle = f);
          async.elapse(const Duration(seconds: 1));
          // Fill the first window with reads whose replies never arrive.
          server.forgets = (type) => type == SftpReadPacket.packetType;
          stuck.readBytes(length: 4 * _mib).ignore();
          stuck.readBytes(offset: 4 * _mib, length: 4 * _mib).ignore();
          async.elapse(const Duration(milliseconds: 200));
          server.forgets = null;
          Object? result;
          SftpClient.withRequestTimeout(
            const Duration(seconds: 1),
            () => picture.readBytes(length: _kib),
          ).then<void>(
            (bytes) => result = bytes.length,
            onError: (Object error) => result = error,
          );
          // The close is confirmed at 950 ms. A newly sent read needs
          // another 100 ms, so its reply arrives after the original limit.
          async.elapse(const Duration(milliseconds: 850));
          expect(result, isNull);
          (freesRoom ? stuck : idle).close().ignore();
          async.elapse(const Duration(milliseconds: 350));
          expect(result, freesRoom ? _kib : isA<TimeoutException>());
        });
      });
    }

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
