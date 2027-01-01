// ignore_for_file: public_member_api_docs, implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/uncaught_errors.dart';

const _packet = 32 * 1024;
const _window = 2 * 1024 * 1024;

/// What one event-loop turn may send: the 128 KiB budget, and as much again
/// because the test's own turn counter can run on either side of the yield.
const _maxBytesPerTurn = 2 * 128 * 1024;

/// Counts event-loop turns: work that runs in microtasks without a break
/// belongs to one turn, however long it takes.
class _Turns {
  _Turns() {
    _tick();
  }

  int count = 0;
  bool _stopped = false;

  void _tick() => Timer.run(() {
    if (_stopped) return;
    count++;
    _tick();
  });

  void stop() => _stopped = true;
}

/// The local side of one channel, with everything it sends.
class _Channel {
  _Channel(
    this.turns, {
    int window = _window,
    this.onData,
    this.id = 1,
    List<(int, SSHMessage)>? wire,
  }) : wire = wire ?? [] {
    controller = SSHChannelController(
      localId: id,
      localMaximumPacketSize: _packet,
      localInitialWindowSize: _window,
      remoteId: id,
      remoteInitialWindowSize: window,
      remoteMaximumPacketSize: _packet,
      sendMessage: (message) {
        if (disconnected) {
          // ignore: only_throw_errors, matches the transport.
          throw SSHStateError('Transport is closed');
        }
        this.wire.add((id, message));
        sent.add(message);
        if (message is SSH_Message_Channel_Data) {
          final turn = turns.count;
          bytesPerTurn[turn] = (bytesPerTurn[turn] ?? 0) + message.data.length;
          onData?.call(this, message.data.length);
        }
      },
    );
  }

  final _Turns turns;
  final int id;
  final void Function(_Channel channel, int length)? onData;
  final List<(int, SSHMessage)> wire;
  late final SSHChannelController controller;
  final sent = <SSHMessage>[];
  final bytesPerTurn = <int, int>{};
  bool disconnected = false;

  SSHChannel get channel => controller.channel;

  Uint8List get data {
    final builder = BytesBuilder(copy: false);
    for (final message in sent.whereType<SSH_Message_Channel_Data>()) {
      builder.add(message.data);
    }
    return builder.takeBytes();
  }

  int get sentBytes => bytesPerTurn.values.fold(0, (a, b) => a + b);

  void grant(int bytes) => controller.handleMessage(
    SSH_Message_Channel_Window_Adjust(recipientChannel: id, bytesToAdd: bytes),
  );
}

/// The local end of a forwarded connection: bytes come from [incoming], and
/// what the relay writes to it is dropped.
class _AppSocket extends Stream<Uint8List> implements Socket {
  // ignore: close_sinks, each test closes it when the app ends its upload.
  final incoming = StreamController<Uint8List>();
  final _done = Completer<void>();

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<void> close() async => destroy();

  @override
  Future<void> get done => _done.future;

  @override
  void destroy() {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _bytes(int length, [int seed = 1]) {
  final random = Random(seed);
  return Uint8List.fromList(
    List.generate(length, (_) => random.nextInt(256), growable: false),
  );
}

Future<void> _until(bool Function() condition) async {
  for (var turn = 0; turn < 10000 && !condition(); turn++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(condition(), isTrue);
}

void registerDomainServicesSshChannelUploadTests() {
  group('ssh channel upload', () {
    late _Turns turns;

    setUp(() => turns = _Turns());
    tearDown(() => turns.stop());

    test('a large write leaves the event loop turns in between', () async {
      final upload = _Channel(turns);
      final payload = _bytes(_window - 1);
      upload.channel.addData(payload);
      unawaited(upload.channel.sink.close());
      await _until(() => upload.sent.lastOrNull is SSH_Message_Channel_EOF);

      expect(upload.data, payload);
      expect(upload.sent.whereType<SSH_Message_Channel_EOF>(), hasLength(1));
      expect(
        upload.bytesPerTurn.values.reduce(max),
        lessThanOrEqualTo(_maxBytesPerTurn),
      );
    });

    test(
      'slow packets leave turns in between before the byte budget',
      () async {
        // An old phone: each packet alone takes longer than the time budget.
        final upload = _Channel(
          turns,
          onData: (_, _) {
            final spent = Stopwatch()..start();
            while (spent.elapsedMilliseconds < 5) {}
          },
        );
        final payload = _bytes(3 * _packet);
        upload.channel.addData(payload);
        await _until(() => upload.sentBytes == payload.length);

        expect(upload.data, payload);
        expect(upload.bytesPerTurn.values, everyElement(_packet));
      },
    );

    test('a peer that keeps reading cannot take every turn', () async {
      // dart:io delivers socket data that is already there in microtasks, so
      // on a fast link each window adjustment arrives before the turn ends.
      final upload = _Channel(
        turns,
        window: 2 * _packet,
        onData: (channel, length) => scheduleMicrotask(
          () => scheduleMicrotask(() => channel.grant(length)),
        ),
      );
      final payload = _bytes(2 * _window);
      upload.channel.addData(payload);
      await _until(() => upload.sentBytes == payload.length);

      expect(upload.data, payload);
      expect(
        upload.bytesPerTurn.values.reduce(max),
        lessThanOrEqualTo(_maxBytesPerTurn),
      );
    });

    test('window granted during the yield is used', () async {
      // The first run ends its budget and its window with the same packet.
      final upload = _Channel(turns, window: 4 * _packet);
      final payload = _bytes(12 * _packet);
      upload.channel.addData(payload);
      await _until(() => upload.sentBytes == 4 * _packet);
      upload
        ..grant(_packet)
        ..grant(2 * _packet);
      await _until(() => upload.sentBytes == 7 * _packet);
      await pumpEventQueue();
      expect(upload.sentBytes, 7 * _packet, reason: 'stays inside the window');
      upload.grant(_window);
      await _until(() => upload.sentBytes == payload.length);
      expect(upload.data, payload);
    });

    for (final ending in [
      'close',
      'destroy',
      'peer close',
      'lost connection',
    ]) {
      test('$ending during the yield ends the upload cleanly', () async {
        final upload = _Channel(turns);
        final errors = await collectUncaughtErrors(() async {
          final payload = _bytes(_window);
          upload.channel.addData(payload);
          await _until(() => upload.sentBytes > 0);
          final before = upload.sentBytes;
          expect(before, lessThan(payload.length));

          switch (ending) {
            case 'close':
              unawaited(upload.channel.close());
            case 'destroy':
              upload.channel.destroy();
            case 'peer close':
              upload.controller.handleMessage(
                SSH_Message_Channel_Close(recipientChannel: 1),
              );
            case 'lost connection':
              upload.disconnected = true;
              upload.controller.destroy(SSHStateError('Connection closed'));
          }
          await pumpEventQueue();
          upload.grant(_window);
          await pumpEventQueue();

          expect(upload.sentBytes, before, reason: 'nothing after the end');
          expect(upload.data, payload.sublist(0, before));
          final control = [
            for (final message in upload.sent)
              if (message is! SSH_Message_Channel_Data) message.runtimeType,
          ];
          expect(control, switch (ending) {
            'lost connection' => isEmpty,
            'close' => [SSH_Message_Channel_EOF],
            _ => [SSH_Message_Channel_EOF, SSH_Message_Channel_Close],
          });
          if (ending == 'close') {
            upload.controller.handleMessage(
              SSH_Message_Channel_Close(recipientChannel: 1),
            );
            await pumpEventQueue();
            expect(upload.sent.last, isA<SSH_Message_Channel_Close>());
          }
          await upload.channel.done.timeout(const Duration(seconds: 1));
        });
        expect(errors, isEmpty);
      });
    }

    test('the end of the data during the yield still sends it all', () async {
      final upload = _Channel(turns);
      final payload = _bytes(_window - 1);
      upload.channel.addData(payload);
      await _until(() => upload.sentBytes > 0);
      expect(upload.sentBytes, lessThan(payload.length));

      // The peer is done as well, so the last byte also closes the channel.
      upload.controller.handleMessage(
        SSH_Message_Channel_EOF(recipientChannel: 1),
      );
      unawaited(upload.channel.sink.close());
      await upload.channel.done.timeout(const Duration(seconds: 5));

      expect(upload.data, payload);
      expect(
        upload.sent.reversed.take(2).map((message) => message.runtimeType),
        [SSH_Message_Channel_Close, SSH_Message_Channel_EOF],
      );
    });

    test('several uploads at once keep their order and content', () async {
      final wire = <(int, SSHMessage)>[];
      final payloads = [
        for (var id = 0; id < 4; id++) _bytes(_window ~/ 2 + id * 1000, id),
      ];
      final uploads = [
        for (var id = 0; id < payloads.length; id++)
          _Channel(turns, id: id, wire: wire),
      ];
      for (final (id, upload) in uploads.indexed) {
        // Uneven writes, so that packets of different sizes mix.
        for (var offset = 0; offset < payloads[id].length;) {
          final end = min(offset + 50000 + id * 7777, payloads[id].length);
          upload.channel.addData(
            Uint8List.sublistView(payloads[id], offset, end),
          );
          offset = end;
        }
        unawaited(upload.channel.sink.close());
      }
      await _until(
        () =>
            uploads.every((u) => u.sent.lastOrNull is SSH_Message_Channel_EOF),
      );

      for (final (id, upload) in uploads.indexed) {
        expect(upload.data, payloads[id]);
      }
      // They share the connection instead of going one after the other.
      final firstEnd = wire.indexWhere((e) => e.$2 is SSH_Message_Channel_EOF);
      expect(
        wire.take(firstEnd).map((entry) => entry.$1).toSet(),
        hasLength(uploads.length),
      );
    });

    test('a key typed during an upload does not wait for it', () async {
      final wire = <(int, SSHMessage)>[];
      final upload = _Channel(turns, wire: wire);
      final shell = _Channel(turns, id: 2, wire: wire);
      final payload = _bytes(_window);
      upload.channel.addData(payload);
      final typed = Completer<int>();
      Timer.run(() {
        typed.complete(upload.sentBytes);
        shell.channel.addData(Uint8List.fromList([97]));
      });
      final sentWhenTyped = await typed.future;
      await _until(() => shell.sentBytes == 1);

      expect(sentWhenTyped, lessThanOrEqualTo(_maxBytesPerTurn));
      expect(
        upload.sentBytes - sentWhenTyped,
        lessThanOrEqualTo(_maxBytesPerTurn),
      );
      await _until(() => upload.sentBytes == payload.length);
      expect(upload.data, payload);
    });

    test('a small write is sent without waiting for a timer', () {
      fakeAsync((async) {
        final sent = <SSHMessage>[];
        final controller = SSHChannelController(
          localId: 1,
          localMaximumPacketSize: _packet,
          localInitialWindowSize: _window,
          remoteId: 1,
          remoteInitialWindowSize: _window,
          remoteMaximumPacketSize: _packet,
          sendMessage: sent.add,
        );
        for (var key = 0; key < 100; key++) {
          controller.channel.addData(Uint8List.fromList([key]));
          async.flushMicrotasks();
          expect(sent, hasLength(key + 1));
        }
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a relayed upload arrives whole after the peer half-closes', () async {
      // The relay destroys the channel once both directions have ended, and
      // here the upload is the last to end. Try every place of the end within
      // the budget.
      final short = <int, int>{};
      for (var packets = 1; packets <= 12; packets++) {
        for (final extra in [0, 1, _packet ~/ 2]) {
          final upload = _Channel(turns);
          final socket = _AppSocket();
          final relay = relayPortForward(
            socket,
            () => SSHForwardChannel(upload.channel),
          );
          upload.controller.handleMessage(
            SSH_Message_Channel_EOF(recipientChannel: 1),
          );
          await pumpEventQueue();
          final payload = _bytes(packets * _packet + extra);
          for (var offset = 0; offset < payload.length; offset += _packet) {
            socket.incoming.add(
              Uint8List.sublistView(
                payload,
                offset,
                min(offset + _packet, payload.length),
              ),
            );
          }
          unawaited(socket.incoming.close());
          await relay.timeout(const Duration(seconds: 10));
          await pumpEventQueue();
          if (upload.sentBytes != payload.length) {
            short[payload.length] = upload.sentBytes;
          }
        }
      }
      expect(short, isEmpty);
    });
  });
}
