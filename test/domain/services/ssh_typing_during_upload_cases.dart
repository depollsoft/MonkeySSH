// ignore_for_file: public_member_api_docs, implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/message/msg_kex.dart';
import 'package:dartssh2/src/socket/ssh_socket_io.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_transport.dart' show transportTestHooks;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/uncaught_errors.dart';

const _packet = 32 * 1024;

/// More than any system buffers for a connection whose peer does not read.
const _upload = 24 * 1024 * 1024;

final _bytes = () {
  final random = Random(7);
  final block = List.generate(1021, (_) => random.nextInt(256));
  final bytes = Uint8List(
    ((_upload + block.length - 1) ~/ block.length) * block.length,
  );
  for (var i = 0; i < bytes.length; i += block.length) {
    bytes.setRange(i, i + block.length, block);
  }
  return bytes;
}();

/// A TCP connection to a peer that reads nothing until [read].
class _Link {
  _Link._(this.near, this._far);

  static Future<_Link> open() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = server.first;
    final near = await Socket.connect(server.address, server.port);
    final far = await accepted;
    far.done.ignore();
    addTearDown(() {
      near.destroy();
      far.destroy();
    });
    return _Link._(near, far);
  }

  final Socket near;
  final Socket _far;

  void send(List<int> data) => _far.add(data);

  void hangUp() => _far.destroy();

  /// Everything sent until the near side closes.
  Future<Uint8List> read() async {
    final builder = BytesBuilder(copy: false);
    await _far.forEach(builder.add);
    return builder.takeBytes();
  }
}

/// A channel whose packets go to [sent] instead of a connection.
SSHChannelController _channel(
  void Function(SSHMessage message) sent, {
  Future<void>? Function()? transportDrained,
  int window = _upload,
  int id = 1,
}) => SSHChannelController(
  localId: id,
  localMaximumPacketSize: _packet,
  localInitialWindowSize: _upload,
  remoteId: id,
  remoteInitialWindowSize: window,
  remoteMaximumPacketSize: _packet,
  sendMessage: sent,
  transportDrained: transportDrained,
);

SSHClient _client(SSHSocket socket) {
  final client = SSHClient(
    socket,
    username: 'tester',
    disableHostkeyVerification: true,
    keepAliveInterval: null,
  );
  client.authenticated.ignore();
  client.done.ignore();
  transportTestHooks(clientTestHooks(client).transport).kexInProgress = false;
  return client;
}

/// Opens channel [id] on a client that skipped the handshake, so that what it
/// sends stays readable.
SSHChannel _open(SSHClient client, int id) =>
    clientTestHooks(client)
        .acceptChannel(
          localChannelId: id,
          remoteChannelId: id,
          remoteInitialWindowSize: 2 * _upload,
          remoteMaximumPacketSize: _packet,
        )
        .channel;

/// The channel data in an unencrypted SSH stream, in the order it was sent.
List<(int, Uint8List)> _channelData(Uint8List stream) {
  final result = <(int, Uint8List)>[];
  var at = stream.indexOf(10) + 1;
  while (at + 5 <= stream.length) {
    final length = ByteData.sublistView(stream, at, at + 4).getUint32(0);
    if (at + 4 + length > stream.length) break;
    final payload = Uint8List.sublistView(
      stream,
      at + 5,
      at + 4 + length - stream[at + 4],
    );
    if (payload.first == SSH_Message_Channel_Data.messageId) {
      final message = SSH_Message_Channel_Data.decode(payload);
      result.add((message.recipientChannel, message.data));
    }
    at += 4 + length;
  }
  return result;
}

Uint8List _join(Iterable<Uint8List> parts) {
  final builder = BytesBuilder(copy: false);
  parts.forEach(builder.add);
  return builder.takeBytes();
}

Future<void> _pause([int milliseconds = 100]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

void registerDomainServicesSshTypingDuringUploadTests() {
  group('typing during an upload', () {
    test('a key goes out ahead of an upload the link cannot take', () async {
      final link = await _Link.open();
      final client = _client(SSHNativeSocket(link.near));
      final upload = _open(client, 1)..addData(_bytes);
      await _pause();
      _open(client, 2).addData(Uint8List.fromList([1, 2, 3]));
      await _pause();

      final received = link.read();
      await upload.sink.close();
      await client.close();
      final data = _channelData(await received);

      final key = data.indexWhere((packet) => packet.$1 == 2);
      expect(data[key].$2, [1, 2, 3]);
      final before = data.take(key).fold(0, (sum, p) => sum + p.$2.length);
      expect(before, lessThan(_upload ~/ 2));
      expect(
        _join([
          for (final (id, part) in data)
            if (id == 1) part,
        ]),
        _bytes,
      );
    });

    test('nor does it wait for the upload through a jump host', () async {
      final link = await _Link.open();
      final jump = _client(SSHNativeSocket(link.near));
      final tunnel = SSHForwardChannel(_open(jump, 9));
      final client = _client(tunnel);
      _open(client, 1).addData(_bytes);
      await _pause();
      _open(client, 2).addData(Uint8List.fromList([1, 2, 3]));
      await _pause();
      // Nothing is lost or reordered once the link moves again.
      final received = link.read();
      final sent = clientTestHooks(client).channels[1]!.channel;
      while (sent.pendingOutputBytes > 0) {
        await _pause(10);
      }
      await SSHPacedSink.drained(tunnel.sink);
      await jump.close();

      final outer = _channelData(await received);
      expect(outer.every((packet) => packet.$1 == 9), isTrue);
      final data = _channelData(_join(outer.map((packet) => packet.$2)));
      final key = data.indexWhere((packet) => packet.$1 == 2);
      expect(data[key].$2, [1, 2, 3]);
      final before = data.take(key).fold(0, (sum, p) => sum + p.$2.length);
      expect(before, lessThan(_upload ~/ 2));
      expect(
        _join([
          for (final (id, part) in data)
            if (id == 1) part,
        ]),
        _bytes,
      );
    });

    test('an upload that loses its connection ends quietly', () async {
      final uncaught = await collectUncaughtErrors(() async {
        for (final tunnelled in [false, true]) {
          final link = await _Link.open();
          final outer = _client(SSHNativeSocket(link.near));
          final client = tunnelled
              ? _client(SSHForwardChannel(_open(outer, 9)))
              : outer;
          final upload = _open(client, 1)..addData(_bytes);
          await _pause();
          expect(upload.pendingOutputBytes, greaterThan(0));
          link
            ..send([1])
            ..hangUp();
          await upload.done;
          await client.done.then((_) {}, onError: (Object _) {});
          await _pause();
        }
      });
      expect(uncaught, isEmpty);
    });

    for (final wrapped in [false, true]) {
      for (final window in [0, _packet]) {
        test('a half-closed jump channel ends a blocked upload '
            '(wrapped $wrapped, window $window)', () async {
          final outer = _channel((_) {}, window: window).channel;
          addTearDown(outer.destroy);
          final tunnel = SSHForwardChannel(outer);
          final client = _client(
            wrapped ? HostKeyCapturingSshSocket(tunnel) : tunnel,
          );
          final upload = _open(client, 1)..addData(Uint8List(4 * _packet));
          await _pause();
          expect(outer.pendingOutputBytes, greaterThan(0));
          expect(upload.pendingOutputBytes, greaterThan(0));
          unawaited(tunnel.close());
          await upload.done.timeout(const Duration(seconds: 2));
          expect(client.isClosed, isTrue);
        });
      }
    }

    test('a full jump channel close still lets the read side finish', () async {
      final outer = _channel((_) {}).channel;
      final tunnel = SSHForwardChannel(outer);
      final client = _client(tunnel);
      await _pause();
      outer.destroy();
      await client.done.timeout(const Duration(seconds: 2));
    });

    test('an upload stays behind during a key exchange', () async {
      final uncaught = await collectUncaughtErrors(() async {
        final link = await _Link.open();
        final client = _client(SSHNativeSocket(link.near));
        final transport = clientTestHooks(client).transport;
        final hooks = transportTestHooks(transport)..kexInProgress = true;
        final upload = _open(client, 1)..addData(_bytes);
        await _pause();
        _open(client, 2).addData(Uint8List.fromList([1, 2, 3]));
        await _pause();
        expect(hooks.rekeyPendingPackets.length, 2);
        // The connection is lost before the exchange is over.
        transport.closeWithError(SSHSocketError('lost'));
        await upload.done;
        await _pause();
        expect(hooks.rekeyPendingPackets.length, 2);
      });
      expect(uncaught, isEmpty);
    });

    test('nor does it get ahead when the exchange ends', () async {
      final link = await _Link.open();
      final client = _client(SSHNativeSocket(link.near));
      final hooks = transportTestHooks(clientTestHooks(client).transport);
      _open(client, 1).addData(_bytes);
      await _pause();
      hooks.kexInProgress = true;
      final upload = _open(client, 2)..addData(_bytes);
      await _pause();
      expect(upload.pendingOutputBytes, _bytes.length - _packet);
      hooks
        ..kexType = SSHKexType.x25519
        ..hostkeyType = SSHHostkeyType.ed25519
        ..clientCipherType = SSHCipherType.aes256gcm
        ..serverCipherType = SSHCipherType.aes256gcm
        ..sharedSecret = BigInt.one
        ..exchangeHash = Uint8List(32)
        ..sessionId = Uint8List(32);
      await hooks.handleMessageNewKeys(SSH_Message_NewKeys().encode());
      await _pause();
      expect(hooks.rekeyPendingPackets, isEmpty);
      expect(upload.pendingOutputBytes, _bytes.length - _packet);
      link.hangUp();
    });

    test(
      'the app connects through a socket that tells when it is full',
      () async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        final accepted = server.first;
        final opened = Completer<SSHSocket>();
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final service = SshService(
          knownHostsRepository: KnownHostsRepository(db),
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                if (!opened.isCompleted) opened.complete(socket);
                return _client(socket);
              },
        );
        final token = SshConnectionCancellationToken();
        final connecting = service.connect(
          SshConnectionConfig(
            hostname: server.address.address,
            port: server.port,
            username: 'tester',
          ),
          cancellationToken: token,
        );
        final far = await accepted;
        final socket = await opened.future;
        await SSHPacedSink.drained(socket.sink);
        expect(SSHPacedSink.drained(socket.sink), isNull);
        socket.sink.add(_bytes);
        expect(SSHPacedSink.drained(socket.sink), isNotNull);
        token.cancel();
        // Closing waits for a peer that is still there to read the rest.
        far.destroy();
        await connecting;
      },
    );
  });

  group('SSHChannel while the socket is full', () {
    test('sends one packet at a time, in order, then EOF', () async {
      final sent = <SSHMessage>[];
      final waits = <Completer<void>>[];
      final channel = _channel(
        sent.add,
        transportDrained: () => (waits..add(Completer<void>())).last.future,
      ).channel;
      final data = Uint8List.sublistView(_bytes, 0, 5 * _packet + 100);
      channel.addData(data);
      unawaited(channel.sink.close());
      for (var packets = 1; packets <= 5; packets++) {
        await _pause(1);
        expect(sent, hasLength(packets));
        expect(waits, hasLength(packets));
        waits.last.complete();
      }
      await _pause(1);
      expect(sent, hasLength(7));
      expect(sent.last, isA<SSH_Message_Channel_EOF>());
      expect(
        _join(sent.whereType<SSH_Message_Channel_Data>().map((m) => m.data)),
        data,
      );
    });

    test('does not hold back keys, but does hold back many of them', () async {
      var keys = 0;
      final channel = _channel(
        (message) => keys++,
        transportDrained: () => Completer<void>().future,
      ).channel;
      for (var i = 0; i < 1000; i++) {
        channel.addData(Uint8List(4));
      }
      await _pause(20);
      expect(keys, 1000);
      for (var i = 0; i < 1000; i++) {
        channel.addData(Uint8List(4));
      }
      await _pause(20);
      expect(keys, 1024);
    });

    test('cancelling a partially sent buffer drops the unsent part', () async {
      final consumer = SSHChannelDataConsumer(
        Stream.value(SSHChannelData(Uint8List(2 * _packet))),
      );
      expect((await consumer.read(_packet))!.bytes.length, _packet);
      await consumer.cancel();
      expect(await consumer.read(_packet), isNull);
    });

    test('sends nothing more once it is closed', () async {
      final sent = <SSHMessage>[];
      final wait = Completer<void>();
      final channel = _channel(
        sent.add,
        transportDrained: () => wait.future,
      ).channel..addData(Uint8List.sublistView(_bytes, 0, 4 * _packet));
      await _pause(1);
      channel.destroy();
      wait.complete();
      await _pause(1);
      expect(sent.map((message) => message.runtimeType), [
        SSH_Message_Channel_Data,
        SSH_Message_Channel_EOF,
        SSH_Message_Channel_Close,
      ]);
    });

    test('a closed channel stops waiting, and only that one', () async {
      final sent = <int>[];
      final channels = [
        for (final id in [1, 2])
          _channel(
            (_) => sent.add(id),
            id: id,
            transportDrained: () => Completer<void>().future,
          ).channel..addData(Uint8List(_packet)),
      ];
      final waiting = [for (final channel in channels) channel.outputSent!];
      channels.last.addData(Uint8List(_packet));
      await _pause(1);
      expect(sent, [1, 2]);
      unawaited(channels.first.close());
      await waiting.first;
      await _pause(1);
      expect(sent, [1, 2, 1]);
      expect(channels.last.pendingOutputBytes, _packet);
    });

    test('counts what a stream adds to a tunnel', () async {
      final sent = <SSHMessage>[];
      final channel = _channel(sent.add, window: _packet).channel;
      final tunnel = SSHForwardChannel(channel);
      final data = Uint8List.sublistView(_bytes, 0, 3 * _packet);
      unawaited(tunnel.sink.addStream(Stream.value(data)));
      await _pause(1);
      expect(sent, hasLength(1));
      expect(channel.pendingOutputBytes, 2 * _packet);
      expect(SSHPacedSink.drained(tunnel.sink), isNotNull);
      channel.destroy();
    });

    test('several uploads take turns', () async {
      final sent = <int>[];
      var drained = Completer<void>();
      for (final id in [1, 2, 3]) {
        _channel(
          (_) => sent.add(id),
          id: id,
          transportDrained: () => drained.future,
        ).channel.addData(Uint8List.sublistView(_bytes, 0, 20 * _packet));
      }
      for (var turn = 1; turn <= 10; turn++) {
        await _pause(1);
        expect(sent, hasLength(3 * turn));
        expect(sent.skip(3 * (turn - 1)).toSet(), {1, 2, 3});
        final full = drained;
        drained = Completer<void>();
        full.complete();
      }
    });
  });

  group('SSHNativeSocket', () {
    test('tells when it is full and when that is over', () async {
      final link = await _Link.open();
      final socket = SSHNativeSocket(link.near);
      expect(SSHPacedSink.drained(socket.sink), isNull);
      socket.sink.add([1]);
      // On Windows a write is under way until the system reports it done.
      await SSHPacedSink.drained(socket.sink);
      expect(SSHPacedSink.drained(socket.sink), isNull);
      socket.sink.add(_bytes);
      final drained = SSHPacedSink.drained(socket.sink);
      final flushed = socket.flush();
      expect(drained, isNotNull);
      // This threw while a flush was under way.
      socket.sink.add([2]);
      final received = link.read();
      await drained;
      await flushed;
      expect(SSHPacedSink.drained(socket.sink), isNull);
      await socket.close();
      final data = await received;
      expect(data.length, _bytes.length + 2);
      expect(data.first, 1);
      expect(data.last, 2);
      expect(Uint8List.sublistView(data, 1, data.length - 1), _bytes);
      expect(() => socket.sink.add([3]), throwsStateError);
    });

    test('sends what it has before it closes', () async {
      final link = await _Link.open();
      final socket = SSHNativeSocket(link.near)..sink.add(_bytes);
      final closed = socket.close();
      expect(await link.read(), _bytes);
      await closed;
      await socket.done;
    });

    test('leaves nobody waiting when it is destroyed', () async {
      final link = await _Link.open();
      final socket = SSHNativeSocket(link.near)..sink.add(_bytes);
      final flushed = socket.flush();
      socket.destroy();
      await flushed;
      await socket.flush();
      await socket.done;
      await socket.close();
      expect(SSHPacedSink.drained(socket.sink), isNull);
    });

    test('reports a lost connection once, to whoever listens', () async {
      final uncaught = await collectUncaughtErrors(() async {
        final link = await _Link.open();
        final socket = SSHNativeSocket(link.near)..sink.add(_bytes);
        link
          ..send([1])
          ..hangUp();
        await expectLater(socket.flush(), throwsA(isA<SocketException>()));
        await expectLater(socket.flush(), throwsA(isA<SocketException>()));
        await expectLater(socket.done, throwsA(isA<SocketException>()));
        await expectLater(socket.sink.done, throwsA(isA<SocketException>()));
        await expectLater(socket.close(), throwsA(isA<SocketException>()));
        await expectLater(socket.sink.close(), throwsA(isA<SocketException>()));
        expect(SSHPacedSink.drained(socket.sink), isNull);

        // A stream that is being added fails with it.
        final third = await _Link.open();
        final adding = SSHNativeSocket(third.near).sink
            .addStream(Stream.value(_bytes));
        third
          ..send([1])
          ..hangUp();
        await expectLater(adding, throwsA(isA<SocketException>()));

        // Nobody listens to this one.
        final other = await _Link.open();
        SSHNativeSocket(other.near).sink.add(_bytes);
        other.hangUp();
        await _pause();
      });
      expect(uncaught, isEmpty);
    });

    test('limits what the system holds unsent', () async {
      final link = await _Link.open();
      SSHNativeSocket(link.near);
      final value = link.near.getRawOption(
        RawSocketOption(6, 25, Uint8List(4)),
      );
      expect(ByteData.sublistView(value).getInt32(0, Endian.host), 16 * 1024);
    }, skip: Platform.isLinux ? false : 'only set on Linux and Android');
  });
}
