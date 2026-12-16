import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/host_agent_features.dart';
import '../../domain/models/host_notifications.dart';
import '../screens/settings/settings_components.dart';

/// The `agents` section of the host edit form.
///
/// Configures host-level MonkeyMux agent automation features: native chat
/// handoff and workspace orchestrator MCP tools.
class HostAgentFeaturesSection extends StatelessWidget {
  /// Creates the section.
  const HostAgentFeaturesSection({
    required this.sessionKind,
    required this.features,
    required this.onChanged,
    this.onUseMonkeyMux,
    super.key,
  });

  /// What the host opens after connecting.
  final HostSessionKind sessionKind;

  /// The agent feature flags being edited.
  final HostAgentFeatures features;

  /// Called with the updated flags.
  final ValueChanged<HostAgentFeatures> onChanged;

  /// Switches the form to MonkeyMux; null when the form cannot do that here.
  final VoidCallback? onUseMonkeyMux;

  @override
  Widget build(BuildContext context) {
    const capabilities =
        'Let agents use MonkeyMux MCP to create, read, prompt, and close windows.';
    const scope =
        'All workspaces on this remote account use the setting from the '
        'last device or app installation to connect.';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader(title: 'agents', topPadding: 0),
        ListTileTheme.merge(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingMd,
            vertical: FluttyTheme.spacingXs,
          ),
          titleAlignment: ListTileTitleAlignment.top,
          child: SettingsGroupCard(
            children: [
              SwitchListTile.adaptive(
                key: const ValueKey('host-agent-handoff'),
                title: const Wrap(
                  spacing: FluttyTheme.spacingSm,
                  runSpacing: FluttyTheme.spacingXs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('Agent handoff'),
                    SettingsValuePill(label: 'beta'),
                  ],
                ),
                subtitle: const Text(
                  'Let native chats delegate to other agents on this host '
                  'and start “Any agent” chats.',
                ),
                value: features.agentHandoff,
                onChanged: (enabled) =>
                    onChanged(features.copyWith(agentHandoff: enabled)),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SwitchListTile.adaptive(
                    key: const ValueKey('host-agent-orchestrator'),
                    title: const Text('Workspace orchestrator'),
                    subtitle: const Text(
                      capabilities,
                      semanticsLabel: '$capabilities $scope',
                    ),
                    value: features.agentOrchestrator,
                    onChanged: (enabled) => onChanged(
                      features.copyWith(agentOrchestrator: enabled),
                    ),
                  ),
                  // Announced once, as part of the switch's description.
                  const ExcludeSemantics(child: _WorkspaceScopeNote(scope)),
                ],
              ),
              if (sessionKind != HostSessionKind.monkeyMux)
                _AgentsMonkeyMuxNote(onUseMonkeyMux: onUseMonkeyMux),
            ],
          ),
        ),
      ],
    );
  }
}

class _WorkspaceScopeNote extends StatelessWidget {
  const _WorkspaceScopeNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final secondary = settingsSecondaryColor(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.devices_outlined, size: 18, color: secondary),
          const SizedBox(width: 12),
          Flexible(
            child: ConstrainedBox(
              // About 70 characters per line on the wide host form.
              constraints: const BoxConstraints(maxWidth: 460),
              child: Text(
                text,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(fontSize: 13, color: secondary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AgentsMonkeyMuxNote extends StatelessWidget {
  const _AgentsMonkeyMuxNote({required this.onUseMonkeyMux});

  final VoidCallback? onUseMonkeyMux;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onUse = onUseMonkeyMux;
    return Padding(
      key: const ValueKey('host-agents-monkeymux-note'),
      padding: EdgeInsets.fromLTRB(16, 12, 16, onUse == null ? 12 : 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Both features use MonkeyMux.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (onUse != null)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                key: const ValueKey('host-agents-use-monkeymux'),
                onPressed: onUse,
                child: const Text('Use MonkeyMux'),
              ),
            ),
        ],
      ),
    );
  }
}
