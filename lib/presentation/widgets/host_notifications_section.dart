import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/host_notifications.dart';
import '../../domain/services/push/push_messaging_gateway.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../../domain/services/settings_service.dart';
import 'push_notification_settings_section.dart';
import 'workspace_form.dart';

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
    this.hostLabel = '',
    this.muteChanged = false,
    this.hostId,
    this.onUseMonkeyMux,
    super.key,
  });

  /// Whether saving would change the mute on this host.
  final bool muteChanged;

  /// Display label from the draft. A new host may still be unnamed.
  final String hostLabel;

  /// Saved host identity, absent for a new host.
  final int? hostId;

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
    final push = ref.watch(pushNotificationControllerProvider);
    final offersPush = push.available && sessionKind.canPushWhenClosed;
    final closed = offersPush
        ? _WhenClosedRow(
            prefs: prefs,
            push: push,
            onChanged: (enabled) =>
                onChanged(prefs.withPushWhenClosed(enabled: enabled)),
          )
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const FormSectionTitle('notifications'),
        _ScopeLine(sessionKind: sessionKind, sessionName: sessionName),
        const SizedBox(height: FluttyTheme.spacingSm),
        AnimatedSize(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 150),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: WorkspaceFieldGroup(
            children: [
              if (offersPush && push.enabled && push.failure != null)
                Padding(
                  padding: const EdgeInsets.all(FluttyTheme.spacingMd),
                  child: PushSetupFailureText(
                    push.failure!,
                    enabled: true,
                    inHostForm: true,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: FluttyTheme.spacingMd,
                ),
                child: HostAlertControls(
                  hostLabel: hostLabel,
                  hostId: hostId,
                  sessionKind: sessionKind,
                  prefs: prefs,
                  applyOnSave: true,
                  muteChanged: muteChanged,
                  onChanged: (edit) => onChanged(edit(prefs)),
                  pushSwitch: push.enabled ? closed : null,
                ),
              ),
              if (!push.enabled && closed != null) closed,
              if (sessionKind != HostSessionKind.monkeyMux)
                _MonkeyMuxNote(
                  sessionKind: sessionKind,
                  onUseMonkeyMux: onUseMonkeyMux,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Identifies the source without promising delivery.
class _ScopeLine extends StatelessWidget {
  const _ScopeLine({required this.sessionKind, required this.sessionName});

  final HostSessionKind sessionKind;
  final String? sessionName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final backend = switch (sessionKind) {
      HostSessionKind.monkeyMux => 'MonkeyMux workspace',
      HostSessionKind.tmux => 'tmux session',
      HostSessionKind.shell => null,
    };
    return Text.rich(
      TextSpan(
        style: theme.textTheme.bodyMedium,
        children: [
          if (backend == null)
            const TextSpan(text: "From this host's shell")
          else if (sessionName == null)
            TextSpan(text: "From this host's $backend")
          else ...[
            TextSpan(text: 'From $backend '),
            TextSpan(
              text: sessionName,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 13,
                color: theme.colorScheme.onSurface,
              ),
            ),
          ],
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
final activeHostMuteProvider = Provider.autoDispose
    .family<({DateTime until, bool today})?, int?>((ref, deadline) {
      if (deadline == null) return null;
      final until = DateTime.fromMillisecondsSinceEpoch(deadline);
      final now = ref.watch(pushClockProvider)().toLocal();
      final remaining = until.difference(now);
      if (remaining <= Duration.zero) return null;
      // A mute that crosses midnight switches to a time-only label at midnight.
      final midnight = DateTime(now.year, now.month, now.day + 1);
      final timer = Timer(
        until.isAfter(midnight) ? midnight.difference(now) : remaining,
        ref.invalidateSelf,
      );
      final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
      ref
        ..onDispose(timer.cancel)
        ..onDispose(lifecycle.dispose);
      return (until: until, today: DateUtils.isSameDay(until, now));
    });

/// Show the date only when the deadline falls on another local day.
String hostMuteLabel(
  BuildContext context,
  ({DateTime until, bool today}) mute, {
  bool pending = false,
}) {
  final local = mute.until;
  final strings = MaterialLocalizations.of(context);
  final time = strings.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  final action = pending ? 'Save to mute until' : 'Muted until';
  if (mute.today) return '$action $time';
  return '$action ${strings.formatShortMonthDay(local)}, $time';
}

const _approvalReminder =
    'Includes approvals. Pending requests can alert you when mute ends.';

/// Shared by the host form and Settings for the selected startup mode.
class HostAlertControls extends ConsumerWidget {
  /// Creates preset choices, a temporary mute and individual switches.
  const HostAlertControls({
    required this.prefs,
    required this.onChanged,
    required this.sessionKind,
    required this.hostLabel,
    this.hostId,
    this.applyOnSave = false,
    this.muteChanged = false,
    this.onPreset,
    this.onUndo,
    this.pushSwitch,
    super.key,
  });

  /// The host's stored choices or the form draft.
  final HostNotificationPrefs prefs;

  /// Applies a change to the draft or saves it from Settings.
  final ValueChanged<HostAlertEdit> onChanged;

  /// Settings can offer undo after replacing a custom configuration.
  final ValueChanged<HostNotificationPreset>? onPreset;

  /// Restores the previous switches for the most recent preset.
  final VoidCallback? onUndo;

  /// Startup mode being edited or currently saved.
  final HostSessionKind sessionKind;

  /// The display label of the affected host.
  final String hostLabel;

  /// A new host has no registration yet.
  final int? hostId;

  /// Whether a form save is needed to apply changes.
  final bool applyOnSave;

  /// Whether the form has an unsaved mute or unmute.
  final bool muteChanged;

  /// The per-host push switch for this editor.
  final Widget? pushSwitch;

  String get _host => hostLabel.isEmpty ? 'this host' : hostLabel;

  String _reminder({required bool registered}) =>
      sessionKind != HostSessionKind.monkeyMux && !registered
      ? 'Alerts resume automatically on this device.'
      : prefs.agentAttention
      ? _approvalReminder
      : 'Approvals and questions will stay off when mute ends.';

  String _summary(bool desktop) {
    final active = [
      if (sessionKind == HostSessionKind.monkeyMux) ...[
        if (prefs.agentAttention) 'Requests',
        if (prefs.agentFinished) 'Completions',
      ],
      if (sessionKind != HostSessionKind.shell && prefs.windowAlerts)
        'Window alerts',
      if (prefs.shellNotifications && desktop) 'Shell notifications',
    ];
    final summary = active.isEmpty ? 'No alerts' : active.join(' · ');
    return prefs.shellNotifications && !desktop
        ? '$summary · Desktop notifications off'
        : summary;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final until = ref.watch(activeHostMuteProvider(prefs.mutedUntilMs));
    final desktop = ref.watch(terminalNotificationsNotifierProvider);
    final scheme = Theme.of(context).colorScheme;
    // Startup mode can change while the old workspace is still registered.
    final id = hostId;
    final push = id == null || !prefs.pushWhenClosed
        ? null
        : ref.watch(pushNotificationControllerProvider);
    final registered =
        push != null &&
        push.enabled &&
        push.registeredHostIds.contains(id) &&
        !push.disabledHostIds.contains(id);
    final reminder = _reminder(registered: registered);
    final guidance = registered ? _guidance(push, muted: until != null) : null;
    final text = Theme.of(context).textTheme;
    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (until != null && applyOnSave)
          Padding(
            padding: const EdgeInsets.only(top: FluttyTheme.spacingMd),
            child: Text(
              hostMuteLabel(context, until, pending: muteChanged),
              style: text.titleMedium,
            ),
          ),
        if (muteChanged && prefs.mutedUntilMs == null)
          const _SyncNote(message: 'Save to unmute this host.'),
        if (until == null)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.notifications_paused_outlined),
            title: Text(
              'Mute this host',
              semanticsLabel: 'Mute $_host on this device',
            ),
            subtitle: const Text('On this device'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => unawaited(_pickMute(context, ref, reminder)),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.symmetric(
              vertical: FluttyTheme.spacingSm,
            ),
            child: Text(
              reminder,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurface),
            ),
          ),
          if (guidance != null) _SyncNote(message: guidance),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton.icon(
              onPressed: () => onChanged(
                (current) => current.mutedUntilMs == prefs.mutedUntilMs
                    ? current.withMuteUntil(null)
                    : current,
              ),
              icon: const Icon(Icons.notifications_active_outlined),
              label: Text('Unmute', semanticsLabel: 'Unmute $_host'),
            ),
          ),
        ],
        if (until == null && guidance != null) _SyncNote(message: guidance),
        if (sessionKind == HostSessionKind.monkeyMux) ...[
          const Divider(height: 1),
          RadioGroup<HostNotificationPreset>(
            groupValue: prefs.preset,
            onChanged: (value) {
              if (value == null || value == prefs.preset) return;
              if (onPreset case final select?) {
                select(value);
              } else {
                onChanged((current) => current.withPreset(value));
              }
            },
            child: Column(
              children: [
                for (final option in HostNotificationPreset.values) ...[
                  // The radio has a wider touch area than the adjacent
                  // icons. Keep the labels on the same leading edge.
                  ListTileTheme.merge(
                    horizontalTitleGap: 0,
                    child: RadioListTile<HostNotificationPreset>(
                      value: option,
                      contentPadding: EdgeInsets.zero,
                      title: Text(option.label),
                      subtitle: Text(option.description),
                    ),
                  ),
                  if (option == prefs.preset && onUndo != null)
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton.icon(
                        onPressed: onUndo,
                        icon: const Icon(Icons.undo),
                        label: Text(
                          'Undo',
                          semanticsLabel: 'Undo preset change for $_host',
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
        const Divider(height: 1),
        ExpansionTile(
          key: const ValueKey('host-notify-customize'),
          tilePadding: EdgeInsets.zero,
          shape: const Border(),
          collapsedShape: const Border(),
          textColor: scheme.onSurface,
          iconColor: scheme.onSurfaceVariant,
          leading: const Icon(Icons.tune),
          title: Text(
            'Customize',
            semanticsLabel: 'Customize alerts for $_host',
          ),
          subtitle: Text(_summary(desktop)),
          children: [
            for (final notification in sessionKind.notificationKinds)
              _KindRow(
                kind: notification,
                sessionKind: sessionKind,
                value: prefs.configured(notification),
                onChanged: (enabled) => onChanged(
                  (current) => current.withKind(notification, enabled: enabled),
                ),
              ),
            ?pushSwitch,
          ],
        ),
      ],
    );
    return ListTileTheme.merge(
      titleTextStyle: text.bodyLarge?.copyWith(fontSize: 15),
      subtitleTextStyle: text.bodyMedium?.copyWith(fontSize: 13),
      child: controls,
    );
  }

  String? _guidance(PushNotificationState push, {required bool muted}) {
    final id = hostId;
    final legacy = push.legacyMuteHostIds.contains(id);
    if (!muted && !legacy) return null;
    final connected = push.linkedHostIds.contains(id);
    if (!muted) {
      return connected ? null : 'Reconnect to resume push notifications.';
    }
    if (!connected) {
      return muteChanged
          ? 'Offline. Reconnect after saving to sync push alerts.'
          : 'Offline. Push alerts may continue until you reconnect.';
    }
    return legacy
        ? 'Keep this host connected or reconnect after mute to resume push.'
        : null;
  }

  Future<void> _pickMute(
    BuildContext context,
    WidgetRef ref,
    String reminder,
  ) async {
    final duration = await showDialog<Duration>(
      context: context,
      builder: (context) => SimpleDialog(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
            child: Semantics(
              header: true,
              namesRoute: true,
              child: Text(
                'Mute $_host?',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text(reminder),
          ),
          for (final (label, value) in const [
            ('15 minutes', Duration(minutes: 15)),
            ('1 hour', Duration(hours: 1)),
            ('8 hours', Duration(hours: 8)),
            ('24 hours', Duration(days: 1)),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, value),
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    label,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ),
              ),
            ),
          if (applyOnSave)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Text('The timer starts now. Save the host to apply.'),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Text(
                  MaterialLocalizations.of(context).cancelButtonLabel,
                ),
              ),
            ),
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

class _SyncNote extends StatelessWidget {
  const _SyncNote({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.sync_outlined, size: 20),
        const SizedBox(width: FluttyTheme.spacingSm),
        Expanded(
          child: Text(message, style: Theme.of(context).textTheme.bodyMedium),
        ),
      ],
    ),
  );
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
      secondary: MediaQuery.sizeOf(context).width >= 480 ? Icon(icon) : null,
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
              // Match the Desktop notifications row, including on narrow panes.
              TextSpan(text: '(OSC\u00A09/777/99)', style: code),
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
                    'Turn on Desktop notifications in Settings to allow shell alerts.',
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
        activeTrackColor: push.failure == null
            ? null
            : Theme.of(context).colorScheme.onSurfaceVariant,
        activeThumbColor: push.failure == null
            ? null
            : Theme.of(context).colorScheme.surfaceContainerHighest,
        contentPadding: EdgeInsets.zero,
        secondary: MediaQuery.sizeOf(context).width >= 480 ? icon : null,
        title: title,
        subtitle: Text(
          pushChoiceWarning(context, push) ??
              (nothingToSend && prefs.pushWhenClosed
                  ? 'All alert types are off'
                  : 'Encrypted push through the MonkeySSH relay'),
        ),
        value: prefs.pushWhenClosed,
        onChanged: push.busy ? null : onChanged,
      );
    }
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final canEnable = push.loaded && !push.busy;
    void enable() => unawaited(controller.enable());
    final failure = push.failure;
    if (failure == PushSetupFailure.permissionDenied &&
        defaultTargetPlatform == TargetPlatform.iOS) {
      return Padding(
        key: const ValueKey('host-notify-push-setup'),
        padding: const EdgeInsets.all(FluttyTheme.spacingMd),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DefaultTextStyle(
              style: Theme.of(context).textTheme.bodyLarge!,
              child: title,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            const PushSetupFailureText(
              PushSetupFailure.permissionDenied,
              inHostForm: true,
            ),
          ],
        ),
      );
    }
    if (failure != null &&
        !push.busy &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return Padding(
        key: const ValueKey('host-notify-push-setup'),
        padding: const EdgeInsets.all(FluttyTheme.spacingMd),
        child: LayoutBuilder(
          builder: (context, constraints) => PushSetupFailureNotice(
            title: title,
            failure: failure,
            compact:
                constraints.maxWidth <
                MediaQuery.textScalerOf(context).scale(348),
            onRetry: canEnable ? enable : null,
          ),
        ),
      );
    }
    final action = TextButton(
      onPressed: canEnable ? enable : null,
      child: const Text('Turn on'),
    );
    return LayoutBuilder(
      key: const ValueKey('host-notify-push-setup'),
      builder: (context, constraints) {
        // Leave enough room for the explanation beside the action.
        final stack =
            constraints.maxWidth < 480 ||
            MediaQuery.textScalerOf(context).scale(16) > 20;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            ListTile(
              leading: icon,
              title: title,
              subtitle: push.busy
                  ? const Text('Turning on…')
                  : failure != null
                  ? PushSetupFailureText(failure, inHostForm: true)
                  : const Text('Push is off on this device'),
              trailing: stack ? null : action,
            ),
            if (stack)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8, bottom: 4),
                child: action,
              ),
          ],
        );
      },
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
        ? 'MonkeyMux supports agent alerts and optional push when the app is closed.'
        : 'MonkeyMux supports window and agent alerts, plus optional push when the app is closed.';
    final onUse = onUseMonkeyMux;
    return Padding(
      key: const ValueKey('host-notify-monkeymux-note'),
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
    );
  }
}
