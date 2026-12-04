import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/security/secret_encryption_service.dart';
import '../models/acp_protocol.dart';
import '../models/acp_session_workspace.dart';
import 'settings_service.dart';

/// Device-local instructions shared by agent sessions in one remote folder.
class AcpWorkspaceInstructionsStore {
  /// Creates the encrypted settings store.
  AcpWorkspaceInstructionsStore(this._settings, this._secrets);

  final SettingsService _settings;
  final SecretEncryptionService _secrets;

  String _key(int hostId, String cwd) =>
      '${SettingKeys.acpWorkspaceInstructionsPrefix}${jsonEncode([hostId, cwd])}';

  /// Reads the saved instruction text for an absolute working directory.
  Future<String?> read(int hostId, String cwd) async =>
      (await readEntry(hostId, cwd))?.text;

  /// Reads the saved instructions and mode for an absolute working directory.
  ///
  /// Legacy plain-string entries decode as [AcpSystemPromptMode.append].
  Future<AcpWorkspaceInstructions?> readEntry(int hostId, String cwd) async {
    final encrypted = await _settings.getString(_key(hostId, cwd));
    if (encrypted == null) return null;
    final decrypted = await _secrets.decryptNullable(encrypted);
    if (decrypted == null) return null;
    final decoded = jsonDecode(decrypted);
    if (decoded is String) {
      return AcpWorkspaceInstructions(text: decoded);
    }
    if (decoded is Map) {
      final text = decoded['text'];
      if (text is! String) return null;
      final rawMode = decoded['mode'];
      return AcpWorkspaceInstructions(
        text: text,
        mode: AcpSystemPromptMode.fromWire(rawMode is String ? rawMode : null),
      );
    }
    throw const FormatException('Invalid workspace instructions payload.');
  }

  /// Replaces the instructions, or clears them when [text] is null.
  Future<void> write(
    int hostId,
    String cwd,
    String? text, {
    AcpSystemPromptMode mode = AcpSystemPromptMode.append,
  }) async {
    final key = _key(hostId, cwd);
    if (text == null) {
      await _settings.delete(key);
    } else {
      final encoded = mode == AcpSystemPromptMode.append
          ? jsonEncode(text)
          : jsonEncode(<String, Object?>{'text': text, 'mode': mode.wireValue});
      await _settings.setString(key, await _secrets.encryptRequired(encoded));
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
