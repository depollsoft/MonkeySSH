import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/services/app_permission_service.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/push/push_messaging_gateway.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../providers/entity_list_providers.dart';
import '../screens/settings/settings_components.dart';
import '../screens/settings/settings_selection.dart';
import 'adaptive_button_row.dart';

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
  const PushNotificationSettingsSection({
    this.embedded = false,
    this.groupedHosts,
    super.key,
  });

  /// Whether this section is inside a grouped settings container.
  final bool embedded;

  /// Host metadata from the separate alert groups in full Settings.
  /// Standalone and onboarding screens provide their own per-host switches.
  final AsyncValue<List<Host>>? groupedHosts;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(pushNotificationsAvailableProvider)) {
      return const SizedBox.shrink();
    }
    final state = ref.watch(pushNotificationControllerProvider);
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final hostList = state.enabled
        ? groupedHosts ?? ref.watch(allHostsProvider)
        : null;
    return LayoutBuilder(
      builder: (context, constraints) => _content(
        context,
        state,
        controller,
        hostList,
        compact:
            constraints.maxWidth < MediaQuery.textScalerOf(context).scale(348),
      ),
    );
  }

  Widget _content(
    BuildContext context,
    PushNotificationState state,
    PushNotificationController controller,
    AsyncValue<List<Host>>? hostList, {
    required bool compact,
  }) {
    final theme = Theme.of(context);
    final hosts = hostList?.asData?.value ?? const <Host>[];
    final showHostChoices = groupedHosts == null;
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final hostInset = compact
        ? FluttyTheme.spacingMd
        : ios
        ? 32.0
        : 56.0;
    final savedOnly = ios && state.enabled && state.failure != null;
    final blocked = ios && state.failure == PushSetupFailure.permissionDenied;

    final colors = theme.colorScheme;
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
        if (ios) _DeliveryStatus(state: state, hosts: hostList),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (savedOnly)
              const Padding(
                padding: EdgeInsetsDirectional.symmetric(horizontal: 12),
                child: SettingsSectionHeader(
                  title: 'saved choices',
                  topPadding: 12,
                ),
              ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: FluttyTheme.spacingMd,
              ),
              key: const ValueKey('push-settings-enabled'),
              secondary: compact || ios
                  ? null
                  : Icon(
                      Icons.notifications_active_outlined,
                      size: 22,
                      color: secondary,
                    ),
              title: const Text('Notify me when the app is closed'),
              subtitle: savedOnly && !state.busy
                  ? null
                  : Text(_subtitle(state), style: supporting),
              activeTrackColor: savedOnly ? colors.onSurfaceVariant : null,
              activeThumbColor: savedOnly
                  ? colors.surfaceContainerHighest
                  : null,
              value: state.enabled,
              onChanged: editable
                  ? (value) => unawaited(
                      value ? controller.enable() : controller.disable(),
                    )
                  : null,
            ).forSetting(target),
            if (state.failure case final failure?
                when !ios && !state.enabled && !state.busy)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 16),
                child: PushSetupFailureNotice(
                  failure: failure,
                  compact: compact,
                  onRetry: editable
                      ? () => unawaited(controller.enable())
                      : null,
                ),
              ),
          ],
        ),
        if (state.enabled) ...[
          if (showHostChoices)
            for (final host in hosts)
              SwitchListTile(
                key: ValueKey('push-settings-host-${host.id}'),
                contentPadding: EdgeInsetsDirectional.fromSTEB(
                  hostInset,
                  4,
                  16,
                  4,
                ),
                activeTrackColor: savedOnly ? colors.onSurfaceVariant : null,
                activeThumbColor: savedOnly
                    ? colors.surfaceContainerHighest
                    : null,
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
                subtitle: savedOnly
                    ? null
                    : Text(
                        pushHostStatus(
                          state,
                          host.id,
                          pushWhenClosed: host.pushWhenClosed,
                        ),
                        style: supporting,
                      ),
                value: state.isHostSelected(
                  host.id,
                  pushWhenClosed: host.pushWhenClosed,
                ),
                onChanged: editable
                    ? (value) => unawaited(
                        controller.setHostEnabled(host.id, enabled: value),
                      )
                    : null,
              ),
          // Wait for the host rows above the search target to have a height.
          if (hostList?.asData != null || (hostList?.hasError ?? false))
            _SendTestTile(
              hosts: hosts,
              compact: compact,
              blocked: blocked,
              enabled: editable && !blocked,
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
        if (showHostChoices && hosts.isNotEmpty && !savedOnly)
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
  const _SendTestTile({
    required this.hosts,
    required this.enabled,
    required this.controller,
    required this.compact,
    required this.blocked,
  });
  final bool compact;
  final bool blocked;
  final List<Host> hosts;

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
      label = widget.hosts
          .where((host) => host.id == hostId)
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
      contentPadding: const EdgeInsets.symmetric(
        horizontal: FluttyTheme.spacingMd,
      ),
      leading: widget.compact
          ? null
          : Icon(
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
              widget.blocked
                  ? 'Requires notification permission'
                  : _sending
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

/// A delivery problem does not change the saved push choice.
String? pushChoiceWarning(BuildContext context, PushNotificationState push) {
  if (push.failure == PushSetupFailure.permissionDenied) {
    return Theme.of(context).platform == TargetPlatform.iOS
        ? 'Saved choice · Blocked by iOS'
        : 'Saved choice · Notifications blocked';
  }
  return push.failure != null ? 'Saved choice · Delivery unconfirmed' : null;
}

/// Status line for one host: whether it will alert this device yet. A host
/// alerts only from the MonkeyMux workspaces this device opened on it.
String pushHostStatus(
  PushNotificationState state,
  int hostId, {
  bool pushWhenClosed = true,
}) {
  if (!state.isHostSelected(hostId, pushWhenClosed: pushWhenClosed)) {
    return 'Off';
  }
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
  PushSetupFailure.apnsUnavailable => 'Apple push registration did not finish. Check your connection and try again.',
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
    TargetPlatform.iOS =>
      'This copy of MonkeySSH could not be verified. Check your connection. '
          'If this continues, update MonkeySSH.',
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
    this.compact = false,
    super.key,
  });

  /// Keep error details aligned with the switch on narrow panes.
  final bool compact;

  /// The setup stage that failed.
  final PushSetupFailure failure;

  /// Retries the user's opt-in, when available.
  final VoidCallback? onRetry;

  /// The host form's setting name, when the switch isn't already shown.
  final Widget? title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final icon = Icon(
      Icons.error_outline,
      size: 22,
      color: theme.colorScheme.error,
      semanticLabel: 'Error',
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!compact) ...[
          SizedBox(width: 24, child: icon),
          const SizedBox(width: FluttyTheme.spacingMd),
        ],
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
              // Save remains the primary action in the host editor.
              if (title != null)
                OutlinedButton(
                  onPressed: onRetry,
                  child: const Text('Try again'),
                )
              else
                FilledButton(
                  onPressed: onRetry,
                  child: const Text('Try again'),
                ),
            ],
          ),
        ),
        if (compact) ...[const SizedBox(width: FluttyTheme.spacingSm), icon],
      ],
    );
  }
}

/// Explains what can arrive before presenting the saved preferences.
class _DeliveryStatus extends StatelessWidget {
  const _DeliveryStatus({required this.state, required this.hosts});

  final PushNotificationState state;
  final AsyncValue<List<Host>>? hosts;

  @override
  Widget build(BuildContext context) {
    final list = hosts?.asData?.value;
    final selected = (list ?? const <Host>[]).where(
      (host) =>
          state.isHostSelected(host.id, pushWhenClosed: host.pushWhenClosed),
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
                  size: 22,
                  color: failure == null
                      ? theme.colorScheme.onSurfaceVariant
                      : theme.colorScheme.error,
                  semanticLabel: failure != null ? 'Error' : null,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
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
    this.inHostForm = false,
    this.style,
    super.key,
  });

  /// The failed registration step.
  final PushSetupFailure failure;

  /// Whether the device is already opted in.
  final bool enabled;

  /// The host form already has a filled Save button.
  final bool inHostForm;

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
              ? 'Allow notifications for MonkeySSH in Settings to receive alerts.'
              : 'Allow notifications for MonkeySSH in Settings, then turn on push here.',
          style: widget.style,
        ),
        const SizedBox(height: 12),
        AdaptiveButtonRow(
          children: [
            if (widget.inHostForm)
              OutlinedButton(
                onPressed: () => unawaited(_openSettings()),
                child: const Text('Open Settings'),
              )
            else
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
