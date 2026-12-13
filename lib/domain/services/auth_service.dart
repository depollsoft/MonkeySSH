import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../data/security/hardened_keychain_store.dart';
import 'agent_notification_privacy.dart';
import 'serial_task_queue.dart';

const _defaultAuthAppName = 'MonkeySSH';

/// Authentication state.
enum AuthState {
  /// Not yet checked.
  unknown,

  /// No authentication configured.
  notConfigured,

  /// Authentication configured but not unlocked.
  locked,

  /// Successfully authenticated.
  unlocked,
}

/// Authentication method.
enum AuthMethod {
  /// No authentication.
  none,

  /// PIN code.
  pin,

  /// Biometric authentication.
  biometric,

  /// Both PIN and biometric available.
  both,
}

/// Current platform biometric readiness.
@immutable
class BiometricAvailability {
  /// Creates a new [BiometricAvailability].
  const BiometricAvailability({
    required this.isDeviceAuthSupported,
    required this.isBiometricHardwareSupported,
    required this.enrolledBiometrics,
  });

  /// Whether the device supports local authentication at all.
  ///
  /// This can be true for device PIN/pattern/passcode even when no biometric
  /// hardware is present.
  final bool isDeviceAuthSupported;

  /// Whether biometric hardware is supported on this device.
  final bool isBiometricHardwareSupported;

  /// Biometrics enrolled and currently available to local_auth.
  final List<BiometricType> enrolledBiometrics;

  /// Whether biometric authentication can be used without setup elsewhere.
  bool get canAuthenticateWithBiometrics =>
      isBiometricHardwareSupported && enrolledBiometrics.isNotEmpty;

  /// Whether biometric hardware exists but the user must enroll first.
  bool get needsBiometricEnrollment =>
      isBiometricHardwareSupported && enrolledBiometrics.isEmpty;
}

/// Service for handling app authentication (PIN/biometric).
class AuthService {
  /// Creates a new [AuthService].
  AuthService({
    this.beforePinSetup,
    FlutterSecureStorage? storage,
    LocalAuthentication? localAuth,
    int pinKdfIterations = 120000,
  }) : _pinKdfIterations = _checkPinKdfIterations(pinKdfIterations),
       _store = HardenedKeychainStore(storage),
       _localAuth = localAuth ?? LocalAuthentication();

  /// Invalidate interactive notification decisions before persisting a PIN.
  final Future<void> Function()? beforePinSetup;
  final HardenedKeychainStore _store;
  final LocalAuthentication _localAuth;

  static const _pinKey = 'flutty_pin_hash';
  static const _pinSaltKey = 'flutty_pin_salt';
  static const _authEnabledKey = 'flutty_auth_enabled';
  static const _biometricEnabledKey = 'flutty_biometric_enabled';
  static const _pinKdfVersion = 1;
  final int _pinKdfIterations;

  /// Upper bound accepted by [_parsePinRecord]; a service configured beyond
  /// it would persist PIN records it can never verify.
  static const _maxPinKdfIterations = 1000000;
  static const _pinKdfBits = 256;

  static int _checkPinKdfIterations(int iterations) {
    if (iterations <= 0 || iterations > _maxPinKdfIterations) {
      throw ArgumentError.value(
        iterations,
        'pinKdfIterations',
        'must be between 1 and $_maxPinKdfIterations',
      );
    }
    return iterations;
  }

  static const _pinHashLength = _pinKdfBits ~/ 8;
  static const _pinSaltLength = 16;
  final _pinWriteQueue = SerialTaskQueue();
  int _pinChanges = 0;

  /// Notification privacy must fail closed throughout PIN setup.
  bool get configuringPin => _pinChanges > 0;

  /// Check if authentication is enabled.
  Future<bool> isAuthEnabled() async {
    final value = await _store.read(_authEnabledKey);
    return value == 'true';
  }

  /// Check if biometric is enabled.
  Future<bool> isBiometricEnabled() async {
    final value = await _store.read(_biometricEnabledKey);
    return value == 'true';
  }

  /// Check if device supports local authentication.
  Future<bool> isDeviceAuthSupported() async {
    try {
      return await _localAuth.isDeviceSupported();
    } on PlatformException {
      return false;
    } on LocalAuthException {
      return false;
    }
  }

  /// Check if device has biometric hardware.
  Future<bool> isBiometricHardwareSupported() async =>
      _isBiometricHardwareSupported();

  /// Check if biometrics are enrolled and ready to use.
  Future<bool> isBiometricAvailable() async {
    if (!await isBiometricHardwareSupported()) return false;

    final biometrics = await getAvailableBiometrics();
    return biometrics.isNotEmpty;
  }

  /// Get the current platform biometric readiness.
  Future<BiometricAvailability> getBiometricAvailability() async {
    final deviceAuthSupported = await isDeviceAuthSupported();
    final biometricHardwareSupported = await isBiometricHardwareSupported();
    final enrolledBiometrics = biometricHardwareSupported
        ? await getAvailableBiometrics()
        : const <BiometricType>[];

    return BiometricAvailability(
      isDeviceAuthSupported: deviceAuthSupported,
      isBiometricHardwareSupported: biometricHardwareSupported,
      enrolledBiometrics: enrolledBiometrics,
    );
  }

  Future<bool> _isBiometricHardwareSupported() async {
    try {
      return await _localAuth.canCheckBiometrics;
    } on PlatformException {
      return false;
    } on LocalAuthException {
      return false;
    }
  }

  /// Get available biometric types.
  Future<List<BiometricType>> getAvailableBiometrics() async {
    try {
      return await _localAuth.getAvailableBiometrics();
    } on PlatformException {
      return [];
    } on LocalAuthException {
      return [];
    }
  }

  /// Get the current auth method.
  Future<AuthMethod> getAuthMethod() async {
    final authEnabled = await isAuthEnabled();
    if (!authEnabled) return AuthMethod.none;

    final hasUsablePin = await _hasUsablePin();
    final biometricEnabled = await isBiometricEnabled();
    final biometricAvailable = biometricEnabled && await isBiometricAvailable();

    if (biometricEnabled && biometricAvailable) {
      return hasUsablePin ? AuthMethod.both : AuthMethod.biometric;
    }

    if (hasUsablePin) {
      return AuthMethod.pin;
    }

    throw StateError(
      'Authentication is enabled but no usable authentication method is available.',
    );
  }

  /// Set up PIN authentication.
  Future<void> setupPin(String pin) async {
    _pinChanges++;
    try {
      await beforePinSetup?.call();
      await _pinWriteQueue.run(() async {
        final salt = await _getOrCreateSalt();
        final hash = await _derivePinHash(
          pin: pin,
          salt: salt,
          iterations: _pinKdfIterations,
        );
        await _store.write(
          _pinKey,
          jsonEncode({
            'version': _pinKdfVersion,
            'iterations': _pinKdfIterations,
            'hash': hash,
          }),
        );
        await _store.write(_authEnabledKey, 'true');
      });
    } finally {
      _pinChanges--;
    }
  }

  /// Enable or disable biometric authentication.
  Future<void> setBiometricEnabled({required bool enabled}) async {
    final canEnable = !enabled || await isBiometricAvailable();
    await _store.write(_biometricEnabledKey, (enabled && canEnable).toString());
  }

  /// Verify PIN.
  Future<bool> verifyPin(String pin) async {
    final storedPinData = await _store.read(_pinKey);
    if (storedPinData == null) return false;

    final pinRecord = _parsePinRecord(storedPinData);
    if (pinRecord == null) {
      return false;
    }
    final salt = await _readSalt();
    if (salt == null) return false;

    final inputHash = await _derivePinHash(
      pin: pin,
      salt: salt,
      iterations: pinRecord.iterations,
    );
    return _constantTimeEquals(pinRecord.hash, inputHash);
  }

  /// Authenticate with biometrics.
  Future<bool> authenticateWithBiometrics({String? reason}) async {
    if (!await isBiometricAvailable()) {
      return false;
    }

    try {
      final localizedReason = reason ?? await _defaultLocalizedReason();
      return await _localAuth.authenticate(
        localizedReason: localizedReason,
        biometricOnly: true,
        persistAcrossBackgrounding: true,
      );
    } on PlatformException {
      return false;
    } on LocalAuthException {
      return false;
    }
  }

  /// Change PIN.
  Future<bool> changePin(String currentPin, String newPin) async {
    final isValid = await verifyPin(currentPin);
    if (!isValid) return false;

    await setupPin(newPin);
    return true;
  }

  Future<List<int>> _getOrCreateSalt() async {
    final existingSalt = await _readSalt();
    if (existingSalt != null) return existingSalt;

    final salt = SecretKeyData.random(length: _pinSaltLength).bytes;
    await _store.write(_pinSaltKey, base64Encode(salt));
    return salt;
  }

  Future<List<int>?> _readSalt() async {
    final saltData = await _store.read(_pinSaltKey);
    if (saltData == null) return null;

    try {
      final salt = base64Decode(saltData);
      if (salt.length != _pinSaltLength) {
        return null;
      }
      return salt;
    } on FormatException {
      return null;
    }
  }

  Future<String> _derivePinHash({
    required String pin,
    required List<int> salt,
    required int iterations,
  }) => compute(_derivePinHashIsolate, (
    pin: pin,
    salt: Uint8List.fromList(salt),
    iterations: iterations,
    bits: _pinKdfBits,
  ));

  ({int iterations, String hash})? _parsePinRecord(String value) {
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map<String, dynamic>) return null;
      final version = decoded['version'];
      final iterations = decoded['iterations'];
      final hash = decoded['hash'];
      if (version is! int ||
          version != _pinKdfVersion ||
          iterations is! int ||
          iterations <= 0 ||
          iterations > _maxPinKdfIterations ||
          hash is! String ||
          base64Decode(hash).length != _pinHashLength) {
        return null;
      }
      return (iterations: iterations, hash: hash);
    } on FormatException {
      return null;
    }
  }

  Future<bool> _hasUsablePin() async {
    final storedPinData = await _store.read(_pinKey);
    if (storedPinData == null) return false;

    if (_parsePinRecord(storedPinData) == null) return false;

    final salt = await _readSalt();
    return salt != null;
  }

  bool _constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    var mismatch = aBytes.length ^ bBytes.length;
    final maxLength = aBytes.length > bBytes.length
        ? aBytes.length
        : bBytes.length;
    for (var i = 0; i < maxLength; i++) {
      final aValue = i < aBytes.length ? aBytes[i] : 0;
      final bValue = i < bBytes.length ? bBytes[i] : 0;
      mismatch |= aValue ^ bValue;
    }
    return mismatch == 0;
  }
}

Future<String> _derivePinHashIsolate(
  ({String pin, Uint8List salt, int iterations, int bits}) args,
) async {
  final pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: args.iterations,
    bits: args.bits,
  );
  final secretKey = await pbkdf2.deriveKey(
    secretKey: SecretKey(utf8.encode(args.pin)),
    nonce: args.salt,
  );
  final hashBytes = await secretKey.extractBytes();
  return base64Encode(hashBytes);
}

Future<String> _defaultLocalizedReason() async {
  final packageInfo = await PackageInfo.fromPlatform();
  final appName = packageInfo.appName.trim();
  final normalizedAppName = appName.isEmpty ? _defaultAuthAppName : appName;
  return 'Authenticate to access $normalizedAppName';
}

/// Provider for [AuthService].
final authServiceProvider = Provider<AuthService>(
  (ref) => AuthService(
    beforePinSetup: () => ref.read(agentAlertOptionsProvider.notifier).revoke(),
  ),
);

/// Provider for the current authentication state.
final authStateProvider = NotifierProvider<AuthStateNotifier, AuthState>(
  AuthStateNotifier.new,
);

/// Notifier for authentication state.
class AuthStateNotifier extends Notifier<AuthState> {
  late final AuthService _authService;
  bool _disposed = false;

  @override
  AuthState build() {
    _authService = ref.watch(authServiceProvider);
    ref.onDispose(() => _disposed = true);
    Future.microtask(_init);
    return AuthState.unknown;
  }

  Future<void> _init() async {
    final isEnabled = await _loadAuthEnabledState();
    if (_disposed) return;
    state = isEnabled ? AuthState.locked : AuthState.notConfigured;
  }

  Future<bool> _loadAuthEnabledState() async {
    try {
      return await _authService.isAuthEnabled();
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'auth',
          context: ErrorDescription(
            'while determining whether app authentication is enabled',
          ),
        ),
      );
      return true;
    }
  }

  /// Attempt to unlock with PIN.
  Future<bool> unlockWithPin(String pin) async {
    final success = await _authService.verifyPin(pin);
    if (success) {
      state = AuthState.unlocked;
    }
    return success;
  }

  /// Attempt to unlock with biometrics.
  Future<bool> unlockWithBiometrics() async {
    final success = await _authService.authenticateWithBiometrics();
    if (success) {
      state = AuthState.unlocked;
    }
    return success;
  }

  /// Lock the app.
  Future<void> lock() async {
    final isEnabled = await _loadAuthEnabledState();
    if (_disposed) return;
    state = isEnabled ? AuthState.locked : AuthState.notConfigured;
  }

  /// Lock the app immediately when auth is already known to be configured.
  void lockForAutoLock() {
    if (_disposed) return;
    state = AuthState.locked;
  }

  /// Skip authentication setup (when not configured).
  void skip() {
    state = AuthState.notConfigured;
  }

  /// Reset state after configuring auth.
  Future<void> refresh() async {
    await _init();
  }
}
