import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../data/database/database.dart';
import '../../../data/repositories/host_repository.dart';
import '../../../domain/models/host_notifications.dart';
import '../../../domain/models/remote_multiplexer.dart';
import '../../../domain/services/push/push_notification_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../providers/host_row_providers.dart';
import '../../widgets/host_notifications_section.dart';
import '../../widgets/push_notification_settings_section.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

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

    // The test action above the search target appears once hosts load.
    // Position the result only after that section has its final height.
    const alertHeader = SettingsSectionHeader(title: 'alerts by host');
    final ready =
        !pushAvailable ||
        (!hosts.isLoading &&
            ref.watch(
              pushNotificationControllerProvider.select((push) => push.loaded),
            ));

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      cardRows:
          hosts.whenOrNull(
            data: (hosts) => [
              for (final host in hosts)
                _HostAlertTile(key: ValueKey(host.id), host: host),
            ],
          ) ??
          const [],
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
        if (pushAvailable)
          PushNotificationSettingsSection(
            // While metadata loads, reserve the group for the host editor.
            // If it has no rows, the shared section can still supply choices.
            groupedHosts: hosts.hasError || hosts.value?.isEmpty == true
                ? null
                : hosts,
          ),
        if (ready)
          alertHeader.forSetting(SettingsControl.hostAlerts)
        else
          alertHeader,
        ?hosts.when(
          data: (hosts) => hosts.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    'Save a host to choose its alerts or mute it temporarily.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                )
              : null,
          loading: () => const LinearProgressIndicator(),
          error: (_, _) => SettingsGroupCard(
            children: [
              ListTile(
                leading: const Icon(Icons.refresh, size: 22),
                title: const Text('Could not load host alerts'),
                subtitle: const Text('Tap to try again'),
                onTap: () => ref.invalidate(_notificationHostsProvider),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _HostAlertTile extends ConsumerStatefulWidget {
  const _HostAlertTile({required this.host, super.key});

  final Host host;

  @override
  ConsumerState<_HostAlertTile> createState() => _HostAlertTileState();
}

class _HostAlertTileState extends ConsumerState<_HostAlertTile>
    with AutomaticKeepAliveClientMixin {
  Host get host => widget.host;

  bool _expanded = false;

  /// Changes that are being saved. The row has to be there when one fails.
  int _saving = 0;

  // A host stays open, and can still be undone, while it is scrolled away.
  @override
  bool get wantKeepAlive => _expanded || _undo != null || _saving > 0;

  Future<void> _keptAlive(Future<void> Function() save) async {
    _saving++;
    updateKeepAlive();
    try {
      await save();
    } finally {
      _saving--;
      if (mounted) updateKeepAlive();
    }
  }

  // One local action per host. Preset changes replace it instead of queuing
  // indistinguishable Undo actions behind other hosts or agent requests.
  ({HostNotificationPrefs before, HostNotificationPreset? after})? _undo;

  // Use the configured launch preset directly. Tools such as OpenClaw
  // can open a workspace without advertising discoverable sessions.
  HostSessionKind _sessionKind() {
    final presetKind = ref.watch(
      agentLaunchPresetMapProvider.select((presets) {
        final preset = presets.value?[host.id.toString()];
        if (preset == null) return null;
        if (!preset.usesMuxSession) return HostSessionKind.shell;
        return preset.usesTmuxSession
            ? HostSessionKind.tmux
            : HostSessionKind.monkeyMux;
      }),
    );
    if (presetKind != null) return presetKind;
    if (host.tmuxSessionName?.trim().isNotEmpty != true) {
      return HostSessionKind.shell;
    }
    final backend = resolveRemoteMuxBackendForStartup(
      storedBackend: host.remoteMuxBackend,
      tmuxExtraFlags: host.tmuxExtraFlags,
    );
    return backend == RemoteMuxBackend.tmux
        ? HostSessionKind.tmux
        : HostSessionKind.monkeyMux;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final undo = _undo;
    final sessionKind = _sessionKind();
    final prefs = HostNotificationPrefs.fromHost(host);
    final desktop = ref.watch(terminalNotificationsNotifierProvider);
    final summary = switch (sessionKind) {
      HostSessionKind.monkeyMux => prefs.presetLabel,
      HostSessionKind.tmux when prefs.windowAlerts =>
        prefs.shellNotifications && desktop
            ? 'Window and shell alerts'
            : 'Window alerts',
      _ when !prefs.shellNotifications => 'Off',
      _ => desktop ? 'Shell notifications' : 'Desktop notifications off',
    };
    final until = ref.watch(activeHostMuteProvider(prefs.mutedUntilMs));
    final push = ref.watch(pushNotificationsAvailableProvider)
        ? ref.watch(pushNotificationControllerProvider)
        : null;
    final selected =
        push?.isHostSelected(host.id, pushWhenClosed: prefs.pushWhenClosed) ??
        false;
    final muted = until == null ? null : hostMuteLabel(context, until);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ExpansionTile(
      leading: Icon(
        until == null
            ? Icons.dns_outlined
            : Icons.notifications_paused_outlined,
        size: 22,
        color: settingsSecondaryColor(context),
      ),
      onExpansionChanged: (expanded) {
        _expanded = expanded;
        updateKeepAlive();
      },
      shape: const Border(),
      collapsedShape: const Border(),
      textColor: scheme.onSurface,
      iconColor: scheme.onSurfaceVariant,
      title: Text(
        host.label,
        style: FluttyTheme.itemTitle(
          theme,
          fontSize: 15,
          background: scheme.surfaceContainerHighest,
        ),
      ),
      subtitle: Text(
        muted ?? summary,
        style: theme.textTheme.bodyMedium?.copyWith(fontSize: 13),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      children: [
        HostAlertControls(
          prefs: prefs,
          sessionKind: sessionKind,
          hostId: host.id,
          hostLabel: host.label,
          onChanged: (edit) => unawaited(_save(edit)),
          onUndo: undo != null && undo.after == prefs.preset
              ? () => unawaited(
                  _save((current) {
                    if (_undo != undo || current.preset != undo.after) {
                      return current;
                    }
                    var restored = current;
                    for (final kind in HostNotificationKind.values) {
                      restored = restored.withKind(
                        kind,
                        enabled: undo.before.configured(kind),
                      );
                    }
                    return restored;
                  }),
                )
              : null,
          onPreset: (preset) => unawaited(
            _save((current) => current.withPreset(preset), offerUndo: true),
          ),
          // Startup settings describe what opens automatically. Even a
          // plain shell host may have saved push preferences for MonkeyMux.
          pushSwitch: push != null && push.enabled
              ? SwitchListTile(
                  key: ValueKey('push-settings-host-${host.id}'),
                  contentPadding: EdgeInsets.zero,
                  secondary: MediaQuery.sizeOf(context).width >= 480
                      ? const Icon(Icons.phonelink_lock_outlined)
                      : null,
                  title: Text(
                    sessionKind.canPushWhenClosed
                        ? 'When MonkeySSH is closed'
                        : 'Push for MonkeyMux',
                    semanticsLabel:
                        'Push notifications for ${host.label} when MonkeySSH is closed',
                  ),
                  subtitle: Text(
                    _pushStatus(push, sessionKind, selected: selected),
                  ),
                  activeTrackColor: push.failure == null
                      ? null
                      : scheme.onSurfaceVariant,
                  activeThumbColor: push.failure == null
                      ? null
                      : scheme.surfaceContainerHighest,
                  value: selected,
                  onChanged: push.busy
                      ? null
                      : (enabled) => unawaited(_setPush(enabled: enabled)),
                )
              : null,
        ),
      ],
    );
  }

  String _pushStatus(
    PushNotificationState push,
    HostSessionKind kind, {
    required bool selected,
  }) {
    if (pushChoiceWarning(context, push) case final warning?) return warning;
    if (!selected) return 'Push off for this host';
    if (push.registeredHostIds.contains(host.id)) {
      return 'Registered for this host’s MonkeyMux workspace';
    }
    if (!kind.canPushWhenClosed) return 'Requires a MonkeyMux workspace';
    return 'Waiting for workspace registration';
  }

  Future<void> _setPush({required bool enabled}) => _keptAlive(() async {
    try {
      await ref
          .read(pushNotificationControllerProvider.notifier)
          .setHostEnabled(host.id, enabled: enabled);
    } on Object {
      if (mounted) _showError(context, 'push');
    }
  });

  Future<void> _save(HostAlertEdit edit, {bool offerUndo = false}) =>
      _keptAlive(() async {
        final repository = ref.read(hostRepositoryProvider);
        late HostNotificationPrefs previous;
        late HostNotificationPrefs applied;
        try {
          final saved = await repository.updateAlertPreferences(host.id, (
            current,
          ) {
            previous = current;
            return applied = edit(current);
          });
          if (!mounted) return;
          if (!saved) {
            _showError(context, 'alert');
            return;
          }
        } on Object {
          if (mounted) _showError(context, 'alert');
          return;
        }
        if (previous == applied) return;
        if (offerUndo) {
          setState(() => _undo = (before: previous, after: applied.preset));
        } else if (_undo != null && previous.preset != applied.preset) {
          setState(() => _undo = null);
        }
      });

  void _showError(BuildContext context, String setting) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Could not save $setting settings for ${host.label}. Try again.',
        ),
      ),
    );
  }
}
