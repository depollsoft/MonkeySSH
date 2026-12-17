// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_registration_outcome.dart';

import '../../../helpers/permission_channel_test_helper.dart';
import '../../../helpers/recording_diagnostics_logger.dart';

class _MockAppCheck extends Mock implements FirebaseAppCheck {}

// FirebaseApp has no public constructor. The test only reads its options.
// ignore: avoid_implementing_value_types
class _MockFirebaseApp extends Mock implements FirebaseApp {}

class _Messaging extends Mock implements FirebaseMessaging {}

class _NotificationSettings extends Mock implements NotificationSettings {}

class _AppCheck extends Mock implements FirebaseAppCheck {}

// FirebaseApp has a private constructor. The gateway reads only its options.
// ignore: avoid_implementing_value_types
class _App extends Mock implements FirebaseApp {}

/// Registers tests for PushMessagingGateway and App Check failure fields.
void registerDomainServicesPushMessagingGatewayTests() {
  group('push_messaging_gateway', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    group('appCheckFailureFields', () {
      FirebaseException failure(String code, String message) =>
          FirebaseException(
            plugin: 'firebase_app_check',
            code: code,
            message: message,
          );

      test('keeps the Play Integrity error code, not the message', () {
        final fields = appCheckFailureFields(
          failure(
            'unknown',
            '-16: Integrity API error (-16): Cloud project number is invalid. '
                'Use the cloud project number 529923319565 from your app.',
          ),
        );
        expect(fields, {'code': 'unknown', 'integrityError': -16});
      });

      test('keeps the token exchange HTTP status', () {
        final fields = appCheckFailureFields(
          failure(
            'unknown',
            'Error returned from API. code: 403 body: App attestation failed.',
          ),
        );
        expect(fields, {
          'code': 'unknown',
          'httpStatus': 403,
          'attestationFailed': true,
        });
        expect(
          appCheckRegistrationOutcome(fields),
          PushRegistrationOutcome.appCheckAttestation403,
        );
      });

      test('retains known native codes and bounded HTTP failures', () {
        for (final code in [
          'server-unreachable',
          'invalid-configuration',
          'code-keychain',
          'code-unsupported',
        ]) {
          expect(
            appCheckFailureFields(failure(code, 'HTTP status code: 403')),
            {'code': code, 'httpStatus': 403},
          );
        }
        for (final status in [400, 503]) {
          expect(
            appCheckFailureFields(
              failure(
                'firebase_app_check',
                'Error returned from API. code: $status body: privateToken123',
              ),
            ),
            {'code': 'firebase_app_check', 'httpStatus': status},
          );
        }
        expect(
          appCheckRegistrationOutcome(
            appCheckFailureFields(
              failure('network-request-failed', 'privateToken123'),
            ),
          ),
          PushRegistrationOutcome.appCheckNetwork,
        );
      });

      test('drops arbitrary codes, identifiers and unrecognized numbers', () {
        final fields = appCheckFailureFields(
          failure('privateToken123', 'code: 403 Integrity API error (-999)'),
        );
        expect(fields, {'code': 'unknown'});
        expect(
          appCheckRegistrationOutcome(fields),
          PushRegistrationOutcome.appCheckFailed,
        );
      });

      test('retains only recognized SDK codes and HTTP failure statuses', () {
        expect(appCheckFailureFields(failure('private-id', 'code: 403')), {
          'code': 'unknown',
        });
        expect(
          appCheckFailureFields(
            failure(
              'network-request-failed',
              'HTTP status code: 429 private-id',
            ),
          ),
          {'code': 'network-request-failed', 'httpStatus': 429},
        );
        expect(
          appCheckFailureFields(
            failure('server-unreachable', 'HTTP status code: 503 private-id'),
          ),
          {'code': 'server-unreachable', 'httpStatus': 503},
        );
      });

      test('separates Play failures, App Check rejection and throttling', () {
        for (final (message, expected) in [
          ('Integrity API error (-16)', PushRegistrationOutcome.playProject),
          (
            'Integrity API error (-15)',
            PushRegistrationOutcome.playUnavailable,
          ),
          ('Integrity API error (-3)', PushRegistrationOutcome.playNetwork),
          ('Integrity API error (-100)', PushRegistrationOutcome.playIntegrity),
          ('Integrity API error (-8)', PushRegistrationOutcome.throttled),
          ('Too many attempts.', PushRegistrationOutcome.sdkBackoff),
          ('Integrity API error (-1)', PushRegistrationOutcome.playUnavailable),
          ('Integrity API error (-4)', PushRegistrationOutcome.playAccount),
          (
            'Error returned from API. code: 429',
            PushRegistrationOutcome.throttled,
          ),
          (
            'Error returned from API. code: 403',
            PushRegistrationOutcome.appCheckForbidden,
          ),
        ]) {
          final fields = appCheckFailureFields(
            failure(
              'unknown',
              'FirebaseException: $message body: privateToken123',
            ),
          );
          expect(appCheckRegistrationOutcome(fields), expected);
          expect(fields.toString(), isNot(contains('privateToken123')));
        }
      });
    });

    test('registration stops at a failed attestation and takes a fresh token on retry', () async {
      final check = _MockAppCheck();
      final app = _MockFirebaseApp();
      final log = RecordingDiagnosticsLogger();
      when(() => check.app).thenReturn(app);
      when(() => app.options).thenReturn(
        const FirebaseOptions(
          apiKey: 'fake',
          appId: 'fake',
          messagingSenderId: 'fake',
          projectId: 'fake',
        ),
      );
      when(
        () => check.activate(
          providerAndroid: const AndroidDebugProvider(),
          providerApple: const AppleDebugProvider(),
        ),
      ).thenAnswer((_) async {});
      when(() => check.setTokenAutoRefreshEnabled(false))
          .thenAnswer((_) async {});
      var attempts = 0;
      when(check.getLimitedUseToken).thenAnswer((_) async {
        if (++attempts == 1) {
          throw FirebaseException(
            plugin: 'firebase_app_check',
            code: 'privateToken123',
            message: 'Error returned from API. code: 403 body: App attestation failed.',
          );
        }
        return 'privateToken123';
      });
      final headers = <String?>[];
      final gateway = FirebasePushMessagingGateway(
        appCheck: check,
        diagnosticsLog: log,
        httpClient: MockClient((request) async {
          headers.add(request.headers['X-Firebase-AppCheck']);
          throw TimeoutException('privateToken123');
        }),
      );
      for (final outcome in [
        PushRegistrationOutcome.appCheckAttestation403,
        PushRegistrationOutcome.callableTransport,
      ]) {
        await expectLater(
          gateway.register(fid: 'fake', platform: 'android'),
          throwsA(
            isA<PushSetupException>().having(
              (e) => e.outcome,
              'outcome',
              outcome,
            ),
          ),
        );
      }
      expect(attempts, 2);
      expect(headers, ['privateToken123']);
      expect(
        log.events.single.searchableText,
        isNot(contains('privateToken123')),
      );
    });

    test('callable failures stay distinct from App Check failures', () {
      for (final (status, expected) in [
        (401, PushRegistrationOutcome.callableAuth),
        (403, PushRegistrationOutcome.callableAuth),
        (400, PushRegistrationOutcome.callableRejected),
        (429, PushRegistrationOutcome.callableThrottled),
        (503, PushRegistrationOutcome.callableServer),
        (200, PushRegistrationOutcome.callableInvalid),
      ]) {
        expect(
          () => parsePushRegistrationResponse(status, 'privateToken123'),
          throwsA(
            isA<PushSetupException>()
                .having((e) => e.outcome, 'outcome', expected)
                .having(
                  (e) => e.toString(),
                  'text',
                  isNot(contains('privateToken123')),
                ),
          ),
        );
      }
    });

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      group('FirebasePushMessagingGateway.requestPermission on $platform', () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);
        tearDown(() => debugDefaultTargetPlatformOverride = null);

        for (final status in AppPermissionStatus.values) {
          test('reads ${status.name} from the permissions channel', () async {
            final calls = answerPermissionChannel((_) async => status.name);

            expect(
              await FirebasePushMessagingGateway().requestPermission(),
              status.isGranted,
            );
            expect(calls.map((call) => (call.method, call.arguments)), [
              ('request', AppPermission.notifications.name),
            ]);
          });
        }

        test('surfaces a failed request', () async {
          answerPermissionChannel(
            (_) async => throw PlatformException(code: 'invalid_args'),
          );

          await expectLater(
            FirebasePushMessagingGateway().requestPermission(),
            throwsA(isA<PlatformException>()),
          );
        });
      });
    }

    // Run the poll and timeout timers on the next turn. Stream events
    // and subscription cancellation still use the normal microtask queue.
    Future<T> withoutWaiting<T>(Future<T> Function() action) => runZoned(
      action,
      zoneSpecification: ZoneSpecification(
        createTimer: (_, parent, zone, duration, callback) =>
            parent.createTimer(zone, Duration.zero, callback),
      ),
    );

    group('Android registration compatibility', () {
      setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
      tearDown(() => debugDefaultTargetPlatformOverride = null);

      test(
        'a missing Android FCM callback still throws TimeoutException',
        () async {
          final events = StreamController<String>.broadcast();
          addTearDown(events.close);
          final messaging = _Messaging();
          when(() => messaging.onRegistered).thenAnswer((_) => events.stream);
          when(messaging.register).thenAnswer((_) async {});
          final gateway = FirebasePushMessagingGateway(messaging: messaging);
          await expectLater(
            withoutWaiting(gateway.registerInstallation),
            throwsA(isA<TimeoutException>()),
          );
          expect(events.hasListener, isFalse);
          verifyNever(messaging.getNotificationSettings);
          verifyNever(messaging.getAPNSToken);
        },
      );

      test('native Android errors reach the caller unchanged', () async {
        final failure = FirebaseException(
          plugin: 'firebase_messaging',
          code: 'unavailable',
        );
        final messaging = _Messaging();
        when(() => messaging.onRegistered)
            .thenAnswer((_) => const Stream.empty());
        when(messaging.register).thenThrow(failure);
        await expectLater(
          FirebasePushMessagingGateway(messaging: messaging)
              .registerInstallation(),
          throwsA(same(failure)),
        );
      });
    });

    group('iOS push registration', () {
      const sensitive = 'never-log-this-value';
      late _Messaging messaging;
      late _NotificationSettings settings;
      late StreamController<String> registrations;
      late FirebasePushMessagingGateway gateway;
      late RecordingDiagnosticsLogger log;

      setUp(() {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        messaging = _Messaging();
        settings = _NotificationSettings();
        registrations = StreamController<String>.broadcast();
        log = RecordingDiagnosticsLogger();
        gateway = FirebasePushMessagingGateway(
          messaging: messaging,
          diagnosticsLog: log,
        );
        when(messaging.getNotificationSettings)
            .thenAnswer((_) async => settings);
        when(() => settings.authorizationStatus)
            .thenReturn(AuthorizationStatus.authorized);
        when(messaging.getAPNSToken).thenAnswer((_) async => sensitive);
        when(() => messaging.setAutoInitEnabled(true)).thenAnswer((_) async {});
        when(() => messaging.onRegistered)
            .thenAnswer((_) => registrations.stream);
      });
      tearDown(() async {
        debugDefaultTargetPlatformOverride = null;
        expect(registrations.hasListener, isFalse);
        await registrations.close();
        for (final event in log.events) {
          expect(event.searchableText, isNot(contains(sensitive)));
        }
      });

      Matcher failsWith(PushSetupFailure failure) => throwsA(
        isA<PushSetupException>().having((e) => e.failure, 'failure', failure),
      );

      for (final repair in [false, true]) {
        test(
          'revoked permission blocks FCM without prompting (repair=$repair)',
          () async {
            when(() => settings.authorizationStatus)
                .thenReturn(AuthorizationStatus.denied);
            await expectLater(
              repair
                  ? gateway.unregisterInstallation(forRepair: true)
                  : gateway.registerInstallation(),
              failsWith(PushSetupFailure.permissionDenied),
            );
            verify(messaging.getNotificationSettings).called(1);
            verifyNoMoreInteractions(messaging);
            expect(log.events.single.fields['stage'], 'permission_check');
          },
        );
      }

      Future<String?> registerWithoutWaiting() =>
          withoutWaiting(gateway.registerInstallation);

      test(
        'no FCM signal by the deadline preserves the late native future',
        () async {
          final native = Completer<void>();
          when(messaging.register).thenAnswer((_) => native.future);
          await expectLater(
            registerWithoutWaiting(),
            throwsA(
              isA<IosFcmRegistrationException>()
                  .having(
                    (e) => e.pendingRegistration,
                    'native completion',
                    same(native.future),
                  )
                  .having((e) => e.fcmRegistered, 'confirmed', isFalse),
            ),
          );
          native.complete();
          expect(registrations.hasListener, isFalse);
        },
      );

      test(
        'a stalled rollback is bounded and a retry joins the pending delete',
        () async {
          final pending = Completer<void>();
          when(messaging.unregister).thenAnswer((_) => pending.future);
          await expectLater(
            withoutWaiting(gateway.unregisterInstallation),
            throwsA(isA<TimeoutException>()),
          );
          await expectLater(
            withoutWaiting(gateway.deleteInstallation),
            throwsA(isA<TimeoutException>()),
          );
          final retry = gateway.unregisterInstallation();
          pending.complete();
          await retry;
          verify(messaging.unregister).called(1);
        },
      );

      test('a stalled APNs reissue does not hang registration', () async {
        when(messaging.getAPNSToken).thenAnswer((_) async => null);
        when(() => messaging.setAutoInitEnabled(true))
            .thenAnswer((_) => Completer<void>().future);
        await expectLater(
          registerWithoutWaiting(),
          failsWith(PushSetupFailure.apnsUnavailable),
        );
        verifyNever(messaging.register);
      });

      test('one APNs retry can recover before FCM registration', () async {
        when(() => settings.authorizationStatus)
            .thenReturn(AuthorizationStatus.provisional);
        var ready = false;
        when(messaging.getAPNSToken)
            .thenAnswer((_) async => ready ? sensitive : null);
        when(() => messaging.setAutoInitEnabled(true)).thenAnswer((_) async {
          ready = true;
        });
        when(messaging.register).thenAnswer((_) async {
          expect(ready, isTrue);
          registrations.add(sensitive);
        });
        expect(await registerWithoutWaiting(), sensitive);
        verify(() => messaging.setAutoInitEnabled(true)).called(1);
        expect(log.events.single.message, 'apns_retry');
      });

      test('missing APNs token never reaches FCM', () async {
        when(messaging.getAPNSToken).thenAnswer((_) async => '');
        await expectLater(
          registerWithoutWaiting(),
          failsWith(PushSetupFailure.apnsUnavailable),
        );
        verifyNever(messaging.register);
        verify(() => messaging.setAutoInitEnabled(true)).called(1);
        expect(log.events.last.fields['stage'], 'apns');
      });

      for (final stage in ['fcm_register', 'fcm_callback']) {
        test('bounds a stalled $stage and cancels the listener', () async {
          when(messaging.register).thenAnswer((_) async {
            if (stage == 'fcm_register') {
              registrations.add(sensitive);
              await Completer<void>().future;
            }
          });
          await expectLater(
            registerWithoutWaiting(),
            throwsA(
              isA<IosFcmRegistrationException>().having(
                (error) => error.fcmRegistered,
                'FCM confirmed',
                isTrue,
              ),
            ),
          );
          expect(log.events.single.fields['stage'], stage);
        });
      }

      test(
        'a stream error before native completion is handled and redacted',
        () async {
          when(messaging.register).thenAnswer((_) async {
            registrations.addError(
              FirebaseException(
                plugin: 'firebase_messaging',
                code: sensitive,
                message: sensitive,
              ),
            );
            await Completer<void>().future;
          });
          await expectLater(
            gateway.registerInstallation(),
            failsWith(PushSetupFailure.tokenUnavailable),
          );
          expect(log.events.single.fields['code'], 'unknown');
        },
      );

      test('separates App Check failure from a rejected callable without logging data', () async {
        final check = _AppCheck();
        final app = _App();
        when(() => app.options).thenReturn(
          const FirebaseOptions(
            apiKey: sensitive,
            appId: sensitive,
            messagingSenderId: sensitive,
            projectId: 'test',
          ),
        );
        when(() => check.app).thenReturn(app);
        when(
          () => check.activate(
            providerAndroid: const AndroidDebugProvider(),
            providerApple: const AppleDebugProvider(),
          ),
        ).thenAnswer((_) async {});
        when(() => check.setTokenAutoRefreshEnabled(false))
            .thenAnswer((_) async {});
        when(check.getLimitedUseToken).thenThrow(
          FirebaseException(
            plugin: 'firebase_app_check',
            code: sensitive,
            message: sensitive,
          ),
        );
        gateway = FirebasePushMessagingGateway(
          diagnosticsLog: log,
          appCheck: check,
          httpClient: MockClient(
            (request) async => http.Response(sensitive, 401),
          ),
        );
        Future<PushRegistration> register() => gateway.register(
          fid: sensitive,
          platform: 'ios',
          deviceId: sensitive,
        );
        await expectLater(
          register(),
          failsWith(PushSetupFailure.appCheckFailed),
        );
        expect(log.events.single.fields['stage'], 'attestation');
        expect(log.events.single.fields['code'], 'unknown');
        when(check.getLimitedUseToken).thenAnswer((_) async => sensitive);
        await expectLater(
          register(),
          failsWith(PushSetupFailure.registrationFailed),
        );
        expect(log.events.last.fields, {
          'stage': 'rejected',
          'httpStatus': 401,
        });
        verify(check.getLimitedUseToken).called(2);
      });
    });

    group('registerForFid', () {
      const timeout = Duration(seconds: 30);

      test('takes an FID that arrives while register() runs', () async {
        final registered = StreamController<String>.broadcast();
        addTearDown(registered.close);

        final fid = await registerForFid(registered.stream, () async {
          registered.add('fid-during');
        }, timeout: timeout);

        expect(fid, 'fid-during');
        expect(registered.hasListener, isFalse);
      });

      test(
        'waits for an FID that arrives after register() completes',
        () async {
          final registered = StreamController<String>.broadcast();
          addTearDown(registered.close);

          final fid = registerForFid(
            registered.stream,
            () async => Timer.run(() {
              registered
                ..add('fid-after')
                ..add('fid-later');
            }),
            timeout: timeout,
          );

          expect(await fid, 'fid-after');
          expect(registered.hasListener, isFalse);
        },
      );

      test('surfaces a failed register() and stops listening', () async {
        final registered = StreamController<String>.broadcast();
        addTearDown(registered.close);

        await expectLater(
          registerForFid(
            registered.stream,
            () async => throw StateError('API disabled'),
            timeout: timeout,
          ),
          throwsStateError,
        );
        expect(registered.hasListener, isFalse);
      });

      test('times out when FCM never reports an FID', () async {
        final registered = StreamController<String>.broadcast();
        addTearDown(registered.close);

        await expectLater(
          registerForFid(
            registered.stream,
            () async {},
            timeout: const Duration(milliseconds: 20),
          ),
          throwsA(isA<TimeoutException>()),
        );
        expect(registered.hasListener, isFalse);
      });
    });

    test('a legacy token from older Play services registers as a token', () {
      expect(pushRegistrationField('cR1oNotARealFid_123456'), 'fid');
      expect(
        pushRegistrationField('cR1oNotARealFid_123456:APA91bLegacyToken'),
        'token',
      );
    });
  });
}
