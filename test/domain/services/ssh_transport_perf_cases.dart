import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_keepalive.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_transport.dart' show transportTestHooks;
import 'package:dartssh2/src/utils/fast_aes_gcm.dart';
import 'package:dartssh2/src/utils/openssh_chacha20_poly1305.dart';
import 'package:dartssh2/src/utils/ssh_compression.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

class _SilentSshSocket implements SSHSocket {
  _SilentSshSocket() {
    _sink.stream.listen((chunk) {
      sentChunks.add(Uint8List.fromList(chunk));
      if (latin1
          .decode(chunk, allowInvalid: true)
          .contains('keepalive@openssh.com')) {
        keepAliveRequestsSent++;
      }
    });
  }

  final _stream = StreamController<Uint8List>();
  // ignore: close_sinks, closed in close()/destroy()
  final _sink = StreamController<List<int>>();
  final _done = Completer<void>();
  final List<Uint8List> sentChunks = <Uint8List>[];
  bool destroyed = false;
  bool closed = false;
  int keepAliveRequestsSent = 0;

  /// Returns SSH message type bytes from plaintext packets sent on [_sink].
  List<int> get sentMessageTypes {
    final builder = BytesBuilder(copy: false);
    for (final chunk in sentChunks) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    final types = <int>[];
    var offset = 0;
    // Skip the ASCII SSH version banner ("SSH-2.0-...\r\n") if present.
    if (bytes.length >= 4 &&
        bytes[0] == 0x53 &&
        bytes[1] == 0x53 &&
        bytes[2] == 0x48 &&
        bytes[3] == 0x2d) {
      for (var i = 4; i + 1 < bytes.length; i++) {
        if (bytes[i] == 0x0d && bytes[i + 1] == 0x0a) {
          offset = i + 2;
          break;
        }
      }
    }
    while (offset + 6 <= bytes.length) {
      final packetLength = ByteData.sublistView(
        bytes,
        offset,
        offset + 4,
      ).getUint32(0);
      if (packetLength < 2 || offset + 4 + packetLength > bytes.length) {
        break;
      }
      types.add(bytes[offset + 5]);
      offset += 4 + packetLength;
    }
    return types;
  }

  /// Injects a plaintext RFC 4253 `SSH_MSG_IGNORE` packet so the transport
  /// records an inbound packet without answering any keepalive request.
  void deliverIgnorePacket() {
    // packet_length = 12 (1 byte padding_length + 5 byte payload + 6 padding)
    // total frame = 4 + 12 = 16 bytes (multiple of 8).
    _stream.add(
      Uint8List.fromList([
        0, 0, 0, 12, // packet_length
        6, // padding_length
        2, 0, 0, 0, 0, // SSH_MSG_IGNORE with empty string
        0, 0, 0, 0, 0, 0, // padding
      ]),
    );
  }

  @override
  Stream<Uint8List> get stream => _stream.stream;

  @override
  StreamSink<List<int>> get sink => _sink.sink;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {
    closed = true;
    if (!_done.isCompleted) _done.complete();
    await _sink.close();
    await _stream.close();
  }

  @override
  void destroy() {
    destroyed = true;
    if (!_done.isCompleted) _done.complete();
    unawaited(_sink.close());
    unawaited(_stream.close());
  }
}

/// Registers tests from ssh_transport_perf_test.dart.
void registerDomainServicesSshTransportPerfTests() {
  group('ssh_transport_perf', () {
    group('FastAesGcm correctness', () {
      test('matches PointyCastle GCMBlockCipher bit-for-bit across lengths and keys', () {
        final rng = Random(42);
        for (final keyLen in [16, 24, 32]) {
          final key = Uint8List.fromList(
            List.generate(keyLen, (_) => rng.nextInt(256)),
          );
          final iv = Uint8List.fromList(
            List.generate(12, (_) => rng.nextInt(256)),
          );
          final fastEnc = FastAesGcm(key, iv);
          final fastDec = FastAesGcm(key, iv);

          for (final seq in [0, 1, 7, 255, 65535, 0x12345678]) {
            for (final len in [0, 1, 5, 15, 16, 17, 31, 32, 64, 1000, 32768]) {
              final aad = Uint8List(4)..buffer.asByteData().setUint32(0, len);
              final pt = Uint8List.fromList(
                List.generate(len, (_) => rng.nextInt(256)),
              );

              // Reference PointyCastle AES-GCM with RFC 5647 nonce = iv + seq
              final refNonce = Uint8List.fromList(iv);
              final view = ByteData.sublistView(refNonce);
              final lo = view.getUint32(8) + (seq & 0xffffffff);
              final hi = view.getUint32(4) + (lo >>> 32);
              view
                ..setUint32(8, lo & 0xffffffff)
                ..setUint32(4, hi & 0xffffffff);

              final pcEnc = GCMBlockCipher(AESEngine())
                ..init(
                  true,
                  AEADParameters(KeyParameter(key), 128, refNonce, aad),
                );
              final expectedCtAndTag = pcEnc.process(pt);

              // FastAesGcm encrypt (both out-of-place and in-place)
              final outBuf = Uint8List(4 + len + 16)
                ..setRange(0, 4, aad)
                ..setRange(4, 4 + len, pt);
              fastEnc.encryptInto(
                sequence: seq,
                aad: outBuf,
                aadOffset: 0,
                aadLength: 4,
                plaintext: outBuf,
                plaintextOffset: 4,
                plaintextLength: len,
                output: outBuf,
                outputOffset: 4,
              );
              final actualCtAndTag = Uint8List.sublistView(outBuf, 4);
              expect(
                actualCtAndTag,
                equals(expectedCtAndTag),
                reason: 'encrypt mismatch keyLen=$keyLen seq=$seq len=$len',
              );

              // FastAesGcm decrypt
              final decrypted = fastDec.decrypt(
                sequence: seq,
                aad: outBuf,
                aadOffset: 0,
                aadLength: 4,
                ciphertextAndTag: outBuf,
                ciphertextOffset: 4,
                ciphertextAndTagLength: len + 16,
              );
              expect(
                decrypted,
                equals(pt),
                reason: 'decrypt mismatch keyLen=$keyLen seq=$seq len=$len',
              );

              // Tampered tag must throw InvalidCipherTextException
              final tamperedTag = Uint8List.fromList(outBuf);
              tamperedTag[tamperedTag.length - 1] ^= 0x01;
              expect(
                () => fastDec.decrypt(
                  sequence: seq,
                  aad: tamperedTag,
                  aadOffset: 0,
                  aadLength: 4,
                  ciphertextAndTag: tamperedTag,
                  ciphertextOffset: 4,
                  ciphertextAndTagLength: len + 16,
                ),
                throwsA(isA<InvalidCipherTextException>()),
              );

              // Tampered AAD must throw InvalidCipherTextException
              final tamperedAad = Uint8List.fromList(outBuf);
              tamperedAad[0] ^= 0x80;
              expect(
                () => fastDec.decrypt(
                  sequence: seq,
                  aad: tamperedAad,
                  aadOffset: 0,
                  aadLength: 4,
                  ciphertextAndTag: tamperedAad,
                  ciphertextOffset: 4,
                  ciphertextAndTagLength: len + 16,
                ),
                throwsA(isA<InvalidCipherTextException>()),
              );
            }
          }
        }
      });
    });

    group('OpenSSHChaCha20Poly1305 correctness', () {
      test('round-trips with knownPacketLength and rejects tampered tags', () {
        final key = Uint8List.fromList(
          List.generate(64, (i) => (i * 7) & 0xff),
        );
        final enc = OpenSSHChaCha20Poly1305(key);
        final dec = OpenSSHChaCha20Poly1305(key);
        for (final len in [16, 64, 4096, 32768]) {
          final packet = Uint8List(4 + len);
          ByteData.sublistView(packet, 0, 4).setUint32(0, len);
          for (var i = 0; i < len; i++) {
            packet[4 + i] = (i * 13) & 0xff;
          }
          final encrypted = enc.encryptPacket(packet, len);
          final decodedLen = dec.decryptPacketLength(
            Uint8List.sublistView(encrypted, 0, 4),
            len,
          );
          expect(decodedLen, len);
          final decrypted = dec.decryptPacket(
            encrypted,
            len,
            knownPacketLength: decodedLen,
          );
          expect(decrypted, equals(packet));
        }
      });
    });

    group('SSH zlib@openssh.com stateful packet compression', () {
      test('round-trips multi-packet stateful stream with Z_SYNC_FLUSH', () {
        final comp = createSSHPacketCompressor(SSHCompressionType.zlibDelayed)!;
        final decomp = createSSHPacketDecompressor(
          SSHCompressionType.zlibDelayed,
        )!;
        var totalRaw = 0;
        var totalComp = 0;
        for (var i = 0; i < 100; i++) {
          final msg = Uint8List.fromList(
            utf8.encode(
              '\x1b[38;2;200;220;240mpacket $i: typical terminal line with ANSI codes and repeated words\r\n' *
                  8,
            ),
          );
          totalRaw += msg.length;
          final c = comp.compress(msg);
          totalComp += c.length;
          final d = decomp.decompress(c);
          expect(d, equals(msg));
        }
        // Stateful zlib should achieve >5x compression on repeated ANSI lines.
        expect(totalComp, lessThan(totalRaw ~/ 5));
      });

      test('enforces maxDecompressedBytes against zip bombs', () {
        final comp = createSSHPacketCompressor(SSHCompressionType.zlibDelayed)!;
        final decomp = createSSHPacketDecompressor(
          SSHCompressionType.zlibDelayed,
        )!;
        final bigZeros = Uint8List(300 * 1024);
        final compressed = comp.compress(bigZeros);
        expect(compressed.length, lessThan(2048));
        expect(
          () => decomp.decompress(compressed, maxDecompressedBytes: 256 * 1024),
          throwsA(isA<SSHPacketError>()),
        );
      });
    });

    group('SSHKeepAlive bounded timeout', () {
      test(
        'fires onTimeout after maxMissed consecutive unanswered pings',
        () async {
          var pingCalls = 0;
          final timedOut = Completer<Object>();
          final keepAlive = SSHKeepAlive(
            ping: () {
              pingCalls++;
              return Completer<void>().future;
            },
            interval: const Duration(milliseconds: 15),
            timeout: const Duration(milliseconds: 15),
            maxMissed: 2,
            readInboundPacketCount: () => 0,
            onTimeout: (error, _) {
              if (!timedOut.isCompleted) timedOut.complete(error);
            },
          );
          addTearDown(keepAlive.stop);
          keepAlive.start();

          final error = await timedOut.future.timeout(
            const Duration(seconds: 2),
          );
          expect(error, isA<TimeoutException>());
          // Reuses the single unanswered probe rather than leaking extra calls.
          expect(pingCalls, 1);
        },
      );

      test('skips keepalive pings while inbound packets advance', () async {
        var pingCalls = 0;
        var inboundPackets = 0;
        var timedOut = false;
        final keepAlive = SSHKeepAlive(
          ping: () async {
            pingCalls++;
          },
          interval: const Duration(milliseconds: 15),
          timeout: const Duration(milliseconds: 15),
          maxMissed: 2,
          readInboundPacketCount: () => ++inboundPackets,
          onTimeout: (_, _) => timedOut = true,
        );
        addTearDown(keepAlive.stop);
        keepAlive.start();

        await Future<void>.delayed(const Duration(milliseconds: 70));
        expect(pingCalls, 0);
        expect(timedOut, isFalse);
      });

      test('inbound traffic during a stalled ping clears the miss count without leaking pings', () async {
        var pingCalls = 0;
        var inboundPackets = 0;
        var timedOut = false;
        final keepAlive = SSHKeepAlive(
          ping: () {
            pingCalls++;
            return Completer<void>().future;
          },
          interval: const Duration(milliseconds: 15),
          timeout: const Duration(milliseconds: 15),
          maxMissed: 2,
          readInboundPacketCount: () => inboundPackets,
          onTimeout: (_, _) => timedOut = true,
        );
        final traffic = Timer.periodic(
          const Duration(milliseconds: 10),
          (_) => inboundPackets++,
        );
        addTearDown(() {
          traffic.cancel();
          keepAlive.stop();
        });
        keepAlive.start();

        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(pingCalls, lessThanOrEqualTo(1));
        expect(timedOut, isFalse);
      });

      test(
        'resets missed count after a late ping reply and allows a fresh probe',
        () async {
          var pingCalls = 0;
          final firstProbe = Completer<void>();
          var timedOut = false;
          final keepAlive = SSHKeepAlive(
            ping: () {
              pingCalls++;
              if (pingCalls == 1) return firstProbe.future;
              if (pingCalls == 2) return Future<void>.value();
              return Completer<void>().future;
            },
            interval: const Duration(milliseconds: 15),
            timeout: const Duration(milliseconds: 15),
            maxMissed: 2,
            readInboundPacketCount: () => 0,
            onTimeout: (_, _) => timedOut = true,
          );
          addTearDown(keepAlive.stop);
          keepAlive.start();

          // Wait past miss #1, then complete probe #1 so probe #2 can run and
          // succeed before probe #3 stalls once (never 2 consecutive misses).
          await Future<void>.delayed(const Duration(milliseconds: 35));
          firstProbe.complete();
          await Future<void>.delayed(const Duration(milliseconds: 40));
          keepAlive.stop();
          expect(pingCalls, greaterThanOrEqualTo(2));
          expect(timedOut, isFalse);
        },
      );

      test('SSHClient keeps at most one keepalive request queued across intermittent traffic and checkLiveness, then detects silence', () {
        fakeAsync((async) {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            disableHostkeyVerification: true,
          );

          Object? closeError;
          client.authenticated.ignore();
          client.done.then<void>(
            (_) {},
            onError: (Object error, StackTrace _) {
              closeError = error;
            },
          );

          // Transition client to authenticated so _keepAlive starts and the
          // transport sends/receives plaintext binary packets directly.
          final hooks = clientTestHooks(client);
          transportTestHooks(hooks.transport)
            ..remoteVersion = 'SSH-2.0-TestServer'
            ..kexInProgress = false;
          hooks.handleTransportReady();
          hooks.transport.onMessage!(Uint8List.fromList([52]));
          async
            ..flushMicrotasks()
            // Tick 1 at t=10s sends the single keepalive global request.
            ..elapse(const Duration(seconds: 10));
          expect(socket.keepAliveRequestsSent, 1);

          // Peer never answers keepalive, but sends intermittent traffic
          // across multiple intervals.
          for (var round = 0; round < 4; round++) {
            async.elapse(const Duration(seconds: 5));
            socket.deliverIgnorePacket();
            async
              ..flushMicrotasks()
              ..elapse(const Duration(seconds: 5));
            expect(client.isClosed, isFalse);
            expect(socket.keepAliveRequestsSent, 1);
          }

          // Calling checkLiveness while the prior keepalive is unanswered
          // reuses the same probe and succeeds when inbound traffic arrives.
          bool? livenessResult;
          unawaited(
            client.checkLiveness().then((alive) => livenessResult = alive),
          );
          async.elapse(const Duration(seconds: 2));
          socket.deliverIgnorePacket();
          async
            ..flushMicrotasks()
            ..elapse(const Duration(seconds: 4));
          expect(livenessResult, isTrue);
          expect(client.isClosed, isFalse);
          expect(socket.keepAliveRequestsSent, 1);

          // Now traffic stops completely: after 3 missed intervals, client
          // closes with SSHSocketError without ever queuing a second probe.
          async.elapse(const Duration(seconds: 70));
          expect(client.isClosed, isTrue);
          expect(closeError, isA<SSHSocketError>());
          expect(socket.keepAliveRequestsSent, 1);
        });
      });
    });

    group('SftpClient lifecycle and SSHClient helpers', () {
      test('SftpClient.isClosed tracks close and failWithError', () async {
        final controller = SSHChannelController(
          localId: 1,
          localMaximumPacketSize: 32768,
          localInitialWindowSize: 1 << 20,
          remoteId: 2,
          remoteInitialWindowSize: 1 << 20,
          remoteMaximumPacketSize: 32768,
          sendMessage: (_) {},
        );
        final sftp = SftpClient(controller.channel);
        expect(sftp.isClosed, isFalse);

        final failure = SSHChannelRequestError('sftp subsystem refused');
        sftp
          // ignore: invalid_use_of_internal_member
          ..failWithError(failure, StackTrace.current)
          // Second call must be a safe no-op.
          // ignore: invalid_use_of_internal_member
          ..failWithError(failure, StackTrace.current);

        expect(sftp.isClosed, isTrue);
        await expectLater(sftp.handshake, throwsA(same(failure)));
        await expectLater(sftp.stat('/'), throwsA(same(failure)));
      });

      test('SftpClient.listdirWithPageTimeout closes handle on stalled readdir and late opendir reply', () async {
        final sentPayloads = <Uint8List>[];
        late final SSHChannelController controller;

        void sendSftpPacket(SftpPacket packet) {
          final payload = packet.encode();
          final writer = SSHMessageWriter()
            ..writeUint32(payload.length)
            ..writeBytes(payload);
          controller.handleMessage(
            SSH_Message_Channel_Data(
              recipientChannel: 1,
              data: writer.takeBytes(),
            ),
          );
        }

        final closedHandles = <List<int>>[];
        int? stalledOpendirRequestId;
        var opendirCount = 0;

        controller = SSHChannelController(
          localId: 1,
          localMaximumPacketSize: 32768,
          localInitialWindowSize: 1 << 20,
          remoteId: 2,
          remoteInitialWindowSize: 1 << 20,
          remoteMaximumPacketSize: 32768,
          sendMessage: (message) {
            if (message is! SSH_Message_Channel_Data) return;
            final reader = SSHMessageReader(message.data);
            while (!reader.isDone) {
              final len = reader.readUint32();
              final payload = reader.readBytes(len);
              sentPayloads.add(payload);
              switch (payload[0]) {
                case SftpInitPacket.packetType:
                  sendSftpPacket(SftpVersionPacket(3));
                case SftpOpenDirPacket.packetType:
                  final req = SftpOpenDirPacket.decode(payload);
                  opendirCount += 1;
                  if (opendirCount == 1) {
                    sendSftpPacket(
                      SftpHandlePacket(
                        req.requestId,
                        Uint8List.fromList([1, 2, 3, 4]),
                      ),
                    );
                  } else {
                    // Stall the second opendir so it times out first.
                    stalledOpendirRequestId = req.requestId;
                  }
                case SftpReadDirPacket.packetType:
                  // Intentionally stall readdir without replying.
                  break;
                case SftpClosePacket.packetType:
                  final req = SftpClosePacket.decode(payload);
                  closedHandles.add(req.handle.toList());
                  sendSftpPacket(
                    SftpStatusPacket(
                      requestId: req.requestId,
                      code: SftpStatusCode.ok,
                      message: 'ok',
                    ),
                  );
              }
            }
          },
        );

        final sftp = SftpClient(controller.channel);
        addTearDown(() async {
          controller.destroy();
          await sftp.close();
        });

        // 1) Stalled readdir: throws TimeoutException and immediately sends
        // SSH_FXP_CLOSE for the opened directory handle.
        await expectLater(
          SftpClient.listdirWithPageTimeout(
            sftp,
            '/slow',
            pageTimeout: const Duration(milliseconds: 30),
          ),
          throwsA(isA<TimeoutException>()),
        );
        await pumpEventQueue();
        expect(closedHandles, [
          [1, 2, 3, 4],
        ]);

        // 2) Stalled opendir: throws TimeoutException, and if the server
        // later delivers a handle for that cancelled request, the client
        // automatically closes the orphaned handle.
        await expectLater(
          SftpClient.listdirWithPageTimeout(
            sftp,
            '/stalled-open',
            pageTimeout: const Duration(milliseconds: 30),
          ),
          throwsA(isA<TimeoutException>()),
        );
        expect(stalledOpendirRequestId, isNotNull);
        sendSftpPacket(
          SftpHandlePacket(
            stalledOpendirRequestId!,
            Uint8List.fromList([9, 8, 7]),
          ),
        );
        await pumpEventQueue();
        expect(closedHandles, [
          [1, 2, 3, 4],
          [9, 8, 7],
        ]);
      });

      test(
        'SSHClient.destroySocket destroys underlying socket immediately',
        () {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            keepAliveInterval: null,
          );
          client.authenticated.ignore();
          client.done.ignore();
          expect(socket.destroyed, isFalse);

          SSHClient.destroySocket(client);
          expect(socket.destroyed, isTrue);
        },
      );

      test(
        'SSHClient.checkLiveness tears down unresponsive real client',
        () async {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            keepAliveInterval: null,
          );
          client.authenticated.ignore();
          client.done.ignore();

          final alive = await client.checkLiveness(
            timeout: const Duration(milliseconds: 25),
          );
          expect(alive, isFalse);
          await expectLater(
            client.done.timeout(const Duration(seconds: 1)),
            throwsA(isA<SSHSocketError>()),
          );
          expect(client.isClosed, isTrue);
        },
      );

      test(
        'SSHClient.withoutChannelRequestPipelining nests and returns value',
        () async {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            keepAliveInterval: null,
            pipelineChannelRequests: true,
          );
          client.authenticated.ignore();
          client.done.ignore();
          addTearDown(() => SSHClient.destroySocket(client));

          final value = await SSHClient.withoutChannelRequestPipelining(
            client,
            () => SSHClient.withoutChannelRequestPipelining(
              client,
              () async => 42,
            ),
          );
          expect(value, 42);
        },
      );

      test('SSHTransport._processPackets yields to the event loop during large receive bursts', () async {
        final socket = _SilentSshSocket();
        final client = SSHClient(
          socket,
          username: 'tester',
          keepAliveInterval: null,
        );
        client.authenticated.ignore();
        client.done.ignore();
        addTearDown(() => SSHClient.destroySocket(client));

        final tHooks = transportTestHooks(clientTestHooks(client).transport);
        // Build a 32 KiB SSH_MSG_IGNORE packet (payload = 32768 bytes, padding = 7).
        const ignoreDataLen = 32763;
        const payloadLen = 5 + ignoreDataLen; // 32768
        const paddingLen = 11; // 4 + 1 + 32768 + 11 = 32784 (multiple of 8)
        const packetLen = 1 + payloadLen + paddingLen;
        final frame = Uint8List(4 + packetLen);
        ByteData.sublistView(frame)
          ..setUint32(0, packetLen)
          ..setUint32(6, ignoreDataLen);
        frame[4] = paddingLen;
        frame[5] = 2; // SSH_MSG_IGNORE

        // Queue 6 packets (~192 KiB > 128 KiB drain budget).
        for (var i = 0; i < 6; i++) {
          tHooks.buffer.add(frame);
        }

        int? packetsWhenTimerRan;
        Timer.run(() {
          packetsWhenTimerRan = clientTestHooks(client)
              .transport
              .inboundPacketCount;
        });
        await tHooks.processPackets();
        expect(tHooks.buffer.length, 0);
        expect(clientTestHooks(client).transport.inboundPacketCount, 6);
        expect(packetsWhenTimerRan, isNotNull);
        expect(packetsWhenTimerRan, greaterThan(0));
        expect(packetsWhenTimerRan, lessThan(6));
      });

      test('SSHTransport defers socket EOF close until a yielded receive burst finishes draining', () async {
        final socket = _SilentSshSocket();
        final client = SSHClient(
          socket,
          username: 'tester',
          keepAliveInterval: null,
        );
        client.authenticated.ignore();
        client.done.ignore();
        addTearDown(() => SSHClient.destroySocket(client));

        final tHooks = transportTestHooks(clientTestHooks(client).transport);
        const ignoreDataLen = 32763;
        const payloadLen = 5 + ignoreDataLen;
        const paddingLen = 11;
        const packetLen = 1 + payloadLen + paddingLen;
        final frame = Uint8List(4 + packetLen);
        ByteData.sublistView(frame)
          ..setUint32(0, packetLen)
          ..setUint32(6, ignoreDataLen);
        frame[4] = paddingLen;
        frame[5] = 2; // SSH_MSG_IGNORE

        // Complete the version banner first (so _processVersionExchange sees
        // a normal-sized banner), then deliver 6 packets (~192 KiB > 128 KiB
        // drain budget) and close the socket stream immediately so EOF
        // arrives while _processPackets is yielded mid-burst.
        socket._stream.add(
          Uint8List.fromList(latin1.encode('SSH-2.0-Test\r\n')),
        );
        await Future<void>.delayed(Duration.zero);

        final burst = BytesBuilder(copy: false);
        for (var i = 0; i < 6; i++) {
          burst.add(frame);
        }
        socket._stream.add(burst.takeBytes());
        await socket._stream.close();

        await client.done.timeout(const Duration(seconds: 2));
        expect(tHooks.buffer.length, 0);
        expect(clientTestHooks(client).transport.inboundPacketCount, 6);
      });

      test(
        'SSHClient sends CHANNEL_CLOSE when a session setup request is refused',
        () async {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            keepAliveInterval: null,
            disableHostkeyVerification: true,
          );
          client.authenticated.ignore();
          client.done.ignore();
          addTearDown(() => SSHClient.destroySocket(client));

          final hooks = clientTestHooks(client);
          transportTestHooks(hooks.transport)
            ..remoteVersion = 'SSH-2.0-OpenSSH_for_Windows_9.5'
            ..kexInProgress = false;
          hooks.handleTransportReady();
          hooks.transport.onMessage!(
            Uint8List.fromList([52]),
          ); // USERAUTH_SUCCESS
          await client.authenticated;

          final shellFuture = SSHClient.withoutChannelRequestPipelining(
            client,
            () => client.shell(environment: const {'COLORTERM': 'truecolor'}),
          );
          final shellError = expectLater(
            shellFuture,
            throwsA(isA<SSHChannelRequestError>()),
          );
          await Future<void>.delayed(Duration.zero);

          // Confirm channel 0 (remote channel 7), then refuse the env request.
          hooks.transport.onMessage!(
            SSH_Message_Channel_Confirmation(
              recipientChannel: 0,
              senderChannel: 7,
              initialWindowSize: 65536,
              maximumPacketSize: 32768,
              data: Uint8List(0),
            ).encode(),
          );
          await Future<void>.delayed(Duration.zero);
          hooks.transport.onMessage!(
            SSH_Message_Channel_Failure(recipientChannel: 0).encode(),
          );
          await shellError;
          await Future<void>.delayed(Duration.zero);

          // Sending only CHANNEL_EOF (96) leaves an unstarted session open on
          // OpenSSH and burns MaxSessions; CHANNEL_CLOSE (97) must go out too.
          expect(
            socket.sentMessageTypes,
            contains(SSH_Message_Channel_Close.messageId),
          );
        },
      );
    });
  });
}
