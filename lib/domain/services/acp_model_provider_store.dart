import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/security/secret_encryption_service.dart';
import '../models/acp_json.dart';
import '../models/acp_mcp_server.dart';
import '../models/acp_model_provider_override.dart';
import 'acp_client.dart';
import 'acp_json_rpc_connection.dart';
import 'diagnostics_log_service.dart';
import 'serial_task_queue.dart';
import 'settings_json_list.dart';
import 'settings_service.dart';

/// How long the agent may take to apply one provider setting. Claude and
/// Codex list the gateway's models while they do.
const acpModelProviderRequestTimeout = Duration(seconds: 30);

/// A model provider setting was invalid, or the agent refused it.
final class AcpModelProviderException implements Exception {
  /// Creates a failure with a short user-facing [message], which never
  /// contains a URL or a header value.
  const AcpModelProviderException(this.message);

  /// Short user-facing reason.
  final String message;

  @override
  String toString() => 'AcpModelProviderException($message)';
}

/// Saves model provider settings per host and agent.
///
/// Follows the MCP server store: rows are JSON in [SettingsService], and
/// each header value is encrypted with [SecretEncryptionService] (a key in
/// the platform keychain or keystore). Provider ids, API types, and base
/// URLs are stored as plain configuration. Nothing here is logged.
class AcpModelProviderStore {
  /// Creates the store.
  AcpModelProviderStore(this._settings, this._encryption);

  final SettingsService _settings;
  final SecretEncryptionService _encryption;
  final _mutations = SerialTaskQueue();

  String _key(int hostId, String agentId) =>
      '${SettingKeys.acpModelProvidersPrefix}${jsonEncode([hostId, agentId])}';

  /// Loads the settings saved for [agentId] on [hostId], in saved order.
  ///
  /// Malformed rows are skipped. A setting whose header value cannot be
  /// decrypted (for example after a restore onto another device) comes back
  /// with that value empty and [AcpModelProviderOverride.hasUnreadableSecrets].
  /// With [strict], a corrupt saved route must not be mistaken for no route.
  Future<List<AcpModelProviderOverride>> read(
    int hostId,
    String agentId, {
    bool strict = false,
  }) async {
    final overrides = <AcpModelProviderOverride>[];
    final seen = <String>{};
    final raw = await _settings.getString(_key(hostId, agentId));
    if (raw == null) return const [];
    final entries = strict
        ? (jsonDecode(raw) as List).cast<AcpJsonMap>()
        : _decodeRaw(raw);
    if (strict && entries.length > kAcpModelProviderMaxOverrides) {
      throw const AcpModelProviderException('Too many saved providers.');
    }
    for (final entry in entries) {
      final override = await _decodeEntry(entry);
      if (override == null || !seen.add(override.providerId)) {
        if (strict) {
          throw const AcpModelProviderException('Invalid saved provider.');
        }
        continue;
      }
      if (strict && !override.disabled) {
        final headers = entry['headers'];
        if (headers is! List ||
            headers.length != override.headers.length ||
            AcpModelProviderValidation.override(override) != null) {
          throw const AcpModelProviderException(
            'Invalid saved provider settings.',
          );
        }
      }
      overrides.add(override);
      if (overrides.length >= kAcpModelProviderMaxOverrides) break;
    }
    return List<AcpModelProviderOverride>.unmodifiable(overrides);
  }

  /// Saves [override], replacing any earlier setting for its provider.
  ///
  /// Throws [AcpModelProviderException] when it is invalid.
  Future<void> save(
    int hostId,
    String agentId,
    AcpModelProviderOverride override,
  ) {
    final error = AcpModelProviderValidation.override(override);
    if (error != null) {
      return Future.error(AcpModelProviderException(error));
    }
    return _mutations.run(() async {
      final key = _key(hostId, agentId);
      final entries = _decodeRaw(await _settings.getString(key));
      final encoded = await _encode(override);
      final index = entries.indexWhere(
        (entry) => entry['providerId'] == override.providerId,
      );
      if (index >= 0) {
        entries[index] = encoded;
      } else {
        if (entries.length >= kAcpModelProviderMaxOverrides) {
          throw const AcpModelProviderException(
            'Too many saved providers for this agent.',
          );
        }
        entries.add(encoded);
      }
      await _settings.setString(key, jsonEncode(entries));
    });
  }

  /// Forgets the saved setting for [providerId], if any.
  Future<void> remove(int hostId, String agentId, String providerId) =>
      _mutations.run(() async {
        final key = _key(hostId, agentId);
        final entries = _decodeRaw(await _settings.getString(key));
        final before = entries.length;
        entries.removeWhere((entry) => entry['providerId'] == providerId);
        if (entries.length == before) return;
        if (entries.isEmpty) {
          await _settings.delete(key);
        } else {
          await _settings.setString(key, jsonEncode(entries));
        }
      });

  Future<AcpJsonMap> _encode(AcpModelProviderOverride override) async =>
      <String, Object?>{
        'providerId': override.providerId,
        if (override.disabled)
          'disabled': true
        else ...<String, Object?>{
          'apiType': override.apiType.trim(),
          'baseUrl': override.baseUrl.trim(),
          'headers': [
            for (final header in override.headers)
              <String, Object?>{
                'name': header.name.trim(),
                'value': await _encryption.encryptRequired(header.value),
              },
          ],
        },
      };

  Future<AcpModelProviderOverride?> _decodeEntry(AcpJsonMap entry) async {
    final providerId = _string(entry['providerId']);
    if (providerId == null ||
        providerId.isEmpty ||
        providerId.length > acpMaxIdentifierCharacters) {
      return null;
    }
    if (entry['disabled'] == true) {
      return AcpModelProviderOverride.disabled(providerId);
    }
    final apiType = _string(entry['apiType']) ?? '';
    final baseUrl = _string(entry['baseUrl']) ?? '';
    if (apiType.isEmpty || baseUrl.isEmpty) return null;
    var unreadable = false;
    final headers = <AcpMcpNameValue>[];
    final rawHeaders = entry['headers'];
    if (rawHeaders is List) {
      for (final item in rawHeaders.take(kAcpModelProviderMaxHeaders)) {
        if (item is! Map) continue;
        final name = _string(item['name']);
        if (name == null || name.isEmpty) continue;
        final stored = _string(item['value']) ?? '';
        var plain = '';
        if (stored.isNotEmpty) {
          try {
            plain = await _encryption.decryptNullable(stored) ?? '';
          } on Object {
            unreadable = true;
          }
        }
        headers.add(AcpMcpNameValue(name: name, value: plain));
      }
    }
    return AcpModelProviderOverride.route(
      providerId: providerId,
      apiType: apiType,
      baseUrl: baseUrl,
      headers: headers,
      hasUnreadableSecrets: unreadable,
    );
  }

  List<AcpJsonMap> _decodeRaw(String? raw) => <AcpJsonMap>[
    for (final item in decodeJsonList(raw))
      if (item is Map) item.cast<String, Object?>(),
  ];

  static String? _string(Object? value) => value is String ? value : null;
}

/// Sends the settings saved for [agentId] on [hostId] to a newly started
/// agent process through [client], before any session starts.
///
/// Returns the number of settings that could not be applied. With
/// [requireSavedRouting], failure to read settings also counts as a failure,
/// and an agent without provider support must have no saved overrides.
/// Ordinary launches keep their best-effort behavior.
Future<int> applySavedAcpModelProviders({
  required AcpModelProviderStore store,
  required AcpClient client,
  required int hostId,
  required String agentId,
  required DiagnosticsLogger diagnostics,
  bool Function()? cancelled,
  bool requireSavedRouting = false,
}) async {
  final supportsProviders =
      client.initialization?.agentCapabilities.providers ?? false;
  if (cancelled?.call() == true ||
      (!supportsProviders && !requireSavedRouting)) {
    return 0;
  }
  List<AcpModelProviderOverride> overrides;
  try {
    overrides = await store.read(hostId, agentId, strict: requireSavedRouting);
  } on Object catch (error) {
    diagnostics.warning(
      'acp.providers',
      'saved_read_failed',
      fields: {'errorType': error.runtimeType},
    );
    return requireSavedRouting ? 1 : 0;
  }
  if (!supportsProviders) return overrides.length;
  var failed = 0;
  var applied = 0;
  for (final override in overrides) {
    // The app may lock during the read or a preceding provider request.
    if (cancelled?.call() == true) break;
    if (override.hasUnreadableSecrets) {
      failed++;
      continue;
    }
    try {
      if (override.disabled) {
        await client.disableProvider(
          override.providerId,
          timeout: acpModelProviderRequestTimeout,
        );
      } else {
        await client.setProvider(
          providerId: override.providerId,
          apiType: override.apiType,
          baseUrl: override.baseUrl,
          headers: override.headerMap,
          timeout: acpModelProviderRequestTimeout,
        );
      }
      applied++;
    } on Object catch (error) {
      failed++;
      diagnostics.warning(
        'acp.providers',
        'saved_apply_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
    }
  }
  if (overrides.isNotEmpty) {
    diagnostics.info(
      'acp.providers',
      'saved_applied',
      fields: {'applied': applied, 'failed': failed},
    );
  }
  return failed;
}

/// Provider for [AcpModelProviderStore].
final acpModelProviderStoreProvider = Provider<AcpModelProviderStore>(
  (ref) => AcpModelProviderStore(
    ref.watch(settingsServiceProvider),
    ref.watch(secretEncryptionServiceProvider),
  ),
);
