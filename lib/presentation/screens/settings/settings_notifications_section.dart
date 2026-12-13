import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/agent_live_activity.dart';
import '../../../app/app_metadata.dart';
import '../../../app/theme.dart';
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
    final liveAvailable =
        agentActivityTrial && defaultTargetPlatform == TargetPlatform.iOS
        ? ref.watch(liveActivitiesAvailableProvider).value
        : null;

    final autoLock =
        liveAvailable != null &&
        ref.watch(authStateProvider) == AuthState.unlocked &&
        ref.watch(autoLockTimeoutNotifierProvider) > 0;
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
                  subtitle: autoLock
                      ? 'Agent and request counts in the Dynamic Island'
                      : 'Agent and request counts on the Lock Screen and Dynamic Island',
                  setEnabled: (notifier, {required enabled}) =>
                      notifier.setEnabled(enabled: enabled),
                ),
            ],
          ),
          if (liveAvailable)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                FluttyTheme.spacingMd,
                FluttyTheme.spacingSm,
                FluttyTheme.spacingMd,
                0,
              ),
              child: Text(
                autoLock
                    ? 'Auto-lock hides counts when you leave MonkeySSH.'
                    : 'Updates pause when iOS suspends MonkeySSH. After 2 minutes '
                          'without an update, tap the activity to check Connections.',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: settingsSecondaryColor(context)),
              ),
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
