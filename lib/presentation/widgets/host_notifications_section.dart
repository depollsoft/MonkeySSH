import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/host_notifications.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../../domain/services/settings_service.dart';
import 'push_notification_settings_section.dart';

/// The `notifications` section of the host edit form.
///
/// It offers only the notifications the host's session can raise, as chosen
/// in Startup behavior, and reshapes as soon as that choice changes.
class HostNotificationsSection extends ConsumerWidget {
  /// Creates the section.
  const HostNotificationsSection({
    required this.sessionKind,
    required this.sessionName,
    required this.prefs,
    required this.onChanged,
    this.onUseMonkeyMux,
    super.key,
  });

  /// What the host opens after connecting.
  final HostSessionKind sessionKind;

  /// The MonkeyMux workspace or tmux session name in the form, or null when empty.
  final String? sessionName;

  /// The preferences being edited.
  final HostNotificationPrefs prefs;

  /// Called with the edited preferences.
  final ValueChanged<HostNotificationPrefs> onChanged;

  /// Switches the form to MonkeyMux; null when the form cannot do that here.
  final VoidCallback? onUseMonkeyMux;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final push = ref.watch(pushNotificationControllerProvider);
    final offersPush = push.available && sessionKind.canPushWhenClosed;
    final reachesWhenClosed =
        offersPush && push.enabled && prefs.pushWhenClosed;
    final animate = !MediaQuery.disableAnimationsOf(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'notifications',
          style: FluttyTheme.displayMono(
            fontSize: 15,
            color: theme.colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 6),
        _ScopeLine(
          sessionKind: sessionKind,
          sessionName: sessionName,
          reachesWhenClosed: reachesWhenClosed,
        ),
        const SizedBox(height: 4),
        AnimatedSize(
          duration: animate ? const Duration(milliseconds: 150) : Duration.zero,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              HostAlertControls(
                sessionKind: sessionKind,
                prefs: prefs,
                applyOnSave: true,
                onChanged: (edit) => onChanged(edit(prefs)),
              ),
              if (offersPush) ...[
                const Divider(height: 17),
                _WhenClosedRow(
                  prefs: prefs,
                  push: push,
                  onChanged: (enabled) =>
                      onChanged(prefs.withPushWhenClosed(enabled: enabled)),
                ),
              ],
              if (sessionKind != HostSessionKind.monkeyMux) ...[
                const SizedBox(height: 12),
                _MonkeyMuxNote(
                  sessionKind: sessionKind,
                  onUseMonkeyMux: onUseMonkeyMux,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Where this host's notifications come from, and when they reach the user.
class _ScopeLine extends StatelessWidget {
  const _ScopeLine({
    required this.sessionKind,
    required this.sessionName,
    required this.reachesWhenClosed,
  });

  final HostSessionKind sessionKind;
  final String? sessionName;
  final bool reachesWhenClosed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final name = sessionName;
    final backend = switch (sessionKind) {
      HostSessionKind.monkeyMux => 'MonkeyMux workspace',
      HostSessionKind.tmux => 'tmux session',
      HostSessionKind.shell => null,
    };
    final when = reachesWhenClosed
        ? 'while MonkeySSH is running or closed.'
        : 'while MonkeySSH is running.';
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          if (backend == null)
            const TextSpan(text: "From this host's shell, ")
          else if (name == null)
            TextSpan(text: "From this host's $backend, ")
          else ...[
            TextSpan(text: 'From $backend '),
            TextSpan(
              text: name,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: (style?.fontSize ?? 12) - 0.5,
                color: theme.colorScheme.onSurface,
              ),
            ),
            const TextSpan(text: ', '),
          ],
          TextSpan(text: when),
        ],
      ),
    );
  }
}

/// The preset name reflects the underlying switches even during a mute.
extension HostAlertLabels on HostNotificationPrefs {
  /// Label for this combination of notification kinds.
  String get presetLabel => preset?.label ?? 'Custom';
}

extension _PresetLabels on HostNotificationPreset {
  String get label => switch (this) {
    HostNotificationPreset.attention => 'Only when you need me',
    HostNotificationPreset.completions => 'All completions',
    HostNotificationPreset.all => 'All activity',
    HostNotificationPreset.off => 'Off',
  };

  String get description => switch (this) {
    HostNotificationPreset.attention => 'Approvals and questions only',
    HostNotificationPreset.completions =>
      'Approvals, questions and finished agent turns',
    HostNotificationPreset.all => 'Agent, window and shell notifications',
    HostNotificationPreset.off => 'No alerts, including approvals',
  };
}

/// Refreshes the visible deadline at expiry and when the app resumes.
/// Delivery checks the clock independently, even without any UI mounted.
final activeHostMuteProvider = Provider.autoDispose.family<DateTime?, int?>((
  ref,
  deadline,
) {
  if (deadline == null) return null;
  final until = DateTime.fromMillisecondsSinceEpoch(deadline);
  final remaining = until.difference(ref.watch(pushClockProvider)());
  if (remaining <= Duration.zero) return null;
  final timer = Timer(remaining, ref.invalidateSelf);
  final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
  ref
    ..onDispose(timer.cancel)
    ..onDispose(lifecycle.dispose);
  return until;
});

/// Give the date as well as the local time for mutes that span midnight.
String hostMuteLabel(BuildContext context, DateTime until) {
  final date = MaterialLocalizations.of(context).formatMediumDate(until);
  final time = TimeOfDay.fromDateTime(until).format(context);
  return 'Muted until $date, $time';
}

/// Shared by the host form and Settings for the selected startup mode.
class HostAlertControls extends ConsumerWidget {
  /// Creates the preset, mute and individual switches.
  const HostAlertControls({
    required this.prefs,
    required this.onChanged,
    required this.sessionKind,
    this.applyOnSave = false,
    super.key,
  });

  /// The host's stored choices or the form draft.
  final HostNotificationPrefs prefs;

  /// Applies a change to the draft or saves it from Settings.
  final ValueChanged<HostAlertEdit> onChanged;

  /// Startup mode being edited or currently saved.
  final HostSessionKind sessionKind;

  /// Whether a form save is needed to apply changes.
  final bool applyOnSave;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final until = ref.watch(activeHostMuteProvider(prefs.mutedUntilMs));
    return Column(
      children: [
        if (sessionKind == HostSessionKind.monkeyMux)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.tune),
            title: const Text('Notification preset'),
            subtitle: Text(prefs.presetLabel),
            trailing: const Icon(Icons.expand_more),
            onTap: () => unawaited(_pickPreset(context)),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.notifications_paused_outlined),
          title: Text(
            until == null ? 'Mute this host' : hostMuteLabel(context, until),
          ),
          subtitle: Text(
            until == null ? 'Pause all alerts, including urgent approvals' : 'Includes approvals. The switches below apply when the mute ends.',
          ),
          trailing: until == null
              ? const Icon(Icons.chevron_right)
              : TextButton(
                  onPressed: () =>
                      onChanged((current) => current.withMuteUntil(null)),
                  child: const Text('Unmute'),
                ),
          onTap: () => unawaited(_pickMute(context, ref)),
        ),
        for (final notification in sessionKind.notificationKinds)
          _KindRow(
            kind: notification,
            sessionKind: sessionKind,
            value: prefs.configured(notification),
            onChanged: (enabled) => onChanged(
              (current) => current.withKind(notification, enabled: enabled),
            ),
          ),
      ],
    );
  }

  Future<void> _pickPreset(BuildContext context) async {
    final preset = await showDialog<HostNotificationPreset>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Notification preset'),
        children: [
          for (final option in HostNotificationPreset.values)
            ListTile(
              title: Text(option.label),
              subtitle: Text(option.description),
              selected: prefs.preset == option,
              trailing: prefs.preset == option ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(context, option),
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              'Adjust individual switches for a custom mix. Push settings stay the same.',
            ),
          ),
        ],
      ),
    );
    if (context.mounted && preset != null) {
      onChanged((current) => current.withPreset(preset));
    }
  }

  Future<void> _pickMute(BuildContext context, WidgetRef ref) async {
    final duration = await showDialog<Duration>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Mute this host'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
            child: Text(
              'Pause alerts for this saved host on this device, including urgent approvals. '
              'If enabled, pending requests can alert you when the mute ends. '
              'Older or offline hosts may need to reconnect for push to resume.'
              "${Theme.of(context).platform == TargetPlatform.iOS ? ' Alerts already sent may appear silently in Notification Center.' : ''}"
              "${applyOnSave ? ' The timer starts now. Save to apply.' : ''}",
            ),
          ),
          for (final (label, value) in const [
            ('15 minutes', Duration(minutes: 15)),
            ('1 hour', Duration(hours: 1)),
            ('8 hours', Duration(hours: 8)),
            ('24 hours', Duration(days: 1)),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, value),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              child: Text(label),
            ),
        ],
      ),
    );
    if (context.mounted && duration != null) {
      final until = ref.read(pushClockProvider)().add(duration);
      onChanged((current) => current.withMuteUntil(until));
    }
  }
}

/// One kind of notification and its switch.
class _KindRow extends ConsumerWidget {
  const _KindRow({
    required this.kind,
    required this.sessionKind,
    required this.value,
    required this.onChanged,
  });

  final HostNotificationKind kind;
  final HostSessionKind sessionKind;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (icon, title) = switch (kind) {
      HostNotificationKind.agentAttention => (
        Icons.pan_tool_outlined,
        'Agent needs you',
      ),
      HostNotificationKind.agentFinished => (
        Icons.task_alt_outlined,
        'Agent finished',
      ),
      HostNotificationKind.windowAlerts => (
        Icons.notifications_outlined,
        'Window alerts',
      ),
      HostNotificationKind.shellNotifications => (
        Icons.terminal_outlined,
        'Shell notifications',
      ),
    };
    final Widget subtitle = switch (kind) {
      HostNotificationKind.agentAttention => const Text(
        'Approvals and questions from coding agents',
      ),
      HostNotificationKind.agentFinished => const Text(
        'A coding agent finished its turn',
      ),
      HostNotificationKind.windowAlerts => Text(
        sessionKind == HostSessionKind.tmux
            ? 'A background window rang the bell or showed activity'
            : 'A background window rang the bell',
      ),
      HostNotificationKind.shellNotifications => _ShellNotificationsSubtitle(
        appWideOff: !ref.watch(terminalNotificationsNotifierProvider),
      ),
    };
    return SwitchListTile(
      key: ValueKey('host-notify-${kind.name}'),
      contentPadding: EdgeInsets.zero,
      secondary: Icon(icon),
      title: Text(title),
      subtitle: subtitle,
      value: value,
      onChanged: onChanged,
    );
  }
}

/// What a shell notification is, with the escape codes set as literals, and
/// a note when the app-wide switch in Settings keeps them off everywhere.
class _ShellNotificationsSubtitle extends StatelessWidget {
  const _ShellNotificationsSubtitle({required this.appWideOff});

  final bool appWideOff;

  @override
  Widget build(BuildContext context) {
    // The list tile's subtitle style, so this row matches the others.
    final style = DefaultTextStyle.of(context).style;
    final code = FluttyTheme.monoStyle.copyWith(
      fontSize: (style.fontSize ?? 14) - 1,
      color: style.color,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text.rich(
          TextSpan(
            style: style,
            children: [
              const TextSpan(text: 'Posted by remote programs '),
              // One unit, so the codes never leave a fragment on a line of
              // their own.
              TextSpan(text: '(OSC\u00A09,\u00A0777,\u00A099)', style: code),
            ],
          ),
        ),
        if (appWideOff)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(Icons.info_outline, size: 16, color: style.color),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Off for every host: Desktop notifications is off in '
                    'Settings',
                    style: style,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Push while MonkeySSH is closed: a switch once this device has push on,
/// otherwise a way to turn push on for the device.
class _WhenClosedRow extends ConsumerWidget {
  const _WhenClosedRow({
    required this.prefs,
    required this.push,
    required this.onChanged,
  });

  final HostNotificationPrefs prefs;
  final PushNotificationState push;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const icon = Icon(Icons.phonelink_lock_outlined);
    const title = Text('When MonkeySSH is closed');
    if (push.enabled) {
      final nothingToSend = prefs.pushEvents.isEmpty;
      return SwitchListTile(
        key: const ValueKey('host-notify-push'),
        contentPadding: EdgeInsets.zero,
        secondary: icon,
        title: title,
        subtitle: Text(
          nothingToSend && prefs.pushWhenClosed
              ? 'Nothing to send: every kind above is off'
              : 'Encrypted push through the MonkeySSH relay',
        ),
        value: prefs.pushWhenClosed,
        onChanged: onChanged,
      );
    }
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final failure = push.failure;
    return ListTile(
      key: const ValueKey('host-notify-push-setup'),
      contentPadding: EdgeInsets.zero,
      leading: icon,
      title: title,
      subtitle: Text(
        push.busy
            ? 'Turning on…'
            : failure != null
            ? pushSetupFailureMessage(failure)
            : 'Push is off on this device',
      ),
      trailing: TextButton(
        onPressed: !push.loaded || push.busy
            ? null
            : () => unawaited(controller.enable()),
        child: Text(failure == null ? 'Turn on' : 'Try again'),
      ),
    );
  }
}

/// What MonkeyMux would add on a tmux or plain-shell host, with a one-tap
/// switch to it.
class _MonkeyMuxNote extends StatelessWidget {
  const _MonkeyMuxNote({
    required this.sessionKind,
    required this.onUseMonkeyMux,
  });

  final HostSessionKind sessionKind;
  final VoidCallback? onUseMonkeyMux;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final body = sessionKind == HostSessionKind.tmux
        ? 'MonkeyMux adds alerts when an agent needs you or finishes, and '
              'reaches you when MonkeySSH is closed.'
        : 'MonkeyMux adds window and agent alerts, and reaches you when '
              'MonkeySSH is closed.';
    final onUse = onUseMonkeyMux;
    return DecoratedBox(
      key: const ValueKey('host-notify-monkeymux-note'),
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
                      body,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                  if (onUse != null)
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        key: const ValueKey('host-notify-use-monkeymux'),
                        onPressed: onUse,
                        child: const Text('Use MonkeyMux'),
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.only(top: 4, bottom: 8),
                      child: Text(
                        'Choose MonkeyMux as the terminal window backend '
                        'above.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
