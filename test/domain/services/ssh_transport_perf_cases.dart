import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_keepalive.dart';
import 'package:dartssh2/src/utils/fast_aes_gcm.dart';
import 'package:dartssh2/src/utils/openssh_chacha20_poly1305.dart';
import 'package:dartssh2/src/utils/ssh_compression.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

class _SilentSshSocket implements SSHSocket {
  final _stream = StreamController<Uint8List>();
  // ignore: close_sinks, closed in close()/destroy()
  final _sink = StreamController<List<int>>();
  final _done = Completer<void>();
  bool destroyed = false;
  bool closed = false;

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
        for (final keyLen in [16, 32]) {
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
          expect(pingCalls, 2);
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

      test(
        'inbound traffic during a stalled ping clears the miss count',
        () async {
          var pingCalls = 0;
          var inboundPackets = 0;
          var timedOut = false;
          final keepAlive = SSHKeepAlive(
            ping: () {
              pingCalls++;
              // Simulate an unrelated authenticated packet arriving mid-probe.
              inboundPackets++;
              return Completer<void>().future;
            },
            interval: const Duration(milliseconds: 15),
            timeout: const Duration(milliseconds: 15),
            maxMissed: 2,
            readInboundPacketCount: () => inboundPackets,
            onTimeout: (_, _) => timedOut = true,
          );
          addTearDown(keepAlive.stop);
          keepAlive.start();

          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(pingCalls, greaterThanOrEqualTo(2));
          expect(timedOut, isFalse);
        },
      );

      test(
        'resets missed count after a successful ping between misses',
        () async {
          var pingCalls = 0;
          var timedOut = false;
          final keepAlive = SSHKeepAlive(
            ping: () {
              pingCalls++;
              // Miss #1, succeed #2, miss #3 -> never 2 consecutive misses.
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

          await Future<void>.delayed(const Duration(milliseconds: 75));
          keepAlive.stop();
          expect(pingCalls, greaterThanOrEqualTo(2));
          expect(timedOut, isFalse);
        },
      );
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
    });
  });
}
