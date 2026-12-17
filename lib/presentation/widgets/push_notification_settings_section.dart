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
  /// When [embedded] is true, omits the standalone header and group so the caller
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
    final hostList = state.enabled ? ref.watch(allHostsProvider) : null;
    return LayoutBuilder(
      builder: (context, constraints) => _content(
        context,
        state,
        controller,
        hostList,
        compact:
            constraints.maxWidth < MediaQuery.textScalerOf(context).scale(360),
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
    final hostInset = compact ? FluttyTheme.spacingMd : 32.0;
    final savedOnly = state.enabled && state.failure != null;
    final blocked = state.failure == PushSetupFailure.permissionDenied;

    final colors = theme.colorScheme;
    final detail = theme.textTheme.bodySmall?.copyWith(
      fontSize: 13,
      color: settingsSecondaryColor(context),
    );
    final selection = SettingsSelection.of(context);
    // When push is off the test action is absent. Reveal the prerequisite
    // without ever switching it on as a side effect of a search.
    final switchTarget = !state.enabled && selection == SettingsControl.sendTest
        ? SettingsControl.sendTest
        : SettingsControl.push;
    final divider = Divider(
      height: 1,
      thickness: 1,
      indent: 16,
      color: colors.outlineVariant,
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _DeliveryStatus(state: state, hosts: hostList),
        divider,
        if (savedOnly)
          const Padding(
            padding: EdgeInsetsDirectional.symmetric(horizontal: 12),
            child: SettingsSectionHeader(
              title: 'saved choices',
              topPadding: 12,
            ),
          ),
        SwitchListTile(
          key: const ValueKey('push-settings-enabled'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          title: const Text('Notify me when the app is closed'),
          subtitle: savedOnly && !state.busy
              ? null
              : Text(_subtitle(state), style: detail),
          activeTrackColor: savedOnly ? colors.onSurfaceVariant : null,
          activeThumbColor: savedOnly ? colors.surfaceContainerHighest : null,
          value: state.enabled,
          onChanged: !state.loaded || state.busy
              ? null
              : (value) => unawaited(
                  value ? controller.enable() : controller.disable(),
                ),
        ).forSetting(switchTarget),
        if (state.enabled) ...[
          for (final host in hosts) ...[
            divider,
            SwitchListTile(
              key: ValueKey('push-settings-host-${host.id}'),
              contentPadding: EdgeInsetsDirectional.only(
                start: hostInset,
                end: 16,
              ),
              title: Text(
                host.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.itemTitle(
                  theme,
                  fontSize: 15,
                  background: colors.surfaceContainerHighest,
                ),
              ),
              subtitle: savedOnly
                  ? null
                  : Text(pushHostStatus(state, host.id), style: detail),
              activeTrackColor: savedOnly ? colors.onSurfaceVariant : null,
              activeThumbColor: savedOnly
                  ? colors.surfaceContainerHighest
                  : null,
              value: !state.disabledHostIds.contains(host.id),
              onChanged: state.busy
                  ? null
                  : (value) => unawaited(
                      controller.setHostEnabled(host.id, enabled: value),
                    ),
            ),
          ],
          if (hosts.isNotEmpty && !savedOnly)
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(hostInset, 4, 16, 12),
              child: Text(
                'Choose alert types in each host’s settings.',
                style: detail,
              ),
            ),
          // Search reveals its target on the first frame. Wait until the
          // host rows above it have a height so they cannot push it away.
          if (hostList?.asData != null || (hostList?.hasError ?? false)) ...[
            divider,
            _SendTestTile(
              enabled: !state.busy && !blocked,
              blocked: blocked,
              compact: compact,
              controller: controller,
            ).forSetting(SettingsControl.sendTest),
          ],
        ],
      ],
    );
    if (embedded) return content;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 0 : FluttyTheme.spacingMd,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SettingsSectionHeader(title: 'background push', topPadding: 12),
          SettingsGroupCard(children: [content]),
        ],
      ),
    );
  }

  static String _subtitle(PushNotificationState state) {
    if (state.busy) return 'Updating…';
    if (state.enabled) {
      return 'Alerts are encrypted. The relay can read the event type.';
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
    required this.compact,
  });

  final bool blocked;
  final bool compact;

  final bool enabled;
  final PushNotificationController controller;

  @override
  State<_SendTestTile> createState() => _SendTestTileState();
}

class _SendTestTileState extends State<_SendTestTile> {
  bool _sending = false;
  PushTestOutcome? _outcome;

  Future<void> _send() async {
    if (_sending) return;
    setState(() => _sending = true);
    PushTestOutcome outcome;
    try {
      outcome = await widget.controller.sendTest();
    } on Object {
      // Sync can fail before a host is selected. Keep the action retryable.
      outcome = PushTestOutcome.failed;
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      _outcome = outcome;
    });
  }

  @override
  Widget build(BuildContext context) => ListTile(
    key: const ValueKey('push-settings-test'),
    contentPadding: const EdgeInsets.symmetric(
      horizontal: FluttyTheme.spacingMd,
    ),
    leading: widget.compact
        ? null
        : const SettingsIconBadge(icon: Icons.send_outlined),
    title: Text(
      'Send test notification',
      style: widget.blocked
          ? TextStyle(color: settingsSecondaryColor(context))
          : null,
    ),
    subtitle: Semantics(
      liveRegion: true,
      child: Text(
        widget.blocked
            ? 'Requires notification permission'
            : _sending
            ? 'Sending…'
            : _outcome == null
            ? 'Uses a connected MonkeyMux host'
            : pushTestOutcomeMessage(_outcome!),
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(fontSize: 13, color: settingsSecondaryColor(context)),
      ),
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
    return 'Registered with this host’s workspace';
  }
  return 'Open a MonkeyMux workspace to register';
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
