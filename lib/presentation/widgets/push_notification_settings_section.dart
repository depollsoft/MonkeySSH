import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/services/app_permission_service.dart';
import '../../domain/services/push/push_messaging_gateway.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../providers/entity_list_providers.dart';
import '../screens/settings/settings_selection.dart';

/// Settings for closed-app agent notifications.
///
/// Self-contained so it can be embedded inside the Notifications settings
/// category or rendered standalone. Renders nothing in builds without Firebase
/// or on other platforms.
class PushNotificationSettingsSection extends ConsumerWidget {
  /// Creates the section.
  ///
  /// When [embedded] is true, omits the standalone `push` header so the caller
  /// can place this section inside a grouped card under its own section title.
  const PushNotificationSettingsSection({this.embedded = false, super.key});

  /// Whether this section is embedded inside a grouped settings container.
  final bool embedded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(pushNotificationsAvailableProvider)) {
      return const SizedBox.shrink();
    }
    final state = ref.watch(pushNotificationControllerProvider);
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final theme = Theme.of(context);
    final hostList = state.enabled ? ref.watch(allHostsProvider) : null;
    final hosts = hostList?.asData?.value ?? const <Host>[];
    final savedOnly = state.enabled && state.failure != null;
    final blocked = state.failure == PushSetupFailure.permissionDenied;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!embedded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 28, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'push',
                  style: FluttyTheme.displayMono(
                    fontSize: 13,
                    color: theme.colorScheme.onSurface,
                    letterSpacing: 0,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Agent alerts while MonkeySSH is closed',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        _DeliveryStatus(state: state, hosts: hostList),
        Divider(height: 1, indent: 16, color: theme.colorScheme.outlineVariant),
        if (savedOnly)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 0),
            child: Semantics(
              header: true,
              child: Text(
                'Saved choices',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        SwitchListTile(
          key: const ValueKey('push-settings-enabled'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          title: const Text('Notify me when the app is closed'),
          subtitle: savedOnly && !state.busy ? null : Text(_subtitle(state)),
          value: state.enabled,
          onChanged: !state.loaded || state.busy
              ? null
              : (value) => unawaited(
                  value ? controller.enable() : controller.disable(),
                ),
        ).forSetting(
          state.enabled
              ? SettingsControl.push
              : SettingsSelection.of(context) == SettingsControl.sendTest
              ? SettingsControl.sendTest
              : SettingsControl.push,
        ),
        if (state.enabled) ...[
          if (embedded)
            Divider(
              height: 1,
              thickness: 1,
              indent: 16,
              color: theme.colorScheme.outlineVariant,
            ),
          for (final host in hosts)
            SwitchListTile(
              key: ValueKey('push-settings-host-${host.id}'),
              contentPadding: const EdgeInsetsDirectional.only(
                start: 32,
                end: 16,
              ),
              title: Text(
                host.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.displayMono(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  letterSpacing: 0,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              subtitle: savedOnly ? null : Text(pushHostStatus(state, host.id)),
              value: !state.disabledHostIds.contains(host.id),
              onChanged: state.busy
                  ? null
                  : (value) => unawaited(
                      controller.setHostEnabled(host.id, enabled: value),
                    ),
            ),
          if (hosts.isNotEmpty && !savedOnly)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(32, 4, 16, 12),
              child: Text(
                'Choose alert types in each host’s settings.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (embedded)
            Divider(
              height: 1,
              thickness: 1,
              indent: 16,
              color: theme.colorScheme.outlineVariant,
            ),
          _SendTestTile(
            enabled: !state.busy && !blocked,
            blocked: blocked,
            controller: controller,
          ).forSetting(SettingsControl.sendTest),
        ],
      ],
    );
  }

  static String _subtitle(PushNotificationState state) {
    if (state.busy) return 'Updating…';
    if (state.enabled) {
      return 'Alerts are encrypted. The relay can read the event type, '
          'such as “approval needed”.';
    }
    return 'Uses the MonkeySSH Firebase relay. Prompts, output, paths '
        'and names stay private.';
  }
}

/// "Send test notification", disabled while a test is on its way.
class _SendTestTile extends StatefulWidget {
  const _SendTestTile({
    required this.enabled,
    required this.controller,
    required this.blocked,
  });

  final bool blocked;

  final bool enabled;
  final PushNotificationController controller;

  @override
  State<_SendTestTile> createState() => _SendTestTileState();
}

class _SendTestTileState extends State<_SendTestTile> {
  bool _sending = false;

  Future<void> _send() async {
    setState(() => _sending = true);
    final messenger = ScaffoldMessenger.of(context)
      ..showSnackBar(
        const SnackBar(content: Text('Sending test notification…')),
      );
    final PushTestOutcome outcome;
    try {
      outcome = await widget.controller.sendTest();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
    if (!messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(pushTestOutcomeMessage(outcome))));
  }

  @override
  Widget build(BuildContext context) => ListTile(
    key: const ValueKey('push-settings-test'),
    leading: const Icon(Icons.send_outlined),
    title: const Text('Send test notification'),
    subtitle: Text(
      widget.blocked
          ? 'Unavailable while notifications are blocked'
          : _sending
          ? 'Sending…'
          : 'Uses a connected MonkeyMux host',
      style: widget.blocked
          ? TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)
          : null,
    ),
    enabled: widget.enabled && !_sending,
    onTap: widget.enabled && !_sending ? () => unawaited(_send()) : null,
  );
}

/// Status line for one host: whether it will alert this device yet. A host
/// alerts only from the MonkeyMux workspaces this device opened on it.
String pushHostStatus(PushNotificationState state, int hostId) {
  if (state.disabledHostIds.contains(hostId)) return 'Off';
  if (state.registeredHostIds.contains(hostId)) {
    return 'Registered with this host’s MonkeyMux workspace';
  }
  return 'Open this host’s MonkeyMux workspace to register';
}

/// User-facing text for a test notification outcome.
String pushTestOutcomeMessage(PushTestOutcome outcome) => switch (outcome) {
  PushTestOutcome.sent =>
    'Test sent. Lock your phone or switch apps to see it arrive.',
  PushTestOutcome.noConnectedHost =>
    'Connect to a host that uses MonkeyMux, then try again.',
  PushTestOutcome.noEnabledHost =>
    'Push is off for every connected host. Turn one on, then try again.',
  PushTestOutcome.hostNeedsUpdate =>
    "This host's MonkeyMux is too old for push. Update it, then try again.",
  PushTestOutcome.rateLimited =>
    'Too many notifications recently. Try again in a few minutes.',
  PushTestOutcome.registrationRejected =>
    'The host rejected this registration. MonkeySSH will retry automatically.',
  PushTestOutcome.failed => 'The test notification could not be sent.',
};

/// User-facing text for an opt-in failure.
String pushSetupFailureMessage(PushSetupFailure failure) => switch (failure) {
  PushSetupFailure.permissionDenied =>
    'Notifications are not allowed for MonkeySSH. Allow them in system '
        'settings, then try again.',
  PushSetupFailure.apnsUnavailable =>
    'Apple push registration did not finish. Check your connection '
        'and try again.',
  PushSetupFailure.tokenUnavailable =>
    'This device could not register for push notifications. Check the '
        'network and try again.',
  PushSetupFailure.appCheckFailed => switch (defaultTargetPlatform) {
    // Play Integrity failed. Production accepts only installs Google Play
    // recognizes; the beta app also accepts its preview builds (see
    // docs/push-notifications.md). A network or Play services failure lands
    // here too, so the text offers a retry before blaming the install.
    TargetPlatform.android =>
      'Google Play could not verify this copy of MonkeySSH. Check your '
          'connection and try again. Copies from outside Google Play may not '
          'be able to use push.',
    TargetPlatform.iOS =>
      'This copy of MonkeySSH could not be verified. Check your connection '
          'and try again. If this continues, update MonkeySSH.',
    _ =>
      'This copy of MonkeySSH could not be verified, so push is unavailable.',
  },
  PushSetupFailure.registrationFailed =>
    'Push registration failed. Try again later.',
};

/// Explains what can arrive before presenting the saved preferences.
class _DeliveryStatus extends StatelessWidget {
  const _DeliveryStatus({required this.state, required this.hosts});

  final PushNotificationState state;
  final AsyncValue<List<Host>>? hosts;

  @override
  Widget build(BuildContext context) {
    final list = hosts?.asData?.value;
    final selected = (list ?? const <Host>[]).where(
      (host) => !state.disabledHostIds.contains(host.id),
    );
    final failure = state.failure;
    final (icon, title) = switch (failure) {
      PushSetupFailure.permissionDenied => (
        defaultTargetPlatform == TargetPlatform.iOS
            ? Icons.notifications_off_outlined
            : Icons.error_outline,
        defaultTargetPlatform == TargetPlatform.iOS
            ? 'Blocked by iOS'
            : 'Notifications blocked',
      ),
      _ when failure != null => (
        Icons.error_outline,
        state.enabled ? 'Delivery unconfirmed' : 'Setup failed',
      ),
      _ when !state.loaded => (
        Icons.notifications_outlined,
        'Checking settings…',
      ),
      _ when !state.enabled => (
        Icons.notifications_off_outlined,
        'Push is off',
      ),
      _ when hosts?.hasError ?? false => (
        Icons.error_outline,
        'Could not load hosts',
      ),
      _ when list == null => (Icons.notifications_outlined, 'Checking hosts…'),
      _ when list.isEmpty => (Icons.notifications_none, 'No saved hosts'),
      _ when selected.isEmpty => (
        Icons.notifications_off_outlined,
        'No hosts selected',
      ),
      _
          when selected.any(
            (host) => state.registeredHostIds.contains(host.id),
          ) =>
        (Icons.notifications_active_outlined, 'Device registered'),
      _ => (Icons.notifications_none, 'Waiting for a workspace'),
    };
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(FluttyTheme.spacingMd),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            liveRegion: true,
            child: Row(
              children: [
                Icon(
                  icon,
                  color: failure == null
                      ? theme.colorScheme.onSurfaceVariant
                      : theme.colorScheme.error,
                  semanticLabel: failure != null ? 'Error' : null,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    title,
                    style: FluttyTheme.displayMono(
                      fontSize: 17,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (failure != null) ...[
            const SizedBox(height: FluttyTheme.spacingSm),
            PushSetupFailureText(
              failure,
              enabled: state.enabled,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Shared recovery for push settings and the MonkeyMux host editor.
class PushSetupFailureText extends ConsumerStatefulWidget {
  /// Creates a failure message for an opt-in or an existing registration.
  const PushSetupFailureText(
    this.failure, {
    this.enabled = false,
    this.style,
    super.key,
  });

  /// The failed registration step.
  final PushSetupFailure failure;

  /// Whether the device is already opted in.
  final bool enabled;

  /// Text style of the surrounding settings row.
  final TextStyle? style;

  @override
  ConsumerState<PushSetupFailureText> createState() =>
      _PushSetupFailureTextState();
}

class _PushSetupFailureTextState extends ConsumerState<PushSetupFailureText> {
  bool _openFailed = false;
  bool _checking = false;

  Future<void> _openSettings() async {
    var opened = false;
    try {
      opened = await ref.read(appPermissionServiceProvider).openAppSettings();
    } on Object {
      // The system can decline the URL or the platform channel can fail.
    }
    if (mounted) setState(() => _openFailed = !opened);
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    try {
      await ref
          .read(pushNotificationControllerProvider.notifier)
          .recheckPermission();
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final failure = widget.failure;
    if (failure != PushSetupFailure.permissionDenied ||
        defaultTargetPlatform != TargetPlatform.iOS) {
      return Text(
        widget.enabled
            ? switch (failure) {
                PushSetupFailure.appCheckFailed =>
                  'MonkeySSH could not verify this app. Check your connection. '
                      'Verification will retry automatically.',
                PushSetupFailure.apnsUnavailable =>
                  'Apple push registration is unavailable. Check your '
                      'connection. MonkeySSH will retry automatically.',
                _ => 'MonkeySSH could not confirm push registration. It will retry automatically.',
              }
            : pushSetupFailureMessage(failure),
        style: widget.style,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _openFailed
              ? 'Couldn’t open Settings. Go to Settings → Notifications → MonkeySSH and turn on Allow Notifications.'
              : widget.enabled
              ? 'To receive alerts, allow notifications for MonkeySSH in Settings.'
              : 'Allow notifications for MonkeySSH in Settings, then turn on push here.',
          style: widget.style,
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: FluttyTheme.spacingSm,
          runSpacing: FluttyTheme.spacingSm,
          children: [
            FilledButton(
              onPressed: () => unawaited(_openSettings()),
              child: const Text('Open Settings'),
            ),
            TextButton(
              onPressed: _checking ? null : () => unawaited(_check()),
              child: Text(_checking ? 'Checking…' : 'Check again'),
            ),
          ],
        ),
      ],
    );
  }
}
