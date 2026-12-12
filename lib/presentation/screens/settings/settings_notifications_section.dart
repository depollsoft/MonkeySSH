import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../data/database/database.dart';
import '../../../data/repositories/host_repository.dart';
import '../../../domain/models/host_notifications.dart';
import '../../../domain/services/push/push_notification_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../widgets/host_notifications_section.dart';
import '../../widgets/push_notification_settings_section.dart';
import 'settings_components.dart';

final _notificationHostsProvider = StreamProvider.autoDispose<List<Host>>(
  (ref) => ref.watch(hostRepositoryProvider).watchHostMetadata(),
);

/// In-session alerts, saved host preferences and closed-app push.
class NotificationsSettingsBody extends ConsumerWidget {
  /// Creates a [NotificationsSettingsBody].
  const NotificationsSettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hosts = ref.watch(_notificationHostsProvider);
    final pushAvailable = ref.watch(pushNotificationsAvailableProvider);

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
        const SettingsSectionHeader(title: 'presets and temporary mute'),
        hosts.when(
          data: (hosts) => hosts.isEmpty
              ? const Text(
                  'Save a host to choose its alerts or mute it temporarily.',
                )
              : SettingsGroupCard(
                  children: [
                    for (final host in hosts)
                      _HostAlertTile(key: ValueKey(host.id), host: host),
                  ],
                ),
          loading: () => const LinearProgressIndicator(),
          error: (_, _) => const Text('Could not load host notifications.'),
        ),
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

class _HostAlertTile extends ConsumerWidget {
  const _HostAlertTile({required this.host, super.key});

  final Host host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = HostNotificationPrefs.fromHost(host);
    final until = ref.watch(activeHostMuteProvider(prefs.mutedUntilMs));
    return ExpansionTile(
      leading: Icon(
        until == null ? Icons.tune : Icons.notifications_paused_outlined,
      ),
      title: Text(host.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        until == null ? prefs.presetLabel : hostMuteLabel(context, until),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      children: [
        Text(
          'Applies to this host on this device. Agent alerts require MonkeyMux.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        HostAlertControls(
          prefs: prefs,
          onChanged: (next) => unawaited(_save(context, ref, prefs, next)),
        ),
      ],
    );
  }

  Future<void> _save(
    BuildContext context,
    WidgetRef ref,
    HostNotificationPrefs previous,
    HostNotificationPrefs next,
  ) async {
    if (previous == next) return;
    try {
      if (await ref
          .read(hostRepositoryProvider)
          .updateAlertPreferences(host.id, previous, next)) {
        return;
      }
    } on Object {
      // The watched host retains the last saved choices.
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save notification settings.')),
      );
    }
  }
}
