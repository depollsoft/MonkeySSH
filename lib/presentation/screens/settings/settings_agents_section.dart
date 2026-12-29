import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../domain/models/host_cli_launch_preferences.dart';
import '../../../domain/models/monetization.dart';
import '../../../domain/services/monetization_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../widgets/premium_access.dart';
import '../../widgets/premium_badge.dart';
import '../acp_custom_providers_screen.dart';
import '../acp_mcp_servers_screen.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// Agents category body: default agent window mode, update indicators,
/// custom ACP agents, and MCP servers.
class AgentsSettingsBody extends ConsumerWidget {
  /// Creates an [AgentsSettingsBody].
  const AgentsSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final agentWindowMode = ref.watch(
      agentWindowModePreferenceNotifierProvider,
    );
    final agentAccess =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final canManageAgents = agentAccess.allowsFeature(
      MonetizationFeature.agentManagement,
    );
    final agentUpdateNotifications = ref.watch(
      agentUpdateNotificationsNotifierProvider,
    );

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const SettingsSectionHeader(title: 'sessions', topPadding: 12),
        SettingsGroupCard(
          children: [
            ListTile(
              key: const ValueKey('settings-agent-window-mode'),
              leading: Icon(
                Icons.view_agenda_outlined,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: const Text('Agent window mode'),
              subtitle: Text(
                '${agentWindowMode.label}\n${agentWindowMode.explanation}',
                maxLines: 3,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              trailing: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: settingsSecondaryColor(context).withAlpha(180),
              ),
              onTap: () =>
                  _showAgentWindowModeDialog(context, ref, agentWindowMode),
            ).forSetting(SettingsControl.agentMode),
            SwitchListTile(
              key: const ValueKey('settings-agent-update-notifications'),
              secondary: Icon(
                Icons.system_update_alt_rounded,
                size: 22,
                color: settingsSecondaryColor(context),
              ),
              title: Row(
                children: [
                  const Expanded(child: Text('Agent update indicators')),
                  if (!canManageAgents) const PremiumBadge(),
                ],
              ),
              subtitle: Text(
                'Show a dot on the terminal menu when CLI updates are available',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: settingsSecondaryColor(context),
                ),
              ),
              value: canManageAgents && agentUpdateNotifications,
              onChanged: (value) async {
                if (!await requireMonetizationFeatureAccess(
                      context: context,
                      ref: ref,
                      feature: MonetizationFeature.agentManagement,
                    ) ||
                    !context.mounted) {
                  return;
                }
                await ref
                    .read(agentUpdateNotificationsNotifierProvider.notifier)
                    .setEnabled(enabled: value);
              },
            ).forSetting(SettingsControl.agentUpdates),
            SettingsSwitchRow(
              key: const ValueKey('settings-linked-artifact-pills'),
              provider: showLinkedArtifactPillsNotifierProvider,
              icon: Icons.link_rounded,
              title: 'Linked artifact pills',
              subtitle: 'Float PR, issue, and file pills at the top of chats and terminals',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.linkedArtifactPills),
          ],
        ),
        if (supportsChatEnterSends(theme.platform)) ...[
          const SettingsSectionHeader(title: 'native chat'),
          SettingsGroupCard(
            children: [
              SettingsSwitchRow(
                key: const ValueKey('settings-chat-enter-sends'),
                provider: chatEnterSendsNotifierProvider,
                icon: Icons.keyboard_return_rounded,
                title: 'Enter sends message',
                subtitle: theme.platform == TargetPlatform.macOS
                    ? 'Shift or Option + Enter adds a line; otherwise Enter '
                          'adds a line and ⌘ + Enter sends'
                    : 'Shift or Alt + Enter adds a line; otherwise Enter '
                          'adds a line and Ctrl + Enter sends',
                setEnabled: (notifier, {required enabled}) =>
                    notifier.setEnabled(enabled: enabled),
              ).forSetting(SettingsControl.chatEnterSends),
            ],
          ),
        ],
        const SettingsSectionHeader(title: 'extensions'),
        SettingsGroupCard(
          children: [
            const AcpCustomProvidersSettingsTile().forSetting(
              SettingsControl.customAgents,
            ),
            const AcpMcpServersSettingsTile().forSetting(
              SettingsControl.mcpServers,
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 16, 4, 0),
          child: Text(
            'Agent handoff and workspace orchestration run on the remote '
            'host and are configured per host when editing a host.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: settingsSecondaryColor(context),
            ),
          ),
        ),
      ],
    );
  }

  void _showAgentWindowModeDialog(
    BuildContext context,
    WidgetRef ref,
    AgentWindowModePreference current,
  ) => showSettingsChoiceDialog(
    context: context,
    title: 'Agent window mode',
    current: current,
    options: AgentWindowModePreference.values,
    label: (preference) => preference.label,
    subtitle: (preference) => preference.explanation,
    explanation: const Text(
      'Choose the default for agents that support both experiences. '
      'You can still pick a different mode from the window menu.',
    ),
    onSelected: ref
        .read(agentWindowModePreferenceNotifierProvider.notifier)
        .setPreference,
  );
}
