import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_json.dart';
import '../models/acp_recent_session.dart';
import '../models/acp_session_keys.dart';
import 'diagnostics_log_service.dart';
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
  Set<int> _rememberedHosts = <int>{};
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
    // Older builds kept recents without recording checklist completion.
    // Check the incoming host even if already present and preserve the last
    // evidence of a chat about to fall off the end of the list.
    await _rememberHost(ref.hostId);
    for (final evicted in updated.skip(bounded.length)) {
      await _rememberHost(evicted.hostId);
    }
    await _write(bounded);
  });

  /// Follows an exact restored chat without changing recency or replacing
  /// newer workspace settings already recorded for its new bridge.
  Future<void> moveToBridge(
    AcpSessionKey key,
    List<String> previousBridgeIds,
  ) => _mutations.run(() async {
    bool previous(AcpSessionKey candidate) =>
        candidate.hostId == key.hostId &&
        candidate.providerId == key.providerId &&
        candidate.acpSessionId == key.acpSessionId &&
        candidate.bridgeId != key.bridgeId &&
        previousBridgeIds.contains(candidate.bridgeId);
    final entries = await list();
    if (entries.any((entry) => previous(entry.key))) {
      var recorded = entries.any((entry) => entry.key == key);
      final moved = <AcpRecentSessionRef>[];
      for (final entry in entries) {
        if (!previous(entry.key)) {
          moved.add(entry);
        } else if (!recorded) {
          moved.add(entry.copyWith(bridgeId: key.bridgeId));
          recorded = true;
        }
      }
      await _write(moved);
    }
    final selected = await getLastSelected();
    if (selected != null && previous(selected)) await _writeSelected(key);
  });

  /// Removes the reference identified by [key], if present.
  Future<void> remove(AcpSessionKey key) => _mutations.run(() async {
    final existing = await list();
    final updated = existing
        .where((entry) => entry.key != key)
        .toList(growable: false);
    if (updated.length == existing.length) return;
    await _rememberHost(key.hostId);
    await _write(updated);
  });

  Future<void> _rememberHost(int hostId) async {
    final remember = _onFirstSession;
    if (remember == null || _rememberedHosts.contains(hostId)) return;
    final generation = _rememberedHosts;
    try {
      await remember(hostId);
      generation.add(hostId);
    } on Object catch (error) {
      // An optional milestone must not prevent saving or removing a chat.
      DiagnosticsLogService.instance.debug(
        'onboarding.checklist',
        'sign_in_save_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Loads the last selected session key, or `null` when none is stored.
  Future<AcpSessionKey?> getLastSelected() async {
    final raw = await _settings.getString(SettingKeys.acpLastSelectedSession);
    return _decodeKey(raw);
  }

  /// Persists [key] as the last selected session, or clears it when `null`.
  Future<void> setLastSelected(AcpSessionKey? key) =>
      _mutations.run(() => _writeSelected(key));

  Future<void> _writeSelected(AcpSessionKey? key) async {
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
  }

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
      final store = ref.read(hostSetupChecklistStoreProvider);
      final saved = await store.load();
      if (!ref.mounted ||
          (saved[hostId]?.done.contains(HostSetupStep.agentSignIn) ?? false)) {
        return;
      }
      await store.markDone(hostId, {HostSetupStep.agentSignIn});
      if (ref.mounted) ref.invalidate(hostSetupChecklistStoreProvider);
    },
  );
  // Import can replace the settings while the session manager stays alive.
  ref
    ..listen(
      settingsGenerationProvider,
      (_, _) => service._rememberedHosts = <int>{},
    )
    ..onDispose(service.dispose);
  return service;
});
