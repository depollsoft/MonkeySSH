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
    final theme = Theme.of(context);
    final usesMonkeyMux = sessionKind == HostSessionKind.monkeyMux;
    const capabilities =
        'Let agents use MCP to create, read, prompt, and close windows';
    const scope =
        'All workspaces on this remote account use the setting from the '
        'last device or app installation to connect.';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'agents',
          style: FluttyTheme.displayMono(
            fontSize: 15,
            color: theme.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Choose what agents can do in MonkeyMux workspaces.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        SwitchListTile(
          key: const ValueKey('host-agent-handoff'),
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.swap_horiz),
          title: const Row(
            children: [
              Flexible(child: Text('Agent handoff')),
              SizedBox(width: 8),
              SettingsValuePill(label: 'beta'),
            ],
          ),
          subtitle: const Text(
            'Let native chats delegate tasks to other agents on this host and '
            'start “Any agent” chats',
          ),
          value: features.agentHandoff,
          onChanged: (enabled) =>
              onChanged(features.copyWith(agentHandoff: enabled)),
        ),
        SwitchListTile(
          key: const ValueKey('host-agent-orchestrator'),
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.hub_outlined),
          title: const Text('Workspace orchestrator'),
          subtitle: const Text(
            capabilities,
            semanticsLabel: '$capabilities. $scope',
          ),
          value: features.agentOrchestrator,
          onChanged: (enabled) =>
              onChanged(features.copyWith(agentOrchestrator: enabled)),
        ),
        // Read the full-width note once, after the switch description.
        ExcludeSemantics(
          child: Text(
            scope,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        if (!usesMonkeyMux) ...[
          const SizedBox(height: 12),
          _AgentsMonkeyMuxNote(onUseMonkeyMux: onUseMonkeyMux),
        ],
      ],
    );
  }
}

class _AgentsMonkeyMuxNote extends StatelessWidget {
  const _AgentsMonkeyMuxNote({required this.onUseMonkeyMux});

  final VoidCallback? onUseMonkeyMux;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final onUse = onUseMonkeyMux;
    return DecoratedBox(
      key: const ValueKey('host-agents-monkeymux-note'),
      decoration: BoxDecoration(
        border: Border.all(color: colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 8, 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                Icons.view_carousel_outlined,
                size: 20,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 8),
                    child: Text(
                      'Agent handoff and workspace orchestration run through '
                      'MonkeyMux.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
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
                    )
                  else
                    const SizedBox(height: 8),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
