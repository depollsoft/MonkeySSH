import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/database/database.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/host_cli_launch_preferences.dart';
import '../../domain/models/terminal_program_status.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/host_setup_checklist_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/entity_list_providers.dart';
import '../providers/host_row_providers.dart';
import '../providers/host_setup_checklist_providers.dart';
import 'connection_window_status.dart';
import 'host_setup_checklist.dart';
import 'push_notification_settings_section.dart';

/// The next optional action when returning to Connections. Uses the window
/// list already on screen. Only opening the checklist runs setup probes.
class ConnectionAgentOnboarding extends ConsumerWidget {
  /// Creates a suggestion for the displayed MonkeyMux workspace.
  const ConnectionAgentOnboarding({
    required this.session,
    required this.workspace,
    required this.entries,
    super.key,
  });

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
    // The checklist and push each pick one connection per saved host. Avoid
    // pointing at a workspace when either could use a different connection.
    final sessions = ref.read(activeSessionsProvider.notifier);
    final unambiguous = ref.watch(
      activeSessionsProvider.select(
        (states) =>
            states[session.connectionId] == SshConnectionState.connected &&
            sessions.getConnectionsForHost(hostId).singleOrNull ==
                session.connectionId,
      ),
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
      (entry) => entry.isNative || entry.window?.foregroundAgentTool != null,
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
      return window.programStatus?.state == TerminalProgramState.working &&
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
        ref.watch(agentWindowModePreferenceNotifierProvider) ==
            AgentWindowModePreference.preferTerminal) {
      return const SizedBox.shrink();
    }
    final dismissed = ref.watch(
      hostSetupPersistedStateProvider.select(
        (states) => states.asData?.value[hostId]?.dismissed ?? false,
      ),
    );
    if (dismissed) return const SizedBox.shrink();
    final checklist = ref.watch(hostSetupChecklistProvider(hostId));
    if (checklist?.statusOf(HostSetupStep.agentSignIn) !=
        HostSetupStepStatus.missing) {
      return const SizedBox.shrink();
    }
    return _Suggestion(
      title: 'Set up agent chat',
      detail:
          'One native chat is free. MonkeyMux keeps your agent running '
          'on the host if you disconnect.',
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
final _offerAlertsProvider = FutureProvider.autoDispose<bool>((ref) async {
  ref.watch(settingsGenerationProvider);
  final push = ref.watch(pushNotificationControllerProvider);
  if (!push.available ||
      !push.loaded ||
      push.busy ||
      push.enabled ||
      push.registeredHostIds.isNotEmpty ||
      push.failure != null) {
    return false;
  }
  final settings = ref.watch(settingsServiceProvider);
  return !await settings.getBool(SettingKeys.agentAlertOfferDismissed) &&
      !await hasPushNotificationChoice(settings);
});

class _AlertSuggestion extends ConsumerWidget {
  const _AlertSuggestion({required this.host});

  final Host host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!host.pushWhenClosed ||
        (!host.notifyAgentAttention && !host.notifyAgentFinished) ||
        !ref.watch(pushNotificationsAvailableProvider) ||
        ref.watch(_offerAlertsProvider).asData?.value != true ||
        ref
            .watch(pushNotificationControllerProvider)
            .disabledHostIds
            .contains(host.id)) {
      return const SizedBox.shrink();
    }
    final when = switch ((
      host.notifyAgentAttention,
      host.notifyAgentFinished,
    )) {
      (true, true) => 'needs you or finishes a turn',
      (true, false) => 'needs you',
      _ => 'finishes a turn',
    };
    Future<void> dismiss() async {
      await ref
          .read(settingsServiceProvider)
          .setBool(SettingKeys.agentAlertOfferDismissed, value: true);
      if (context.mounted) ref.invalidate(_offerAlertsProvider);
    }

    return _Suggestion(
      title: 'Background alert settings',
      detail:
          'Your agent keeps working when you close MonkeySSH. '
          'Get notified when it $when.',
      dismissLabel: 'Hide background alert suggestion',
      onDismiss: dismiss,
      onOpen: () async {
        unawaited(dismiss());
        await showModalBottomSheet<void>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          showDragHandle: true,
          builder: (context) => const SafeArea(
            top: false,
            child: SingleChildScrollView(child: _AlertSettings()),
          ),
        );
      },
    );
  }
}

class _AlertSettings extends StatelessWidget {
  const _AlertSettings();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text('Background alerts', style: theme.textTheme.titleMedium),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            'Turning this on may ask for notification permission. It applies '
            'to all eligible hosts on this device. You can turn off individual '
            'hosts and send a test below.',
            style: theme.textTheme.bodySmall,
          ),
        ),
        const PushNotificationSettingsSection(embedded: true),
      ],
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
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
      subtitle: Text(detail, style: theme.textTheme.bodySmall),
      onTap: onOpen,
      trailing: IconButton(
        icon: const Icon(Icons.close, size: 18),
        tooltip: dismissLabel,
        onPressed: onDismiss,
      ),
    );
  }
}
