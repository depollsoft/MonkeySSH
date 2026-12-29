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
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/agent_runtime_info.dart';
import '../../domain/services/acp_concurrency_policy.dart';
import '../../domain/services/acp_executable_probe.dart';
import '../../domain/services/acp_launch_profile_service.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monkeymux_acp_bridge_service.dart';
import '../../domain/services/monkeymux_installer_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/shell_quoting.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/windows_remote_powershell.dart';
import 'acp_concurrency_choice.dart';
import 'acp_launch_routes.dart';
import 'connection_attempt_dialog.dart';

export '../../domain/models/acp_provider.dart' show applyAcpAgentLaunchSettings;
export '../../domain/services/acp_handoff_agent_discovery.dart'
    show RemoteAcpHandoffAgents, acpHandoffServiceProvider;

/// Reuses an active SSH session for [hostId], or connects through the standard
/// progress and error surface when the host is currently disconnected.
Future<SshConnectionResult> ensureAcpHostConnection(
  BuildContext context,
  WidgetRef ref,
  int hostId, {
  Host? knownHost,
  ShareRouteRegistration? registerShareRoute,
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
  return connectToHostWithProgressDialog(
    context,
    ref,
    host,
    forceNew: false,
    registerShareRoute: registerShareRoute,
  );
}

/// Returns the terminal recovery command for [providerId], if the provider is
/// a built-in that advertises one for [errorKind].
///
/// When [errorKind] is [AcpSessionErrorKind.keychainLocked], returns the
/// provider's dedicated keychain-unlock command, or `null` when it has none.
/// Otherwise returns the provider's sign-in command.
AcpLaunchCommand? acpTerminalAuthCommandFor(
  String providerId, {
  AcpSessionErrorKind? errorKind,
}) {
  final provider = acpBuiltinProviderForId(providerId);
  if (provider == null) return null;
  if (errorKind == AcpSessionErrorKind.keychainLocked) {
    return provider.keychainUnlockCommand;
  }
  return provider.terminalAuthCommand;
}

/// Resolves the terminal recovery command using the same executable probe as
/// native launch.
///
/// When [errorKind] is [AcpSessionErrorKind.keychainLocked], selects the
/// provider's keychain-unlock command instead of its sign-in command. When the
/// chosen command's executable resolves on standard `PATH` (for example
/// `opencode2` vs `opencode`, `github-copilot` vs `copilot`, `agent` vs
/// `cursor-agent`, or `muse`), the clean bare command name is used so the
/// copied command stays concise and avoids Windows `.ps1` shim paths. When an
/// explicit environment override points outside `PATH` (for example Muse's
/// `MUSE_CODE_EXECUTABLE`) or a `PATH` lookup was shadowed by a rejected alias
/// (such as Grok Build's `cursor-agent` alias), the resolved executable path is
/// substituted instead so recovery invokes the detected CLI rather than the
/// shadowing alias. Any other command is returned as declared.
Future<AcpLaunchCommand?> resolveAcpTerminalAuthCommand({
  required String providerId,
  SshSession? session,
  MonkeyMuxService? monkeyMux,
  AcpSessionErrorKind? errorKind,
}) async {
  final provider = acpBuiltinProviderForId(providerId);
  final command = acpTerminalAuthCommandFor(providerId, errorKind: errorKind);
  if (command == null || session == null) {
    return command;
  }
  final probe = provider!.executableProbe;
  final candidates = probe.candidateExecutableNames;
  final isCandidate = candidates.contains(command.executable);
  final isDependency =
      probe.requiredExecutableNames.contains(command.executable) ||
      probe.executableOverrideEnvironmentVariables.containsKey(
        command.executable,
      );
  if (!isCandidate && !isDependency) {
    return command;
  }
  try {
    final probeResult = await loadAcpRemoteExecutableProbeResult(
      session,
      monkeyMux: monkeyMux,
    );
    final found = probeResult.paths;
    final overrides = probeResult.overrides;
    String selectExecutable(String name, String resolvedPath) =>
        overrides.contains(name) ? resolvedPath : name;

    if (isCandidate) {
      for (final candidate in candidates) {
        final resolvedPath = found[candidate];
        if (resolvedPath != null && resolvedPath.isNotEmpty) {
          return AcpLaunchCommand(
            executable: selectExecutable(candidate, resolvedPath),
            arguments: command.arguments,
          );
        }
      }
    } else {
      final resolvedPath = found[command.executable];
      if (resolvedPath != null && resolvedPath.isNotEmpty) {
        return AcpLaunchCommand(
          executable: selectExecutable(command.executable, resolvedPath),
          arguments: command.arguments,
        );
      }
    }
  } on Object {
    // Keep the normal recovery action available if the probe cannot complete.
  }
  return command;
}

final _plainPosixAuthToken = RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$');
final _plainWindowsAuthToken = RegExp(r'^[A-Za-z0-9_.:\\/-]+$');
final _unsafeWindowsDoubleQuotedCommandChars = RegExp(r'["%!$`\r\n]');

bool _isWindowsPowerShellScriptPath(String path) =>
    path.trim().toLowerCase().endsWith('.ps1');

/// Formats [command] as a shell command for pasting or running in the remote
/// terminal, shell-quoting executables and arguments whose paths contain spaces
/// or shell metacharacters.
String formatAcpTerminalAuthCommand(
  AcpLaunchCommand command, {
  bool windows = false,
}) {
  if (!windows) {
    return command.argv
        .map(
          (token) => _plainPosixAuthToken.hasMatch(token)
              ? token
              : shellEscapePosixArg(token),
        )
        .join(' ');
  }
  final normalizedExecutable =
      RegExp('^[A-Za-z]:/').hasMatch(command.executable) ||
          command.executable.startsWith('//')
      ? command.executable.replaceAll('/', r'\')
      : command.executable;
  final isPs1 = _isWindowsPowerShellScriptPath(normalizedExecutable);
  final argv = <String>[normalizedExecutable, ...command.arguments];
  if (!isPs1 && argv.every(_plainWindowsAuthToken.hasMatch)) {
    return argv.join(' ');
  }
  final psInvocation = [
    '&',
    powerShellSingleQuote(normalizedExecutable),
    for (final arg in command.arguments)
      if (_plainWindowsAuthToken.hasMatch(arg))
        arg
      else
        powerShellSingleQuote(arg),
  ].join(' ');
  if (_unsafeWindowsDoubleQuotedCommandChars.hasMatch(psInvocation)) {
    return buildWindowsPowerShellCommand(psInvocation);
  }
  // Never emit a bare `.ps1` path on Windows: cmd.exe cannot execute `.ps1`
  // files directly and restricted PowerShell policies block it.
  final executionPolicy = isPs1 ? '-ExecutionPolicy Bypass ' : '';
  return 'powershell -NoProfile $executionPolicy-Command "$psInvocation"';
}

/// Copies the provider's terminal recovery command for [hostId] to the
/// clipboard and confirms with a snackbar. Returns the resolved command, or
/// `null` when the provider has none; callers then open the terminal.
Future<AcpLaunchCommand?> copyAcpTerminalAuthCommand(
  BuildContext context,
  WidgetRef ref, {
  required String providerId,
  required int hostId,
  AcpSessionErrorKind? errorKind,
}) async {
  final session = ref
      .read(sshServiceProvider)
      .getSessionsForHost(hostId)
      .firstOrNull;
  final command = await resolveAcpTerminalAuthCommand(
    providerId: providerId,
    session: session,
    monkeyMux: ref.read(monkeyMuxServiceProvider),
    errorKind: errorKind,
  );
  if (command == null || !context.mounted) {
    return command;
  }
  final messenger = ScaffoldMessenger.of(context);
  await Clipboard.setData(
    ClipboardData(
      text: formatAcpTerminalAuthCommand(
        command,
        windows: session?.remoteIsWindows ?? false,
      ),
    ),
  );
  final message = errorKind == AcpSessionErrorKind.keychainLocked
      ? 'Keychain unlock command copied — run it in the terminal.'
      : 'Sign-in command copied — run it in the terminal.';
  messenger.showSnackBar(SnackBar(content: Text(message)));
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
///
/// Probing the host can take a while. Once [stillWanted] says no, this asks
/// nothing and returns `null` where it would have asked.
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
  bool Function()? stillWanted,
}) async {
  String? unavailableReason;
  // A probe that failed says nothing about what the host is missing.
  var probeFailed = false;
  final Map<String, String> found;
  Iterable<String> candidates = const [];
  final supportCheck = provider.supportCheck;
  if (supportCheck?.failClosed ?? false) {
    found = const {};
    try {
      candidates = [
        await resolveBuiltinAcpExecutable(
          session,
          provider,
          monkeyMux: monkeyMux,
        ),
      ];
    } on AcpProviderSupportUnavailable catch (error) {
      unavailableReason = error.message;
      probeFailed = error.probeFailed;
    }
  } else {
    found = await loadAcpRemoteExecutables(
      session,
      monkeyMux: monkeyMux,
      launching: provider,
    );
    if (!context.mounted) return null;
    final missing = provider.executableProbe.requiredExecutableNames
        .where((name) => !found.containsKey(name))
        .toList();
    if (missing.isNotEmpty) {
      if (stillWanted?.call() == false) return null;
      await showAcpLaunchDialog<void>(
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
    final status = await checkBuiltinAcpSupport(
      session,
      provider,
      executable,
      monkeyMux: monkeyMux,
    );
    if (status == AcpSupportStatus.missing &&
        supportCheck is AcpPythonExtraSupportCheck) {
      if (!context.mounted ||
          stillWanted?.call() == false ||
          !await _confirmAcpSupportInstall(context, provider) ||
          !context.mounted ||
          !await _runAcpInstall(
            context,
            session,
            provider,
            command: buildAcpSupportRepairCommand(
              supportCheck,
              executable,
              isWindows: session.remoteIsWindows,
            ),
            subject: '${provider.label} ACP support',
            event: 'support_install',
          )) {
        return null;
      }
      markBuiltinAcpSupportVerified(session, provider, executable);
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
      stillWanted: stillWanted,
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
            (provider.isDeprecated
                ? provider.deprecationNotice ??
                      '${provider.label} is deprecated and not installed on '
                          'this host.'
                : 'Native chat needs $subject, which is not installed on this '
                      'host.');
  if (unavailableReason == null && provider.isDeprecated) {
    unavailableReason =
        provider.deprecationNotice ??
        '${provider.label} is deprecated and not installed on this host.';
  }
  if (!context.mounted || stillWanted?.call() == false) return null;
  final choice = await showAcpLaunchDialog<_AcpUnavailableChoice>(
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
          stillWanted: stillWanted,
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
              if (supportCheck is AcpHelpOutputSupportCheck) {
                try {
                  await resolveBuiltinAcpExecutable(
                    session,
                    provider,
                    monkeyMux: monkeyMux,
                  );
                  return null;
                } on AcpProviderSupportUnavailable catch (error) {
                  return error.probeFailed
                      ? error.message
                      : supportCheck.postInstallMissingMessage;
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
        stillWanted: stillWanted,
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
    (windows && runtime.wingetId != null
        ? 'winget install ${runtime.wingetId}'
        : null) ??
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

/// Explains that [provider] cannot serve ACP on this host and asks whether to
/// install what it is missing.
Future<bool> _confirmAcpSupportInstall(
  BuildContext context,
  AcpBuiltinProvider provider,
) async {
  final install = await showAcpLaunchDialog<bool>(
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
  final register = AcpLaunchScope.maybeOf(context);
  var revoked = false;
  if (register?.call(progress, onRevoke: () => revoked = true) == false) {
    return false;
  }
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
      cancelled: register == null
          ? null
          : () => revoked || !context.mounted || !progress.isActive,
    );
    if (revoked) return false;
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
  if (revoked) return false;
  if (failure == null) return true;
  if (!context.mounted) return false;
  await showAcpLaunchDialog<void>(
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

/// Discovers and, when necessary, asks which isolated provider profile to use.
///
/// The returned profile is shared by terminal and native launches. Discovery
/// failures and a single profile preserve one-tap launch; `null` means the user
/// explicitly cancelled a picker containing multiple profiles, or that
/// [stillWanted] ruled the picker out.
Future<AcpLaunchProfile?> selectAcpLaunchProfile({
  required BuildContext context,
  required SshSession session,
  required AcpBuiltinProvider provider,
  MonkeyMuxService? monkeyMux,
  bool Function()? stillWanted,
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
  if (!context.mounted || stillWanted?.call() == false) return null;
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
  bool Function()? stillWanted,
}) async {
  final support = provider.launchProfileSupport;
  if (support == null) return resolvedCommand;
  final selected = await selectAcpLaunchProfile(
    monkeyMux: monkeyMux,
    context: context,
    session: session,
    provider: provider,
    stillWanted: stillWanted,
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
}) => showAcpLaunchSheet<AcpLaunchProfile>(
  context,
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
  MonkeyMuxInstallRequest request, {
  ShareRouteRegistration? registerShareRoute,
  bool Function()? stillWanted,
}) async {
  if (stillWanted != null) request.bindApproval?.call(stillWanted);
  if (!context.mounted || stillWanted?.call() == false) {
    return false;
  }
  final confirmed = await showAcpLaunchDialog<bool>(
    context: context,
    registerShareRoute: registerShareRoute,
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
  ShareRouteRegistration? registerShareRoute,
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
      relaunch: (replace) async =>
          isCurrent?.call() == false ? null : launch(replace),
      registerShareRoute: registerShareRoute,
      allowStopAndContinue: allowStopAndContinue?.call(result.decision) ?? true,
      cancellation: cancellation,
    );
  }
  return result;
}
