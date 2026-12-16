import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:notification_privacy/notification_privacy.dart';
import 'package:uuid/uuid.dart';

import '../models/host_notifications.dart';
import 'auth_service.dart';
import 'push/push_notification_context.dart';
import 'serial_task_queue.dart';
import 'settings_service.dart';

/// Device-only consent. Never imported from a host, backup or push opt-in.
@immutable
final class AgentAlertOptions {
  /// Private unless a new explicit consent epoch has been saved.
  const AgentAlertOptions({
    this.epoch,
    this.quickReply = false,
    this.hostEpochs = const {},
  });

  /// Refuse unreadable, unknown and partially saved choices. Unchanged hosts
  /// retain their original epoch when another host changes its enrollment.
  factory AgentAlertOptions.decode(String? value) {
    final parts = (value ?? '').split(',');
    final match = _choice.firstMatch(parts.first);
    if (match == null) return const AgentAlertOptions();
    final overrides = <int, String>{};
    for (final part in parts.skip(1)) {
      final item = _override.firstMatch(part);
      final id = int.tryParse(item?[1] ?? '');
      if (id == null || overrides.containsKey(id)) {
        return const AgentAlertOptions();
      }
      overrides[id] = item![2]!;
    }
    return AgentAlertOptions(
      epoch: match[1],
      quickReply: match[2] == '1',
      hostEpochs: Map.unmodifiable(overrides),
    );
  }

  static const _uuid =
      '[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  static final _choice = RegExp('^v1:($_uuid):([01])\$');
  static final _override = RegExp('^([1-9][0-9]*):($_uuid)\$');

  /// Overrides for changed enrollments. A host ID is local to this device.
  final Map<int, String> hostEpochs;

  /// The effective choice and revocation epoch for one saved host.
  AgentAlertOptions forHost(int id) => previews
      ? AgentAlertOptions(
          epoch: hostEpochs[id] ?? epoch,
          quickReply: quickReply,
        )
      : const AgentAlertOptions();

  /// Fresh random epoch. Rotating it rejects already encrypted pushes.
  final String? epoch;

  /// Whether an authenticated live reply is allowed.
  final bool quickReply;

  /// Whether to show supported questions.
  bool get previews => epoch != null;

  /// Opaque permission for exactly one installation, saved host and workspace.
  String? grant(String? device, String hostRef, String? session) {
    if (epoch == null ||
        device == null ||
        device.isEmpty ||
        hostRef.isEmpty ||
        session == null ||
        session.isEmpty) {
      return null;
    }
    return Hmac(sha256, utf8.encode(epoch!))
        .convert(utf8.encode('question-v1\n$device\n$hostRef\n$session'))
        .toString();
  }

  /// Stored only by the platform on this device.
  String get encoded => [
    'v1:${epoch ?? ''}:${quickReply ? 1 : 0}',
    for (final entry in hostEpochs.entries) '${entry.key}:${entry.value}',
  ].join(',');
}

/// Both Android engines and the iOS extension read the current choice.
Future<AgentAlertOptions> readAgentAlertOptions() async {
  if (defaultTargetPlatform != TargetPlatform.android &&
      defaultTargetPlatform != TargetPlatform.iOS) {
    return const AgentAlertOptions();
  }
  return AgentAlertOptions.decode(
    await notificationPrivacyChannel.invokeMethod<String>('read'),
  );
}

/// Access to the protected preference, injectable without platform storage.
final agentAlertReaderProvider = Provider<Future<AgentAlertOptions> Function()>(
  (_) => readAgentAlertOptions,
);

/// Observable preferences for settings and push registration.
final agentAlertOptionsProvider =
    NotifierProvider<AgentAlertPreferences, AgentAlertOptions>(
      AgentAlertPreferences.new,
    );

/// Invalidates pending replies before the first await of a privacy change.
class AgentAlertPreferences extends Notifier<AgentAlertOptions> {
  final _writes = SerialTaskQueue();
  int _revision = 0;
  int _deviceRevision = 0;
  int _changing = 0;
  final _hostRevisions = <int, int>{};
  final _enrollmentRevisions = <int, int>{};
  final _changingHosts = <int, int>{};
  final _routeEdits = <Object, int>{};
  bool _revoked = false;
  // A new local choice may be made before an interrupted push opt-out
  // finishes. It cannot clear that opt-out or authorize push enrollment.
  String? _localChoiceDuringOptOut;

  /// Invoked while the app can still decrypt delivered push identifiers.
  Future<void> Function(int? hostId)? clearDelivered;

  /// All-host snapshot for registration batches and settings dialogs.
  int get revision => _revision;

  /// A reply for one host is independent of another host's enrollment.
  int revisionFor(int hostId) => _hostRevisions[hostId] ?? _deviceRevision;

  /// An edit disarms an in-flight answer before the DB read. Only an
  /// actual change of destination or consent invalidates a registration.
  int enrollmentRevisionFor(int hostId) =>
      _enrollmentRevisions[hostId] ?? _deviceRevision;

  @override
  AgentAlertOptions build() {
    unawaited(Future.microtask(refresh));
    return const AgentAlertOptions();
  }

  /// Read again after protected data becomes accessible.
  Future<void> refresh() async {
    if (!ref.mounted || _changing != 0 || _changingHosts.isNotEmpty) return;
    final start = revision;
    final options = await read();
    if (ref.mounted && revision == start && state.encoded != options.encoded) {
      state = options;
    }
  }

  /// Never use a cached affirmative decision.
  Future<AgentAlertOptions> read([int? hostId]) async =>
      await readForRegistration(hostId) ?? const AgentAlertOptions();

  /// Null only while the OS has locked protected data. The sync loop can
  /// defer an unchanged registration, never use that state to grant one.
  Future<AgentAlertOptions?> readForRegistration(int? hostId) async {
    int current() => hostId == null ? _deviceRevision : revisionFor(hostId);
    bool busy() =>
        _revoked ||
        _changing > 0 ||
        (hostId != null && _changingHosts.containsKey(hostId));
    if (busy()) return const AgentAlertOptions();
    final start = current();
    bool stillCurrent() => ref.mounted && !busy() && current() == start;
    try {
      var value = await ref.read(agentAlertReaderProvider)();
      if (!value.previews || !stillCurrent()) {
        return const AgentAlertOptions();
      }
      // Local alerts can start before the push controller or without FCM.
      final settings = ref.read(settingsServiceProvider);
      if (await _resetPending(settings, value)) {
        return const AgentAlertOptions();
      }
      final pending = await _pendingHosts(settings);
      if (pending.isNotEmpty && (hostId == null || pending.contains(hostId))) {
        // The post can hold this notification's slot while an enrollment
        // change waits to clear it. A stale post must fall back to private
        // display before joining the queue that owns that change.
        if (!stillCurrent()) return const AgentAlertOptions();
        value = await _writes.run(() async {
          if (!stillCurrent()) return const AgentAlertOptions();
          final latest = await ref.read(agentAlertReaderProvider)();
          if (!latest.previews || await _resetPending(settings, latest)) {
            return const AgentAlertOptions();
          }
          final hosts = await _pendingHosts(settings);
          if (hosts.isEmpty) return latest;
          final rotated = _rotate(latest, hosts);
          await _save(rotated);
          await settings.delete(SettingKeys.pushPreviewHostResets);
          return rotated;
        });
      }
      if (stillCurrent()) {
        return hostId == null ? value : value.forHost(hostId);
      }
    } on PlatformException catch (error) {
      if (error.code == 'locked' && stillCurrent()) return null;
    } on Object {
      // An unreadable preference grants nothing.
    }
    return const AgentAlertOptions();
  }

  Future<bool> _resetPending(
    SettingsService settings,
    AgentAlertOptions value,
  ) async =>
      await settings.getBool(SettingKeys.pushPreviewResetPending) ||
      (await settings.getBool(SettingKeys.pushOptOutPending) &&
          value.epoch != _localChoiceDuringOptOut);

  Future<Set<int>> _pendingHosts(SettingsService settings) async {
    final raw = await settings.getString(SettingKeys.pushPreviewHostResets);
    if (raw == null) return {};
    return (jsonDecode(raw) as List).cast<int>().toSet();
  }

  // A closed app cannot consult SQLite. Drop its decryption context when
  // a platform failure prevents immediate invalidation of protected consent.
  Future<void> _forgetContext() async {
    try {
      await ref.read(pushNotificationContextWriterProvider).delete();
    } on Object {
      // The pending reset continues to block local replies and registration.
    }
  }

  Future<void> _clearVisible(int? hostId) async {
    try {
      await clearDelivered?.call(hostId);
    } on Object {
      // OS cleanup is best effort and cannot keep a grant alive.
    }
  }

  /// Close the dispatch gate immediately, before queued push work, DB
  /// writes or native unlock callbacks can complete.
  void disarm() {
    _localChoiceDuringOptOut = null;
    _deviceRevision = ++_revision;
    _hostRevisions.clear();
    _enrollmentRevisions.clear();
    _revoked = true;
    state = const AgentAlertOptions();
  }

  /// Saves an explicit choice, replacing all prior grants.
  Future<void> set({required bool previews, required bool quickReply}) {
    _changing++;
    if (previews) {
      _deviceRevision = ++_revision;
      _hostRevisions.clear();
      _enrollmentRevisions.clear();
    } else {
      disarm();
    }
    return _writes
        .run(() async {
          try {
            final settings = ref.read(settingsServiceProvider);
            if (!previews) {
              // Mark first, even when only the preview switch changed. If the
              // DB write fails, still try to remove the protected choice.
              try {
                await settings.setBool(
                  SettingKeys.pushPreviewResetPending,
                  value: true,
                );
              } finally {
                await _save(const AgentAlertOptions());
              }
            } else {
              final interrupted = await settings.getBool(
                SettingKeys.pushOptOutPending,
              );
              final auth = ref.read(authServiceProvider);
              if (await auth.isAuthEnabled() || auth.configuringPin) {
                throw StateError('App lock keeps questions private');
              }
              final next = AgentAlertOptions(
                epoch: const Uuid().v4(),
                quickReply: quickReply,
              );
              await _save(next);
              _localChoiceDuringOptOut = interrupted ? next.epoch : null;
            }
            // A successful deletion or a fresh explicit epoch supersedes every
            // old host grant. Ordinary push opt-in never writes an affirmative choice.
            await settings.delete(SettingKeys.pushPreviewHostResets);
            await settings.setBool(
              SettingKeys.pushPreviewResetPending,
              value: false,
            );
            if (_changing == 1 || !previews) _revoked = !previews;
          } on Object {
            if (!previews) await _forgetContext();
            rethrow;
          } finally {
            if (!previews) await _clearVisible(null);
            _changing--;
            _deviceRevision = ++_revision;
            _hostRevisions.clear();
            _enrollmentRevisions.clear();
          }
        })
        .whenComplete(() async {
          if (ref.mounted && _changing == 0) await refresh();
        });
  }

  /// A failed protected deletion leaves a durable reset for the next start.
  Future<void> revoke() => set(previews: false, quickReply: false);

  /// Only the owner of an outstanding edit loses permission to answer.
  void invalidateHost(int id) => _hostRevisions[id] = ++_revision;

  /// Protect dependent replies before even the first read of the old host.
  /// Each edit has its own token so overlapping edits cannot release each
  /// other. Only changeEnrollment rotates grants after checking the rows.
  Future<T> guardRouteEdit<T>(int id, Future<T> Function() edit) async {
    invalidateHost(id);
    final token = Object();
    _routeEdits[token] = id;
    try {
      return await edit();
    } finally {
      _routeEdits.remove(token);
    }
  }

  /// A final synchronous check. When the live window has no route snapshot,
  /// defer to in-app review while the destination is uncertain.
  bool blocksReply(int hostId, NotificationRoute? route) => _routeEdits.values
      .any((id) => id == hostId || route == null || route.mayUseGateway(id));

  void _invalidateEnrollment(int id) {
    invalidateHost(id);
    _enrollmentRevisions[id] = _revision;
  }

  /// Rotate the affected host before changing its saved enrollment. A failed
  /// protected read cannot justify deleting consent for unrelated hosts.
  Future<T> changeEnrollment<T>(
    int hostId,
    Future<T> Function() change, {
    Iterable<int> dependentHosts = const [],
  }) {
    final affected = {hostId, ...dependentHosts};
    for (final id in affected) {
      _invalidateEnrollment(id);
      _changingHosts.update(id, (n) => n + 1, ifAbsent: () => 1);
    }
    return _writes.run(() async {
      try {
        final settings = ref.read(settingsServiceProvider);
        try {
          final old = await ref.read(agentAlertReaderProvider)();
          if (old.previews &&
              !_revoked &&
              !await _resetPending(settings, old)) {
            final rotated = _rotate(old, affected);
            if (await _trySave(rotated)) {
              if (ref.mounted && !_revoked) state = rotated;
            } else {
              await _deferRotation(settings, affected);
            }
          }
        } on MissingPluginException {
          await _deferRotation(settings, affected);
        } on PlatformException {
          await _deferRotation(settings, affected);
        }
        for (final id in affected) {
          await _clearVisible(id);
        }
        return await change();
      } finally {
        for (final id in affected) {
          _invalidateEnrollment(id);
          if (_changingHosts[id] == 1) {
            _changingHosts.remove(id);
          } else {
            _changingHosts[id] = _changingHosts[id]! - 1;
          }
        }
      }
    });
  }

  AgentAlertOptions _rotate(AgentAlertOptions old, Set<int> hostIds) =>
      AgentAlertOptions(
        epoch: old.epoch,
        quickReply: old.quickReply,
        hostEpochs: Map.unmodifiable({
          ...old.hostEpochs,
          for (final id in hostIds) id: const Uuid().v4(),
        }),
      );

  Future<void> _deferRotation(
    SettingsService settings,
    Set<int> affected,
  ) async {
    final hosts = await _pendingHosts(settings)
      ..addAll(affected);
    await settings.setString(
      SettingKeys.pushPreviewHostResets,
      jsonEncode(hosts.toList()),
    );
    await _forgetContext();
  }

  Future<void> _save(AgentAlertOptions options) async {
    if (!await _trySave(options)) {
      throw StateError('Notification preference not saved');
    }
  }

  Future<bool> _trySave(AgentAlertOptions options) async {
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return true;
    }
    final saved = await notificationPrivacyChannel.invokeMethod<bool>(
      options.previews ? 'write' : 'disable',
      options.previews ? options.encoded : null,
    );
    return saved == true;
  }
}
