// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/sftp/sftp_request_id.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/slow_sftp_server.dart';

const _limit = Duration(seconds: 10);
const _bytesPerSecond = 32 * 1024;

/// A server that has another file's data to take in.
class _BusyServer extends SlowSftpServer {
  _BusyServer(this._async, {required int seconds})
    : super(
        DistantSftpClient(
          InMemorySftpClient()..writeFile('/home/demo/old', Uint8List(1 << 20)),
        ),
        bytesPerSecond: _bytesPerSecond,
      ) {
    client.open('/home/demo/old').then((file) => _old = file);
    client.createPrivateFile('/home/demo/new').then((file) => _new = file);
    _async.elapse(const Duration(seconds: 1));
    _new.writeBytes(Uint8List(seconds * _bytesPerSecond)).ignore();
    _async.flushMicrotasks();
  }

  final FakeAsync _async;
  late final SftpFile _old;
  late final SftpFile _new;

  /// Asks for as much data as the link carries in [seconds].
  void readData({required int seconds}) {
    _old.readBytes(length: seconds * _bytesPerSecond).ignore();
    _async.flushMicrotasks();
  }
}

/// Sends [count] requests with a limit. The list tells how and when they end.
List<({Object result, DateTime at})> _ask(
  SlowSftpServer server, {
  int count = 1,
}) {
  final ended = <({Object result, DateTime at})>[];
  void end(Object result) => ended.add((result: result, at: clock.now()));
  for (var i = 0; i < count; i++) {
    SftpClient.withRequestTimeout(
      _limit,
      () => server.client.stat('/home/demo'),
    ).then<void>(end, onError: end);
  }
  return ended;
}

void registerDomainServicesSftpReplyLimitTests() {
  group('the limit on a reply from an SFTP server', () {
    test('answers before the ID wraps keep a later request alive', () {
      fakeAsync((async) {
        const chunks = 20;
        // The open and the writes use the last IDs. The stat gets zero.
        final server = SlowSftpServer(
          DistantSftpClient(InMemorySftpClient()),
          bytesPerSecond: _bytesPerSecond,
          initialRequestId: SftpRequestId.max - chunks - 1,
        );
        late SftpFile file;
        server.client.createPrivateFile('/home/demo/big').then((f) => file = f);
        async.elapse(const Duration(seconds: 1));
        unawaited(
          file.writeBytes(
            Uint8List(chunks * _bytesPerSecond),
            chunkSize: _bytesPerSecond,
            maxPendingRequests: chunks,
          ),
        );
        async.flushMicrotasks();
        final ended = _ask(server);
        async.elapse(const Duration(seconds: 30));
        expect(ended.single.result, isA<SftpFileAttrs>());
      });
    });

    test('answers after the ID wraps cannot save a forgotten request', () {
      fakeAsync((async) {
        final server = SlowSftpServer(
          DistantSftpClient(InMemorySftpClient()),
          bytesPerSecond: _bytesPerSecond,
          initialRequestId: SftpRequestId.max - 1,
        )..forgets = (type) => type == SftpStatPacket.packetType;
        async.elapse(const Duration(seconds: 1));
        final ended = _ask(server);
        async.elapse(const Duration(seconds: 6));
        unawaited(server.client.absolute('.'));
        async.elapse(const Duration(seconds: 5));
        expect(ended, hasLength(1));
        expect(ended.single.result, isA<TimeoutException>());
      });
    });

    test('does not count the wait behind the data of other files', () {
      fakeAsync((async) {
        final server = _BusyServer(async, seconds: 60);
        final asked = clock.now();
        final ended = _ask(server);
        async.elapse(const Duration(seconds: 90));
        expect(ended.single.result, isA<SftpFileAttrs>());
        expect(ended.single.at.difference(asked), greaterThan(_limit * 3));
      });
    });

    test('lets a large file arrive although its last parts take minutes', () {
      fakeAsync((async) {
        final host = InMemorySftpClient()
          ..writeFile('/home/demo/big', Uint8List(100 * _bytesPerSecond));
        final server = SlowSftpServer(
          DistantSftpClient(host),
          bytesPerSecond: _bytesPerSecond,
        );
        Object? result;
        SftpClient.withRequestTimeout(_limit, () async {
          final file = await server.client.open('/home/demo/big');
          return (await file.readBytes()).length;
        }).then<void>((r) => result = r, onError: (Object e) => result = e);
        async.elapse(const Duration(minutes: 3));
        expect(result, 100 * _bytesPerSecond);
      });
    });

    test('lets a folder wait behind the data of other files', () {
      fakeAsync((async) {
        final server = _BusyServer(async, seconds: 30);
        Object? result;
        SftpClient.listdirWithPageTimeout(
          server.client,
          '/home/demo',
          pageTimeout: _limit,
        ).then<void>((names) => result = names, onError: (e) => result = e);
        async.flushMicrotasks();
        // This is in front of the requests for the names, which are only sent
        // once the folder is open.
        server.readData(seconds: 30);
        async.elapse(const Duration(seconds: 45));
        expect(result, isNull);
        async.elapse(const Duration(seconds: 25));
        expect(result, hasLength(2));
      });
    });

    test('ends requests once the server has been silent that long', () {
      fakeAsync((async) {
        final server = _BusyServer(async, seconds: 60);
        final ended = _ask(server, count: 3);
        async.elapse(const Duration(seconds: 25));
        expect(ended, isEmpty);
        server.silent = true;
        async.elapse(const Duration(seconds: 30));
        expect(ended, hasLength(3));
        for (final (:result, :at) in ended) {
          expect(result, isA<TimeoutException>());
          expect(at.difference(server.lastReply!), _limit);
        }
      });
    });

    test('ends forgotten requests although later ones are answered', () {
      fakeAsync((async) {
        final server = _BusyServer(async, seconds: 3)
          ..forgets = (type) => type == SftpStatPacket.packetType;
        final ended = _ask(server, count: 5);
        var answered = 0;
        final others = Timer.periodic(const Duration(seconds: 1), (_) {
          server.client.absolute('.').then((_) => answered++);
        });
        async.elapse(const Duration(seconds: 4) + _limit);
        expect(ended, hasLength(5));
        expect(
          ended.map((end) => end.result),
          everyElement(isA<TimeoutException>()),
        );
        expect(answered, greaterThan(5));
        others.cancel();
      });
    });
  });
}
