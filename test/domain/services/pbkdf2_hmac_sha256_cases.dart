// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/domain/services/pbkdf2_hmac_sha256.dart';

/// The implementation the app used before, as the reference.
Future<List<int>> _packageDerive(
  List<int> password,
  List<int> salt,
  int iterations,
) async {
  final key = await Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: iterations,
    bits: 256,
  ).deriveKey(secretKey: SecretKey(password), nonce: salt);
  return key.extractBytes();
}

String _hex(List<int> bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

void registerUnitPbkdf2HmacSha256Tests() {
  group('pbkdf2HmacSha256', () {
    // RFC 7914, section 11 (its first 32 bytes; the RFC lists 64), and the
    // RFC 6070 inputs with SHA-256 as in Go's crypto/pbkdf2 tests, whose
    // outputs are the same but shorter. All were checked against OpenSSL.
    for (final (password, salt, iterations, expected) in [
      (
        'passwd',
        'salt',
        1,
        '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc',
      ),
      (
        'Password',
        'NaCl',
        80000,
        '4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56',
      ),
      (
        'password',
        'salt',
        1,
        '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
      ),
      (
        'password',
        'salt',
        2,
        'ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43',
      ),
      (
        'password',
        'salt',
        4096,
        'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
      ),
      (
        'passwordPASSWORDpassword',
        'saltSALTsaltSALTsaltSALTsaltSALTsalt',
        4096,
        '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1',
      ),
      (
        'pass\x00word',
        'sa\x00lt',
        4096,
        '89b69d0516f829893c696226650a86878c029ac13ee276509d5ae58b6466a724',
      ),
    ]) {
      test('matches the published vector for ${jsonEncode(password)}, '
          '${jsonEncode(salt)}, $iterations iterations', () {
        final key = pbkdf2HmacSha256(
          password: utf8.encode(password),
          salt: utf8.encode(salt),
          iterations: iterations,
        );
        expect(_hex(key), expected);
      });
    }

    test('matches OpenSSL for a password and a salt over one block', () {
      final key = pbkdf2HmacSha256(
        password: utf8.encode('p' * 200),
        salt: utf8.encode('s' * 100),
        iterations: 4096,
      );
      expect(
        _hex(key),
        'fbaaf98e3918be440662ab1c20fc658b8b24b10453a8b13e4493f763f5fb72d4',
      );
    });

    test('matches package:cryptography around every block boundary', () async {
      final random = Random(20261225);
      List<int> bytes(int length) =>
          List.generate(length, (_) => random.nextInt(256));
      const lengths = [0, 1, 4, 16, 51, 52, 55, 56, 63, 64, 65, 119, 128, 200];
      for (final passwordLength in lengths) {
        for (final saltLength in lengths) {
          final password = bytes(passwordLength);
          final salt = bytes(saltLength);
          final iterations = 1 + random.nextInt(4);
          expect(
            pbkdf2HmacSha256(
              password: password,
              salt: salt,
              iterations: iterations,
            ),
            await _packageDerive(password, salt, iterations),
            reason:
                'password $passwordLength bytes, salt $saltLength bytes, '
                '$iterations iterations',
          );
        }
      }
    });

    test('matches package:cryptography for many PINs', () async {
      final random = Random(7);
      final pins = [
        '',
        '0',
        '0000',
        'пароль',
        '1234५६',
        '🔒🔑',
        'é' * 32,
        '7' * 64,
        '7' * 65,
        for (var i = 0; i < 300; i++)
          '${random.nextInt(1 << 32)}'.substring(0, 1 + random.nextInt(4)),
        for (var i = 0; i < 300; i++) '${random.nextInt(1 << 32)}',
      ];
      for (final pin in pins) {
        final password = utf8.encode(pin);
        final salt = List.generate(16, (_) => random.nextInt(256));
        final iterations = 1 + random.nextInt(20);
        expect(
          pbkdf2HmacSha256(
            password: password,
            salt: salt,
            iterations: iterations,
          ),
          await _packageDerive(password, salt, iterations),
          reason: '$pin, $salt, $iterations iterations',
        );
      }
    });

    test("matches package:cryptography at the app's work factor", () async {
      final password = utf8.encode('123456');
      final salt = List.generate(16, (i) => 255 - i);
      expect(
        pbkdf2HmacSha256(password: password, salt: salt, iterations: 120000),
        await _packageDerive(password, salt, 120000),
      );
    });

    test('hashes two blocks per iteration', () {
      debugHashedBlocks = 0;
      pbkdf2HmacSha256(password: [1], salt: [2], iterations: 1000);
      // One for each pad, then two for each iteration after the first, which
      // package:crypto does.
      expect(debugHashedBlocks, 2 + 2 * 999);
    });

    test('refuses an iteration count below one', () {
      for (final iterations in [0, -1]) {
        expect(
          () => pbkdf2HmacSha256(
            password: const [1],
            salt: const [2],
            iterations: iterations,
          ),
          throwsArgumentError,
        );
      }
    });
  });
}
