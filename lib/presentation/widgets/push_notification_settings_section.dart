import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/push/push_messaging_gateway.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../providers/entity_list_providers.dart';
import '../screens/settings/settings_components.dart';
import '../screens/settings/settings_selection.dart';

/// Settings for closed-app agent notifications.
///
/// Self-contained so it can be embedded inside the Notifications settings
/// category or rendered standalone. Renders nothing in builds without Firebase
/// or on other platforms.
class PushNotificationSettingsSection extends ConsumerWidget {
  /// Creates the section.
  ///
  /// When [embedded] is true, the caller supplies the [SettingsGroupCard]
  /// and any section header.
  const PushNotificationSettingsSection({this.embedded = false, super.key});

  /// Whether this section is inside a grouped settings container.
  final bool embedded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(pushNotificationsAvailableProvider)) {
      return const SizedBox.shrink();
    }
    final state = ref.watch(pushNotificationControllerProvider);
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final theme = Theme.of(context);
    final hosts = state.enabled
        ? ref.watch(allHostsProvider).asData?.value ?? const <Host>[]
        : const <Host>[];

    final secondary = settingsSecondaryColor(context);
    final supporting = _supportingText(context);
    final editable = state.loaded && !state.busy;
    final target =
        !state.enabled &&
            SettingsSelection.of(context) == SettingsControl.sendTest
        ? SettingsControl.sendTest
        : SettingsControl.push;
    final group = _buildGroup(
      context,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              key: const ValueKey('push-settings-enabled'),
              secondary: Icon(
                Icons.notifications_active_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Notify me when the app is closed'),
              subtitle: Text(_subtitle(state), style: supporting),
              value: state.enabled,
              onChanged: editable
                  ? (value) => unawaited(
                      value ? controller.enable() : controller.disable(),
                    )
                  : null,
            ).forSetting(target),
            if (state.failure case final failure?
                when !state.enabled && !state.busy)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 16),
                child: PushSetupFailureNotice(
                  failure: failure,
                  onRetry: editable
                      ? () => unawaited(controller.enable())
                      : null,
                ),
              ),
          ],
        ),
        if (state.enabled) ...[
          for (final host in hosts)
            SwitchListTile(
              key: ValueKey('push-settings-host-${host.id}'),
              // Align with the text following the leading settings icons.
              contentPadding: const EdgeInsetsDirectional.fromSTEB(
                56,
                4,
                16,
                4,
              ),
              title: Text(
                host.label,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.itemTitle(
                  theme,
                  fontSize: 15,
                  background: theme.colorScheme.surfaceContainerHighest,
                ),
              ),
              subtitle: Text(pushHostStatus(state, host.id), style: supporting),
              value: !state.disabledHostIds.contains(host.id),
              onChanged: editable
                  ? (value) => unawaited(
                      controller.setHostEnabled(host.id, enabled: value),
                    )
                  : null,
            ),
          _SendTestTile(
            enabled: editable,
            controller: controller,
          ).forSetting(SettingsControl.sendTest),
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!embedded) const SettingsSectionHeader(title: 'background push'),
        group,
        if (hosts.isNotEmpty)
          Padding(
            padding: embedded
                ? const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 16)
                : const EdgeInsetsDirectional.fromSTEB(4, 8, 4, 0),
            child: Text(
              'Choose alert types in each host’s settings.',
              style: supporting,
            ),
          ),
      ],
    );
  }

  Widget _buildGroup(BuildContext context, {required List<Widget> children}) {
    if (!embedded) return SettingsGroupCard(children: children);

    // The enclosing card sees the whole section as one child. Keep the same
    // inset dividers between its rows without drawing another card.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, row) in children.indexed) ...[
          if (index > 0)
            Divider(
              height: 1,
              thickness: 1,
              indent: 16,
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          row,
        ],
      ],
    );
  }

  static String _subtitle(PushNotificationState state) {
    if (!state.loaded) return 'Checking settings…';
    if (state.busy) return 'Updating…';
    if (state.enabled) {
      return 'Alerts are encrypted for this device. The relay sees the event type.';
    }
    return 'Uses the MonkeySSH Firebase relay. Prompts, output, paths and names stay private.';
  }
}

TextStyle? _supportingText(BuildContext context) =>
    Theme.of(context).textTheme.bodySmall
        ?.copyWith(fontSize: 13, color: settingsSecondaryColor(context));

/// "Send test notification", disabled while a test is on its way.
class _SendTestTile extends ConsumerStatefulWidget {
  const _SendTestTile({required this.enabled, required this.controller});

  final bool enabled;
  final PushNotificationController controller;

  @override
  ConsumerState<_SendTestTile> createState() => _SendTestTileState();
}

class _SendTestTileState extends ConsumerState<_SendTestTile> {
  bool _sending = false;
  PushTestResult? _result;

  @override
  void didUpdateWidget(_SendTestTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled || widget.controller != oldWidget.controller) {
      _result = null;
    }
  }

  Future<void> _send() async {
    if (_sending || !widget.enabled) return;
    setState(() {
      _sending = true;
      _result = null;
    });
    final controller = widget.controller;
    PushTestResult result;
    try {
      result = await controller.sendTestWithResult();
    } on Object {
      result = const PushTestResult(PushTestOutcome.failed);
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (widget.enabled && controller == widget.controller) _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final result = widget.enabled ? _result : null;
    final hostId = result?.hostId;
    String? label;
    // Keep host names on this screen only. A snackbar could outlive it or
    // appear over the lock screen after an in-flight test completes.
    if (hostId != null &&
        switch (ref.watch(authStateProvider)) {
          AuthState.unlocked || AuthState.notConfigured => true,
          _ => false,
        }) {
      final hosts = ref.watch(allHostsProvider).asData?.value;
      label = hosts
          ?.where((host) => host.id == hostId)
          .firstOrNull
          ?.label
          .trim();
    }
    final theme = Theme.of(context);
    final secondary = settingsSecondaryColor(context);
    final icon = switch (result?.outcome) {
      PushTestOutcome.registrationRejected => Icons.autorenew_rounded,
      PushTestOutcome.noEnabledHost => Icons.notifications_off_outlined,
      PushTestOutcome.noConnectedHost => Icons.link_off_rounded,
      PushTestOutcome.rateLimited => Icons.schedule_outlined,
      PushTestOutcome.hostNeedsUpdate => Icons.system_update_alt_outlined,
      PushTestOutcome.registrationChanged ||
      PushTestOutcome.registrationUnavailable ||
      PushTestOutcome.targetUnverified => Icons.info_outline,
      PushTestOutcome.failed => Icons.error_outline,
      _ => Icons.send_outlined,
    };
    final canSend = widget.enabled && !_sending;
    return ListTile(
      key: const ValueKey('push-settings-test'),
      leading: Icon(
        icon,
        size: 22,
        color: result?.outcome == PushTestOutcome.failed
            ? theme.colorScheme.error
            : secondary,
      ),
      title: Text(
        'Send test notification',
        style: canSend
            ? null
            : theme.textTheme.bodyLarge?.copyWith(color: secondary),
      ),
      subtitle: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (label != null && label.isNotEmpty)
              Text(
                'Via $label',
                style: FluttyTheme.itemTitle(
                  theme,
                  selected: true,
                  background: theme.colorScheme.surfaceContainerHighest,
                ),
              ),
            Text(
              _sending
                  ? 'Sending…'
                  : result == null
                  ? 'Uses a connected MonkeyMux host'
                  : pushTestOutcomeMessage(result.outcome),
              style: _supportingText(context),
            ),
          ],
        ),
      ),
      enabled: canSend,
      onTap: canSend ? () => unawaited(_send()) : null,
    );
  }
}

/// Status line for one host: whether it will alert this device yet. A host
/// alerts only from the MonkeyMux workspaces this device opened on it.
String pushHostStatus(PushNotificationState state, int hostId) {
  if (state.disabledHostIds.contains(hostId)) return 'Off';
  if (state.registeredHostIds.contains(hostId)) {
    return 'On for this workspace';
  }
  return 'Open a MonkeyMux workspace to register';
}

/// User-facing text for a test notification outcome.
String pushTestOutcomeMessage(PushTestOutcome outcome) => switch (outcome) {
  PushTestOutcome.sent =>
    'Test accepted for delivery. Check this device for the notification.',
  PushTestOutcome.noConnectedHost =>
    'Connect to a host that uses MonkeyMux, then try again.',
  PushTestOutcome.noEnabledHost =>
    'Push is off for every connected host. Turn one on, then try again.',
  PushTestOutcome.hostNeedsUpdate => 'Update MonkeyMux on the connected host, then reconnect to test notifications.',
  PushTestOutcome.targetUnverified => 'Could not verify the test destination. Reconnect to MonkeyMux before trying again.',
  PushTestOutcome.rateLimited =>
    'Too many notifications recently. Try again in a few minutes.',
  PushTestOutcome.registrationRejected =>
    'Registration retry scheduled. The test won’t resend automatically.',
  PushTestOutcome.registrationChanged =>
    'The connection or registration changed. Send a new test when ready.',
  PushTestOutcome.registrationUnavailable =>
    'Could not confirm push registration. Try again in a moment.',
  PushTestOutcome.failed =>
    'Could not confirm submission. Check your connection and try again.',
};

/// User-facing text for an opt-in failure.
String pushSetupFailureMessage(PushSetupFailure failure) => switch (failure) {
  PushSetupFailure.permissionDenied =>
    'Notifications are not allowed for MonkeySSH. Allow them in system '
        'settings, then try again.',
  PushSetupFailure.tokenUnavailable =>
    'This device could not register for push notifications. Check the '
        'network and try again.',
  PushSetupFailure.appCheckFailed => switch (defaultTargetPlatform) {
    // Play Integrity failed. Production accepts only installs Google Play
    // recognizes; the beta app also accepts its preview builds (see
    // docs/push-notifications.md). A network or Play services failure lands
    // here too, so the text offers a retry before blaming the install.
    TargetPlatform.android =>
      'Google Play could not verify MonkeySSH. Check your connection. '
          'Push may be unavailable outside Google Play.',
    _ =>
      'This copy of MonkeySSH could not be verified, so push is unavailable.',
  },
  PushSetupFailure.registrationFailed =>
    'Push registration failed. Try again later.',
};

/// An inline setup error and explicit retry in Settings or the host editor.
class PushSetupFailureNotice extends StatelessWidget {
  /// Creates a notice with an optional heading in a host form.
  const PushSetupFailureNotice({
    required this.failure,
    required this.onRetry,
    this.title,
    super.key,
  });

  /// The setup stage that failed.
  final PushSetupFailure failure;

  /// Retries the user's opt-in, when available.
  final VoidCallback? onRetry;

  /// The host form's setting name, when the switch isn't already shown.
  final Widget? title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 24,
          child: Icon(
            Icons.error_outline,
            size: 22,
            color: theme.colorScheme.error,
            semanticLabel: 'Error',
          ),
        ),
        const SizedBox(width: FluttyTheme.spacingMd),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title != null) ...[
                DefaultTextStyle(
                  style: theme.textTheme.bodyLarge!,
                  child: title!,
                ),
                const SizedBox(height: FluttyTheme.spacingXs),
              ],
              Semantics(
                liveRegion: true,
                child: Text(
                  pushSetupFailureMessage(failure),
                  style: _supportingText(context)
                      ?.copyWith(color: theme.colorScheme.onSurface),
                ),
              ),
              const SizedBox(height: FluttyTheme.spacingSm),
              FilledButton(onPressed: onRetry, child: const Text('Try again')),
            ],
          ),
        ),
      ],
    );
  }
}
