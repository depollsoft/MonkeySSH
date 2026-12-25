// ignore_for_file: public_member_api_docs

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/security/hardened_keychain_store.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

const _loginKeychain = MacOsOptions(usesDataProtectionKeychain: false);

final _missingEntitlement = PlatformException(
  code: 'Unexpected security result code',
  message: "Code: -34018, Message: A required entitlement isn't present",
  details: -34018,
);

void main() {
  group('HardenedKeychainStore on macOS', () {
    late _MockSecureStorage storage;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      storage = _MockSecureStorage();
    });

    When<Future<String?>> whenRead(String key, MacOsOptions options) =>
        when(() => storage.read(key: key, mOptions: options));

    When<Future<void>> whenWrite(
      String key,
      String value,
      MacOsOptions options,
    ) => when(() => storage.write(key: key, value: value, mOptions: options));

    test(
      'uses default data-protection keychain options when available',
      () async {
        whenRead(
          'test_key',
          MacOsOptions.defaultOptions,
        ).thenAnswer((_) async => 'secret-value');
        whenWrite(
          'test_key',
          'new-value',
          MacOsOptions.defaultOptions,
        ).thenAnswer((_) async {});

        final store = HardenedKeychainStore(storage);
        expect(await store.read('test_key'), 'secret-value');
        await store.write('test_key', 'new-value');

        verify(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).called(1);
      },
    );

    test(
      'falls back to login keychain on errSecMissingEntitlement (-34018)',
      () async {
        whenRead(
          'test_key',
          MacOsOptions.defaultOptions,
        ).thenThrow(_missingEntitlement);
        whenRead(
          'test_key',
          _loginKeychain,
        ).thenAnswer((_) async => 'secret-value');
        whenWrite(
          'test_key',
          'new-value',
          MacOsOptions.defaultOptions,
        ).thenThrow(_missingEntitlement);
        whenWrite(
          'test_key',
          'new-value',
          _loginKeychain,
        ).thenAnswer((_) async {});

        final store = HardenedKeychainStore(storage);
        expect(await store.read('test_key'), 'secret-value');
        await store.write('test_key', 'new-value');

        verify(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: _loginKeychain,
          ),
        ).called(1);
      },
    );

    test('migrates secret from login keychain when data-protection lookup returns null', () async {
      whenRead(
        'master_key',
        MacOsOptions.defaultOptions,
      ).thenAnswer((_) async => null);
      whenRead(
        'master_key',
        _loginKeychain,
      ).thenAnswer((_) async => 'legacy-login-secret');
      whenWrite(
        'master_key',
        'legacy-login-secret',
        MacOsOptions.defaultOptions,
      ).thenAnswer((_) async {});

      final store = HardenedKeychainStore(storage);
      expect(await store.read('master_key'), 'legacy-login-secret');

      verify(
        () => storage.write(
          key: 'master_key',
          value: 'legacy-login-secret',
          mOptions: MacOsOptions.defaultOptions,
        ),
      ).called(1);
    });

    test(
      'returns login keychain secret if migration write throws -34018',
      () async {
        whenRead(
          'master_key',
          MacOsOptions.defaultOptions,
        ).thenAnswer((_) async => null);
        whenRead(
          'master_key',
          _loginKeychain,
        ).thenAnswer((_) async => 'legacy-login-secret');
        whenWrite(
          'master_key',
          'legacy-login-secret',
          MacOsOptions.defaultOptions,
        ).thenThrow(_missingEntitlement);

        final store = HardenedKeychainStore(storage);
        expect(await store.read('master_key'), 'legacy-login-secret');
      },
    );
  });
}
