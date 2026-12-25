import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/kex/ml_kem.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/message/msg_kex.dart';
import 'package:dartssh2/src/message/msg_kex_ecdh.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_keepalive.dart';
import 'package:dartssh2/src/ssh_kex_utils.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_packet.dart';
import 'package:dartssh2/src/ssh_transport.dart'
    show SSHTransport, transportTestHooks;
import 'package:dartssh2/src/utils/fast_aes_gcm.dart';
import 'package:dartssh2/src/utils/openssh_chacha20_poly1305.dart';
import 'package:dartssh2/src/utils/ssh_compression.dart';
import 'package:dartssh2/src/utils/windows_aes_gcm.dart';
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
      void followClockOf(FakeAsync async) {
        final clock = async.getClock(DateTime.utc(2026));
        SSHKeepAlive.now = clock.now;
      }

      tearDown(() => SSHKeepAlive.now = DateTime.now);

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

      test('probes seldom, and closer together after a missed reply', () {
        fakeAsync((async) {
          followClockOf(async);
          final probes = <Duration>[];
          var answering = true;
          var timedOut = false;
          final keepAlive = SSHKeepAlive(
            ping: () {
              probes.add(async.elapsed);
              return answering
                  ? Future<void>.value()
                  : Future<void>.delayed(const Duration(seconds: 12));
            },
            interval: const Duration(minutes: 1),
            retryInterval: const Duration(seconds: 10),
            timeout: const Duration(seconds: 10),
            onTimeout: (_, _) => timedOut = true,
          )..start();
          async.elapse(const Duration(minutes: 2));
          expect(probes, const [Duration(minutes: 1), Duration(minutes: 2)]);

          answering = false;
          async.elapse(const Duration(minutes: 2));
          expect(timedOut, isTrue);
          expect(probes.length, greaterThan(3));
          expect(probes.last, lessThan(const Duration(minutes: 4)));
          keepAlive.stop();
        });
      });

      test('a thorough check probes until the answer or the end is known', () {
        fakeAsync((async) {
          var probes = 0;
          var inbound = 0;
          var answers = false;
          var timedOut = false;
          var checked = false;
          final keepAlive = SSHKeepAlive(
            ping: () async {
              probes++;
              if (!answers) await Completer<void>().future;
            },
            interval: const Duration(minutes: 1),
            retryInterval: const Duration(seconds: 10),
            timeout: const Duration(seconds: 10),
            readInboundPacketCount: () => inbound,
            onTimeout: (_, _) => timedOut = true,
          )..start();

          // A router needs the probe even though data came in.
          answers = true;
          inbound++;
          unawaited(
            keepAlive.checkNow(thorough: true).then((_) => checked = true),
          );
          async.flushMicrotasks();
          expect((probes, checked), (1, true));

          // Its own retries would stop with a phone that sleeps again.
          answers = false;
          checked = false;
          unawaited(
            keepAlive.checkNow(thorough: true).then((_) => checked = true),
          );
          async.elapse(const Duration(seconds: 29));
          expect((checked, timedOut), (false, false));
          async.elapse(const Duration(seconds: 1));
          expect((checked, timedOut), (true, true));
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('checkNow waits for a probe already on its way', () {
        fakeAsync((async) {
          final answer = Completer<void>();
          var checked = false;
          final keepAlive = SSHKeepAlive(
            ping: () => answer.future,
            interval: const Duration(minutes: 1),
          )..start();
          async.elapse(const Duration(minutes: 1));
          unawaited(keepAlive.checkNow().then((_) => checked = true));
          async.flushMicrotasks();
          expect(checked, isFalse);
          answer.complete();
          async.flushMicrotasks();
          expect(checked, isTrue);
          keepAlive.stop();
        });
      });

      test('follows the interval that applies now', () {
        fakeAsync((async) {
          followClockOf(async);
          final probes = <Duration>[];
          var current = const Duration(seconds: 30);
          final keepAlive = SSHKeepAlive(
            ping: () async => probes.add(async.elapsed),
            interval: current,
            currentInterval: () => current,
          )..start();
          async.elapse(const Duration(seconds: 45));
          current = const Duration(minutes: 1);
          async.elapse(const Duration(minutes: 2));
          current = const Duration(seconds: 30);
          async.elapse(const Duration(minutes: 1));
          expect(probes, const [
            Duration(seconds: 30),
            Duration(minutes: 1),
            Duration(minutes: 2),
            Duration(minutes: 3),
            Duration(minutes: 3, seconds: 30),
          ]);
          keepAlive.stop();
        });
      });

      test('connections probe together', () {
        fakeAsync((async) {
          followClockOf(async);
          final probes = <Duration>[];
          SSHKeepAlive start() => SSHKeepAlive(
            ping: () async => probes.add(async.elapsed),
            interval: const Duration(minutes: 1),
          )..start();
          final first = start();
          async.elapse(const Duration(seconds: 20));
          final second = start();
          async.elapse(const Duration(seconds: 35));
          // Too close to the next shared tick to be worth a probe there.
          final third = start();
          async.elapse(const Duration(seconds: 75));
          expect(probes, const [
            Duration(minutes: 1),
            Duration(minutes: 1),
            Duration(minutes: 2),
            Duration(minutes: 2),
            Duration(minutes: 2),
          ]);
          first.stop();
          second.stop();
          third.stop();
        });
      });

      test('checkNow probes at once and restarts the interval', () {
        fakeAsync((async) {
          followClockOf(async);
          var probes = 0;
          var checked = false;
          final keepAlive = SSHKeepAlive(
            ping: () async => probes++,
            interval: const Duration(minutes: 1),
          );
          unawaited(keepAlive.checkNow());
          async.flushMicrotasks();
          expect(probes, 0, reason: 'It is not running yet.');

          keepAlive.start();
          async.elapse(const Duration(seconds: 55));
          unawaited(keepAlive.checkNow().then((_) => checked = true));
          async.flushMicrotasks();
          expect((probes, checked), (1, true));
          async.elapse(const Duration(seconds: 64));
          expect(probes, 1);
          async.elapse(const Duration(seconds: 1));
          expect(probes, 2);
          keepAlive.stop();
          expect(async.pendingTimers, isEmpty);
        });
      });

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
      test(
        'a failed channel open write reports only to the SFTP caller',
        () async {
          final socket = _SilentSshSocket();
          final client = SSHClient(
            socket,
            username: 'tester',
            keepAliveInterval: null,
            disableHostkeyVerification: true,
          );
          client.done.ignore();
          addTearDown(() => SSHClient.destroySocket(client));
          final hooks = clientTestHooks(client);
          transportTestHooks(hooks.transport)
            ..remoteVersion = 'SSH-2.0-OpenSSH_9.5'
            ..kexInProgress = false;
          hooks.handleTransportReady();
          hooks.transport.onMessage!(
            Uint8List.fromList([52]),
          ); // USERAUTH_SUCCESS
          await client.authenticated;

          // The socket can reject a write before the transport sees it close.
          await socket.sink.close();
          await expectLater(client.sftp(), throwsStateError);
          expect(hooks.pendingChannelOpens, isEmpty);
        },
      );

      test(
        'a failed channel request write settles both pending replies once',
        () async {
          final failure = SSHStateError('Transport is closed');
          var sent = 0;
          final controller = SSHChannelController(
            localId: 1,
            localMaximumPacketSize: 32768,
            localInitialWindowSize: 1 << 20,
            remoteId: 2,
            remoteInitialWindowSize: 1 << 20,
            remoteMaximumPacketSize: 32768,
            sendMessage: (_) {
              if (++sent == 2) {
                // ignore: only_throw_errors, matches the transport.
                throw failure;
              }
            },
          );
          addTearDown(controller.destroy);
          final first = expectLater(
            controller.sendPtyReq(),
            throwsA(same(failure)),
          );
          await expectLater(controller.sendShell(), throwsA(same(failure)));
          await first;
          expect(controller.requestReplyQueue.hasWaiters, isFalse);
        },
      );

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

      group('SftpClient.listdirWithPageTimeout read-ahead', () {
        const pageTimeout = Duration(seconds: 30);

        test(
          'joins pages in request order when replies are reordered',
          () async {
            final server = _ScriptedReaddirServer();
            addTearDown(server.dispose);
            final listing = server.list(pageTimeout);
            await pumpEventQueue();
            expect(server.pending, hasLength(4));

            // Answer the first window backwards.
            final window = server.pending.toList();
            for (var page = 3; page >= 0; page--) {
              server.replyNames(window[page], ['p$page-a', 'p$page-b']);
            }
            await pumpEventQueue();
            expect(server.pending, hasLength(4));
            server.pending.toList().forEach(server.replyEof);

            expect(await listing, [
              for (var page = 0; page < 4; page++) ...['p$page-a', 'p$page-b'],
            ]);
            expect(server.maxPending, 4);
            expect(server.readdirCount, 8);
          },
        );

        test('stops asking at the end and sends CLOSE last', () async {
          final server = _ScriptedReaddirServer();
          addTearDown(server.dispose);
          final listing = server.list(pageTimeout);
          await pumpEventQueue();
          final window = server.pending.toList();
          server
            ..replyNames(window[0], ['a'])
            ..replyNames(window[1], ['b'])
            ..replyEof(window[2]);
          await pumpEventQueue();
          expect(server.closedHandles, isEmpty);
          server.pending.toList().forEach(server.replyEof);

          expect(await listing, ['a', 'b']);
          await pumpEventQueue();
          expect(server.log, [
            'open 1',
            for (var i = 0; i < 4; i++) 'read 1',
            'close 1',
          ]);
        });

        test('lists an empty folder', () async {
          final server = _ScriptedReaddirServer();
          addTearDown(server.dispose);
          final listing = server.list(pageTimeout);
          await pumpEventQueue();
          server.pending.toList().forEach(server.replyEof);
          expect(await listing, isEmpty);
          await pumpEventQueue();
          expect(server.readdirCount, 4);
          expect(server.closedHandles, [1]);
        });

        test('keeps names after the end and ignores later failures', () async {
          final server = _ScriptedReaddirServer();
          addTearDown(server.dispose);
          final listing = server.list(pageTimeout);
          await pumpEventQueue();
          final window = server.pending.toList();
          server
            ..replyEof(window[0])
            ..replyNames(window[1], ['late'])
            ..replyFailure(window[2])
            ..replyNames(window[3], ['later']);
          expect(await listing, ['late', 'later']);
          await pumpEventQueue();
          expect(server.log.where((entry) => entry.startsWith('open')), [
            'open 1',
          ]);
          expect(server.closedHandles, [1]);
        });

        test('returns the listing when replies after the end never come', () {
          fakeAsync((async) {
            final server = _ScriptedReaddirServer();
            List<String>? names;
            unawaited(server.list(pageTimeout).then((value) => names = value));
            async.flushMicrotasks();
            final window = server.pending.toList();
            server
              ..replyEof(window[0])
              ..replyNames(window[2], ['late']);
            async.elapse(const Duration(seconds: 29));
            expect(names, isNull);
            // One timeout covers both missing replies, and the page between
            // them is kept.
            async.elapse(const Duration(seconds: 2));
            expect(names, ['late']);
            expect(server.closedHandles, [1]);
            server.dispose();
            async.flushMicrotasks();
          });
        });

        test('lists again one page at a time after a failed page', () async {
          final server = _ScriptedReaddirServer();
          addTearDown(server.dispose);
          final listing = server.list(pageTimeout);
          await pumpEventQueue();
          final window = server.pending.toList();
          server
            ..replyNames(window[0], ['a'])
            ..replyFailure(window[1])
            ..replyFailure(window[2]);
          await pumpEventQueue();
          expect(server.closedHandles, [1]);
          // Replies to the abandoned window change nothing.
          server.replyNames(window[3], ['stale']);

          for (final name in ['a', 'b', 'c']) {
            final request = server.pending.last;
            expect(server.pendingOn(2), 1);
            server.replyNames(request, [name]);
            await pumpEventQueue();
          }
          expect(server.pendingOn(2), 1);
          server.replyEof(server.pending.last);
          expect(await listing, ['a', 'b', 'c']);
          await pumpEventQueue();
          expect(server.closedHandles, [1, 2]);
        });

        test(
          'reports a failure that also happens one page at a time',
          () async {
            final server = _ScriptedReaddirServer();
            addTearDown(server.dispose);
            final listing = expectLater(
              server.list(pageTimeout),
              throwsA(isA<SftpStatusError>()),
            );
            await pumpEventQueue();
            server.pending.toList().forEach(server.replyFailure);
            await pumpEventQueue();
            server.replyFailure(server.pending.single);
            await listing;
            await pumpEventQueue();
            expect(server.closedHandles, [1, 2]);
          },
        );

        test('limits the wait for the oldest page, not the whole window', () {
          fakeAsync((async) {
            final server = _ScriptedReaddirServer();
            List<String>? names;
            unawaited(server.list(pageTimeout).then((value) => names = value));
            async.flushMicrotasks();
            for (var page = 0; page < 6; page++) {
              async.elapse(const Duration(seconds: 20));
              server.replyNames(server.pending.first, ['p$page']);
              async.flushMicrotasks();
            }
            server.pending.toList().forEach(server.replyEof);
            async.flushMicrotasks();
            expect(names, [for (var page = 0; page < 6; page++) 'p$page']);
            server.dispose();
            async.flushMicrotasks();
          });
        });

        test('a stalled page drops every waiter and closes the handle', () {
          fakeAsync((async) {
            final server = _ScriptedReaddirServer();
            Object? failure;
            server
                .list(pageTimeout)
                .then(
                  (_) {},
                  onError: (Object error) {
                    failure = error;
                  },
                )
                .ignore();
            async.flushMicrotasks();
            server.replyNames(server.pending.first, ['a']);
            async.elapse(const Duration(seconds: 29));
            expect(failure, isNull);
            async.elapse(const Duration(seconds: 2));
            expect(failure, isA<TimeoutException>());
            expect(server.log.last, 'close 1');
            expect(
              server.log.where((entry) => entry == 'open 1'),
              hasLength(1),
            );

            // Late replies have no waiter, and closing the client has nobody
            // left to fail. fakeAsync rethrows any unhandled error.
            server.replyNames(server.pending.first, ['late']);
            server.dispose();
            async.flushMicrotasks();
          });
        });

        test('a dropped channel fails the listing once', () async {
          final server = _ScriptedReaddirServer();
          final listing = expectLater(
            server.list(pageTimeout),
            throwsA(isA<SftpAbortError>()),
          );
          await pumpEventQueue();
          server.replyNames(server.pending.first, ['a']);
          server.dispose();
          await listing;
          await pumpEventQueue();
        });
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

      for (final (pipeline, signIn) in [
        (false, false),
        (true, false),
        (false, true),
        (true, true),
      ]) {
        test(
          'a revoked share sends no exec on a late SSH channel (pipeline=$pipeline, signIn=$signIn)',
          () async {
            final socket = _SilentSshSocket();
            final client = SSHClient(
              socket,
              username: 'tester',
              keepAliveInterval: null,
              disableHostkeyVerification: true,
              pipelineChannelRequests: pipeline,
            );
            client.authenticated.ignore();
            client.done.ignore();
            addTearDown(() => SSHClient.destroySocket(client));
            final hooks = clientTestHooks(client);
            transportTestHooks(hooks.transport)
              ..remoteVersion = 'SSH-2.0-OpenSSH_9.9'
              ..kexInProgress = false;
            hooks.handleTransportReady();
            hooks.transport.onMessage!(Uint8List.fromList([52]));
            await client.authenticated;
            var cancelled = false;
            final rejected = expectLater(
              client.execute(
                'synthetic-sign-in',
                pty: signIn ? const SSHPtyConfig() : null,
                cancelled: () => cancelled,
              ),
              throwsA(isA<SSHChannelRequestError>()),
            );
            await Future<void>.delayed(Duration.zero);
            expect(hooks.pendingChannelOpens, hasLength(1));
            cancelled = true;
            hooks.transport.onMessage!(
              SSH_Message_Channel_Confirmation(
                recipientChannel: 0,
                senderChannel: 7,
                initialWindowSize: 65536,
                maximumPacketSize: 32768,
                data: Uint8List(0),
              ).encode(),
            );
            if (signIn) {
              // The server accepts the PTY after the sign-in route is gone.
              await Future<void>.delayed(Duration.zero);
              hooks.transport.onMessage!(
                SSH_Message_Channel_Success(recipientChannel: 0).encode(),
              );
            }
            await rejected.timeout(const Duration(seconds: 2));
            await Future<void>.delayed(Duration.zero);
            expect(
              socket.sentMessageTypes.where(
                (type) => type == SSH_Message_Channel_Request.messageId,
              ),
              hasLength(signIn ? 1 : 0),
            );
            expect(
              latin1.decode(
                socket.sentChunks.expand((chunk) => chunk).toList(),
              ),
              isNot(contains('synthetic-sign-in')),
            );
            expect(
              socket.sentMessageTypes,
              contains(SSH_Message_Channel_Close.messageId),
            );
          },
        );
      }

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

      test(
        'SSHTransport completes mlkem768x25519 hybrid KEX and AES-GCM packet round-trip',
        tags: ['windows-ci'],
        () async {
          const defaults = SSHAlgorithms();
          expect(defaults.kex.first, SSHKexType.mlkem768x25519);
          expect(defaults.cipher.first, SSHCipherType.aes256gcm);

          const serverVersion = 'SSH-2.0-OpenSSH_10.0';
          final socket = _SilentSshSocket();
          final received = <Uint8List>[];
          final transport = SSHTransport(
            socket,
            algorithms: const SSHAlgorithms(
              kex: [SSHKexType.mlkem768x25519],
              cipher: [SSHCipherType.aes256gcm],
            ),
            disableHostkeyVerification: true,
            onMessage: (payload) {
              received.add(Uint8List.fromList(payload));
              return true;
            },
          );
          addTearDown(transport.close);

          final hooks = transportTestHooks(transport)
            ..remoteVersion = serverVersion;

          final serverKexInit = SSH_Message_KexInit(
            kexAlgorithms: [SSHKexType.mlkem768x25519.name],
            serverHostKeyAlgorithms: [SSHHostkeyType.ed25519.name],
            encryptionClientToServer: [SSHCipherType.aes256gcm.name],
            encryptionServerToClient: [SSHCipherType.aes256gcm.name],
            macClientToServer: [SSHMacType.hmacSha256.name],
            macServerToClient: [SSHMacType.hmacSha256.name],
            compressionClientToServer: const ['none'],
            compressionServerToClient: const ['none'],
            firstKexPacketFollows: false,
          ).encode();
          await hooks.handleMessageKexInit(serverKexInit);
          await pumpEventQueue();

          Uint8List cleartextPayload(Uint8List packet) {
            final paddingLength = SSHPacket.readPaddingLength(packet);
            return Uint8List.sublistView(
              packet,
              SSHPacket.headerLength,
              packet.length - paddingLength,
            );
          }

          final clientKexInit = cleartextPayload(socket.sentChunks[1]);
          final clientInit = SSH_Message_KexECDH_Init.decode(
            cleartextPayload(socket.sentChunks[2]),
          ).ecdhPublicKey;
          expect(clientInit, hasLength(MLKem768.encapsulationKeyLength + 32));

          // Retry until top bit is set so string encoding differs from mpint.
          late Uint8List serverReply;
          late Uint8List secret;
          do {
            final encapsulation = MLKem768.encapsulate(
              Uint8List.sublistView(
                clientInit,
                0,
                MLKem768.encapsulationKeyLength,
              ),
            );
            final serverX25519 = SSHKexX25519();
            serverReply = Uint8List.fromList([
              ...encapsulation.ciphertext,
              ...serverX25519.publicKey,
            ]);
            secret = SHA256Digest().process(
              Uint8List.fromList([
                ...encapsulation.sharedSecret,
                ...serverX25519.computeSharedKey(
                  Uint8List.sublistView(
                    clientInit,
                    MLKem768.encapsulationKeyLength,
                  ),
                ),
              ]),
            );
          } while (secret.first < 0x80);

          final hostKey = Uint8List.fromList(List.filled(51, 7));
          final encodedSecret = SSHKexUtils.encodeStringSecret(secret);
          Uint8List computeHash(Uint8List encoded) =>
              SSHKexUtils.computeExchangeHash(
                digest: SHA256Digest(),
                clientVersion: 'SSH-2.0-${transport.version}',
                serverVersion: serverVersion,
                clientKexInit: clientKexInit,
                serverKexInit: serverKexInit,
                hostKey: hostKey,
                clientPublicKey: clientInit,
                serverPublicKey: serverReply,
                encodedSecret: encoded,
              );

          await hooks.handleMessageKexReply(
            (SSHMessageWriter()
                  ..writeUint8(SSH_Message_KexECDH_Reply.messageId)
                  ..writeString(hostKey)
                  ..writeString(serverReply)
                  ..writeString(Uint8List(4)))
                .takeBytes(),
          );
          final expectedHash = computeHash(encodedSecret);
          expect(transport.sessionId, equals(expectedHash));

          final asMpint = BigInt.parse(
            secret.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
            radix: 16,
          );
          expect(
            transport.sessionId,
            isNot(equals(computeHash(SSHKexUtils.encodeMpintSecret(asMpint)))),
          );

          await hooks.handleMessageNewKeys(SSH_Message_NewKeys().encode());
          await pumpEventQueue();
          expect(hooks.localCipherType, SSHCipherType.aes256gcm);
          expect(hooks.remoteCipherType, SSHCipherType.aes256gcm);

          Uint8List derive(SSHDeriveKeyType type, int size) =>
              SSHKexUtils.deriveKey(
                digest: SHA256Digest(),
                encodedSecret: encodedSecret,
                exchangeHash: expectedHash,
                keyType: type,
                sessionId: expectedHash,
                keySize: size,
              );

          // Verify client outbound AES-256-GCM frame decrypts with derived keys.
          final outboundPayload = Uint8List.fromList([90, 1, 2, 3, 4, 5]);
          final sentBefore = socket.sentChunks.length;
          transport.sendPacket(outboundPayload);
          await pumpEventQueue();
          expect(socket.sentChunks.length, sentBefore + 1);

          final wireFrame = socket.sentChunks.last;
          final wirePacketLen = ByteData.sublistView(
            wireFrame,
            0,
            4,
          ).getUint32(0);
          final serverDecrypt = FastAesGcm(
            derive(SSHDeriveKeyType.clientKey, SSHCipherType.aes256gcm.keySize),
            derive(SSHDeriveKeyType.clientIV, SSHCipherType.aes256gcm.ivSize),
          );
          final decryptedOutbound = serverDecrypt.decrypt(
            sequence: 0,
            aad: wireFrame,
            aadOffset: 0,
            aadLength: 4,
            ciphertextAndTag: wireFrame,
            ciphertextOffset: 4,
            ciphertextAndTagLength: wirePacketLen + 16,
          );
          final outPadding = decryptedOutbound[0];
          expect(
            Uint8List.sublistView(
              decryptedOutbound,
              1,
              wirePacketLen - outPadding,
            ),
            equals(outboundPayload),
          );

          // Verify client inbound AES-256-GCM decrypts a server packet.
          final inboundPayload = Uint8List.fromList([91, 9, 8, 7, 6]);
          const inPaddingLen = 10; // 1 + 5 + 10 = 16 (aligned to 16)
          final inPacketLen = 1 + inboundPayload.length + inPaddingLen;
          final inboundFrame = Uint8List(4 + inPacketLen + 16);
          ByteData.sublistView(inboundFrame, 0, 4).setUint32(0, inPacketLen);
          inboundFrame[4] = inPaddingLen;
          inboundFrame.setRange(5, 5 + inboundPayload.length, inboundPayload);

          FastAesGcm(
            derive(SSHDeriveKeyType.serverKey, SSHCipherType.aes256gcm.keySize),
            derive(SSHDeriveKeyType.serverIV, SSHCipherType.aes256gcm.ivSize),
          ).encryptInto(
            sequence: 0,
            aad: inboundFrame,
            aadOffset: 0,
            aadLength: 4,
            plaintext: inboundFrame,
            plaintextOffset: 4,
            plaintextLength: inPacketLen,
            output: inboundFrame,
            outputOffset: 4,
          );
          hooks.buffer.add(inboundFrame);
          await hooks.processPackets();
          expect(received, [inboundPayload]);

          // On Windows, assert CNG handles AES-256-GCM directly and rejects a
          // modified tag so silent fallback cannot make Windows CI pass.
          if (Platform.isWindows) {
            final key = Uint8List.fromList(List.generate(32, (i) => i));
            final iv = Uint8List.fromList(List.generate(12, (i) => i + 32));
            final aad = Uint8List.fromList([0, 0, 0, 16]);
            final plaintext = Uint8List.fromList(
              List.generate(16, (i) => i + 64),
            );
            final fast = FastAesGcm(key, iv);
            final nonce = fast.prepareNonce(0);
            final expectedSealed = Uint8List(plaintext.length + 16);
            fast.encryptInto(
              sequence: 0,
              aad: aad,
              aadOffset: 0,
              aadLength: aad.length,
              plaintext: plaintext,
              plaintextOffset: 0,
              plaintextLength: plaintext.length,
              output: expectedSealed,
              outputOffset: 0,
            );

            final cngSealed = tryWindowsAesGcm(
              key: key,
              nonce: nonce,
              aad: aad,
              input: plaintext,
              forEncryption: true,
            );
            expect(cngSealed, isNotNull);
            expect(cngSealed, equals(expectedSealed));

            final cngOpened = tryWindowsAesGcm(
              key: key,
              nonce: nonce,
              aad: aad,
              input: cngSealed!,
              forEncryption: false,
            );
            expect(cngOpened, equals(plaintext));

            final tampered = Uint8List.fromList(cngSealed);
            tampered[tampered.length - 1] ^= 0x01;
            expect(
              () => tryWindowsAesGcm(
                key: key,
                nonce: nonce,
                aad: aad,
                input: tampered,
                forEncryption: false,
              ),
              throwsA(isA<InvalidCipherTextException>()),
            );
          }
        },
      );
    });
  });
}

/// An in-memory SFTP server whose READDIR replies the test sends itself.
/// Every OPENDIR gets a new handle, numbered from 1.
class _ScriptedReaddirServer {
  _ScriptedReaddirServer() {
    _controller = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 32768,
      localInitialWindowSize: 1 << 20,
      remoteId: 2,
      remoteInitialWindowSize: 1 << 20,
      remoteMaximumPacketSize: 32768,
      sendMessage: _receive,
    );
    _sftp = SftpClient(_controller.channel);
  }

  late final SSHChannelController _controller;
  late final SftpClient _sftp;
  final _handles = <int, int>{};
  final log = <String>[];
  final closedHandles = <int>[];
  var _opened = 0;
  int readdirCount = 0;
  int maxPending = 0;

  /// Unanswered READDIR request ids, oldest first.
  Iterable<int> get pending => _handles.keys;

  int pendingOn(int handle) =>
      _handles.values.where((value) => value == handle).length;

  Future<List<String>> list(Duration pageTimeout) async {
    final names = await SftpClient.listdirWithPageTimeout(
      _sftp,
      '/folder',
      pageTimeout: pageTimeout,
    );
    return [for (final name in names) name.filename];
  }

  void replyNames(int requestId, List<String> names) {
    _handles.remove(requestId);
    _send(
      SftpNamePacket(requestId, [
        for (final name in names)
          SftpName(filename: name, longname: name, attr: SftpFileAttrs()),
      ]),
    );
  }

  void replyEof(int requestId) => _status(requestId, SftpStatusCode.eof);

  void replyFailure(int requestId) =>
      _status(requestId, SftpStatusCode.failure);

  void dispose() {
    _controller.destroy();
    unawaited(_sftp.close());
  }

  void _status(int requestId, int code) {
    _handles.remove(requestId);
    _send(SftpStatusPacket(requestId: requestId, code: code, message: ''));
  }

  void _send(SftpPacket packet) {
    final payload = packet.encode();
    final writer = SSHMessageWriter()
      ..writeUint32(payload.length)
      ..writeBytes(payload);
    _controller.handleMessage(
      SSH_Message_Channel_Data(recipientChannel: 1, data: writer.takeBytes()),
    );
  }

  void _receive(SSHMessage message) {
    if (message is! SSH_Message_Channel_Data) return;
    final reader = SSHMessageReader(message.data);
    while (!reader.isDone) {
      final payload = reader.readBytes(reader.readUint32());
      switch (payload[0]) {
        case SftpInitPacket.packetType:
          _send(SftpVersionPacket(3));
        case SftpOpenDirPacket.packetType:
          final request = SftpOpenDirPacket.decode(payload);
          _opened += 1;
          log.add('open $_opened');
          _send(
            SftpHandlePacket(request.requestId, Uint8List.fromList([_opened])),
          );
        case SftpReadDirPacket.packetType:
          final request = SftpReadDirPacket.decode(payload);
          readdirCount += 1;
          log.add('read ${request.handle.single}');
          _handles[request.requestId] = request.handle.single;
          maxPending = max(maxPending, _handles.length);
        case SftpClosePacket.packetType:
          final request = SftpClosePacket.decode(payload);
          log.add('close ${request.handle.single}');
          closedHandles.add(request.handle.single);
          _status(request.requestId, SftpStatusCode.ok);
      }
    }
  }
}
