import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/security/secret_encryption_service.dart';
import 'settings_service.dart';

/// Device-local instructions shared by agent sessions in one remote folder.
class AcpWorkspaceInstructionsStore {
  /// Creates the encrypted settings store.
  AcpWorkspaceInstructionsStore(this._settings, this._secrets);

  final SettingsService _settings;
  final SecretEncryptionService _secrets;

  String _key(int hostId, String cwd) =>
      '${SettingKeys.acpWorkspaceInstructionsPrefix}${jsonEncode([hostId, cwd])}';

  /// Reads the instructions for an absolute working directory.
  Future<String?> read(int hostId, String cwd) async {
    final encrypted = await _settings.getString(_key(hostId, cwd));
    if (encrypted == null) return null;
    return jsonDecode((await _secrets.decryptNullable(encrypted))!) as String;
  }

  /// Replaces the instructions, or clears them when text is null.
  Future<void> write(int hostId, String cwd, String? text) async {
    final key = _key(hostId, cwd);
    if (text == null) {
      await _settings.delete(key);
    } else {
      await _settings.setString(
        key,
        await _secrets.encryptRequired(jsonEncode(text)),
      );
    }
  }
}

/// Provides device-local workspace instructions.
final acpWorkspaceInstructionsProvider =
    Provider<AcpWorkspaceInstructionsStore>(
      (ref) => AcpWorkspaceInstructionsStore(
        ref.watch(settingsServiceProvider),
        ref.watch(secretEncryptionServiceProvider),
      ),
    );
