import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/agent_runtime_info.dart';
import '../../domain/models/command_names.dart';
import '../../domain/services/acp_concurrency_policy.dart';
import '../../domain/services/acp_executable_probe.dart';
import '../../domain/services/acp_handoff_service.dart';
import '../../domain/services/acp_launch_profile_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/host_cli_launch_preferences_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/monkeymux_installer_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import 'acp_concurrency_choice.dart';
import 'connection_attempt_dialog.dart';

/// Reuses an active SSH session for [hostId], or connects through the standard
/// progress and error surface when the host is currently disconnected.
Future<SshConnectionResult> ensureAcpHostConnection(
  BuildContext context,
  WidgetRef ref,
  int hostId, {
  Host? knownHost,
}) async {
  final active = ref.read(sshServiceProvider).getSessionsForHost(hostId);
  if (active.isNotEmpty) {
    return SshConnectionResult(
      success: true,
      connectionId: active.first.connectionId,
      reusedConnection: true,
    );
  }

  final host =
      knownHost ?? await ref.read(hostRepositoryProvider).getById(hostId);
  if (host == null) {
    return const SshConnectionResult(
      success: false,
      error: 'This saved host is no longer available.',
    );
  }
  if (!context.mounted) {
    return const SshConnectionResult(
      success: false,
      error: 'The connection was canceled.',
    );
  }
  return connectToHostWithProgressDialog(context, ref, host, forceNew: false);
}

/// Returns the terminal sign-in command for [providerId], if the provider is
/// a built-in that advertises one.
AcpLaunchCommand? acpTerminalAuthCommandFor(String providerId) =>
    acpBuiltinProviders
        .firstWhereOrNull((provider) => provider.id == providerId)
        ?.terminalAuthCommand;

/// Resolves the terminal sign-in command using the same executable probe as
/// native launch.
///
/// When the command's executable is one of the provider's probe candidates
/// (for example `opencode` vs `opencode2`, `copilot` vs `github-copilot`), the
/// first candidate installed on the host is substituted so the copied command
/// runs there. Any other command is returned as declared.
Future<AcpLaunchCommand?> resolveAcpTerminalAuthCommand({
  required String providerId,
  SshSession? session,
  MonkeyMuxService? monkeyMux,
}) async {
  final provider = acpBuiltinProviders.firstWhereOrNull(
    (candidate) => candidate.id == providerId,
  );
  final command = provider?.terminalAuthCommand;
  if (command == null || session == null) {
    return command;
  }
  final candidates = provider!.executableProbe.candidateExecutableNames;
  if (!candidates.contains(command.executable)) {
    return command;
  }
  try {
    final found = await loadAcpRemoteExecutables(session, monkeyMux: monkeyMux);
    for (final candidate in candidates) {
      if (found.containsKey(candidate)) {
        return AcpLaunchCommand(
          executable: candidate,
          arguments: command.arguments,
        );
      }
    }
  } on Object {
    // Keep the normal recovery action available if the probe cannot complete.
  }
  return command;
}

/// Copies the provider's terminal sign-in command for [hostId] to the
/// clipboard and confirms with a snackbar. Returns the resolved command, or
/// `null` when the provider has none; callers then open the terminal.
Future<AcpLaunchCommand?> copyAcpTerminalAuthCommand(
  BuildContext context,
  WidgetRef ref, {
  required String providerId,
  required int hostId,
}) async {
  final session = ref
      .read(sshServiceProvider)
      .getSessionsForHost(hostId)
      .firstOrNull;
  final command = await resolveAcpTerminalAuthCommand(
    providerId: providerId,
    session: session,
    monkeyMux: ref.read(monkeyMuxServiceProvider),
  );
  if (command == null || !context.mounted) {
    return command;
  }
  final messenger = ScaffoldMessenger.of(context);
  await Clipboard.setData(ClipboardData(text: command.argv.join(' ')));
  messenger.showSnackBar(
    const SnackBar(
      content: Text('Sign-in command copied — run it in the terminal.'),
    ),
  );
  return command;
}

/// Warms approved ACP executable paths while the terminal is already usable.
///
/// This is best-effort and never blocks shell startup. The launch path awaits
/// the same deduplicated probe if the user acts before it completes.
Future<void> prewarmAcpRemoteExecutables(
  SshSession session, {
  MonkeyMuxService? monkeyMux,
}) async {
  try {
    await loadAcpRemoteExecutables(session, monkeyMux: monkeyMux);
  } on Object {
    // Launch performs the normal checked probe and surfaces any real failure.
  }
}

/// Resolves and confirms the exact remote command used for a built-in ACP
/// provider, regardless of which launch surface initiated the session.
///
/// Only absolute external executable paths survive the probe. Shell aliases and
/// functions are ignored, and adapter fallbacks remain pinned to their bundled
/// arguments.
///
/// Installing a missing agent or adapter is Agent Management's install, so it
/// is gated the same way: [requireAgentManagementAccess] runs first and
/// offers Pro to a user without it.
Future<({AcpLaunchCommand? override, bool terminal})?>
resolveAcpRemoteProviderLaunch({
  required BuildContext context,
  required SshSession session,
  required AcpBuiltinProvider provider,
  required bool canUseTerminalCli,
  required Future<bool> Function() requireAgentManagementAccess,
  MonkeyMuxService? monkeyMux,
  bool startInYoloMode = false,
  ValueChanged<AcpLaunchProfile>? onProfileSelected,
}) async {
  String? unavailableReason;
  // A probe that failed says nothing about what the host is missing.
  var probeFailed = false;
  final Map<String, String> found;
  Iterable<String> candidates = const [];
  if (provider.id == AcpBuiltinProviderIds.antigravity) {
    found = const {};
    try {
      candidates = [
        await resolveAntigravityAcpExecutable(session, monkeyMux: monkeyMux),
      ];
    } on AntigravityAcpUnavailable catch (error) {
      unavailableReason = error.message;
      probeFailed = error.probeFailed;
    }
  } else {
    found = await loadAcpRemoteExecutables(session, monkeyMux: monkeyMux);
    if (!context.mounted) return null;
    final missing = provider.executableProbe.requiredExecutableNames
        .where((name) => !found.containsKey(name))
        .toList();
    if (missing.isNotEmpty) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('${provider.label} unavailable'),
          content: Text(
            'Install ${missing.join(', ')} on this host before starting ${provider.label} native chat.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return null;
    }
    candidates = provider.executableProbe.candidateExecutableNames
        .map((name) => found[name])
        .nonNulls;
    if (candidates.isEmpty && !acpRemoteExecutableProbeCompleted(session)) {
      probeFailed = true;
      unavailableReason =
          'Could not check this host for ${provider.label}. Try again to '
          'start native chat.';
    }
  }
  for (final executable in candidates) {
    final status = await _checkAcpSupport(
      session,
      provider,
      executable,
      monkeyMux,
    );
    if (status == AcpSupportStatus.missing) {
      if (!context.mounted ||
          !await _confirmAcpSupportInstall(context, provider) ||
          !context.mounted ||
          !await _runAcpInstall(
            context,
            session,
            provider,
            command: buildAcpSupportRepairCommand(
              provider.supportCheck!,
              executable,
              isWindows: session.remoteIsWindows,
            ),
            subject: '${provider.label} ACP support',
            event: 'support_install',
          )) {
        return null;
      }
      (_acpSupportedExecutables[session] ??= <String>{}).add(executable);
    }
    if (!context.mounted) return null;
    final resolved = AcpLaunchCommand(
      executable: executable,
      arguments: provider.launchCommand.arguments,
    );
    final profiled = await resolveAcpLaunchProfile(
      monkeyMux: monkeyMux,
      context: context,
      session: session,
      provider: provider,
      resolvedCommand: resolved,
      onProfileSelected: onProfileSelected,
    );
    if (profiled == null) return null;
    return (
      override: applyAcpAgentLaunchSettings(
        provider: provider,
        command: profiled,
        startInYoloMode: startInYoloMode,
      ),
      terminal: false,
    );
  }

  // Install what Agent Management lists for this provider, with the command
  // that screen runs: the adapter's own package, or the agent CLI when its
  // ACP server ships inside it.
  final runtime = probeFailed
      ? null
      : agentRuntimeDefinitions
            .where((definition) => definition.tool == provider.tool)
            .sorted(
              (a, b) => (a.kind == AgentRuntimeKind.acpAdapter ? 0 : 1)
                  .compareTo(b.kind == AgentRuntimeKind.acpAdapter ? 0 : 1),
            )
            .firstOrNull;
  final installSummary = runtime == null
      ? null
      : _acpInstallSummary(runtime, windows: session.remoteIsWindows);
  final missingNpm =
      (installSummary?.startsWith('npm ') ?? false) &&
      !found.containsKey('npm');
  final installCommand = runtime == null || missingNpm
      ? null
      : buildAgentInstallCommand(
          runtime,
          windows: session.remoteIsWindows,
          update: false,
        );
  final isAdapter = runtime?.kind == AgentRuntimeKind.acpAdapter;
  // What gets installed, as the dialogs name it.
  final subject = isAdapter
      ? '${provider.label} adapter'
      : runtime?.label ?? provider.label;
  final missing = isAdapter
      ? 'Native chat talks to ${provider.label} through its ACP adapter, '
            'which is not installed on this host.'
      : unavailableReason ??
            'Native chat needs $subject, which is not installed on this '
                'host.';
  if (!context.mounted) return null;
  final choice = await showDialog<_AcpUnavailableChoice>(
    context: context,
    builder: (context) => _AcpUnavailableDialog(
      title: installCommand != null
          ? isAdapter
                ? 'Install the $subject?'
                : unavailableReason == null
                ? 'Install $subject?'
                : 'Install or update $subject?'
          : missingNpm
          ? '$subject not installed'
          : '${provider.label} unavailable',
      message: installCommand != null
          ? '$missing MonkeySSH can install it the way Agent Management '
                'does, then start the chat.'
          : missingNpm
          ? '$missing Installing it needs npm, which this host’s shell does '
                'not have.'
          : unavailableReason ??
                'The native provider executable is not available in this '
                    'host’s interactive shell.',
      command: installCommand == null ? null : installSummary,
      canInstall: installCommand != null,
      canUseTerminalCli: canUseTerminalCli,
    ),
  );
  switch (choice) {
    case _AcpUnavailableChoice.terminal:
      return (override: null, terminal: true);
    case _AcpUnavailableChoice.install:
      if (!await requireAgentManagementAccess()) {
        // Back from the Pro screen without it: the terminal CLI is still a
        // way forward, so ask again.
        if (!context.mounted) return null;
        return resolveAcpRemoteProviderLaunch(
          monkeyMux: monkeyMux,
          context: context,
          session: session,
          provider: provider,
          canUseTerminalCli: canUseTerminalCli,
          requireAgentManagementAccess: requireAgentManagementAccess,
          startInYoloMode: startInYoloMode,
          onProfileSelected: onProfileSelected,
        );
      }
      if (!context.mounted ||
          !await _runAcpInstall(
            context,
            session,
            provider,
            command: installCommand!,
            subject: subject,
            event: 'adapter_install',
            verify: () async {
              invalidateAcpRemoteExecutables(session);
              if (provider.id == AcpBuiltinProviderIds.antigravity) {
                try {
                  await resolveAntigravityAcpExecutable(
                    session,
                    monkeyMux: monkeyMux,
                  );
                  return null;
                } on AntigravityAcpUnavailable catch (error) {
                  return error.probeFailed
                      ? error.message
                      : 'The install finished, but the Antigravity CLI on '
                            'this host still has no built-in ACP server.';
                }
              }
              final installed = await loadAcpRemoteExecutables(
                session,
                monkeyMux: monkeyMux,
              );
              final names = provider.executableProbe.candidateExecutableNames;
              if (names.any(installed.containsKey)) return null;
              return !acpRemoteExecutableProbeCompleted(session)
                  ? 'The install finished, but this host could not be '
                        'checked for ${names.first}. Start the chat again.'
                  : 'The install finished, but ${names.first} is not on this '
                        'host’s PATH. Add its install directory to your '
                        'shell profile, then start the chat again.';
            },
          ) ||
          !context.mounted) {
        return null;
      }
      // The executable resolves now, so this does not ask again.
      return resolveAcpRemoteProviderLaunch(
        monkeyMux: monkeyMux,
        context: context,
        session: session,
        provider: provider,
        canUseTerminalCli: canUseTerminalCli,
        requireAgentManagementAccess: requireAgentManagementAccess,
        startInYoloMode: startInYoloMode,
        onProfileSelected: onProfileSelected,
      );
    case _AcpUnavailableChoice.cancel:
    case null:
      return null;
  }
}

/// What installing [runtime] runs, as the dialog shows it: the official
/// installer's address when there is one, the package command otherwise.
/// Mirrors the choice [buildAgentInstallCommand] makes for a new install.
String? _acpInstallSummary(
  AgentRuntimeDefinition runtime, {
  required bool windows,
}) =>
    (windows ? runtime.windowsInstallerUrl : runtime.posixInstallerUrl) ??
    switch (runtime.registry) {
      AgentPackageRegistry.npm =>
        'npm install -g ${runtime.packageName}@latest',
      AgentPackageRegistry.pipx => 'pipx install ${runtime.installPackageSpec}',
      null => null,
    };

enum _AcpUnavailableChoice { install, terminal, cancel }

/// Says why a provider cannot start natively and offers the ways forward:
/// install the missing adapter, open the terminal CLI, or cancel.
///
/// The actions stack full width so three of them fit a phone and stay in
/// reach of a thumb, with the single filled button marking the way forward.
class _AcpUnavailableDialog extends StatelessWidget {
  const _AcpUnavailableDialog({
    required this.title,
    required this.message,
    required this.command,
    required this.canInstall,
    required this.canUseTerminalCli,
  });

  final String title;
  final String message;
  final String? command;
  final bool canInstall;
  final bool canUseTerminalCli;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    void close(_AcpUnavailableChoice choice) => Navigator.pop(context, choice);
    const terminalLabel = Text('Use terminal CLI');
    return AlertDialog(
      // The default 40 leaves a phone too little width for the command.
      insetPadding: const EdgeInsets.all(24),
      title: Text(title),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Only the explanation scrolls, so the actions stay on screen at
            // any text size.
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      message,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                    if (command case final command?) ...[
                      const SizedBox(height: 16),
                      _AcpMachineText(command),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            if (canInstall)
              FilledButton(
                onPressed: () => close(_AcpUnavailableChoice.install),
                child: const Text('Install and start'),
              ),
            if (canUseTerminalCli) ...[
              if (canInstall) const SizedBox(height: 8),
              if (canInstall)
                OutlinedButton(
                  onPressed: () => close(_AcpUnavailableChoice.terminal),
                  child: terminalLabel,
                )
              else
                FilledButton(
                  onPressed: () => close(_AcpUnavailableChoice.terminal),
                  child: terminalLabel,
                ),
            ],
            const SizedBox(height: 4),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: scheme.onSurfaceVariant,
                minimumSize: const Size.fromHeight(48),
              ),
              onPressed: () => close(_AcpUnavailableChoice.cancel),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }
}

/// A command or its output, set apart as what the host runs or printed.
class _AcpMachineText extends StatelessWidget {
  const _AcpMachineText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: SelectableText(
          text,
          style: FluttyTheme.monoStyle.copyWith(
            fontSize: 12.5,
            height: 1.5,
            color: scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

const _acpSupportInstallTimeout = Duration(minutes: 10);
final _acpSupportedExecutables = Expando<Set<String>>('acp-supported');

/// Runs [provider]'s support check against [executable].
///
/// A passing check is remembered for the SSH session. A check that fails to
/// run or times out reports [AcpSupportStatus.unknown], which never blocks the
/// launch.
Future<AcpSupportStatus> _checkAcpSupport(
  SshSession session,
  AcpBuiltinProvider provider,
  String executable,
  MonkeyMuxService? monkeyMux,
) async {
  final check = provider.supportCheck;
  if (check == null) return AcpSupportStatus.supported;
  final supported = _acpSupportedExecutables[session] ??= <String>{};
  if (supported.contains(executable)) return AcpSupportStatus.supported;
  final startedAt = DateTime.now();
  try {
    final result = await runAcpSupportCommand(
      session,
      buildAcpSupportCheckCommand(
        check,
        executable,
        isWindows: session.remoteIsWindows,
      ),
      acpSupportCheckTimeout,
      monkeyMux: monkeyMux,
    );
    final status = parseAcpSupportCheckOutput(result.stdout);
    if (status == AcpSupportStatus.supported) supported.add(executable);
    DiagnosticsLogService.instance.info(
      'acp.launch',
      'support_check_complete',
      fields: {
        'connectionId': session.connectionId,
        'provider': provider.telemetryCategory,
        'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        'status': status.name,
      },
    );
    return status;
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'acp.launch',
      'support_check_failed',
      fields: {
        'connectionId': session.connectionId,
        'provider': provider.telemetryCategory,
        'errorType': error.runtimeType,
      },
    );
    return AcpSupportStatus.unknown;
  }
}

/// Explains that [provider] cannot serve ACP on this host and asks whether to
/// install what it is missing.
Future<bool> _confirmAcpSupportInstall(
  BuildContext context,
  AcpBuiltinProvider provider,
) async {
  final install = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('${provider.label} needs ACP support'),
      content: Text(
        '${provider.supportCheck!.missingMessage} MonkeySSH can install them '
        'into the Python environment ${provider.label} runs from, then start '
        'the chat.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Install and start'),
        ),
      ],
    ),
  );
  return install ?? false;
}

/// Runs the install [command] for [subject] behind a progress dialog and
/// returns whether it succeeded. [verify] then checks the result, returning
/// what is still wrong or `null`.
///
/// A failure shows the end of the install output, which stays on screen and
/// out of diagnostics.
Future<bool> _runAcpInstall(
  BuildContext context,
  SshSession session,
  AcpBuiltinProvider provider, {
  required String command,
  required String subject,
  required String event,
  Future<String?> Function()? verify,
}) async {
  final navigator = Navigator.of(context);
  // Track the route itself: the install can finish before the dialog builds,
  // and an app lock can remove the dialog while the install runs.
  final progress = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (context) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(width: 20),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Installing $subject…',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'This can take a minute.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
  unawaited(navigator.push(progress));
  final startedAt = DateTime.now();
  String? failure;
  // Install output reads as machine text; our own explanations do not.
  var failureIsOutput = false;
  try {
    final result = await runAcpSupportCommand(
      session,
      command,
      _acpSupportInstallTimeout,
    );
    DiagnosticsLogService.instance.info(
      'acp.launch',
      '${event}_complete',
      fields: {
        'connectionId': session.connectionId,
        'provider': provider.telemetryCategory,
        'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        'exitCode': result.exitCode,
      },
    );
    if (result.exitCode == 0) {
      failure = await verify?.call();
    } else {
      final lines = const LineSplitter().convert(result.output.trim());
      failure = lines
          .skip(lines.length > 12 ? lines.length - 12 : 0)
          .join('\n');
      failureIsOutput = failure.isNotEmpty;
      if (failure.isEmpty) {
        failure = 'The install exited with ${result.exitCode}.';
      }
    }
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'acp.launch',
      '${event}_failed',
      fields: {
        'connectionId': session.connectionId,
        'provider': provider.telemetryCategory,
        'errorType': error.runtimeType,
      },
    );
    failure = error is TimeoutException
        ? 'The install did not finish in time.'
        : 'The install could not run on this host.';
  } finally {
    // Popping blindly could remove whatever replaced the dialog.
    if (progress.isActive) navigator.removeRoute(progress);
  }
  if (failure == null) return true;
  if (!context.mounted) return false;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Could not install $subject'),
      content: SingleChildScrollView(
        child: failureIsOutput ? _AcpMachineText(failure!) : Text(failure!),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    ),
  );
  return false;
}

/// Applies global terminal-agent settings before a provider's ACP entrypoint.
///
/// Direct ACP implementations use the same profile/YOLO argument plan as their
/// terminal CLI. Adapter executables keep their pinned argv; native YOLO still
/// applies generically when MonkeySSH answers ACP permission requests.
AcpLaunchCommand applyAcpAgentLaunchSettings({
  required AcpBuiltinProvider provider,
  required AcpLaunchCommand command,
  required bool startInYoloMode,
}) {
  if (!startInYoloMode) return command;
  final tool = agentLaunchToolForBuiltinAcpProviderId(provider.id);
  if (tool == null ||
      !_isResolvedTerminalExecutable(tool, command.executable)) {
    return command;
  }
  final profileSupport = provider.launchProfileSupport;
  String? profile;
  if (profileSupport != null &&
      command.arguments.length >= 2 &&
      command.arguments.first == profileSupport.profileOption) {
    profile = command.arguments[1];
  }
  return AcpLaunchCommand(
    executable: command.executable,
    arguments: <String>[
      ...buildAgentGlobalLaunchArguments(
        tool,
        startInYoloMode: true,
        launchProfile: profile,
        quoteProfileForShell: false,
        acpEntrypoint: true,
      ),
      ...provider.launchCommand.arguments,
    ],
  );
}

bool _isResolvedTerminalExecutable(AgentLaunchTool tool, String executable) {
  final name = normalizeCommandBasename(
    executable.replaceAll(r'\', '/').split('/').last,
  );
  return tool.candidateCommandNames.any(
    (candidate) => candidate.toLowerCase() == name,
  );
}

/// Discovers and, when necessary, asks which isolated provider profile to use.
///
/// The returned profile is shared by terminal and native launches. Discovery
/// failures and a single profile preserve one-tap launch; `null` means the user
/// explicitly cancelled a picker containing multiple profiles.
Future<AcpLaunchProfile?> selectAcpLaunchProfile({
  required BuildContext context,
  required SshSession session,
  required AcpBuiltinProvider provider,
  MonkeyMuxService? monkeyMux,
}) async {
  final support = provider.launchProfileSupport;
  if (support == null) {
    return const AcpLaunchProfile(argument: null, label: 'Default');
  }

  List<AcpLaunchProfile> profiles;
  try {
    final discoveryCommand = buildAcpLaunchProfileDiscoveryCommand(
      support: support,
      isWindows: session.remoteIsWindows,
    );
    final result = await runAcpSupportCommand(
      session,
      discoveryCommand,
      acpSupportCheckTimeout,
      monkeyMux: monkeyMux,
    );
    profiles = parseAcpLaunchProfiles(result.stdout, support);
  } on Object {
    profiles = parseAcpLaunchProfiles('', support);
  }

  if (profiles.length <= 1) return profiles.single;
  if (!context.mounted) return null;
  final selected = await showAcpLaunchProfilePicker(
    context: context,
    providerLabel: provider.label,
    profiles: profiles,
  );
  if (selected == null) return null;
  return AcpLaunchProfile(
    argument: selected.argument,
    label: selected.label,
    isActive: selected.isActive,
    showInTitle: true,
  );
}

/// Applies the shared launch-profile choice to a resolved ACP executable.
Future<AcpLaunchCommand?> resolveAcpLaunchProfile({
  required BuildContext context,
  required SshSession session,
  required AcpBuiltinProvider provider,
  required AcpLaunchCommand resolvedCommand,
  MonkeyMuxService? monkeyMux,
  ValueChanged<AcpLaunchProfile>? onProfileSelected,
}) async {
  final support = provider.launchProfileSupport;
  if (support == null) return resolvedCommand;
  final selected = await selectAcpLaunchProfile(
    monkeyMux: monkeyMux,
    context: context,
    session: session,
    provider: provider,
  );
  if (selected == null) return null;
  onProfileSelected?.call(selected);
  return support.apply(resolvedCommand, selected.argument);
}

/// Shows the one-handed launch-profile chooser used by profile-aware agents.
Future<AcpLaunchProfile?> showAcpLaunchProfilePicker({
  required BuildContext context,
  required String providerLabel,
  required List<AcpLaunchProfile> profiles,
}) => showModalBottomSheet<AcpLaunchProfile>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (sheetContext) {
    final theme = Theme.of(sheetContext);
    final scheme = theme.colorScheme;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.72,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Choose $providerLabel profile',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Select the isolated profile for this native session.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Cancel',
                  onPressed: () => Navigator.pop(sheetContext),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outlineVariant),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: profiles.length,
              itemBuilder: (context, index) {
                final profile = profiles[index];
                return ListTile(
                  leading: Icon(
                    profile.argument == null || profile.label == 'Default'
                        ? Icons.settings_outlined
                        : Icons.account_tree_outlined,
                  ),
                  title: Text(
                    profile.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  trailing: profile.isActive
                      ? Text(
                          'Current',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        )
                      : null,
                  onTap: () => Navigator.pop(sheetContext, profile),
                );
              },
            ),
          ),
        ],
      ),
    );
  },
);

/// Requests permission to install or update the bundled MonkeyMux helper used
/// by persistent ACP sessions.
Future<bool> confirmAcpMonkeyMuxInstall(
  BuildContext context,
  MonkeyMuxInstallRequest request,
) async {
  if (!context.mounted) {
    return false;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Install or update MonkeyMux?'),
      content: Text(
        'Agent sessions use MonkeyMux ${request.version} on this host so work '
        'can survive reconnects. The bundled ${request.platform} helper will '
        'be installed in your user account.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Continue'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Formats a provider display label when a non-default launch [profile] should
/// appear in the window/session title.
String? formatAcpProfileProviderLabel(
  String? providerLabel,
  AcpLaunchProfile? profile,
) {
  if (profile == null || !profile.showInTitle) {
    return null;
  }
  return '${providerLabel ?? 'Agent'} · ${profile.label}';
}

/// Runs [launch] and, when blocked by free-tier concurrency limits, resolves
/// the block via [resolveAcpConcurrencyBlock] and relaunches once.
///
/// When [isCurrent] is supplied and returns `false` after the initial launch
/// completes, the original result is returned without prompting.
Future<AcpSessionLaunchResult?> runAcpLaunchWithConcurrencyResolution(
  BuildContext context,
  WidgetRef ref, {
  required Future<AcpSessionLaunchResult?> Function(List<AcpSessionKey> replace)
  launch,
  bool Function(AcpConcurrencyRequiresChoice decision)? allowStopAndContinue,
  bool Function()? isCurrent,
  Future<void>? cancellation,
}) async {
  final result = await launch(const <AcpSessionKey>[]);
  if (isCurrent != null && !isCurrent()) {
    return result;
  }
  if (result is AcpSessionLaunchBlocked && context.mounted) {
    return resolveAcpConcurrencyBlock(
      context,
      ref,
      result.decision,
      relaunch: launch,
      allowStopAndContinue: allowStopAndContinue?.call(result.decision) ?? true,
      cancellation: cancellation,
    );
  }
  return result;
}

/// The built-in agents a host can run for a handed-off task, started the way
/// the new-window menu starts them but without asking the user anything.
///
/// An agent whose ACP support is not installed is listed, since its command
/// exists, but cannot be started: installing is the user's decision, which
/// they make by opening that agent's chat themselves.
final class RemoteAcpHandoffAgents implements AcpHandoffAgents {
  /// Creates the lookup.
  RemoteAcpHandoffAgents({
    required SshSession? Function(int hostId) sessionFor,
    required Future<bool> Function(int hostId) startsInYoloMode,
    MonkeyMuxService? monkeyMux,
  }) : _sessionFor = sessionFor,
       _startsInYoloMode = startsInYoloMode,
       _monkeyMux = monkeyMux;

  final SshSession? Function(int hostId) _sessionFor;
  final Future<bool> Function(int hostId) _startsInYoloMode;
  final MonkeyMuxService? _monkeyMux;

  /// The short id agents name [provider] by.
  static String agentId(AcpBuiltinProvider provider) => switch (provider.tool) {
    AgentLaunchTool.antigravity => 'antigravity',
    AgentLaunchTool.cursorAgent => 'cursor',
    final tool => tool.commandName,
  };

  @override
  Future<List<AcpHandoffAgent>> list(int hostId) async {
    final session = _sessionFor(hostId);
    if (session == null) return const <AcpHandoffAgent>[];
    final Map<String, String> found;
    try {
      found = await loadAcpRemoteExecutables(session, monkeyMux: _monkeyMux);
    } on Object {
      return const <AcpHandoffAgent>[];
    }
    return [
      for (final provider in acpBuiltinProviders)
        if (provider.executableProbe.requiredExecutableNames.every(
              found.containsKey,
            ) &&
            provider.executableProbe.candidateExecutableNames.any(
              found.containsKey,
            ))
          AcpHandoffAgent(
            id: agentId(provider),
            providerId: provider.id,
            label: provider.label,
            aliases: [provider.tool.commandName, provider.tool.label],
          ),
    ];
  }

  @override
  Future<AcpHandoffLaunch> resolve(int hostId, AcpHandoffAgent agent) async {
    final session = _sessionFor(hostId);
    final provider = acpBuiltinProviders.firstWhereOrNull(
      (candidate) => candidate.id == agent.providerId,
    );
    if (session == null || provider == null) {
      return AcpHandoffLaunch.unavailable(
        '${agent.label} is not available on this machine.',
      );
    }
    final startInYoloMode = await _startsInYoloMode(hostId);
    final Iterable<String> candidates;
    if (provider.id == AcpBuiltinProviderIds.antigravity) {
      try {
        candidates = [
          await resolveAntigravityAcpExecutable(session, monkeyMux: _monkeyMux),
        ];
      } on AntigravityAcpUnavailable catch (error) {
        return AcpHandoffLaunch.unavailable(error.message);
      }
    } else {
      final found = await loadAcpRemoteExecutables(
        session,
        monkeyMux: _monkeyMux,
      );
      candidates = provider.executableProbe.candidateExecutableNames
          .map((name) => found[name])
          .nonNulls;
    }
    for (final executable in candidates) {
      final status = await _checkAcpSupport(
        session,
        provider,
        executable,
        _monkeyMux,
      );
      if (status == AcpSupportStatus.missing) continue;
      return AcpHandoffLaunch.ready(
        command: applyAcpAgentLaunchSettings(
          provider: provider,
          command: AcpLaunchCommand(
            executable: executable,
            arguments: provider.launchCommand.arguments,
          ),
          startInYoloMode: startInYoloMode,
        ),
        autoApprovePermissions: startInYoloMode,
      );
    }
    return AcpHandoffLaunch.unavailable(
      '${agent.label} is not set up for native chat on this machine. The '
      'user needs to start a ${agent.label} chat from MonkeySSH once, which '
      'offers to install what is missing.',
    );
  }
}

/// The app's agent handoff service, registered with the session manager.
///
/// Read it (or [acpHandoffEventsProvider]) once before native chats start so
/// their agents get the handoff tools; the terminal screen does.
final acpHandoffServiceProvider = Provider<AcpHandoffService>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final preferences = ref.watch(hostCliLaunchPreferencesServiceProvider);
  final service = AcpHandoffService(
    manager: ref.watch(acpSessionManagerProvider),
    agents: RemoteAcpHandoffAgents(
      sessionFor: (hostId) => sshService.getSessionsForHost(hostId).firstOrNull,
      startsInYoloMode: (hostId) async =>
          (await preferences.getPreferencesForHost(hostId)).startInYoloMode,
      monkeyMux: ref.watch(monkeyMuxServiceProvider),
    ),
    isEnabled: () => ref.read(acpAgentHandoffNotifierProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

/// Handed-off tasks starting and ending, from [acpHandoffServiceProvider].
final acpHandoffEventsProvider = Provider<Stream<AcpHandoffEvent>>(
  (ref) => ref.watch(acpHandoffServiceProvider).events,
);
