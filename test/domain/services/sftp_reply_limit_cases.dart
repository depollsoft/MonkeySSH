// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/slow_sftp_server.dart';

const _limit = Duration(seconds: 10);
const _bytesPerSecond = 32 * 1024;

/// A server that has another file's data to take in for [seconds].
SlowSftpServer _busyServer(FakeAsync async, {required int seconds}) {
  final server = SlowSftpServer(
    DistantSftpClient(InMemorySftpClient()),
    bytesPerSecond: _bytesPerSecond,
  );
  late final SftpFile file;
  server.client.createPrivateFile('/home/demo/big').then((opened) {
    file = opened;
  });
  async.elapse(const Duration(seconds: 1));
  file.writeBytes(Uint8List(seconds * _bytesPerSecond)).ignore();
  async.flushMicrotasks();
  return server;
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
    test('does not count the wait behind the data of other files', () {
      fakeAsync((async) {
        final server = _busyServer(async, seconds: 60);
        final asked = clock.now();
        final ended = _ask(server);
        async.elapse(const Duration(seconds: 90));
        expect(ended.single.result, isA<SftpFileAttrs>());
        expect(ended.single.at.difference(asked), greaterThan(_limit * 5));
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

    test('ends requests once the server has been silent that long', () {
      fakeAsync((async) {
        final server = _busyServer(async, seconds: 60);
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
        final server = _busyServer(async, seconds: 3)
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
