// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/data/security/pbkdf2_sha256.dart';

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
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Uint8List _derive({
  required List<int> password,
  required List<int> salt,
  required int iterations,
}) => derivePbkdf2Sha256(
  password: Uint8List.fromList(password),
  salt: Uint8List.fromList(salt),
  iterations: iterations,
);

/// Registers the PBKDF2 tests.
void registerPbkdf2Sha256Tests() {
  group('PBKDF2-HMAC-SHA256', () {
    // RFC 7914, section 11, cut to the first 32 bytes, and the SHA-256
    // counterparts of the RFC 6070 vectors.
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
        4096,
        'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
      ),
    ]) {
      test('matches the published vector for $iterations iterations', () {
        final passwordBytes = utf8.encode(password);
        final saltBytes = utf8.encode(salt);
        expect(
          _hex(
            derivePbkdf2Sha256(
              password: passwordBytes,
              salt: saltBytes,
              iterations: iterations,
            ),
          ),
          expected,
        );
        expect(
          _hex(
            derivePbkdf2Sha256InDart(
              password: passwordBytes,
              salt: saltBytes,
              iterations: iterations,
            ),
          ),
          expected,
        );
      });
    }

    test('matches OpenSSL for a password and a salt over one block', () {
      final key = _derive(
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
            _derive(password: password, salt: salt, iterations: iterations),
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
          random
              .nextInt(10000)
              .toString()
              .padLeft(4, '0')
              .substring(0, 1 + random.nextInt(4)),
        for (var i = 0; i < 300; i++) '${random.nextInt(1 << 32)}',
      ];
      for (final pin in pins) {
        final password = utf8.encode(pin);
        final salt = List.generate(16, (_) => random.nextInt(256));
        final iterations = 1 + random.nextInt(20);
        expect(
          _derive(password: password, salt: salt, iterations: iterations),
          await _packageDerive(password, salt, iterations),
          reason: '$pin, $salt, $iterations iterations',
        );
      }
    });

    test("matches package:cryptography at the app's work factor", () async {
      final password = utf8.encode('123456');
      final salt = List.generate(16, (i) => 255 - i);
      expect(
        _derive(password: password, salt: salt, iterations: 120000),
        await _packageDerive(password, salt, 120000),
      );
    });

    test('refuses counts outside the stored PIN record limits', () {
      for (final iterations in [0, -1, 1000001]) {
        expect(
          () => _derive(
            password: const [1],
            salt: const [2],
            iterations: iterations,
          ),
          throwsArgumentError,
        );
      }
    });
    test('matches the package that made the stored PIN hashes', () async {
      final random = Random(7);
      Uint8List bytes(int length) =>
          Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
      // Lengths around the 64-byte HMAC block, where the password is hashed.
      for (final passwordLength in [0, 1, 4, 6, 63, 64, 65, 200]) {
        for (final iterations in [1, 2, 3, 257]) {
          final password = bytes(passwordLength);
          final salt = bytes(16);
          final before = await Pbkdf2(
            macAlgorithm: Hmac.sha256(),
            iterations: iterations,
            bits: 256,
          ).deriveKey(secretKey: SecretKey(password), nonce: salt);
          final expected = _hex(await before.extractBytes());
          final reason = '$passwordLength bytes, $iterations iterations';
          expect(
            _hex(
              derivePbkdf2Sha256InDart(
                password: password,
                salt: salt,
                iterations: iterations,
              ),
            ),
            expected,
            reason: reason,
          );
          final native = derivePbkdf2Sha256WithCommonCrypto(
            password: password,
            salt: salt,
            iterations: iterations,
          );
          if (Platform.isMacOS || Platform.isIOS) {
            expect(_hex(native!), expected, reason: reason);
          } else {
            expect(native, isNull);
          }
        }
      }
    });

    test('uses the native key, and Dart only when there is none', () {
      final password = utf8.encode('password');
      final salt = utf8.encode('salt');
      final nativeKey = Uint8List(32)..fillRange(0, 32, 7);
      Uint8List derive(Uint8List? nativeResult) => derivePbkdf2Sha256(
        password: password,
        salt: salt,
        iterations: 2,
        native: ({required password, required salt, required iterations}) =>
            nativeResult,
      );
      expect(derive(nativeKey), nativeKey);
      expect(
        derive(null),
        derivePbkdf2Sha256InDart(password: password, salt: salt, iterations: 2),
      );
    });

    test('invalid counts do not reach CommonCrypto', () {
      // Do not pass invalid work factors through unsigned native types.
      expect(
        derivePbkdf2Sha256WithCommonCrypto(
          password: utf8.encode('password'),
          salt: utf8.encode('salt'),
          iterations: 0,
        ),
        isNull,
      );
    });
  });
}
