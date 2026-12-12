/// The host setup checklist, opened from host actions or a live workspace.
/// Each step uses its existing setup flow.
library;

import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/monetization.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/host_setup_checklist_service.dart';
import '../../domain/services/local_notification_service.dart'
    show buildAgentChatLocation;
import '../../domain/services/monetization_service.dart';
import '../../domain/services/monkeymux_installer_service.dart';
import '../../domain/services/ssh_exec_queue.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/tmux_service.dart';
import '../controllers/acp_open_chats.dart';
import '../providers/entity_list_providers.dart';
import '../providers/host_setup_checklist_providers.dart';
import '../screens/agent_management_screen.dart';
import 'acp_connection_support.dart'
    show confirmAcpMonkeyMuxInstall, ensureAcpHostConnection;
import 'acp_new_session_sheet.dart';
import 'key_install_sheet.dart';
import 'premium_access.dart';

/// Title of a step in the checklist sheet.
String hostSetupStepTitle(HostSetupStep step) => switch (step) {
  HostSetupStep.keyLogin => 'Key login',
  HostSetupStep.monkeyMux => 'MonkeyMux installed',
  HostSetupStep.agents => 'Coding agent detected',
  HostSetupStep.agentSignIn => 'Agent signed in',
};

/// What a missing step needs, shown under its title.
String hostSetupStepHint(HostSetupStep step) => switch (step) {
  HostSetupStep.keyLogin =>
    'This host still signs in with a saved password. Install a key and '
        'check it works on its own.',
  HostSetupStep.monkeyMux =>
    'MonkeyMux keeps agent sessions and windows alive across reconnects.',
  HostSetupStep.agents =>
    'No coding agent found. Install a supported CLI in the terminal, '
        'then check again. Agent Management can also install it.',
  HostSetupStep.agentSignIn =>
    'Choose an agent and sign in if needed. One connected native chat is free.',
};

/// Label of the button that runs a step. Agent Management says "(Pro)" only
/// to users who don't have it, like other Pro actions.
String hostSetupStepActionLabel(
  HostSetupStep step, {
  bool hasAgentManagement = false,
}) => switch (step) {
  HostSetupStep.keyLogin => 'Set Up Key Login',
  HostSetupStep.monkeyMux => 'Install MonkeyMux',
  HostSetupStep.agents =>
    hasAgentManagement
        ? 'Open Agent Management'
        : 'Open Agent Management (Pro)',
  HostSetupStep.agentSignIn => 'Start Agent Chat',
};

void _probeWhenConnected(WidgetRef ref, HostSetupChecklist checklist) {
  if (!checklist.needsProbe) return;
  final connectionId = ref.watch(
    hostConnectedConnectionIdProvider(checklist.hostId),
  );
  if (connectionId == null) return;
  final notifier = ref.read(hostSetupProbeResultsProvider.notifier);
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => unawaited(notifier.ensureProbed(checklist.hostId, connectionId)),
  );
}

/// Opens the checklist sheet for [hostId].
Future<void> showHostSetupChecklistSheet(
  BuildContext context,
  int hostId, {
  bool forAgentChat = false,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) =>
      HostSetupChecklistSheet(hostId: hostId, forAgentChat: forAgentChat),
);

/// Lists every step for one host and runs the next missing one.
class HostSetupChecklistSheet extends ConsumerStatefulWidget {
  /// Creates the sheet for [hostId].
  const HostSetupChecklistSheet({
    required this.hostId,
    this.forAgentChat = false,
    super.key,
  });

  /// Prioritize starting a chat over optional SSH key setup.
  final bool forAgentChat;

  /// Saved host ID.
  final int hostId;

  @override
  ConsumerState<HostSetupChecklistSheet> createState() =>
      _HostSetupChecklistSheetState();
}

class _HostSetupChecklistSheetState
    extends ConsumerState<HostSetupChecklistSheet> {
  var _running = false;

  @override
  void initState() {
    super.initState();
    // Pick up agent sessions started elsewhere since the list was read.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.invalidate(hostIdsWithAgentSessionsProvider);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final host = ref.watch(
      allHostsProvider.select(
        (hosts) => hosts.asData?.value.firstWhereOrNull(
          (host) => host.id == widget.hostId,
        ),
      ),
    );
    final checklist = ref.watch(hostSetupChecklistProvider(widget.hostId));
    if (host == null || checklist == null) {
      return const SizedBox(height: 120);
    }
    _probeWhenConnected(ref, checklist);
    final next = widget.forAgentChat
        ? checklist.nextAgentStep
        : checklist.nextStep;
    final connectionId = ref.watch(
      hostConnectedConnectionIdProvider(widget.hostId),
    );
    final connected = connectionId != null;
    final checked =
        connected &&
        ref.watch(
          hostSetupProbeResultsProvider.select(
            (results) => results[widget.hostId]?.connectionId == connectionId,
          ),
        );
    final hasAgentManagement = ref.watch(
      monetizationStateProvider.select(
        (state) =>
            state.asData?.value.allowsFeature(
              MonetizationFeature.agentManagement,
            ) ??
            false,
      ),
    );

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        0,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingLg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Host Setup',
            style: FluttyTheme.displayMono(color: colorScheme.onSurface),
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          Text(
            '${host.label} · ${checklist.doneCount} of '
            '${HostSetupStep.values.length} done',
            style: FluttyTheme.monoStyle.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: FluttyTheme.spacingMd),
          for (final step in HostSetupStep.values)
            _StepTile(
              step: step,
              status: checklist.statusOf(step),
              isNext: step == next,
              optional: widget.forAgentChat && step == HostSetupStep.keyLogin,
              connected: connected,
              checked: checked,
            ),
          const SizedBox(height: FluttyTheme.spacingMd),
          if (checked &&
              (next == HostSetupStep.agents ||
                  (next == null && checklist.needsProbe)))
            OutlinedButton(
              onPressed: _running
                  ? null
                  : () {
                      ref
                          .read(tmuxServiceProvider)
                          .invalidateInstalledAgentTools(connectionId);
                      ref
                          .read(hostSetupProbeResultsProvider.notifier)
                          .forget(host.id);
                    },
              child: const Text('Check again'),
            ),
          if (next != null)
            _stepButton(host, next, hasAgentManagement: hasAgentManagement)
          else if (checklist.isComplete ||
              (widget.forAgentChat &&
                  checklist.statusOf(HostSetupStep.agentSignIn) ==
                      HostSetupStepStatus.done))
            Text(
              'All set. This host is ready for agents.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            )
          else
            Text(
              !connected
                  ? 'Connect to this host to check the remaining steps.'
                  : checked
                  ? 'Couldn’t verify the remaining steps.'
                  : 'Checking this host…',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }

  Widget _stepButton(
    Host host,
    HostSetupStep step, {
    required bool hasAgentManagement,
  }) {
    final label = Text(
      hostSetupStepActionLabel(step, hasAgentManagement: hasAgentManagement),
    );
    final onPressed = _running ? null : () => _run(host, step);
    if (step == HostSetupStep.agents && !hasAgentManagement) {
      return TextButton(onPressed: onPressed, child: label);
    }
    return FilledButton(onPressed: onPressed, child: label);
  }

  Future<void> _run(Host host, HostSetupStep step) async {
    setState(() => _running = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    DiagnosticsLogService.instance.info(
      'onboarding.checklist',
      'step_started',
      fields: {'hostId': host.id, 'step': step.storageValue},
    );
    try {
      await runHostSetupStep(context, ref, host, step);
      // Each step reports its own expected failures; anything else (an SSH
      // error, a timeout) still ends in a message rather than nothing.
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'onboarding.checklist',
        'step_failed',
        fields: {
          'hostId': host.id,
          'step': step.storageValue,
          'errorType': error.runtimeType,
        },
      );
      messenger?.showSnackBar(
        const SnackBar(
          content: Text(
            'That step didn’t finish. Check the connection and '
            'try again.',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({
    required this.step,
    required this.status,
    required this.isNext,
    required this.optional,
    required this.connected,
    required this.checked,
  });

  final HostSetupStep step;
  final HostSetupStepStatus status;
  final bool isNext;
  final bool optional;
  final bool connected;
  final bool checked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final (icon, color, label) = switch (status) {
      HostSetupStepStatus.done => (
        Icons.check_circle,
        colorScheme.onSurfaceVariant,
        'done',
      ),
      HostSetupStepStatus.missing => (
        isNext
            ? Icons.arrow_circle_right_outlined
            : Icons.radio_button_unchecked,
        colorScheme.onSurface,
        isNext
            ? 'next'
            : optional
            ? 'optional'
            : 'to do',
      ),
      HostSetupStepStatus.unknown => (
        Icons.help_outline,
        colorScheme.onSurfaceVariant,
        !connected
            ? 'connect to check'
            : checked
            ? 'unknown'
            : 'checking',
      ),
    };
    return Semantics(
      label: '${hostSetupStepTitle(step)}: $label',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 22, color: color),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    hostSetupStepTitle(step),
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: isNext ? FontWeight.w600 : null,
                    ),
                  ),
                  if (isNext)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        hostSetupStepHint(step),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: FluttyTheme.spacingSm),
            Text(
              label,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 12,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Runs [step] for [host] through the flow the app already has for it.
Future<void> runHostSetupStep(
  BuildContext context,
  WidgetRef ref,
  Host host,
  HostSetupStep step,
) async {
  switch (step) {
    case HostSetupStep.keyLogin:
      await showKeyInstallSheet(context, host);
    case HostSetupStep.monkeyMux:
      await _installMonkeyMux(context, ref, host);
    case HostSetupStep.agents:
      await _openAgentManagement(context, ref, host);
    case HostSetupStep.agentSignIn:
      await _startAgentChat(context, ref, host);
  }
}

Future<SshSession?> _connectedSession(
  BuildContext context,
  WidgetRef ref,
  Host host,
) async {
  final connection = await ensureAcpHostConnection(
    context,
    ref,
    host.id,
    knownHost: host,
  );
  final connectionId = connection.connectionId;
  if (!connection.success || connectionId == null) {
    if (context.mounted && !connection.cancelled) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(connection.error ?? 'Couldn’t connect to this host.'),
        ),
      );
    }
    return null;
  }
  return ref.read(sshServiceProvider).getSession(connectionId);
}

Future<void> _installMonkeyMux(
  BuildContext context,
  WidgetRef ref,
  Host host,
) async {
  final session = await _connectedSession(context, ref, host);
  if (session == null || !context.mounted) return;
  final installer = ref.read(monkeyMuxInstallerServiceProvider);
  final store = ref.read(hostSetupPersistedStateProvider.notifier);
  final probes = ref.read(hostSetupProbeResultsProvider.notifier);
  final messenger = ScaffoldMessenger.of(context);
  NavigatorState? progressNavigator;
  var progressOpen = false;
  try {
    await installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
      confirmInstall: (request) async {
        if (!context.mounted) return false;
        final confirmed = await confirmAcpMonkeyMuxInstall(context, request);
        if (confirmed && context.mounted) {
          progressNavigator = Navigator.of(context, rootNavigator: true);
          progressOpen = true;
          unawaited(
            showDialog<void>(
              context: context,
              barrierDismissible: false,
              builder: (_) => _MonkeyMuxUploadDialog(
                installer: installer,
                connectionId: session.connectionId,
              ),
            ).whenComplete(() => progressOpen = false),
          );
        }
        return confirmed;
      },
    );
    await store.markDone(host.id, {HostSetupStep.monkeyMux});
    probes.forget(host.id);
    messenger.showSnackBar(
      const SnackBar(content: Text('MonkeyMux is installed on this host.')),
    );
  } on MonkeyMuxInstallDeclinedException {
    // The user chose "Not now".
  } on MonkeyMuxInstallException catch (error) {
    messenger.showSnackBar(SnackBar(content: Text(error.message)));
    // SSH, SFTP and timeout errors from the platform probe or the upload.
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'onboarding.checklist',
      'monkeymux_install_failed',
      fields: {'hostId': host.id, 'errorType': error.runtimeType},
    );
    messenger.showSnackBar(
      const SnackBar(
        content: Text(
          'Couldn’t install MonkeyMux. Check the connection and try again.',
        ),
      ),
    );
  } finally {
    if (progressOpen) progressNavigator?.pop();
  }
}

class _MonkeyMuxUploadDialog extends StatelessWidget {
  const _MonkeyMuxUploadDialog({
    required this.installer,
    required this.connectionId,
  });

  final MonkeyMuxInstallerService installer;
  final int connectionId;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<Map<int, MonkeyMuxInstallProgress>>(
        valueListenable: installer.uploadProgress,
        builder: (context, progress, _) {
          final current = progress[connectionId];
          final fraction = current == null || current.totalBytes == 0
              ? null
              : current.uploadedBytes / current.totalBytes;
          return AlertDialog(
            title: const Text('Installing MonkeyMux'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: fraction),
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(
                  fraction == null
                      ? 'Uploading…'
                      : 'Uploading ${(fraction * 100).round()}%',
                  style: FluttyTheme.monoStyle,
                ),
              ],
            ),
          );
        },
      );
}

Future<void> _openAgentManagement(
  BuildContext context,
  WidgetRef ref,
  Host host,
) async {
  if (!await requireMonetizationFeatureAccess(
        context: context,
        ref: ref,
        feature: MonetizationFeature.agentManagement,
      ) ||
      !context.mounted) {
    return;
  }
  final session = await _connectedSession(context, ref, host);
  if (session == null || !context.mounted) return;
  final tmuxService = ref.read(tmuxServiceProvider);
  final probes = ref.read(hostSetupProbeResultsProvider.notifier);
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (context) => AgentManagementScreen(
        session: session,
        onProvidersRefreshed: () =>
            tmuxService.invalidateInstalledAgentTools(session.connectionId),
      ),
    ),
  );
  tmuxService.invalidateInstalledAgentTools(session.connectionId);
  probes.forget(host.id);
}

Future<void> _startAgentChat(
  BuildContext context,
  WidgetRef ref,
  Host host,
) async {
  final store = ref.read(hostSetupPersistedStateProvider.notifier);
  final router = GoRouter.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final openChats = ref.read(acpOpenChatsProvider);
  final manager = ref.read(acpSessionManagerProvider);
  final launch = await showAcpNewSessionSheet(
    context,
    initialHostId: host.id,
    lockHost: true,
  );
  if (launch == null) return;
  final key = launch.key;
  final location = buildAgentChatLocation(
    hostId: key.host.hostId,
    providerId: key.provider.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
  );
  // The chat opens while the agent may still be starting; the step is done
  // once it has started, signed in.
  unawaited(
    launch.outcome.then((result) async {
      switch (result) {
        case AcpSessionLaunchStarted():
          await store.markDone(host.id, {HostSetupStep.agentSignIn});
          container.invalidate(hostIdsWithAgentSessionsProvider);
        case AcpSessionLaunchFailed():
          notifyNativeAcpSetupFailed(
            openChats: openChats,
            manager: manager,
            key: key,
            show: () => unawaited(router.push<void>(location)),
          );
        case AcpSessionLaunchBlocked() || null:
      }
    }),
  );
  if (context.mounted) await Navigator.of(context).maybePop();
  unawaited(router.push<void>(location));
}
