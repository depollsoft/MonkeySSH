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

/// The next task, before a check or a successful sign-in confirms it.
String _task(HostSetupStep step) => switch (step) {
  HostSetupStep.keyLogin => 'set up key login',
  HostSetupStep.monkeyMux => 'install MonkeyMux',
  HostSetupStep.agents => 'install a coding agent',
  HostSetupStep.agentSignIn => 'sign in to an agent',
};

String _hint(HostSetupStep step, {required bool connected}) => switch (step) {
  HostSetupStep.keyLogin =>
    'Install an SSH key and verify it before removing your saved password.',
  HostSetupStep.monkeyMux =>
    'MonkeyMux keeps your workspace running on the host if SSH disconnects.',
  HostSetupStep.agents =>
    'No supported agent found. Install one in the terminal, then check again.',
  HostSetupStep.agentSignIn when connected => 'You’re connected over SSH. Start a chat and sign in to the agent if prompted.',
  HostSetupStep.agentSignIn =>
    'Choose an agent to start a chat. Sign in if prompted.',
};

String _probeIssue(HostSetupChecklist checklist) {
  final missing = [
    if (checklist.statusOf(HostSetupStep.monkeyMux) ==
        HostSetupStepStatus.unknown)
      'MonkeyMux',
    if (checklist.statusOf(HostSetupStep.agents) == HostSetupStepStatus.unknown)
      'installed agents',
  ];
  return 'Couldn’t check ${missing.join(' or ')}. Try again.';
}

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
  ({HostSetupStep step, int? sourceId, int? visibleOn, String message})? _error;

  @override
  void initState() {
    super.initState();
    // Pick up agent sessions started elsewhere since the list was read.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.invalidate(hostIdsWithAgentSessionsProvider);
    });
  }

  @override
  void didUpdateWidget(HostSetupChecklistSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.hostId != oldWidget.hostId ||
        widget.forAgentChat != oldWidget.forAgentChat) {
      _error = null;
    }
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
    final requiredSteps = widget.forAgentChat
        ? HostSetupChecklist.agentSteps
        : HostSetupStep.values;
    final done = checklist.doneCountFor(requiredSteps);
    final next = widget.forAgentChat
        ? checklist.nextAgentStep
        : checklist.nextStep;
    final connectionId = ref.watch(
      hostConnectedConnectionIdProvider(widget.hostId),
    );
    final connected = connectionId != null;
    // A failure delivered during a reconnect belongs to that attempt. Once
    // a later connection takes over, it must not resurface on that channel.
    ref.listen(hostConnectedConnectionIdProvider(widget.hostId), (_, current) {
      if (current != null &&
          current != _error?.visibleOn &&
          current != _error?.sourceId) {
        _error = null;
      }
    });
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

    final complete = done == requiredSteps.length;
    final failedCheck = next == null && !complete && checked;
    final isAgentStep = next == HostSetupStep.agents;
    final title = !widget.forAgentChat
        ? 'host setup'
        : next != null
        ? _task(next)
        : 'agent chat setup';
    final failure = _error;
    final showError =
        failure != null &&
        (!connected ||
            failure.visibleOn == connectionId ||
            failure.sourceId == connectionId) &&
        checklist.statusOf(failure.step) != HostSetupStepStatus.done &&
        (failure.step == next ||
            (next == null &&
                (!connected ||
                    checklist.statusOf(failure.step) ==
                        HostSetupStepStatus.unknown)) ||
            (widget.forAgentChat && failure.step == HostSetupStep.keyLogin));
    final message = showError
        ? _failureMessage(failure.message, failure.sourceId, connectionId)
        : (next != null
              ? _hint(next, connected: connected)
              : complete
              ? 'All set. This host is ready for agents.'
              : !connected
              ? 'Connect to this host to check the remaining steps.'
              : failedCheck
              ? _probeIssue(checklist)
              : 'Checking this host…');

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          0,
          FluttyTheme.spacingMd,
          FluttyTheme.spacingMd,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: FluttyTheme.displayMono(
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingXs),
                    Text.rich(
                      TextSpan(
                        text: host.label,
                        style: FluttyTheme.itemTitle(
                          theme,
                          background: colorScheme.surface,
                        ),
                        children: [
                          TextSpan(
                            text: ' · $done of ${requiredSteps.length} done',
                            style: FluttyTheme.monoStyle.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingMd),
                    Semantics(
                      liveRegion: true,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (showError || failedCheck) ...[
                            Icon(
                              Icons.error_outline,
                              size: 20,
                              color: colorScheme.error,
                            ),
                            const SizedBox(width: FluttyTheme.spacingSm),
                          ],
                          Expanded(
                            child: Text(
                              message,
                              style: showError || failedCheck
                                  ? theme.textTheme.bodyMedium?.copyWith(
                                      color: colorScheme.onSurface,
                                    )
                                  : theme.textTheme.bodyMedium,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingSm),
                    for (final step in requiredSteps) ...[
                      _StepTile(
                        step: step,
                        status: checklist.statusOf(step),
                        isNext: step == next,
                        connected: connected,
                        checked: checked,
                      ),
                      if (step == HostSetupStep.agents && isAgentStep)
                        _AgentActions(
                          hasManagement: hasAgentManagement,
                          onManage: _running
                              ? null
                              : () => _run(host, HostSetupStep.agents),
                          onCheck: _running || !checked
                              ? null
                              : () => _retryCheck(connectionId),
                        ),
                    ],
                    if (widget.forAgentChat && hostUsesPasswordOnly(host)) ...[
                      Divider(
                        height: FluttyTheme.spacingMd,
                        thickness: 1,
                        color: colorScheme.outlineVariant,
                      ),
                      TextButton.icon(
                        onPressed: _running
                            ? null
                            : () => _run(host, HostSetupStep.keyLogin),
                        style: TextButton.styleFrom(
                          foregroundColor: colorScheme.onSurfaceVariant,
                        ),
                        icon: const Icon(Icons.key_outlined, size: 18),
                        label: const Text(
                          'Set up SSH key (optional)',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (next != null && !isAgentStep) ...[
              const SizedBox(height: FluttyTheme.spacingSm),
              FilledButton(
                onPressed: _running ? null : () => _run(host, next),
                child: Text(
                  hostSetupStepActionLabel(
                    next,
                    hasAgentManagement: hasAgentManagement,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ] else if (failedCheck) ...[
              const SizedBox(height: FluttyTheme.spacingSm),
              FilledButton(
                onPressed: _running ? null : () => _retryCheck(connectionId),
                child: const Text('Check again'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _failureMessage(String message, int? sourceId, int? currentId) {
    if (currentId == null) {
      return '$message Reconnect to this host to continue.';
    }
    if (sourceId != null && sourceId != currentId) {
      return 'The previous SSH connection reported an error. $message';
    }
    return message;
  }

  void _retryCheck(int connectionId) {
    setState(() => _error = null);
    ref.read(tmuxServiceProvider).invalidateInstalledAgentTools(connectionId);
    ref.read(hostSetupProbeResultsProvider.notifier).forget(widget.hostId);
  }

  Future<void> _run(Host host, HostSetupStep step) async {
    final initialId = ref.read(hostConnectedConnectionIdProvider(host.id));
    void fail(String message, [int? sourceId]) {
      if (!mounted || widget.hostId != host.id) return;
      // The SSH helper can select a different connection while resolving the
      // host. Keep the attempted channel separate from the one on screen.
      final visibleOn = ref.read(hostConnectedConnectionIdProvider(host.id));
      setState(
        () => _error = (
          step: step,
          sourceId: sourceId ?? initialId,
          visibleOn: visibleOn,
          message: message,
        ),
      );
    }

    setState(() {
      _running = true;
      _error = null;
    });
    DiagnosticsLogService.instance.info(
      'onboarding.checklist',
      'step_started',
      fields: {'hostId': host.id, 'step': step.storageValue},
    );
    try {
      await runHostSetupStep(context, ref, host, step, onFailure: fail);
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
      fail(switch (step) {
        HostSetupStep.keyLogin => 'Couldn’t open SSH key setup. Try again.',
        HostSetupStep.monkeyMux =>
          'Couldn’t install MonkeyMux. Check the connection and try again.',
        HostSetupStep.agents => 'Couldn’t open Agent Management. Try again.',
        HostSetupStep.agentSignIn =>
          'Couldn’t start the chat. Check your connection and try again.',
      });
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }
}

/// Keep both agent choices attached to the missing CLI, outside SSH key setup.
class _AgentActions extends StatelessWidget {
  const _AgentActions({
    required this.hasManagement,
    required this.onManage,
    required this.onCheck,
  });

  final bool hasManagement;
  final VoidCallback? onManage;
  final VoidCallback? onCheck;

  @override
  Widget build(BuildContext context) {
    final manage = Text(
      hostSetupStepActionLabel(
        HostSetupStep.agents,
        hasAgentManagement: hasManagement,
      ),
      textAlign: TextAlign.center,
    );
    const check = Text('Check again');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: hasManagement ? onManage : onCheck,
          child: hasManagement ? manage : check,
        ),
        TextButton(
          onPressed: hasManagement ? onCheck : onManage,
          child: hasManagement ? check : manage,
        ),
      ],
    );
  }
}

class _StepTile extends StatelessWidget {
  const _StepTile({
    required this.step,
    required this.status,
    required this.isNext,
    required this.connected,
    required this.checked,
  });

  final HostSetupStep step;
  final HostSetupStepStatus status;
  final bool isNext;
  final bool connected;
  final bool checked;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final done = status == HostSetupStepStatus.done;
    final title = switch (step) {
      HostSetupStep.keyLogin => 'Key login',
      HostSetupStep.monkeyMux => done ? 'MonkeyMux installed' : 'MonkeyMux',
      HostSetupStep.agents => done ? 'Coding agent detected' : 'Coding agent',
      HostSetupStep.agentSignIn => done ? 'Agent signed in' : 'Agent sign-in',
    };
    final (icon, label) = switch (status) {
      HostSetupStepStatus.done => (Icons.check_circle_outline, 'done'),
      HostSetupStepStatus.missing when isNext => (
        Icons.arrow_circle_right_outlined,
        'next',
      ),
      HostSetupStepStatus.missing => (Icons.radio_button_unchecked, 'to do'),
      HostSetupStepStatus.unknown => (
        Icons.help_outline,
        !connected
            ? 'connect to check'
            : checked
            ? 'unknown'
            : 'checking',
      ),
    };
    return Semantics(
      label: '$title: $label',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              icon,
              size: 22,
              color: isNext ? theme.colorScheme.onSurface : muted,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: FluttyTheme.spacingSm,
                children: [
                  Text(
                    title,
                    style: FluttyTheme.itemTitle(
                      theme,
                      background: theme.colorScheme.surface,
                      fontSize: 15,
                      selected: isNext,
                    ),
                  ),
                  if (isNext ||
                      (status == HostSetupStepStatus.unknown && connected))
                    Text(
                      label,
                      style: FluttyTheme.monoStyle.copyWith(color: muted),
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

class _StepFailure implements Exception {
  const _StepFailure(this.message, {this.connectionId});
  final String message;
  final int? connectionId;
}

/// Runs [step] for [host] through its existing flow. Expected failures go to
/// [onFailure] with the attempted connection, or to the caller's messenger.
Future<void> runHostSetupStep(
  BuildContext context,
  WidgetRef ref,
  Host host,
  HostSetupStep step, {
  void Function(String message, int? connectionId)? onFailure,
}) async {
  try {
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
  } on _StepFailure catch (error) {
    if (!context.mounted) return;
    if (onFailure != null) {
      onFailure(error.message, error.connectionId);
    } else {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(error.message)));
    }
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
    if (!connection.cancelled) {
      throw _StepFailure(
        connection.error ?? 'Couldn’t connect to this host. Try again.',
        connectionId: connectionId,
      );
    }
    return null;
  }
  if (!context.mounted) return null;
  final session = ref.read(sshServiceProvider).getSession(connectionId);
  if (session == null || session.hostId != host.id) {
    throw _StepFailure('SSH disconnected.', connectionId: connectionId);
  }
  return session;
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
  } on MonkeyMuxInstallDeclinedException {
    // The user chose "Not now".
  } on MonkeyMuxInstallException catch (error) {
    throw _StepFailure(error.message, connectionId: session.connectionId);
    // SSH, SFTP and timeout errors from the platform probe or the upload.
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'onboarding.checklist',
      'monkeymux_install_failed',
      fields: {'hostId': host.id, 'errorType': error.runtimeType},
    );
    throw _StepFailure(
      'Couldn’t install MonkeyMux. Check the connection and try again.',
      connectionId: session.connectionId,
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
        hostLabel: host.label,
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
