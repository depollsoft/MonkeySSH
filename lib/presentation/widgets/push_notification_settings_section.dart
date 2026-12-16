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
    final hosts = state.enabled
        ? ref.watch(allHostsProvider).asData?.value ?? const <Host>[]
        : const <Host>[];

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
        SwitchListTile(
          key: const ValueKey('push-settings-enabled'),
          secondary: const Icon(Icons.notifications_active_outlined),
          title: const Text('Notify me when the app is closed'),
          subtitle: Text(_subtitle(state)),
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
        if (state.failure case final failure? when !state.enabled)
          _FailureNote(failure: failure),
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
                start: 72,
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
              subtitle: Text(pushHostStatus(state, host.id)),
              value: !state.disabledHostIds.contains(host.id),
              onChanged: state.busy
                  ? null
                  : (value) => unawaited(
                      controller.setHostEnabled(host.id, enabled: value),
                    ),
            ),
          if (hosts.isNotEmpty)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(72, 4, 16, 8),
              child: Text(
                "Each host's own settings choose which notifications it "
                'sends.',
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
            enabled: !state.busy,
            controller: controller,
          ).forSetting(SettingsControl.sendTest),
        ],
      ],
    );
  }

  static String _subtitle(PushNotificationState state) {
    if (state.busy) return 'Updating…';
    if (state.enabled) {
      return 'Alerts are encrypted to this device. Only the event type, such '
          'as "approval needed", is readable on the way.';
    }
    return 'Relayed by a MonkeySSH Firebase service. Prompts, output, paths '
        'and names stay on your hosts.';
  }
}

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
    return ListTile(
      key: const ValueKey('push-settings-test'),
      leading: const Icon(Icons.send_outlined),
      title: const Text('Send test notification'),
      subtitle: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (label != null && label.isNotEmpty)
              Text(
                'Via $label',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.displayMono(
                  fontSize: 14,
                  letterSpacing: 0,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            Text(
              _sending
                  ? 'Sending…'
                  : result == null
                  ? 'Send to this device through a connected MonkeyMux host.'
                  : pushTestOutcomeMessage(result.outcome),
            ),
          ],
        ),
      ),
      enabled: widget.enabled && !_sending,
      onTap: () => unawaited(_send()),
    );
  }
}

/// Status line for one host: whether it will alert this device yet. A host
/// alerts only from the MonkeyMux workspaces this device opened on it.
String pushHostStatus(PushNotificationState state, int hostId) {
  if (state.disabledHostIds.contains(hostId)) return 'Off';
  if (state.registeredHostIds.contains(hostId)) {
    return 'On for the MonkeyMux workspace this host opens';
  }
  return 'On once this host opens a MonkeyMux workspace';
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
      'Google Play could not verify this copy of MonkeySSH. Check your '
          'connection and try again. Copies from outside Google Play may not '
          'be able to use push.',
    _ =>
      'This copy of MonkeySSH could not be verified, so push is unavailable.',
  },
  PushSetupFailure.registrationFailed =>
    'Push registration failed. Try again later.',
};

class _FailureNote extends StatelessWidget {
  const _FailureNote({required this.failure});

  final PushSetupFailure failure;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(72, 0, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.error_outline,
              size: 18,
              color: theme.colorScheme.error,
              semanticLabel: 'Error',
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              pushSetupFailureMessage(failure),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
