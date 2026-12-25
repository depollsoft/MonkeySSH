// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/data/security/pbkdf2_sha256.dart';

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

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

    test('returns no native key when CommonCrypto refuses the call', () {
      // CommonCrypto rejects zero rounds.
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
