import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../data/repositories/host_repository.dart';
import '../../models/host_notifications.dart';
import '../host_notification_prefs_reader.dart';
import '../serial_task_queue.dart';
import 'push_crypto.dart';
import 'push_event.dart';

/// What the phone needs to show a push while MonkeySSH is not running: the
/// device's private key, to open the payload, each saved host's label and id
/// by the reference its payloads carry, and what each host may push now. It
/// never leaves the device.
@immutable
class PushNotificationContext {
  /// Creates a context.
  const PushNotificationContext({
    required this.seed,
    required this.hosts,
    this.deviceId,
    this.hostIds = const {},
    this.allowed = const {},
  });

  /// Present only after a fresh read of the host selections.
  final String? deviceId;

  /// The device's 32-byte X25519 private key.
  final Uint8List seed;

  /// Saved host labels by host reference.
  final Map<String, String> hosts;

  /// Saved host ids by host reference, so a push lands in the notification
  /// slot the app's own notifications for that window use.
  final Map<String, int> hostIds;

  /// The push categories (`attention`, `finished`, `bell`, `notice`) each
  /// host may raise now, by host reference. A host's registration lags a
  /// change made while it could not be reached, so the phone drops what the
  /// host no longer allows. A host missing here is not filtered.
  final Map<String, Set<String>> allowed;

  /// Whether the host behind [event] may raise it now (see [allowed]).
  bool allows(PushEvent event) {
    final categories = allowed[event.hostRef];
    if (categories == null) return true;
    return pushKindAllowedByHost(
      event.kind,
      HostNotificationPrefs(
        agentAttention: categories.contains('attention'),
        agentFinished: categories.contains('finished'),
        windowAlerts: categories.contains('bell'),
        shellNotifications: categories.contains('notice'),
      ),
      alertCategories: event.alertCategories,
    );
  }

  /// The stored form, shared with the iOS notification service extension,
  /// which reads only the seed and labels:
  ///
  /// ```json
  /// {"v":1,"seed":"<base64url>","hosts":{"<hostRef>":"<label>"},"ids":{"<hostRef>":3},"allow":{"<hostRef>":["attention"]}}
  /// ```
  String encode() => jsonEncode({
    'v': 1,
    'seed': encodePushBase64(seed),
    'deviceId': ?deviceId,
    'hosts': hosts,
    if (hostIds.isNotEmpty) 'ids': hostIds,
    if (allowed.isNotEmpty)
      'allow': {
        for (final MapEntry(:key, :value) in allowed.entries)
          key: [...value]..sort(),
      },
  });

  /// Parses [encoded], or returns null when it is missing or malformed.
  static PushNotificationContext? decode(String? encoded) {
    if (encoded == null || encoded.isEmpty) return null;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, Object?> || decoded['v'] != 1) return null;
      final seed = decodePushBase64(decoded['seed'] as String? ?? '');
      final hosts = decoded['hosts'];
      final ids = decoded['ids'];
      final allow = decoded['allow'];
      if (seed == null || seed.length != 32 || hosts is! Map) return null;
      return PushNotificationContext(
        seed: seed,
        deviceId: decoded['deviceId'] as String?,
        hosts: {
          for (final MapEntry(:key, :value) in hosts.entries)
            if (key is String && value is String) key: value,
        },
        hostIds: {
          if (ids is Map)
            for (final MapEntry(:key, :value) in ids.entries)
              if (key is String && value is int) key: value,
        },
        allowed: {
          if (allow is Map)
            for (final MapEntry(:key, :value) in allow.entries)
              if (key is String && value is List)
                key: {...value.whereType<String>()},
        },
      );
    } on Object {
      return null;
    }
  }
}

/// Where the [PushNotificationContext] lives.
abstract interface class PushNotificationContextStore {
  /// Stores [encoded] (see [PushNotificationContext.encode]).
  Future<void> write(String encoded);

  /// Reads the stored context, or null.
  Future<String?> read();

  /// Removes the stored context.
  Future<void> delete();
}

/// The platform store. Android keeps the context in secure storage, which the
/// background message handler reads. iOS hands it to the app's native code,
/// which keeps it in a keychain group the notification service extension
/// shares. Elsewhere nothing is stored.
class PlatformPushNotificationContextStore
    implements PushNotificationContextStore {
  /// Creates the store.
  const PlatformPushNotificationContextStore();

  /// Secure-storage key on Android.
  static const androidKey = 'monkeyssh_push_notify_v1';

  static const _storage = FlutterSecureStorage();
  static const _channel = MethodChannel(
    'xyz.depollsoft.monkeyssh/push_notification_context',
  );

  @override
  Future<void> write(String encoded) async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        await _storage.write(key: androidKey, value: encoded);
      case TargetPlatform.iOS:
        await _channel.invokeMethod<bool>('write', {'json': encoded});
      default:
        return;
    }
  }

  @override
  Future<String?> read() async =>
      defaultTargetPlatform == TargetPlatform.android
      ? _storage.read(key: androidKey)
      : null;

  @override
  Future<void> delete() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        await _storage.delete(key: androidKey);
      case TargetPlatform.iOS:
        await _channel.invokeMethod<void>('delete');
      default:
        return;
    }
  }
}

/// The store the push controller writes the notification context to.
final pushNotificationContextStoreProvider =
    Provider<PushNotificationContextStore>(
      (ref) => const PlatformPushNotificationContextStore(),
    );

/// Both the controller and privacy cleanup mutate the same platform item.
/// Neither party can infer whether that item exists from its previous bytes.
final pushNotificationContextWriterProvider =
    Provider<PushNotificationContextWriter>(
      (ref) => PushNotificationContextWriter(
        ref.watch(pushNotificationContextStoreProvider),
      ),
    );

/// Orders app-side writes and deletes without holding a copy of the key.
final class PushNotificationContextWriter {
  /// Coordinates mutations of one notification context store.
  PushNotificationContextWriter(this._store);

  final PushNotificationContextStore _store;
  final _updates = SerialTaskQueue();
  int _generation = 0;

  /// Capture before preparing a context, including before any async reads.
  int get generation => _generation;

  /// Invalidate cached and queued writes immediately. A write already in
  /// platform storage must finish before deletion, even if consent is lost.
  Future<void> delete() {
    _generation++;
    return _updates.run(_store.delete);
  }

  /// Only publish and cache a snapshot prepared after the last invalidation.
  Future<bool> writeIfCurrent(String encoded, int generation) =>
      _updates.run(() async {
        if (_generation != generation) return false;
        await _store.write(encoded);
        return _generation == generation;
      });
}

/// Saved host labels by host id, read when the context is refreshed.
final pushHostLabelsProvider = Provider<Future<Map<int, String>> Function()>(
  (ref) => ref.read(hostRepositoryProvider).getHostLabels,
);
