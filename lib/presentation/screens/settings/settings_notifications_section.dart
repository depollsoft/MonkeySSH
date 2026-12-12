import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/agent_live_activity.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/push/push_notification_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../widgets/push_notification_settings_section.dart';
import 'settings_components.dart';

/// Notifications category body: in-session terminal alerts and closed-app push
/// notifications.
class NotificationsSettingsBody extends ConsumerWidget {
  /// Creates a [NotificationsSettingsBody].
  const NotificationsSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pushAvailable = ref.watch(pushNotificationsAvailableProvider);
    final liveAvailable = defaultTargetPlatform == TargetPlatform.iOS
        ? ref.watch(liveActivitiesAvailableProvider).value
        : null;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const SettingsSectionHeader(title: 'in-session alerts', topPadding: 12),
        SettingsGroupCard(
          children: [
            SettingsSwitchRow(
              provider: bellSoundNotifierProvider,
              icon: Icons.notifications_outlined,
              title: 'Bell sound',
              subtitle: 'Play sound on terminal bell',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ),
            SettingsSwitchRow(
              provider: terminalNotificationsNotifierProvider,
              icon: Icons.notifications_active_outlined,
              title: 'Desktop notifications',
              subtitle:
                  'Let the remote shell post notifications (OSC 9/777/99)',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ),
          ],
        ),
        if (liveAvailable != null) ...[
          const SettingsSectionHeader(title: 'live activity'),
          SettingsGroupCard(
            children: [
              if (!liveAvailable)
                const ListTile(
                  leading: Icon(Icons.info_outline),
                  title: Text('Live Activities unavailable'),
                  subtitle: Text(
                    'Requires iOS 16.1 or later and Live Activities '
                    'enabled for MonkeySSH in iOS Settings.',
                  ),
                ),
              if (liveAvailable || ref.watch(agentLiveActivityEnabledProvider))
                SettingsSwitchRow(
                  provider: agentLiveActivityEnabledProvider,
                  icon: Icons.dynamic_feed_outlined,
                  title: 'Show agent activity',
                  subtitle:
                      ref.watch(authStateProvider) == AuthState.unlocked &&
                          ref.watch(autoLockTimeoutNotifierProvider) > 0
                      ? 'Show running agent and request counts in the Dynamic Island. '
                            'Auto-lock hides counts when you leave MonkeySSH.'
                      : 'Add running agent and request counts to the Lock Screen '
                            'and Dynamic Island. Updates may pause in the background.',
                  setEnabled: (notifier, {required enabled}) =>
                      notifier.setEnabled(enabled: enabled),
                ),
            ],
          ),
        ],
        if (pushAvailable) ...[
          const SettingsSectionHeader(title: 'background push'),
          const SettingsGroupCard(
            children: [PushNotificationSettingsSection(embedded: true)],
          ),
        ],
      ],
    );
  }
}
