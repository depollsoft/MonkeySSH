// ignore_for_file: public_member_api_docs

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/security/hardened_keychain_store.dart';

class _MockSecureStorage extends Mock implements FlutterSecureStorage {}

void main() {
  group('HardenedKeychainStore on macOS', () {
    test(
      'uses default data-protection keychain options when available',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final storage = _MockSecureStorage();
        when(
          () => storage.read(
            key: 'test_key',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).thenAnswer((_) async => 'secret-value');
        when(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: MacOsOptions.defaultOptions,
          ),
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
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final storage = _MockSecureStorage();
        when(
          () => storage.read(
            key: 'test_key',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).thenThrow(
          PlatformException(
            code: 'Unexpected security result code',
            message:
                "Code: -34018, Message: A required entitlement isn't present",
            details: -34018,
          ),
        );
        when(
          () => storage.read(
            key: 'test_key',
            mOptions: const MacOsOptions(usesDataProtectionKeychain: false),
          ),
        ).thenAnswer((_) async => 'secret-value');

        when(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).thenThrow(
          PlatformException(
            code: 'Unexpected security result code',
            message: 'Code: -34018',
            details: -34018,
          ),
        );
        when(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: const MacOsOptions(usesDataProtectionKeychain: false),
          ),
        ).thenAnswer((_) async {});

        final store = HardenedKeychainStore(storage);
        expect(await store.read('test_key'), 'secret-value');
        await store.write('test_key', 'new-value');

        verify(
          () => storage.write(
            key: 'test_key',
            value: 'new-value',
            mOptions: const MacOsOptions(usesDataProtectionKeychain: false),
          ),
        ).called(1);
      },
    );

    test('migrates secret from login keychain when data-protection lookup returns null', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final storage = _MockSecureStorage();
      when(
        () => storage.read(
          key: 'master_key',
          mOptions: MacOsOptions.defaultOptions,
        ),
      ).thenAnswer((_) async => null);
      when(
        () => storage.read(
          key: 'master_key',
          mOptions: const MacOsOptions(usesDataProtectionKeychain: false),
        ),
      ).thenAnswer((_) async => 'legacy-login-secret');
      when(
        () => storage.write(
          key: 'master_key',
          value: 'legacy-login-secret',
          mOptions: MacOsOptions.defaultOptions,
        ),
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
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final storage = _MockSecureStorage();
        when(
          () => storage.read(
            key: 'master_key',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).thenAnswer((_) async => null);
        when(
          () => storage.read(
            key: 'master_key',
            mOptions: const MacOsOptions(usesDataProtectionKeychain: false),
          ),
        ).thenAnswer((_) async => 'legacy-login-secret');
        when(
          () => storage.write(
            key: 'master_key',
            value: 'legacy-login-secret',
            mOptions: MacOsOptions.defaultOptions,
          ),
        ).thenThrow(
          PlatformException(
            code: 'Unexpected security result code',
            message: 'Code: -34018',
            details: -34018,
          ),
        );

        final store = HardenedKeychainStore(storage);
        expect(await store.read('master_key'), 'legacy-login-secret');
      },
    );
  });
}
