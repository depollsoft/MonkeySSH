import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/agent_catalog.dart';
import '../../domain/services/settings_service.dart';

/// Visibility belongs to the saved host, independent of SSH connections and
/// of the remote installation cache. A CLI and its adapter share one identity.
final hiddenAgentToolsProvider =
    AsyncNotifierProvider.family<
      HiddenAgentToolsNotifier,
      Set<AgentLaunchTool>,
      int
    >(HiddenAgentToolsNotifier.new);

/// Stores each host's hidden agents by their persisted tool names.
class HiddenAgentToolsNotifier extends AsyncNotifier<Set<AgentLaunchTool>> {
  /// Creates the visibility preferences for a saved host.
  HiddenAgentToolsNotifier(this._hostId);

  final int _hostId;

  Set<String> _names(Map<String, dynamic>? saved) {
    final names = saved?[_hostId.toString()];
    return names is List ? names.whereType<String>().toSet() : {};
  }

  Set<AgentLaunchTool> _tools(Set<String> names) =>
      Set.unmodifiable(names.map(agentLaunchToolFromStorageName).nonNulls);

  @override
  Future<Set<AgentLaunchTool>> build() async {
    ref.watch(settingsGenerationProvider);
    final settings = ref.watch(settingsServiceProvider);
    try {
      return _tools(
        _names(await settings.getJson(SettingKeys.hiddenAgentTools)),
      );
    } on Object {
      // An unreadable local preference must not block opening a window.
      return const {};
    }
  }

  /// Changes just this tool, preserving concurrent edits and unknown names.
  Future<void> setHidden(AgentLaunchTool tool, {required bool hidden}) async {
    final settings = ref.read(settingsServiceProvider);
    late Set<String> names;
    await settings.updateJson(SettingKeys.hiddenAgentTools, (current) {
      final saved = current ?? {};
      names = _names(saved);
      if (hidden) {
        names.add(tool.name);
      } else {
        names.remove(tool.name);
      }
      if (names.isEmpty) {
        saved.remove(_hostId.toString());
      } else {
        saved[_hostId.toString()] = names.toList();
      }
      return saved.isEmpty ? null : saved;
    });
    if (ref.mounted) state = AsyncData(_tools(names));
  }
}
