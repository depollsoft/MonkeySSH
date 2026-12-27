// ignore_for_file: public_member_api_docs, directives_ordering

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:mocktail/mocktail.dart';

import 'package:monkeyssh/domain/services/auth_service.dart';

import '../../helpers/mocks.dart';

const _validPinHash = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';
const _shortPinHash = 'AAECAwQFBgcICQoLDA0ODw==';
const _validPinSalt = 'AAECAwQFBgcICQoLDA0ODw==';

const _storedPinRecord =
    '{"version":1,"iterations":120000,'
    '"hash":"jolpzq3YokNtH5OvKaaTwkTrbGWTkJMPxIMvhsqrMw4="}';

class MockLocalAuthentication extends Mock implements LocalAuthentication {}

/// Registers tests from auth_service_test.dart.
void registerUnitAuthServiceTests() {
  group('auth_service', () {
    setUpAll(() {
      registerFallbackValue(IOSOptions.defaultOptions);
    });

    late AuthService authService;
    late MockFlutterSecureStorage mockStorage;
    late MockLocalAuthentication mockLocalAuth;

    setUp(() {
      mockStorage = MockFlutterSecureStorage();
      mockLocalAuth = MockLocalAuthentication();
      authService = AuthService(
        storage: mockStorage,
        localAuth: mockLocalAuth,
        pinKdfIterations: 10,
      );
      when(() => mockStorage.read(key: any(named: 'key')))
          .thenAnswer((_) async => null);
      when(
        () => mockStorage.write(
          key: any(named: 'key'),
          value: any(named: 'value'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockStorage.delete(key: any(named: 'key')))
          .thenAnswer((_) async {});
    });

    test('rejects PIN KDF iteration counts the record parser would refuse', () {
      for (final iterations in [0, -1, 1000001]) {
        expect(
          () => AuthService(
            storage: mockStorage,
            localAuth: mockLocalAuth,
            pinKdfIterations: iterations,
          ),
          throwsArgumentError,
          reason: '$iterations',
        );
      }
      expect(
        AuthService(
          storage: mockStorage,
          localAuth: mockLocalAuth,
          pinKdfIterations: 1000000,
        ),
        isNotNull,
      );
    });

    group('AuthService', () {
      group('isAuthEnabled', () {
        test('returns false when not configured', () async {
          when(() => mockStorage.read(key: any(named: 'key')))
              .thenAnswer((_) async => null);

          final result = await authService.isAuthEnabled();

          expect(result, false);
        });

        test('returns true when configured', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');

          final result = await authService.isAuthEnabled();

          expect(result, true);
        });

        test(
          'reads and migrates iOS keychain items with legacy accessibility',
          () async {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            addTearDown(() {
              debugDefaultTargetPlatformOverride = null;
            });
            const hardenedOptions = IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            );
            const legacyOptions = IOSOptions.defaultOptions;
            when(
              () => mockStorage.read(
                key: 'flutty_auth_enabled',
                iOptions: hardenedOptions,
              ),
            ).thenAnswer((_) async => null);
            when(
              () => mockStorage.read(
                key: 'flutty_auth_enabled',
                iOptions: legacyOptions,
              ),
            ).thenAnswer((_) async => 'true');
            when(
              () => mockStorage.write(
                key: 'flutty_auth_enabled',
                value: 'true',
                iOptions: hardenedOptions,
              ),
            ).thenAnswer((_) async {});

            final result = await authService.isAuthEnabled();

            expect(result, true);
            verify(
              () => mockStorage.write(
                key: 'flutty_auth_enabled',
                value: 'true',
                iOptions: hardenedOptions,
              ),
            ).called(1);
          },
        );
        test(
          'recovers a legacy iOS keychain item when the hardened read throws',
          () async {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            addTearDown(() {
              debugDefaultTargetPlatformOverride = null;
            });
            const hardenedOptions = IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            );
            when(
              () => mockStorage.read(
                key: 'flutty_auth_enabled',
                iOptions: hardenedOptions,
              ),
            ).thenThrow(PlatformException(code: 'read_failed'));
            when(
              () => mockStorage.read(
                key: 'flutty_auth_enabled',
                iOptions: IOSOptions.defaultOptions,
              ),
            ).thenAnswer((_) async => 'true');
            when(
              () => mockStorage.write(
                key: 'flutty_auth_enabled',
                value: 'true',
                iOptions: hardenedOptions,
              ),
            ).thenAnswer((_) async {});

            expect(await authService.isAuthEnabled(), isTrue);
            verify(
              () => mockStorage.write(
                key: 'flutty_auth_enabled',
                value: 'true',
                iOptions: hardenedOptions,
              ),
            ).called(1);
          },
        );
      });

      group('setupPin', () {
        test('stores hardened PIN data and enables auth', () async {
          authService = AuthService(
            storage: mockStorage,
            localAuth: mockLocalAuth,
          );
          final writes = <String, String>{};
          when(
            () => mockStorage.write(
              key: any(named: 'key'),
              value: any(named: 'value'),
            ),
          ).thenAnswer((invocation) async {
            writes[invocation.namedArguments[const Symbol('key')] as String] =
                invocation.namedArguments[const Symbol('value')] as String;
          });

          await authService.setupPin('1234');

          expect(writes['flutty_pin_salt'], isNotNull);
          expect(writes['flutty_auth_enabled'], 'true');
          final pinPayload =
              jsonDecode(writes['flutty_pin_hash']!) as Map<String, dynamic>;
          expect(pinPayload['version'], 1);
          expect(pinPayload['iterations'], 120000);
          expect(pinPayload['hash'], isA<String>());
        });
      });

      group('PIN retry limits', () {
        const attempts = 'flutty_pin_attempts';
        late Map<String, String> saved;
        var micros = 0;
        AuthService service() => AuthService(
          storage: mockStorage,
          localAuth: mockLocalAuth,
          pinKdfIterations: 10,
          monotonicMicros: () => micros,
        );
        Future<void> wrong([int count = 1]) async {
          for (var i = 0; i < count; i++) {
            expect(await authService.verifyPin('000000'), isFalse);
          }
        }

        setUp(() async {
          micros = 1000000000;
          saved = {};
          when(() => mockStorage.read(key: any(named: 'key')))
              .thenAnswer((i) async => saved[i.namedArguments[#key]]);
          when(
            () => mockStorage.write(
              key: any(named: 'key'),
              value: any(named: 'value'),
            ),
          ).thenAnswer((i) async {
            saved[i.namedArguments[#key] as String] =
                i.namedArguments[#value] as String;
          });
          authService = service();
          await authService.setupPin('123456');
        });
        test('five wrong PINs delay the next unlock and PIN change', () async {
          await wrong(5);
          expect(await authService.verifyPin('123456'), isFalse);
          expect(await authService.changePin('123456', '654321'), isFalse);
          expect(authService.pinRetry.secondsLeft, 30);
          micros += 30000000;
          expect(await authService.changePin('123456', '654321'), isTrue);
          expect(await authService.verifyPin('654321'), isTrue);
        });
        test(
          'step deadlines survive restart and a correct PIN resets the count',
          () async {
            await wrong(4);
            for (final seconds in [30, 60, 300, 900, 3600, 3600]) {
              expect(authService.pinRetry.secondsLeft, 0);
              await wrong();
              final record = saved[attempts];
              authService = service();
              expect(await authService.getAuthMethod(), AuthMethod.pin);
              expect(authService.pinRetry.secondsLeft, seconds);
              micros += seconds * 1000000 - 1;
              expect(await authService.verifyPin('123456'), isFalse);
              expect(authService.pinRetry.secondsLeft, 1);
              expect(saved[attempts], record);
              micros++;
            }
            expect(await authService.verifyPin('123456'), isTrue);
            await wrong(4);
            expect(await authService.verifyPin('123456'), isTrue);
          },
        );
        test('a reset monotonic clock reanchors the delay once', () async {
          await wrong(5);
          micros = 100;
          authService = service();
          expect(await authService.verifyPin('123456'), isFalse);
          micros += 15000000;
          expect(await service().verifyPin('123456'), isFalse);
          micros += 15000000;
          expect(await service().verifyPin('123456'), isTrue);
        });
        test('two callers share the last attempt', () async {
          await wrong(4);
          expect(
            await Future.wait([
              authService.verifyPin('000000'),
              service().verifyPin('123456'),
            ]),
            [false, false],
          );
          expect(authService.pinRetry.secondsLeft, 30);
        });
        test('abandoning a check after its reservation cannot give back an attempt', () async {
          await wrong(4);
          final original = saved[attempts];
          when(
            () => mockStorage.write(
              key: attempts,
              value: any(named: 'value'),
            ),
          ).thenAnswer((i) async {
            saved[attempts] = i.namedArguments[#value] as String;
            throw StateError('interrupted after write');
          });
          await expectLater(authService.verifyPin('123456'), throwsStateError);
          expect(saved[attempts], isNot(original));
          expect(authService.pinRetry.secondsLeft, 30);
          expect(await service().verifyPin('123456'), isFalse);
        });
        test(
          'a broken counter does not silently grant more attempts',
          () async {
            saved[attempts] = 'invalid';
            expect(await service().verifyPin('123456'), isFalse);
          },
        );
        test('biometric success leaves PIN delays untouched', () async {
          await wrong(5);
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(mockLocalAuth.getAvailableBiometrics)
              .thenAnswer((_) async => [BiometricType.fingerprint]);
          when(
            () => mockLocalAuth.authenticate(
              localizedReason: 'Unlock',
              biometricOnly: true,
              persistAcrossBackgrounding: true,
            ),
          ).thenAnswer((_) async => true);
          expect(
            await authService.authenticateWithBiometrics(reason: 'Unlock'),
            isTrue,
          );
          expect(await authService.verifyPin('123456'), isFalse);
        });
      });

      group('verifyPin', () {
        for (final (description, pin, expected) in [
          ('returns true for correct PIN', '1234', true),
          ('returns false for incorrect PIN', '9999', false),
        ]) {
          test(description, () async {
            final storage = <String, String>{};
            when(
              () => mockStorage.write(
                key: any(named: 'key'),
                value: any(named: 'value'),
              ),
            ).thenAnswer((invocation) async {
              storage[invocation.namedArguments[const Symbol('key')]
                      as String] =
                  invocation.namedArguments[const Symbol('value')] as String;
            });
            when(() => mockStorage.read(key: any(named: 'key'))).thenAnswer(
              (invocation) async =>
                  storage[invocation.namedArguments[const Symbol('key')]],
            );

            await authService.setupPin('1234');

            expect(
              (jsonDecode(storage['flutty_pin_hash']!) as Map)['iterations'],
              10,
            );
            // Verification reads the saved work factor, even with default settings.
            final result = await AuthService(
              storage: mockStorage,
              localAuth: mockLocalAuth,
            ).verifyPin(pin);

            expect(result, expected);
          });
        }

        // Written by the version of the app that derived with
        // package:cryptography, for the PIN 123456 and _validPinSalt.
        for (final (pin, expected) in [
          ('123456', true),
          ('123457', false),
          ('', false),
        ]) {
          test('checks "$pin" against a PIN record from before', () async {
            when(() => mockStorage.read(key: 'flutty_pin_hash'))
                .thenAnswer((_) async => _storedPinRecord);
            when(() => mockStorage.read(key: 'flutty_pin_salt'))
                .thenAnswer((_) async => _validPinSalt);

            expect(await authService.verifyPin(pin), expected);
          });
        }

        test('writes the record it wrote before', () async {
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);
          final service = AuthService(
            storage: mockStorage,
            localAuth: mockLocalAuth,
          );

          await service.setupPin('123456');

          verify(
            () => mockStorage.write(
              key: 'flutty_pin_hash',
              value: _storedPinRecord,
            ),
          ).called(1);
        });

        test('accepts a PIN record written by an earlier version', () async {
          // PBKDF2-HMAC-SHA256 of PIN 482913 with 120,000 iterations, computed
          // outside the app.
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': 'fz5Omg/IY5NjOrexuLYgci8AW5Q7zXSmOcXCn13T4WY=',
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);

          expect(await authService.verifyPin('482913'), true);
          expect(await authService.verifyPin('482914'), false);
        });

        for (final (description, stored) in [
          ('legacy PIN hash format', 'legacy-hash-value'),
          (
            'unsupported PIN KDF version',
            jsonEncode({'version': 99, 'iterations': 120000, 'hash': 'hash'}),
          ),
          (
            'invalid PIN KDF iterations',
            jsonEncode({'version': 1, 'iterations': 0, 'hash': 'hash'}),
          ),
          (
            'decodable PIN hash with invalid length',
            jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': _shortPinHash,
            }),
          ),
          ('no PIN is set', null),
        ]) {
          test('returns false for $description', () async {
            when(() => mockStorage.read(key: 'flutty_pin_hash'))
                .thenAnswer((_) async => stored);
            when(() => mockStorage.read(key: 'flutty_pin_salt'))
                .thenAnswer((_) async => _validPinSalt);
            final result = await authService.verifyPin('1234');
            expect(result, false);
          });
        }
      });

      group('isDeviceAuthSupported', () {
        test(
          'returns true when device auth is supported without biometrics',
          () async {
            when(() => mockLocalAuth.isDeviceSupported())
                .thenAnswer((_) async => true);
            when(() => mockLocalAuth.canCheckBiometrics)
                .thenAnswer((_) async => false);

            final result = await authService.isDeviceAuthSupported();

            expect(result, true);
          },
        );

        test('returns false when device auth is unsupported', () async {
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => false);

          final result = await authService.isDeviceAuthSupported();

          expect(result, false);
        });
      });

      group('isBiometricHardwareSupported', () {
        test('returns true when the device can check biometrics', () async {
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);

          final result = await authService.isBiometricHardwareSupported();

          expect(result, true);
        });
      });

      group('isBiometricAvailable', () {
        test('returns true when biometrics available', () async {
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.getAvailableBiometrics())
              .thenAnswer((_) async => [BiometricType.fingerprint]);

          final result = await authService.isBiometricAvailable();

          expect(result, true);
        });

        test('returns false when no biometrics', () async {
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.getAvailableBiometrics())
              .thenAnswer((_) async => []);

          final result = await authService.isBiometricAvailable();

          expect(result, false);
        });

        test('returns false when device cannot check biometrics', () async {
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => false);

          final result = await authService.isBiometricAvailable();

          expect(result, false);
        });
      });

      group('getBiometricAvailability', () {
        test(
          'distinguishes device credentials from biometric hardware',
          () async {
            when(() => mockLocalAuth.isDeviceSupported())
                .thenAnswer((_) async => true);
            when(() => mockLocalAuth.canCheckBiometrics)
                .thenAnswer((_) async => false);

            final result = await authService.getBiometricAvailability();

            expect(result.isDeviceAuthSupported, true);
            expect(result.isBiometricHardwareSupported, false);
            expect(result.canAuthenticateWithBiometrics, false);
            verifyNever(() => mockLocalAuth.getAvailableBiometrics());
          },
        );
      });

      group('setBiometricEnabled', () {
        test('does not enable biometrics before enrollment is ready', () async {
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.getAvailableBiometrics())
              .thenAnswer((_) async => []);

          await authService.setBiometricEnabled(enabled: true);

          verify(
            () => mockStorage.write(
              key: 'flutty_biometric_enabled',
              value: 'false',
            ),
          ).called(1);
        });
      });

      group('authenticateWithBiometrics', () {
        test(
          'does not open a platform prompt before enrollment is ready',
          () async {
            when(() => mockLocalAuth.canCheckBiometrics)
                .thenAnswer((_) async => true);
            when(() => mockLocalAuth.getAvailableBiometrics())
                .thenAnswer((_) async => []);

            final result = await authService.authenticateWithBiometrics(
              reason: 'Unlock MonkeySSH',
            );

            expect(result, false);
            verifyNever(
              () => mockLocalAuth.authenticate(
                localizedReason: any(named: 'localizedReason'),
                biometricOnly: any(named: 'biometricOnly'),
                persistAcrossBackgrounding: any(
                  named: 'persistAcrossBackgrounding',
                ),
              ),
            );
          },
        );
      });

      group('getAuthMethod', () {
        test('returns none when auth not enabled', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => null);

          final result = await authService.getAuthMethod();

          expect(result, AuthMethod.none);
        });

        test('returns pin when only PIN is configured', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => null);
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': _validPinHash,
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => false);

          final result = await authService.getAuthMethod();

          expect(result, AuthMethod.pin);
        });

        test('throws when auth is enabled but PIN material is partial and biometrics are unavailable', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => null);
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': 'somehash',
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => null);
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => false);

          await expectLater(
            authService.getAuthMethod(),
            throwsA(isA<StateError>()),
          );
        });

        test('throws when auth is enabled but the stored PIN salt decodes to an invalid length', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => null);
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': 'somehash',
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => '');
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => false);

          await expectLater(
            authService.getAuthMethod(),
            throwsA(isA<StateError>()),
          );
        });

        test('throws when auth is enabled but the stored PIN hash decodes to an invalid length', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => null);
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': _shortPinHash,
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => false);

          await expectLater(
            authService.getAuthMethod(),
            throwsA(isA<StateError>()),
          );
        });

        test(
          'returns biometric when biometrics work but PIN material is corrupt',
          () async {
            when(() => mockStorage.read(key: 'flutty_auth_enabled'))
                .thenAnswer((_) async => 'true');
            when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
                .thenAnswer((_) async => 'true');
            when(() => mockStorage.read(key: 'flutty_pin_hash'))
                .thenAnswer((_) async => 'legacy-hash-value');
            when(() => mockLocalAuth.isDeviceSupported())
                .thenAnswer((_) async => true);
            when(() => mockLocalAuth.canCheckBiometrics)
                .thenAnswer((_) async => true);
            when(() => mockLocalAuth.getAvailableBiometrics())
                .thenAnswer((_) async => [BiometricType.fingerprint]);

            final result = await authService.getAuthMethod();

            expect(result, AuthMethod.biometric);
          },
        );

        test('returns biometric when biometrics work but the stored PIN hash decodes to an invalid length', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': _shortPinHash,
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.getAvailableBiometrics())
              .thenAnswer((_) async => [BiometricType.fingerprint]);

          final result = await authService.getAuthMethod();

          expect(result, AuthMethod.biometric);
        });

        test('returns both when PIN and biometric enabled', () async {
          when(() => mockStorage.read(key: 'flutty_auth_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_biometric_enabled'))
              .thenAnswer((_) async => 'true');
          when(() => mockStorage.read(key: 'flutty_pin_hash')).thenAnswer(
            (_) async => jsonEncode({
              'version': 1,
              'iterations': 120000,
              'hash': _validPinHash,
            }),
          );
          when(() => mockStorage.read(key: 'flutty_pin_salt'))
              .thenAnswer((_) async => _validPinSalt);
          when(() => mockLocalAuth.isDeviceSupported())
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.canCheckBiometrics)
              .thenAnswer((_) async => true);
          when(() => mockLocalAuth.getAvailableBiometrics())
              .thenAnswer((_) async => [BiometricType.fingerprint]);

          final result = await authService.getAuthMethod();

          expect(result, AuthMethod.both);
        });
      });

      group('changePin', () {
        test('changes PIN when current PIN is correct', () async {
          final storage = <String, String>{};
          when(
            () => mockStorage.write(
              key: any(named: 'key'),
              value: any(named: 'value'),
            ),
          ).thenAnswer((invocation) async {
            storage[invocation.namedArguments[const Symbol('key')] as String] =
                invocation.namedArguments[const Symbol('value')] as String;
          });
          when(() => mockStorage.read(key: any(named: 'key'))).thenAnswer(
            (invocation) async =>
                storage[invocation.namedArguments[const Symbol('key')]],
          );

          await authService.setupPin('1234');

          final result = await authService.changePin('1234', '5678');

          expect(result, true);
        });

        test('fails when current PIN is incorrect', () async {
          when(() => mockStorage.read(key: 'flutty_pin_hash'))
              .thenAnswer((_) async => 'wronghash');

          final result = await authService.changePin('1234', '5678');

          expect(result, false);
        });
      });
    });
  });
}
