import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_agent_config_preferences.dart';
import '../models/acp_permission_policy.dart';
import 'serial_task_queue.dart';
import 'settings_service.dart';

/// Persists remembered native-chat config choices per saved host and ACP agent.
///
/// Stored in [SettingsService] under [SettingKeys.acpAgentConfig] as a JSON
/// object keyed by `hostId.toString()` → `providerId` →
/// [AcpAgentConfigPreferences] JSON, so offline migration transfers remap and
/// merge it automatically alongside other host-scoped settings.
class AcpAgentConfigStore {
  /// Creates an [AcpAgentConfigStore].
  AcpAgentConfigStore(this._settings);

  final SettingsService _settings;
  final _mutations = SerialTaskQueue();

  /// Loads the remembered configuration for [providerId] on [hostId].
  Future<AcpAgentConfigPreferences> read(int hostId, String providerId) async {
    final normalizedProvider = providerId.trim();
    if (normalizedProvider.isEmpty) return AcpAgentConfigPreferences.empty;
    final allHosts = await _settings.getJson(SettingKeys.acpAgentConfig);
    final hostEntry = allHosts?[hostId.toString()];
    if (hostEntry is! Map) return AcpAgentConfigPreferences.empty;
    return AcpAgentConfigPreferences.fromJson(hostEntry[normalizedProvider]);
  }

  /// Loads all remembered agent configurations for [hostId], keyed by provider.
  Future<Map<String, AcpAgentConfigPreferences>> readForHost(int hostId) async {
    final allHosts = await _settings.getJson(SettingKeys.acpAgentConfig);
    final hostEntry = allHosts?[hostId.toString()];
    if (hostEntry is! Map) return const <String, AcpAgentConfigPreferences>{};
    final result = <String, AcpAgentConfigPreferences>{};
    for (final entry in hostEntry.entries) {
      final providerId = entry.key;
      if (providerId is! String || providerId.trim().isEmpty) continue;
      final prefs = AcpAgentConfigPreferences.fromJson(entry.value);
      if (!prefs.isEmpty) {
        result[providerId] = prefs;
      }
    }
    return Map<String, AcpAgentConfigPreferences>.unmodifiable(result);
  }

  /// Records a single generic config option choice for [providerId] on [hostId].
  Future<void> saveConfigOption(
    int hostId,
    String providerId, {
    required String configId,
    required Object value,
    List<String>? optionOrder,
    bool? isPermissionOption,
  }) => _updateProvider(
    hostId,
    providerId,
    (current) => current.withConfigOption(
      configId,
      value,
      optionOrder: optionOrder,
      isPermissionOption: isPermissionOption,
    ),
  );

  /// Records multiple generic config option choices for [providerId] on
  /// [hostId].
  Future<void> saveConfigOptions(
    int hostId,
    String providerId,
    Map<String, Object> values, {
    List<String>? optionOrder,
    Set<String>? permissionOptionIds,
    Set<String>? nonPermissionOptionIds,
  }) {
    if (values.isEmpty) return Future<void>.value();
    return _updateProvider(
      hostId,
      providerId,
      (current) => current.withConfigOptions(
        values,
        optionOrder: optionOrder,
        permissionOptionIds: permissionOptionIds,
        nonPermissionOptionIds: nonPermissionOptionIds,
      ),
    );
  }

  /// Records the legacy `session/set_model` choice for [providerId] on [hostId].
  Future<void> saveLegacyModel(int hostId, String providerId, String modelId) =>
      _updateProvider(
        hostId,
        providerId,
        (current) => current.withLegacyModel(modelId),
      );

  /// Records the legacy `session/set_mode` choice for [providerId] on [hostId].
  Future<void> saveLegacyMode(int hostId, String providerId, String modeId) =>
      _updateProvider(
        hostId,
        providerId,
        (current) => current.withLegacyMode(modeId),
      );

  /// Records MonkeySSH's local permission policy for [providerId] on [hostId].
  Future<void> savePermissionPolicy(
    int hostId,
    String providerId,
    AcpPermissionPolicy policy,
  ) => _updateProvider(
    hostId,
    providerId,
    (current) => current.withPermissionPolicy(policy),
  );

  /// Copies every remembered agent configuration from [sourceHostId] to
  /// [targetHostId].
  ///
  /// Calls [SettingsService.updateJson] directly without waiting on the store's
  /// mutation queue so callers running inside an open database transaction
  /// (such as host duplication) cannot deadlock with an in-flight save.
  Future<void> copyHost(int sourceHostId, int targetHostId) async {
    if (sourceHostId == targetHostId) return;
    await _settings.updateJson(SettingKeys.acpAgentConfig, (current) {
      if (current == null) return null;
      final source = current[sourceHostId.toString()];
      if (source is! Map) return current;
      final copied = <String, dynamic>{};
      for (final entry in source.entries) {
        final providerId = entry.key;
        if (providerId is! String || providerId.trim().isEmpty) continue;
        final prefs = AcpAgentConfigPreferences.fromJson(entry.value);
        if (!prefs.isEmpty) {
          copied[providerId] = prefs.toJson();
        }
      }
      if (copied.isEmpty) return current;
      return <String, dynamic>{...current, targetHostId.toString(): copied};
    });
  }

  /// Deletes all remembered agent configurations for [hostId].
  Future<void> deleteForHost(int hostId) => _mutations.run(
    () => _settings.updateJson(SettingKeys.acpAgentConfig, (current) {
      if (current == null) return null;
      final next = <String, dynamic>{...current}..remove(hostId.toString());
      return next.isEmpty ? null : next;
    }),
  );

  Future<void> _updateProvider(
    int hostId,
    String providerId,
    AcpAgentConfigPreferences Function(AcpAgentConfigPreferences current)
    update,
  ) {
    final normalizedProvider = providerId.trim();
    if (normalizedProvider.isEmpty) return Future<void>.value();
    return _mutations.run(
      () => _settings.updateJson(SettingKeys.acpAgentConfig, (current) {
        final root = <String, dynamic>{...?current};
        final hostKey = hostId.toString();
        final rawHost = root[hostKey];
        final hostMap = rawHost is Map
            ? Map<String, dynamic>.from(rawHost)
            : <String, dynamic>{};
        final existing = AcpAgentConfigPreferences.fromJson(
          hostMap[normalizedProvider],
        );
        final updated = update(existing);
        if (updated.isEmpty) {
          hostMap.remove(normalizedProvider);
        } else {
          hostMap[normalizedProvider] = updated.toJson();
        }
        if (hostMap.isEmpty) {
          root.remove(hostKey);
        } else {
          root[hostKey] = hostMap;
        }
        return root.isEmpty ? null : root;
      }),
    );
  }
}

/// Provider for [AcpAgentConfigStore].
final acpAgentConfigStoreProvider = Provider<AcpAgentConfigStore>(
  (ref) => AcpAgentConfigStore(ref.watch(settingsServiceProvider)),
);
