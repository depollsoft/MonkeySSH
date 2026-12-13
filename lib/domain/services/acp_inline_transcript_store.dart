/// Device-local, encrypted history of terminal runs in native chats.
library;

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/security/secret_encryption_service.dart';
import '../models/acp_session_keys.dart';
import 'diagnostics_log_service.dart';
import 'serial_task_queue.dart';
import 'settings_service.dart';

/// Most commands retained in one conversation.
const kAcpInlineTranscriptLimit = 20;

/// Each run has its own row so a checkpoint doesn't rewrite old scrollback.
/// A provider session can return on a different bridge after window recovery.
/// Until setup assigns an id, the registry keeps the run in memory.
class AcpInlineTranscriptStore {
  /// Creates an encrypted transcript store.
  AcpInlineTranscriptStore(this._settings, this._secrets);

  final SettingsService _settings;
  final SecretEncryptionService _secrets;
  final _queue = SerialTaskQueue();
  final _forgottenHosts = <int>{};
  static const _prefix = SettingKeys.acpInlineTranscriptPrefix;
  static const _maxRuns = 200;

  String _sessionPrefix(AcpSessionKey key) =>
      '$_prefix${jsonEncode([key.hostId, key.providerId, key.acpSessionId])}:';

  /// Reads this session's runs in launch order, skipping damaged records.
  Future<List<Map<String, Object?>>> read(AcpSessionKey key) =>
      _queue.run(() async {
        final result = <Map<String, Object?>>[];
        if (key.acpSessionId.isEmpty || _forgottenHosts.contains(key.hostId)) {
          return result;
        }
        try {
          final prefix = _sessionPrefix(key);
          final rows = await _settings.getStringsWithPrefix(prefix);
          for (final id in rows.keys.toList()..sort()) {
            try {
              final text = await _secrets.decryptNullable(rows[id]);
              if (text == null) continue;
              final decoded = jsonDecode(text);
              if (decoded is Map<String, Object?> && decoded['key'] == id) {
                result.add(decoded);
              }
            } on FormatException {
              // A corrupt record must not hide the rest of the window.
              continue;
            }
          }
        } on Object catch (error) {
          _warn(error);
        }
        return result;
      });

  /// Saves a bounded, rendered text snapshot. Never falls back to plaintext.
  Future<void> save(AcpSessionKey key, String id, Map<String, Object?> data) =>
      _queue.run(() async {
        if (key.acpSessionId.isEmpty || _forgottenHosts.contains(key.hostId)) {
          return;
        }
        try {
          final prefix = _sessionPrefix(key);
          final row = '$prefix$id';
          final encrypted = await _secrets.encryptRequired(
            jsonEncode({...data, 'key': row}),
          );
          // IDs sort by launch time. Bound both a single busy session and
          // total disk usage without reading other conversations' contents.
          final keys = await _settings.getKeysWithPrefix(_prefix);
          if (!keys.contains(row)) keys.add(row);
          keys.sort(
            (a, b) => b
                .substring(b.lastIndexOf(':'))
                .compareTo(a.substring(a.lastIndexOf(':'))),
          );
          final expired = keys
              .where((k) => k.startsWith(prefix))
              .skip(kAcpInlineTranscriptLimit)
              .toSet();
          expired.addAll(
            keys.where((k) => !expired.contains(k)).skip(_maxRuns).toList(),
          );
          if (_forgottenHosts.contains(key.hostId)) return;
          await _settings.setStrings({
            row: encrypted,
            for (final old in expired) old: null,
          });
        } on Object catch (error) {
          _warn(error);
        }
      });

  /// Discards any checkpoint racing the deletion of this saved host.
  Future<void> forgetHost(int hostId) {
    _forgottenHosts.add(hostId);
    return _deletePrefix('$_prefix[$hostId,');
  }

  /// Erases this conversation's encrypted runs after session deletion.
  Future<void> forgetSession(AcpSessionKey key) =>
      _deletePrefix(_sessionPrefix(key));

  Future<void> _deletePrefix(String prefix) => _queue.run(() async {
    try {
      final keys = await _settings.getKeysWithPrefix(prefix);
      if (keys.isNotEmpty) {
        await _settings.setStrings({for (final key in keys) key: null});
      }
    } on Object catch (error) {
      _warn(error);
    }
  });

  void _warn(Object error) => DiagnosticsLogService.instance.warning(
    'acp.inline_terminal',
    'storage_failed',
    fields: {'errorType': error.runtimeType},
  );
}

/// Encrypted history shared across chat screens and registry lifetimes.
final acpInlineTranscriptStoreProvider = Provider<AcpInlineTranscriptStore>(
  (ref) => AcpInlineTranscriptStore(
    ref.watch(settingsServiceProvider),
    ref.watch(secretEncryptionServiceProvider),
  ),
);
