import 'dart:async';
import 'dart:convert';

import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_app_installations/firebase_app_installations.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../app_permission_service.dart';
import '../diagnostics_log_service.dart';
import 'push_registration_outcome.dart';

/// Region the push functions are deployed to.
const pushFunctionsRegion = 'us-central1';

/// A push message reduced to what the app reads.
@immutable
class PushRemoteMessage {
  /// Creates a message.
  const PushRemoteMessage({required this.data});

  /// FCM data: `v` and the encrypted payload `p`.
  final Map<String, Object?> data;

  /// The encrypted payload, when this is a MonkeySSH push.
  String? get encryptedPayload {
    final payload = data['p'];
    return data['v'] == '1' && payload is String && payload.isNotEmpty
        ? payload
        : null;
  }
}

/// What `registerPushDevice` returned.
@immutable
class PushRegistration {
  /// Creates a registration.
  const PushRegistration({required this.deviceId, required this.ticket});

  /// Stable device id assigned by the function.
  final String deviceId;

  /// Sealed ticket that hosts send back to the function.
  final String ticket;
}

/// Why a push setup step failed. Carries no server or user text.
enum PushSetupFailure {
  /// The user declined notification permission.
  permissionDenied,

  /// iOS did not supply a device token for Apple Push Notification service.
  apnsUnavailable,

  /// FCM did not register this app instance.
  tokenUnavailable,

  /// App Check could not attest this app.
  appCheckFailed,

  /// The registration function failed or rejected the request.
  registrationFailed,
}

/// Thrown by [PushMessagingGateway] with a coarse [failure].
class PushSetupException implements Exception {
  /// Creates an exception.
  const PushSetupException(this.failure, {this.outcome});

  /// What went wrong.
  final PushSetupFailure failure;

  /// More specific evidence for diagnostics, when available.
  final PushRegistrationOutcome? outcome;

  @override
  String toString() => 'PushSetupException(${failure.name})';
}

/// iOS may confirm registration after the Dart deadline. Keep the cleanup
/// information separate from the platform-independent setup failure.
class IosFcmRegistrationException extends PushSetupException {
  /// Creates a failure without retaining any FID or token.
  const IosFcmRegistrationException({
    this.fcmRegistered = false,
    this.pendingRegistration,
  }) : super(PushSetupFailure.tokenUnavailable);

  /// A native registration that can still succeed after rollback.
  final Future<void>? pendingRegistration;

  /// Whether FCM already confirmed registration on either channel.
  final bool fcmRegistered;
}

/// Seam over Firebase Messaging, App Check and the registration callable.
abstract interface class PushMessagingGateway {
  /// Asks the user for notification permission.
  Future<bool> requestPermission();

  /// Reads system authorization without prompting.
  Future<bool> hasPermission();

  /// Turns FCM auto-init on or off. Off means no registration until asked
  /// for.
  Future<void> setAutoInitEnabled({required bool enabled});

  /// Registers this app instance with FCM and returns its Firebase
  /// Installation ID (FID), which the function sends to. Contacts FCM.
  Future<String?> registerInstallation();

  /// Unregisters this app instance from FCM, so sends to its FID fail until
  /// it registers again.
  /// For a refused ticket, [forRepair] checks iOS prerequisites before
  /// removing the cached registration. Opt-out must always be possible.
  Future<void> unregisterInstallation({bool forRepair = false});

  /// Unregisters from FCM and deletes the Firebase installation, so the next
  /// registration gets a new FID and tickets that seal the old one never
  /// deliver again.
  Future<void> deleteInstallation();

  /// Emits the FID each time FCM registers this app instance, including
  /// after the FID rotates.
  Stream<String> get onRegistered;

  /// Emits messages received while the app is in the foreground.
  Stream<PushRemoteMessage> get onMessage;

  /// Emits messages whose notification the user tapped.
  Stream<PushRemoteMessage> get onMessageOpenedApp;

  /// Returns the message whose notification launched the app, once.
  Future<PushRemoteMessage?> getInitialMessage();

  /// Calls `registerPushDevice` with an App Check token. With
  /// [appNotifications] the ticket says this app posts its own notifications
  /// from data-only messages, which builds before that could not show.
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
    String? liveActivityToken,
  });
}

/// [PushMessagingGateway] backed by Firebase.
class FirebasePushMessagingGateway implements PushMessagingGateway {
  /// Creates the gateway. Nothing touches Firebase until a method is called.
  FirebasePushMessagingGateway({
    http.Client? httpClient,
    FirebaseMessaging? messaging,
    FirebaseAppCheck? appCheck,
    DiagnosticsLogger? diagnosticsLog,
    AppPermissionService permissions = const AppPermissionService(),
  }) : _httpClient = httpClient ?? http.Client(),
       _messagingOverride = messaging,
       _appCheckOverride = appCheck,
       _log = diagnosticsLog ?? DiagnosticsLogService.instance,
       _permissions = permissions;

  final http.Client _httpClient;
  final FirebaseMessaging? _messagingOverride;
  final FirebaseAppCheck? _appCheckOverride;
  final DiagnosticsLogger _log;
  final AppPermissionService _permissions;
  bool _appCheckActivated = false;

  static const _apnsTokenAttempts = 20;
  static const _apnsTokenPollInterval = Duration(milliseconds: 500);
  static const _registrationTimeout = Duration(seconds: 30);

  FirebaseMessaging get _messaging =>
      _messagingOverride ?? FirebaseMessaging.instance;
  FirebaseAppCheck get _appCheck =>
      _appCheckOverride ?? FirebaseAppCheck.instance;

  @override
  Future<bool> requestPermission() async {
    // Android and iOS share the app's permissions channel with local
    // notifications. It asks iOS for the alerts, sounds and badges Firebase
    // asks for by default.
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS)) {
      final status = await _permissions.request(AppPermission.notifications);
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        _log.debug(
          'push',
          'permission_result',
          fields: {'status': status.name},
        );
      }
      return status.isGranted;
    }
    final settings = await _messaging.requestPermission();
    return settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
  }

  @override
  Future<bool> hasPermission() async {
    final settings = await _messaging.getNotificationSettings().timeout(
      _registrationTimeout,
    );
    return settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
  }

  @override
  Future<void> setAutoInitEnabled({required bool enabled}) {
    final request = _messaging.setAutoInitEnabled(enabled);
    return defaultTargetPlatform == TargetPlatform.iOS
        ? request.timeout(_registrationTimeout)
        : request;
  }

  @override
  Future<String?> registerInstallation() async {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      // Android distinguishes a callback timeout from other FCM failures.
      return registerForFid(
        _messaging.onRegistered,
        _messaging.register,
        timeout: _registrationTimeout,
      );
    }

    await _checkIosPrerequisites();
    var fcmRegistered = false;
    Future<void>? native;
    var stage = 'fcm_register';
    try {
      // On iOS either the event or native completion can arrive first.
      final events = _messaging.onRegistered.map((fid) {
        if (fid.isNotEmpty) fcmRegistered = true;
        return fid;
      });
      final fid = await registerForFid(events, () async {
        native = _messaging.register();
        await native;
        fcmRegistered = true;
        stage = 'fcm_callback';
      }, timeout: _registrationTimeout);
      if (fid.isEmpty) {
        throw const IosFcmRegistrationException(fcmRegistered: true);
      }
      return fid;
    } on Object catch (error) {
      _logInstallationFailure(stage, error);
      if (error is PushSetupException) rethrow;
      throw IosFcmRegistrationException(
        fcmRegistered: fcmRegistered,
        pendingRegistration: fcmRegistered ? null : native,
      );
    }
  }

  Future<void> _checkIosPrerequisites() async {
    var stage = 'permission_check';
    try {
      if (!await hasPermission()) {
        throw const PushSetupException(PushSetupFailure.permissionDenied);
      }
      stage = 'apns';
      await _waitForApns();
    } on Object catch (error) {
      _logInstallationFailure(stage, error);
      if (error is PushSetupException) rethrow;
      throw PushSetupException(
        stage == 'apns'
            ? PushSetupFailure.apnsUnavailable
            : PushSetupFailure.tokenUnavailable,
      );
    }
  }

  void _logInstallationFailure(String stage, Object error) {
    _log.warning(
      'push',
      'installation_failed',
      fields: {
        'stage': stage,
        'errorType': error.runtimeType,
        if (error is FirebaseException) 'code': _messagingErrorCode(error.code),
      },
    );
  }

  // Only reached during an explicit opt-in or for an existing registration.
  // FlutterFire requests APNs once at launch if auto-init was on. Setting it
  // to true again reissues that request even if the first one failed.
  Future<void> _waitForApns() async {
    for (var attempt = 0; attempt <= _apnsTokenAttempts; attempt++) {
      final token = await _messaging.getAPNSToken().timeout(
        _registrationTimeout,
      );
      if (token != null && token.isNotEmpty) return;
      if (attempt == _apnsTokenAttempts) break;
      if (attempt == _apnsTokenAttempts ~/ 2) {
        _log.debug('push', 'apns_retry');
        await setAutoInitEnabled(enabled: true);
      }
      await Future<void>.delayed(_apnsTokenPollInterval);
    }
    throw const PushSetupException(PushSetupFailure.apnsUnavailable);
  }

  // Firebase queues deletion behind registration on iOS. A timed-out call
  // still owns that queue. Join it on retry so a new opt-in cannot pass it.
  Future<void>? _unregistering;

  @override
  Future<void> unregisterInstallation({bool forRepair = false}) async {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      return _messaging.unregister();
    }
    if (forRepair) await _checkIosPrerequisites();
    final request = _unregistering ??= _messaging.unregister().whenComplete(() {
      _unregistering = null;
    });
    try {
      await request.timeout(_registrationTimeout);
    } on Object catch (error) {
      if (forRepair) _logInstallationFailure('fcm_unregister', error);
      rethrow;
    }
  }

  @override
  Future<void> deleteInstallation() async {
    // Deleting the installation is what retires the FID; unregistering first
    // only stops FCM sooner, and fails harmlessly when nothing is registered.
    try {
      await unregisterInstallation();
    } on Object catch (error) {
      if (_unregistering != null) rethrow;
      _log.debug(
        'push',
        'fcm_unregister_skipped',
        fields: {'errorType': error.runtimeType},
      );
    }
    await FirebaseInstallations.instance.delete();
  }

  @override
  Stream<String> get onRegistered => _messaging.onRegistered;

  @override
  Stream<PushRemoteMessage> get onMessage =>
      FirebaseMessaging.onMessage.map(_toMessage);

  @override
  Stream<PushRemoteMessage> get onMessageOpenedApp =>
      FirebaseMessaging.onMessageOpenedApp.map(_toMessage);

  @override
  Future<PushRemoteMessage?> getInitialMessage() async {
    final message = await _messaging.getInitialMessage();
    return message == null ? null : _toMessage(message);
  }

  static PushRemoteMessage _toMessage(RemoteMessage message) =>
      PushRemoteMessage(data: Map<String, Object?>.from(message.data));

  Future<String> _appCheckToken() async {
    try {
      if (!_appCheckActivated) {
        await _appCheck.activate(
          providerAndroid: kDebugMode
              ? const AndroidDebugProvider()
              : const AndroidPlayIntegrityProvider(),
          providerApple: kDebugMode
              ? const AppleDebugProvider()
              : const AppleAppAttestWithDeviceCheckFallbackProvider(),
        );
        // Only fetch tokens when registering, never in the background.
        await _appCheck.setTokenAutoRefreshEnabled(false);
        _appCheckActivated = true;
      }
      // A limited-use token is consumed by the function, so a captured one
      // cannot be replayed to mint more tickets.
      final request = _appCheck.getLimitedUseToken();
      final token = await (defaultTargetPlatform == TargetPlatform.iOS
          ? request.timeout(_registrationTimeout)
          : request);
      if (token.isEmpty) {
        throw const PushSetupException(PushSetupFailure.appCheckFailed);
      }
      return token;
    } on FirebaseException catch (error) {
      final fields = appCheckFailureFields(error);
      _log.warning(
        'push',
        'app_check_failed',
        fields: {
          ...fields,
          if (defaultTargetPlatform == TargetPlatform.iOS)
            'stage': _appCheckActivated ? 'attestation' : 'activation',
        },
      );
      throw PushSetupException(
        PushSetupFailure.appCheckFailed,
        outcome: appCheckRegistrationOutcome(fields),
      );
    } on Object catch (error) {
      if (defaultTargetPlatform != TargetPlatform.iOS) rethrow;
      _log.warning(
        'push',
        'app_check_failed',
        fields: {
          'stage': _appCheckActivated ? 'attestation' : 'activation',
          'errorType': error.runtimeType,
        },
      );
      if (error is PushSetupException) rethrow;
      throw const PushSetupException(PushSetupFailure.appCheckFailed);
    }
  }

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
    String? liveActivityToken,
  }) async {
    final appCheckToken = await _appCheckToken();
    final projectId = _appCheck.app.options.projectId;
    final uri = Uri.https(
      '$pushFunctionsRegion-$projectId.cloudfunctions.net',
      '/registerPushDevice',
    );
    final http.Response response;
    try {
      response = await _httpClient
          .post(
            uri,
            headers: <String, String>{
              'Content-Type': 'application/json',
              'X-Firebase-AppCheck': appCheckToken,
            },
            body: jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                pushRegistrationField(fid): fid,
                'platform': platform,
                'deviceId': ?deviceId,
                'liveActivityToken': ?liveActivityToken,
                if (appNotifications) 'appNotifications': true,
              },
            }),
          )
          .timeout(const Duration(seconds: 20));
    } on Object catch (error) {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        _log.warning(
          'push',
          'callable_failed',
          fields: {'stage': 'transport', 'errorType': error.runtimeType},
        );
      }
      throw const PushSetupException(
        PushSetupFailure.registrationFailed,
        outcome: PushRegistrationOutcome.callableTransport,
      );
    }
    try {
      return parsePushRegistrationResponse(response.statusCode, response.body);
    } on PushSetupException {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        _log.warning(
          'push',
          'callable_failed',
          fields: {
            'stage': response.statusCode == 200
                ? 'invalid_response'
                : 'rejected',
            'httpStatus': response.statusCode,
          },
        );
      }
      rethrow;
    }
  }
}

// FlutterFire error messages and arbitrary platform error codes can include
// identifiers. Only keep known codes from the messaging plugin.
String _messagingErrorCode(String code) => switch (code) {
  'unavailable' ||
  'invalid-request' ||
  'invalid-argument' ||
  'missing-device-id' ||
  'save-failed' ||
  'apns-token-not-set' => code,
  _ => 'unknown',
};

/// The `registerPushDevice` field that carries [registration].
///
/// With FID registration on, Android devices whose Google Play services
/// predate it (before 26.12) still get a legacy registration token through
/// onRegistered. FCM tokens contain ":" and FIDs never do.
@visibleForTesting
String pushRegistrationField(String registration) =>
    registration.contains(':') ? 'token' : 'fid';

/// Calls [register] and returns the first FID [onRegistered] emits.
///
/// FCM hands the FID only to onRegistered, which it fires on every register()
/// call. The event can arrive before or after register() completes, so this
/// listens before asking. On iOS the deadline covers the native call too.
@visibleForTesting
Future<String> registerForFid(
  Stream<String> onRegistered,
  Future<void> Function() register, {
  required Duration timeout,
}) async {
  final fid = Completer<String>();
  final subscription = onRegistered.listen(
    (value) {
      if (!fid.isCompleted) fid.complete(value);
    },
    onError: (Object error, StackTrace stack) {
      if (!fid.isCompleted) fid.completeError(error, stack);
    },
  );
  try {
    // Subscribe to both futures immediately. A stream error can arrive before
    // the native method returns, just like a successful callback.
    final native = Future<void>.sync(register);
    final both = Future.wait<void>([fid.future, native], eagerError: true);
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      // Keep the existing callback-only deadline elsewhere. Still surface
      // a stream error if it precedes native completion.
      await Future.any<void>([native, both]);
    }
    await both.timeout(timeout);
    return await fid.future;
  } finally {
    await subscription.cancel();
  }
}

/// Keep only recognized App Check codes, bounded Play Integrity errors,
/// and the HTTP status from known token exchange error formats.
@visibleForTesting
Map<String, Object> appCheckFailureFields(FirebaseException error) {
  final message = error.message ?? '';
  final integrityError = RegExp(r'Integrity API error \((-[0-9]{1,3})\)')
      .firstMatch(message)
      ?.group(1);
  final httpStatus = RegExp(
    r'(?:Error returned from API\. code|HTTP status code): ([45][0-9]{2})\b',
  ).firstMatch(message)?.group(1);
  return {
    'code': switch (error.code) {
      'firebase_app_check' ||
      'network-request-failed' ||
      'server-unreachable' ||
      'invalid-configuration' ||
      'code-keychain' ||
      'code-unsupported' ||
      'no-messenger' => error.code,
      _ => 'unknown',
    },
    if (int.tryParse(integrityError ?? '') case final int code
        when code == -100 || (code >= -19 && code <= -1))
      'integrityError': code,
    'httpStatus': ?int.tryParse(httpStatus ?? ''),
    if (httpStatus == '403' &&
        message.contains('body: App attestation failed.'))
      'attestationFailed': true,
    if (message.contains('Too many attempts.')) 'sdkBackoff': true,
  };
}

/// Distinguish Play Integrity errors from an App Check HTTP rejection and
/// the SDK's local backoff. A 403 alone gives no specific integrity verdict.
@visibleForTesting
PushRegistrationOutcome appCheckRegistrationOutcome(
  Map<String, Object> fields,
) => switch (fields) {
  {'attestationFailed': true} => PushRegistrationOutcome.appCheckAttestation403,
  {'httpStatus': 403} => PushRegistrationOutcome.appCheckForbidden,
  {'sdkBackoff': true} => PushRegistrationOutcome.sdkBackoff,
  {'code': 'network-request-failed'} => PushRegistrationOutcome.appCheckNetwork,
  {'httpStatus': 429} ||
  {'integrityError': -8} => PushRegistrationOutcome.throttled,
  {'integrityError': -16} => PushRegistrationOutcome.playProject,
  {'integrityError': -4} => PushRegistrationOutcome.playAccount,
  {'integrityError': -1 || -2 || -6 || -14 || -15} =>
    PushRegistrationOutcome.playUnavailable,
  {'integrityError': -3} => PushRegistrationOutcome.playNetwork,
  {'integrityError': _} => PushRegistrationOutcome.playIntegrity,
  _ => PushRegistrationOutcome.appCheckFailed,
};

/// Parses the callable protocol response from `registerPushDevice`.
@visibleForTesting
PushRegistration parsePushRegistrationResponse(int statusCode, String body) {
  if (statusCode != 200) {
    throw PushSetupException(
      PushSetupFailure.registrationFailed,
      outcome: switch (statusCode) {
        401 || 403 => PushRegistrationOutcome.callableAuth,
        429 => PushRegistrationOutcome.callableThrottled,
        >= 500 && < 600 => PushRegistrationOutcome.callableServer,
        _ => PushRegistrationOutcome.callableRejected,
      },
    );
  }
  try {
    final decoded = jsonDecode(body);
    final result = decoded is Map<String, Object?> ? decoded['result'] : null;
    if (result is Map<String, Object?>) {
      final deviceId = result['deviceId'];
      final ticket = result['ticket'];
      if (deviceId is String &&
          deviceId.isNotEmpty &&
          ticket is String &&
          ticket.startsWith('v1.')) {
        return PushRegistration(deviceId: deviceId, ticket: ticket);
      }
    }
  } on FormatException {
    // Fall through.
  }
  throw const PushSetupException(
    PushSetupFailure.registrationFailed,
    outcome: PushRegistrationOutcome.callableInvalid,
  );
}
