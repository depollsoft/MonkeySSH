import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/agent_live_activity.dart';
import '../../../app/theme.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/push/push_notification_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../widgets/push_notification_settings_section.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// In-session alerts, the iOS Live Activity and closed-app push notifications.
class NotificationsSettingsBody extends ConsumerWidget {
  /// Creates a [NotificationsSettingsBody].
  const NotificationsSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pushAvailable = ref.watch(pushNotificationsAvailableProvider);
    final liveAvailable = defaultTargetPlatform == TargetPlatform.iOS
        ? ref.watch(liveActivitiesAvailableProvider).value
        : null;

    final autoLock =
        liveAvailable != null &&
        ref.watch(authStateProvider) == AuthState.unlocked &&
        ref.watch(autoLockTimeoutNotifierProvider) > 0;
    return SettingsDetailList(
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
            ).forSetting(SettingsControl.bell),
            SettingsSwitchRow(
              provider: terminalNotificationsNotifierProvider,
              icon: Icons.notifications_active_outlined,
              title: 'Desktop notifications',
              subtitle:
                  'Let the remote shell post notifications (OSC 9/777/99)',
              setEnabled: (notifier, {required enabled}) =>
                  notifier.setEnabled(enabled: enabled),
            ).forSetting(SettingsControl.desktopNotifications),
          ],
        ),
        if (liveAvailable != null) ...[
          const SettingsSectionHeader(title: 'live activity'),
          SettingsGroupCard(
            children: [
              // Keep opt-out reachable if iOS disabled Live Activities
              // after the user enabled counts on this device.
              if (liveAvailable || ref.watch(agentLiveActivityEnabledProvider))
                SettingsSwitchRow(
                  provider: agentLiveActivityEnabledProvider,
                  icon: Icons.dynamic_feed_outlined,
                  title: 'Show agent activity',
                  subtitle: !liveAvailable
                      ? 'Live Activities unavailable'
                      : autoLock
                      ? 'Agent and request counts in the Dynamic Island'
                      : 'Agent and request counts on the Lock Screen and Dynamic Island',
                  setEnabled: (notifier, {required enabled}) =>
                      notifier.setEnabled(enabled: enabled),
                ).forSetting(SettingsControl.agentActivity)
              else
                ListTile(
                  leading: Icon(
                    Icons.info_outline,
                    size: 22,
                    color: settingsSecondaryColor(context),
                  ),
                  title: const Text('Live Activities unavailable'),
                ).forSetting(SettingsControl.agentActivity),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingXs,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingXs,
              0,
            ),
            child: Text(
              !liveAvailable
                  ? 'Requires iOS 16.1 or later. Enable Live Activities for MonkeySSH in iOS Settings.'
                  : autoLock
                  ? 'Auto-lock hides counts when you leave MonkeySSH.'
                  : 'Updates pause when iOS suspends MonkeySSH. After 2 minutes '
                        'without an update, tap to check Connections.',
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
