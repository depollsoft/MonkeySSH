import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_json.dart';
import '../models/acp_recent_session.dart';
import '../models/acp_session_keys.dart';
import 'host_setup_checklist_service.dart';
import 'serial_task_queue.dart';
import 'settings_json_list.dart';
import 'settings_service.dart';

/// Persists non-content references to recently used ACP sessions and the last
/// selected session through [SettingsService].
///
/// This service only ever stores host/provider/bridge/session identifiers, an
/// optional title and working directory, the session's workspace choices
/// (local MCP server ids and additional directories), and activity
/// timestamps. It never
/// reads, logs, or persists prompts, messages, attachments, tool data, or
/// reasoning. Malformed storage is handled defensively and all mutations are
/// serialized so overlapping writes cannot drop one another's changes.
class AcpRecentSessionsService {
  /// Creates a recent-sessions service.
  AcpRecentSessionsService(
    this._settings, {
    int maxEntries = defaultMaxEntries,
    Future<void> Function(int hostId)? onFirstSession,
  }) : _maxEntries = maxEntries,
       _onFirstSession = onFirstSession;

  /// Default maximum number of retained recent-session references.
  static const defaultMaxEntries = 50;

  final SettingsService _settings;
  final int _maxEntries;
  final Future<void> Function(int hostId)? _onFirstSession;

  final _mutations = SerialTaskQueue();
  final _revision = ValueNotifier<int>(0);
  var _disposed = false;

  /// Bumps after every change to the stored recent sessions, so readers that
  /// cache the list (such as the setup checklist) know to read it again.
  ValueListenable<int> get revision => _revision;

  /// Releases the [revision] notifier. A write still in flight completes
  /// without notifying.
  void dispose() {
    _disposed = true;
    _revision.dispose();
  }

  /// Loads all persisted recent-session references, most recent first.
  ///
  /// Entries that fail to parse are skipped rather than surfaced as an error.
  Future<List<AcpRecentSessionRef>> list() async {
    final raw = await _settings.getString(SettingKeys.acpRecentSessions);
    return _decode(raw);
  }

  /// Inserts or updates [ref], moving it to the front and bounding the list.
  ///
  /// A reference with the same [AcpSessionKey] replaces the previous entry so
  /// updated titles and timestamps are retained without duplication.
  Future<void> record(AcpRecentSessionRef ref) => _mutations.run(() async {
    final mcpServerIds = ref.mcpServerIds;
    final safeRef = ref.copyWith(
      title: _bounded(ref.title, kAcpRecentTitleMaxCharacters),
      cwd: _bounded(ref.cwd, kAcpRecentCwdMaxCharacters),
      mcpServerIds: mcpServerIds == null
          ? null
          : AcpRecentSessionRef.boundedMcpServerIds(mcpServerIds),
      additionalDirectories: AcpRecentSessionRef.boundedAdditionalDirectories(
        ref.additionalDirectories,
      ),
    );
    final existing = await list();
    final deduped = existing
        .where((entry) => entry.key != safeRef.key)
        .toList(growable: true);
    final updated = <AcpRecentSessionRef>[safeRef, ...deduped];
    final bounded = updated.length > _maxEntries
        ? updated.sublist(0, _maxEntries)
        : updated;
    await _write(bounded);
    // A host's first chat can be launched and deleted without ever visiting
    // Connections. Remember the milestone independently of the bounded list.
    if (!existing.any((entry) => entry.hostId == ref.hostId)) {
      await _onFirstSession?.call(ref.hostId);
    }
  });

  /// Removes the reference identified by [key], if present.
  Future<void> remove(AcpSessionKey key) => _mutations.run(() async {
    final existing = await list();
    final updated = existing
        .where((entry) => entry.key != key)
        .toList(growable: false);
    if (updated.length == existing.length) return;
    await _write(updated);
  });

  /// Loads the last selected session key, or `null` when none is stored.
  Future<AcpSessionKey?> getLastSelected() async {
    final raw = await _settings.getString(SettingKeys.acpLastSelectedSession);
    return _decodeKey(raw);
  }

  /// Persists [key] as the last selected session, or clears it when `null`.
  Future<void> setLastSelected(AcpSessionKey? key) => _mutations.run(() async {
    if (key == null) {
      await _settings.delete(SettingKeys.acpLastSelectedSession);
      return;
    }
    await _settings.setString(
      SettingKeys.acpLastSelectedSession,
      jsonEncode(<String, Object?>{
        'hostId': key.hostId,
        'providerId': key.providerId,
        'bridgeId': key.bridgeId,
        'acpSessionId': key.acpSessionId,
      }),
    );
  });

  static String? _bounded(String? value, int maxCharacters) {
    if (value == null || value.length <= maxCharacters) return value;
    return value.substring(0, maxCharacters);
  }

  Future<void> _write(List<AcpRecentSessionRef> refs) async {
    if (refs.isEmpty) {
      await _settings.delete(SettingKeys.acpRecentSessions);
    } else {
      await _settings.setString(
        SettingKeys.acpRecentSessions,
        jsonEncode([for (final ref in refs) ref.toJson()]),
      );
    }
    if (!_disposed) _revision.value++;
  }

  List<AcpRecentSessionRef> _decode(String? raw) {
    final refs = <AcpRecentSessionRef>[];
    for (final item in decodeJsonList(raw)) {
      final ref = AcpRecentSessionRef.tryFromJson(item);
      if (ref != null) refs.add(ref);
      if (refs.length >= _maxEntries) break;
    }
    return List.unmodifiable(refs);
  }

  AcpSessionKey? _decodeKey(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final hostId = decoded['hostId'];
    final providerId = decoded['providerId'];
    final bridgeId = decoded['bridgeId'];
    final acpSessionId = decoded['acpSessionId'];
    if (hostId is! int ||
        providerId is! String ||
        providerId.isEmpty ||
        providerId.length > acpMaxIdentifierCharacters ||
        bridgeId is! String ||
        bridgeId.isEmpty ||
        bridgeId.length > acpMaxIdentifierCharacters ||
        acpSessionId is! String ||
        acpSessionId.isEmpty ||
        acpSessionId.length > acpMaxIdentifierCharacters) {
      return null;
    }
    return AcpSessionKey.of(
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    );
  }
}

/// Provider for [AcpRecentSessionsService].
final acpRecentSessionsServiceProvider = Provider<AcpRecentSessionsService>((
  ref,
) {
  final service = AcpRecentSessionsService(
    ref.watch(settingsServiceProvider),
    onFirstSession: (hostId) async {
      if (!ref.mounted) return;
      await ref.read(hostSetupChecklistStoreProvider).markDone(hostId, {
        HostSetupStep.agentSignIn,
      });
      if (ref.mounted) ref.invalidate(hostSetupChecklistStoreProvider);
    },
  );
  ref.onDispose(service.dispose);
  return service;
});
