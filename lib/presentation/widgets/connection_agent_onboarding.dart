import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/host_notifications.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/services/app_permission_service.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/host_setup_checklist_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/entity_list_providers.dart';
import '../providers/host_row_providers.dart';
import '../providers/host_setup_checklist_providers.dart';
import '../screens/settings/settings_components.dart';
import '../screens/settings/settings_selection.dart';
import 'connection_window_status.dart';
import 'host_setup_checklist.dart';
import 'push_notification_settings_section.dart';
import 'system_vertical_bar.dart';

/// The next optional action when returning to Connections. Uses the window
/// list already on screen. Only opening the checklist runs setup probes.
class ConnectionAgentOnboarding extends ConsumerWidget {
  /// Creates a suggestion for the displayed MonkeyMux workspace.
  const ConnectionAgentOnboarding({
    required this.session,
    required this.workspace,
    required this.entries,
    this.secondaryAttachments = const {},
    super.key,
  });

  /// Other connections grouped by Home under a shared window list. Only
  /// its owner displays a suggestion.
  final Set<int> secondaryAttachments;

  /// Live SSH connection behind the window list.
  final SshSession session;

  /// Workspace whose windows the connection badge is showing.
  final String workspace;

  /// The badge's current windows, including native chats.
  final List<ConnectionWindowEntry> entries;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hostId = session.hostId;
    if (session.isClosing ||
        MonkeyMuxService.workspaceName(session) != workspace ||
        isAppReviewDemoSession(session) ||
        entries.isEmpty) {
      return const SizedBox.shrink();
    }
    // Both flows pick a connection per saved host. Other attachments to
    // the same workspace are safe, but a second workspace is ambiguous.
    final sessions = ref.read(activeSessionsProvider.notifier);
    final unambiguous = ref.watch(
      activeSessionsProvider.select((states) {
        final owners = sessions
            .getConnectionsForHost(hostId)
            .where(
              (id) =>
                  states.containsKey(id) && !secondaryAttachments.contains(id),
            );
        return states[session.connectionId] == SshConnectionState.connected &&
            owners.singleOrNull == session.connectionId;
      }),
    );
    if (!unambiguous) return const SizedBox.shrink();
    final host = ref.watch(
      allHostsProvider.select(
        (hosts) =>
            hosts.asData?.value.firstWhereOrNull((host) => host.id == hostId),
      ),
    );
    if (host == null || isAppReviewDemoHost(host)) {
      return const SizedBox.shrink();
    }

    if (entries.any(_workingAgent)) return _AlertSuggestion(host: host);
    if (entries.any(
      (entry) =>
          entry.isNative ||
          entry.window?.foregroundAgentTool != null ||
          entry.window?.hasUnsupportedAgentTool == true ||
          entry.window?.programStatus != null ||
          entry.window?.programStatusReporter == true,
    )) {
      return const SizedBox.shrink();
    }
    return _SetupSuggestion(hostId: hostId);
  }

  // A real window is required for delivery. Never infer a turn from redraws,
  // idle time, or a chat on this host that belongs to another workspace.
  static bool _workingAgent(ConnectionWindowEntry entry) {
    final window = entry.window;
    if (window == null || entry.reason != null) return false;
    if (!entry.isNative) {
      return !window.hasUnsupportedAgentTool &&
          window.programStatus?.state == TerminalProgramState.working &&
          window.foregroundAgentTool != null;
    }
    final session = entry.session;
    return session != null &&
        session.attached &&
        session.status == AcpConnectionStatus.ready &&
        !session.pendingAuthentication &&
        session.promptStatus == AcpPromptStatus.streaming;
  }
}

// Wait for the actual window preference. The notifier's initial fallback
// is "ask" while settings are loading, even for terminal-only users.
final _suggestChatProvider = FutureProvider.autoDispose.family<bool, int>((
  ref,
  hostId,
) async {
  ref.watch(settingsGenerationProvider);
  // Host edits invalidate the host list after saving CLI defaults. A change
  // to those defaults alone need not change the host row or launch preset.
  if (ref.watch(allHostsProvider.select((hosts) => hosts.isLoading))) {
    return false;
  }
  final preferences = ref.watch(hostCliLaunchPreferencesServiceProvider);
  await ref
      .watch(agentWindowModePreferenceNotifierProvider.notifier)
      .initializedValue();
  if (!ref.mounted ||
      ref.watch(agentWindowModePreferenceNotifierProvider) ==
          AgentWindowModePreference.preferTerminal) {
    return false;
  }
  return (await preferences.getPreferencesForHost(hostId)).isEmpty;
});

class _SetupSuggestion extends ConsumerWidget {
  const _SetupSuggestion({required this.hostId});

  final int hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasPreset = ref.watch(
      agentLaunchPresetMapProvider.select(
        (presets) => presets.asData?.value.containsKey('$hostId'),
      ),
    );
    if (hasPreset != false ||
        ref.watch(_suggestChatProvider(hostId)).asData?.value != true) {
      return const SizedBox.shrink();
    }
    // Only a successful load can establish that a missing host entry is new.
    final canSuggest = ref.watch(
      hostSetupPersistedStateProvider.select(
        (states) =>
            !states.isLoading &&
            !states.hasError &&
            states.hasValue &&
            states.value?[hostId]?.dismissed != true,
      ),
    );
    if (!canSuggest) return const SizedBox.shrink();
    final checklist = ref.watch(hostSetupChecklistProvider(hostId));
    if (checklist?.statusOf(HostSetupStep.agentSignIn) !=
        HostSetupStepStatus.missing) {
      return const SizedBox.shrink();
    }
    return _Suggestion(
      title: 'Set up agent chat',
      detail: 'One native chat is free. Your agent keeps working if you disconnect.',
      dismissLabel: 'Hide agent setup for this host',
      onDismiss: () =>
          ref.read(hostSetupPersistedStateProvider.notifier).dismiss(hostId),
      onOpen: () =>
          showHostSetupChecklistSheet(context, hostId, forAgentChat: true),
    );
  }
}

// Unlike checklist progress, this choice is for the whole device. A prior
// attempt or opt-out still counts when the switch currently reads off.
final _offerAlertsProvider =
    AsyncNotifierProvider.autoDispose<_AlertOffer, bool>(_AlertOffer.new);

class _AlertOffer extends AsyncNotifier<bool> {
  // A resume or a push-state change can rebuild this notifier before the
  // device setting is saved. Keep the dismissal for this notifier's lifetime.
  bool _dismissed = false;

  @override
  Future<bool> build() async {
    ref.watch(settingsGenerationProvider);
    final push = ref.watch(pushNotificationControllerProvider);
    if (_dismissed ||
        !push.available ||
        !push.loaded ||
        push.busy ||
        push.enabled ||
        push.registeredHostIds.isNotEmpty ||
        push.failure != null) {
      return false;
    }
    final settings = ref.watch(settingsServiceProvider);
    final permissions = ref.watch(appPermissionServiceProvider);
    if (await settings.getBool(SettingKeys.agentAlertOfferDismissed) ||
        await hasPushNotificationChoice(settings) ||
        !ref.mounted) {
      return false;
    }
    // A local notification uses the same OS permission. It can also change
    // while the user visits system settings.
    final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
    ref.onDispose(lifecycle.dispose);
    final eligible = await permissions.canOfferNotifications();
    return eligible && !_dismissed && ref.mounted;
  }

  Future<void> dismiss() async {
    if (_dismissed) return;
    _dismissed = true;
    final settings = ref.read(settingsServiceProvider);
    // Keep the choice across a gap with no active turns until the next
    // subscriber can safely read it from disk.
    final keepAlive = ref.keepAlive();
    state = const AsyncData(false);
    try {
      await settings.setBool(SettingKeys.agentAlertOfferDismissed, value: true);
    } finally {
      keepAlive.close();
    }
  }
}

/// Uses the effective delivery choices, including temporary mutes, for
/// both eligibility and the events the suggestion promises.
String? agentAlertSuggestionDetail(HostNotificationPrefs prefs) {
  if (!prefs.pushWhenClosed) return null;
  final when = switch ((
    prefs.allows(HostNotificationKind.agentAttention),
    prefs.allows(HostNotificationKind.agentFinished),
  )) {
    (true, true) => 'needs you or finishes a turn',
    (true, false) => 'needs you',
    (false, true) => 'finishes a turn',
    (false, false) => null,
  };
  if (when == null) return null;
  return 'Your agent keeps working when you close MonkeySSH. '
      'Get alerts when it $when.';
}

class _AlertSuggestion extends ConsumerWidget {
  const _AlertSuggestion({required this.host});

  final Host host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final detail = agentAlertSuggestionDetail(
      HostNotificationPrefs.fromHost(host),
    );
    if (detail == null ||
        !ref.watch(pushNotificationsAvailableProvider) ||
        ref.watch(_offerAlertsProvider).asData?.value != true ||
        ref
            .watch(pushNotificationControllerProvider)
            .disabledHostIds
            .contains(host.id)) {
      return const SizedBox.shrink();
    }
    final offer = ref.read(_offerAlertsProvider.notifier);
    return _Suggestion(
      title: 'Background alert settings',
      detail: detail,
      dismissLabel: 'Hide background alert suggestion',
      onDismiss: offer.dismiss,
      onOpen: () {
        unawaited(
          Navigator.of(context).push<void>(
            MaterialPageRoute<void>(builder: (_) => const _AlertSettings()),
          ),
        );
        // Visiting settings retires only the suggestion. The device switch
        // remains the sole way to opt in, here or in Settings.
        unawaited(offer.dismiss());
      },
    );
  }
}

// Use the same controls as Settings, with room for host choices and feedback.
class _AlertSettings extends ConsumerWidget {
  const _AlertSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final available = ref.watch(pushNotificationsAvailableProvider);
    final enabled =
        available &&
        ref.watch(
          pushNotificationControllerProvider.select((state) => state.enabled),
        );
    final theme = Theme.of(context);
    return Scaffold(
      appBar: VerticalBarAppBar(
        AppBar(
          title: LayoutBuilder(
            builder: (context, constraints) => Text(
              constraints.maxWidth < MediaQuery.textScalerOf(context).scale(224)
                  ? 'Alerts'
                  : 'Background Alerts',
            ),
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: SettingsDetailList(
              padding: const EdgeInsets.all(FluttyTheme.spacingMd),
              children: [
                const SettingsSectionHeader(
                  title: 'on this device',
                  topPadding: 0,
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: FluttyTheme.spacingXs,
                  ),
                  child: Text(
                    !available
                        ? 'Background alerts aren’t available on this device.'
                        : enabled
                        ? 'Choose which hosts can send alerts.'
                        : 'Alerts apply to all eligible hosts. You may need to allow notifications.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (available) ...[
                  const SizedBox(height: FluttyTheme.spacingMd),
                  const SettingsGroupCard(
                    children: [PushNotificationSettingsSection(embedded: true)],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Suggestion extends StatelessWidget {
  const _Suggestion({
    required this.title,
    required this.detail,
    required this.dismissLabel,
    required this.onDismiss,
    required this.onOpen,
  });

  final String title;
  final String detail;
  final String dismissLabel;
  final VoidCallback onDismiss;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Divider(
          height: 1,
          thickness: 1,
          indent: 12,
          color: theme.colorScheme.outlineVariant,
        ),
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: 12),
          minVerticalPadding: FluttyTheme.spacingSm,
          title: Text(
            title,
            style: FluttyTheme.itemTitle(theme, fontSize: 15, selected: true),
          ),
          subtitle: Text(
            detail,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          onTap: onOpen,
          trailing: IconButton(
            constraints: const BoxConstraints.tightFor(width: 48, height: 48),
            icon: const Icon(Icons.close, size: 18),
            tooltip: dismissLabel,
            onPressed: onDismiss,
          ),
        ),
      ],
    );
  }
}
