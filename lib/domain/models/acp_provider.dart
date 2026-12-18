import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'agent_catalog.dart';
import 'agent_launch_preset.dart';
import 'command_names.dart';

export 'agent_catalog.dart' show AcpBuiltinProviderIds;

part 'acp_custom_provider.dart';

/// ID prefix shared by every built-in ACP provider.
const acpBuiltinProviderIdPrefix = kAgentBuiltinAcpProviderIdPrefix;

const _listEquality = ListEquality<String>();
const _mapEquality = MapEquality<String, String>();

/// Provider of an "any agent" chat: one native chat answered by whichever
/// installed agent's model is selected, turn by turn.
///
/// It is not in [acpBuiltinProviders] because nothing is installed for it:
/// MonkeyMux itself is the provider process, and starts the real agents.
const kAcpAnyAgentProviderId = kAgentAnyProviderId;

/// Name of an any-agent chat.
const kAcpAnyAgentLabel = 'Any agent';

/// The command MonkeyMux is sent for an any-agent chat. MonkeyMux runs its
/// own executable whatever this says; it only names the kind of chat.
final acpAnyAgentLaunchCommand = AcpLaunchCommand(
  executable: 'monkeymux',
  arguments: const ['acp-any'],
);

/// Returns the built-in ACP provider matching [providerId], or `null` for
/// `any-agent`, custom providers, and unrecognized IDs.
AcpBuiltinProvider? acpBuiltinProviderForId(String providerId) =>
    acpBuiltinProviders.firstWhereOrNull(
      (provider) => provider.id == providerId,
    );

/// Whether [providerId] is a provider the app defines, so its command needs
/// no approval by the user.
bool isAcpAppDefinedProviderId(String providerId) =>
    providerId == kAcpAnyAgentProviderId ||
    acpBuiltinProviderForId(providerId) != null;

/// Whether [providerId] refers to a user-defined custom provider rather than
/// an app-defined built-in or `any-agent` provider.
bool isAcpCustomProviderId(String providerId) =>
    !isAcpAppDefinedProviderId(providerId);

/// The name of a provider the app defines, or `null` for any other id.
String? acpAppDefinedProviderLabel(String providerId) =>
    providerId == kAcpAnyAgentProviderId
    ? kAcpAnyAgentLabel
    : acpBuiltinProviderForId(providerId)?.label;

/// Resolves the terminal-agent identity sharing a built-in ACP provider.
AgentLaunchTool? agentLaunchToolForBuiltinAcpProviderId(String providerId) =>
    agentToolForBuiltinAcpProviderId(providerId);

/// Resolves the built-in ACP provider for [tool], if one is registered.
AcpBuiltinProvider? acpBuiltinProviderForTool(AgentLaunchTool tool) =>
    acpBuiltinProviders.firstWhereOrNull((provider) => provider.tool == tool);

/// Returns the canonical built-in ACP provider ID for [tool].
String acpBuiltinProviderIdForTool(AgentLaunchTool tool) =>
    agentDescriptorFor(tool).identity.acpProviderId;

/// Maps a terminal-agent [tool] to an ACP provider ID.
///
/// When [providers] is supplied, selects the first matching built-in or
/// command-matching provider from [providers], returning `null` when none is
/// available. When omitted, returns the canonical built-in ACP provider ID for
/// [tool].
String? acpProviderIdForAgentLaunchTool(
  AgentLaunchTool tool, [
  List<AcpProvider>? providers,
]) {
  if (providers == null) {
    return acpBuiltinProviderIdForTool(tool);
  }
  return providers
      .firstWhereOrNull(
        (provider) =>
            (provider is AcpBuiltinProvider && provider.tool == tool) ||
            agentLaunchToolForBuiltinAcpProviderId(provider.id) == tool ||
            agentLaunchToolForCommandName(provider.launchCommand.executable) ==
                tool,
      )
      ?.id;
}

/// A single non-interactive process invocation: an executable plus its
/// arguments.
///
/// The working directory is deliberately not part of this model. The remote
/// bridge always controls the working directory a provider launches into.
@immutable
class AcpLaunchCommand {
  /// Creates a new [AcpLaunchCommand].
  ///
  /// [arguments] is defensively copied so later mutations to a caller-owned
  /// list can never change this command after construction.
  AcpLaunchCommand({
    required this.executable,
    List<String> arguments = const [],
  }) : arguments = List.unmodifiable(arguments);

  /// The executable name or path to launch.
  final String executable;

  /// Arguments passed to [executable], in order.
  final List<String> arguments;

  /// The full argument vector, with [executable] first.
  List<String> get argv => [executable, ...arguments];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpLaunchCommand &&
          executable == other.executable &&
          _listEquality.equals(arguments, other.arguments);

  @override
  int get hashCode => Object.hash(executable, _listEquality.hash(arguments));

  @override
  String toString() => 'AcpLaunchCommand(argumentCount: ${arguments.length})';
}

/// Metadata used to detect whether an ACP provider's executable is installed.
@immutable
class AcpExecutableProbe {
  /// Creates a new [AcpExecutableProbe].
  ///
  /// [candidateExecutableNames], [versionArguments],
  /// [requiredExecutableNames], and [executableOverrideEnvironmentVariables]
  /// are defensively copied so later mutations to a caller-owned collection
  /// can never change this probe after construction.
  AcpExecutableProbe({
    required List<String> candidateExecutableNames,
    List<String> versionArguments = const ['--version'],
    List<String> requiredExecutableNames = const [],
    Map<String, String> executableOverrideEnvironmentVariables = const {},
  }) : candidateExecutableNames = List.unmodifiable(candidateExecutableNames),
       versionArguments = List.unmodifiable(versionArguments),
       requiredExecutableNames = List.unmodifiable(requiredExecutableNames),
       executableOverrideEnvironmentVariables = Map.unmodifiable(
         executableOverrideEnvironmentVariables,
       );

  /// Executable names or aliases that may resolve to this provider on PATH.
  final List<String> candidateExecutableNames;

  /// Commands needed by both the installed adapter and its fallback.
  final List<String> requiredExecutableNames;

  /// Arguments used to probe the resolved executable's version.
  final List<String> versionArguments;

  /// Environment variables that, when set on the host, name the absolute path
  /// to use for an executable instead of the PATH lookup, keyed by executable
  /// name.
  final Map<String, String> executableOverrideEnvironmentVariables;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpExecutableProbe &&
          _listEquality.equals(
            candidateExecutableNames,
            other.candidateExecutableNames,
          ) &&
          _listEquality.equals(versionArguments, other.versionArguments) &&
          _listEquality.equals(
            requiredExecutableNames,
            other.requiredExecutableNames,
          ) &&
          _mapEquality.equals(
            executableOverrideEnvironmentVariables,
            other.executableOverrideEnvironmentVariables,
          );

  @override
  int get hashCode => Object.hash(
    _listEquality.hash(candidateExecutableNames),
    _listEquality.hash(versionArguments),
    _listEquality.hash(requiredExecutableNames),
    _mapEquality.hash(executableOverrideEnvironmentVariables),
  );

  @override
  String toString() =>
      'AcpExecutableProbe(candidates: $candidateExecutableNames)';
}

/// How a built-in provider stores launch profiles on the remote host.
typedef AcpLaunchProfileDiscoveryKind = AgentLaunchProfileDiscoveryKind;

/// Profile-selection metadata for a built-in ACP provider.
typedef AcpLaunchProfileSupport = AgentLaunchProfileConfig;

/// Command-line profile helpers for [AcpLaunchProfileSupport].
extension AcpLaunchProfileSupportCommand on AgentLaunchProfileConfig {
  /// Adds an explicit profile selection before the provider subcommand.
  AcpLaunchCommand apply(AcpLaunchCommand command, String? profile) {
    if (profile == null) return command;
    if (!isValidAcpLaunchProfileName(profile)) {
      throw const FormatException('Invalid ACP launch profile name');
    }
    return AcpLaunchCommand(
      executable: command.executable,
      arguments: [profileOption, profile, ...command.arguments],
    );
  }

  /// Whether [arguments] is the bundled argv plus one valid profile selector.
  bool matches(List<String> arguments, List<String> baseArguments) {
    if (_listEquality.equals(arguments, baseArguments)) return true;
    return arguments.length == baseArguments.length + 2 &&
        arguments[0] == profileOption &&
        isValidAcpLaunchProfileName(arguments[1]) &&
        _listEquality.equals(arguments.sublist(2), baseArguments);
  }
}

/// Returns whether [name] can safely be passed as one exact profile argument.
bool isValidAcpLaunchProfileName(String name) =>
    isValidAgentLaunchProfileName(name);

/// Confirms that an installed CLI can start its ACP server before a native
/// launch, and describes how MonkeySSH handles a missing server.
@immutable
sealed class AcpSupportCheck {
  const AcpSupportCheck({
    required this.arguments,
    required this.missingMessage,
  });

  /// Arguments passed to the resolved executable.
  final List<String> arguments;

  /// Explains what the installation is missing.
  final String missingMessage;

  /// Whether an executable that fails or cannot complete this check must be
  /// skipped rather than launched directly.
  bool get failClosed;
}

/// Support check for CLIs whose ACP server ships as an optional Python extra
/// and can be repaired in place.
///
/// Exit status 1 means the installation cannot serve ACP. Any other result
/// lets the launch proceed, so a CLI too old to know these arguments still
/// launches.
@immutable
final class AcpPythonExtraSupportCheck extends AcpSupportCheck {
  /// Creates an immutable Python-extra support check.
  const AcpPythonExtraSupportCheck({
    required super.arguments,
    required super.missingMessage,
    required this.distribution,
    required this.extra,
    this.selfInstallArguments = const [],
  });

  /// Python distribution that declares [extra].
  final String distribution;

  /// Optional extra whose requirements provide the ACP server.
  final String extra;

  /// Arguments for the CLI's own installer, used when the executable does not
  /// run from a Python environment MonkeySSH can find.
  final List<String> selfInstallArguments;

  @override
  bool get failClosed => false;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpPythonExtraSupportCheck &&
          _listEquality.equals(arguments, other.arguments) &&
          missingMessage == other.missingMessage &&
          distribution == other.distribution &&
          extra == other.extra &&
          _listEquality.equals(
            selfInstallArguments,
            other.selfInstallArguments,
          );

  @override
  int get hashCode => Object.hash(
    _listEquality.hash(arguments),
    missingMessage,
    distribution,
    extra,
    _listEquality.hash(selfInstallArguments),
  );
}

/// Support check for CLIs whose built-in ACP server is verified by matching a
/// pattern against combined stdout and stderr (for example `--help`).
///
/// Fails closed so older CLIs that treat unknown subcommands as prompts are
/// never launched without verified ACP support.
@immutable
final class AcpHelpOutputSupportCheck extends AcpSupportCheck {
  /// Creates an immutable help-output support check.
  const AcpHelpOutputSupportCheck({
    required super.arguments,
    required this.requiredOutputPattern,
    required super.missingMessage,
    required this.probeFailedMessage,
    required this.postInstallMissingMessage,
  });

  /// Pattern matched against combined stdout and stderr from the check.
  final RegExp requiredOutputPattern;

  /// Message shown when the remote support check fails to complete.
  final String probeFailedMessage;

  /// Message shown when reinstalling still leaves a CLI without ACP support.
  final String postInstallMissingMessage;

  @override
  bool get failClosed => true;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpHelpOutputSupportCheck &&
          _listEquality.equals(arguments, other.arguments) &&
          requiredOutputPattern.pattern ==
              other.requiredOutputPattern.pattern &&
          requiredOutputPattern.isMultiLine ==
              other.requiredOutputPattern.isMultiLine &&
          requiredOutputPattern.isCaseSensitive ==
              other.requiredOutputPattern.isCaseSensitive &&
          missingMessage == other.missingMessage &&
          probeFailedMessage == other.probeFailedMessage &&
          postInstallMissingMessage == other.postInstallMissingMessage;

  @override
  int get hashCode => Object.hash(
    _listEquality.hash(arguments),
    requiredOutputPattern.pattern,
    requiredOutputPattern.isMultiLine,
    requiredOutputPattern.isCaseSensitive,
    missingMessage,
    probeFailedMessage,
    postInstallMissingMessage,
  );
}

/// Reads a bounded remote file on the target host for a provider hook.
typedef AcpRemoteHostFileReader = Future<List<int>> Function(
  String path, {
  required int maxBytes,
});

/// Translates a persisted legacy session ID before resuming on the host.
///
/// Returns the replacement session ID, `null` to start a new native session
/// instead, or [sessionId] unchanged when no translation applies.
typedef AcpLegacyResumeSessionIdResolver = Future<String?> Function(
  String sessionId, {
  required AcpRemoteHostFileReader readHostFile,
});

/// Immutable, app-bundled definition of an ACP-compatible coding-agent
/// provider.
@immutable
class AcpBuiltinProvider implements AcpProvider {
  /// Creates a new [AcpBuiltinProvider].
  const AcpBuiltinProvider({
    required this.id,
    required this.label,
    required this.tool,
    required this.telemetryCategory,
    required this.launchCommand,
    required this.executableProbe,
    this.terminalAuthCommand,
    this.keychainUnlockCommand,
    this.adapterFallbackCommand,
    this.launchProfileSupport,
    this.posixLaunchPreamble,
    this.windowsLaunchPreamble,
    this.supportCheck,
    this.defaultLaunchEnvironment = const <String, String>{},
    this.resolveLegacyResumeSessionId,
  });

  /// Stable identifier for this provider.
  @override
  final String id;

  /// Human-readable label shown in provider pickers.
  @override
  final String label;

  /// Terminal-agent identity sharing this provider's icon, sessions and
  /// launch arguments.
  final AgentLaunchTool tool;

  /// Coarse snake_case category reported to telemetry instead of the id.
  final String telemetryCategory;

  /// Default stdio ACP launch command for this provider.
  @override
  final AcpLaunchCommand launchCommand;

  /// Executable probe metadata used to detect whether this provider is
  /// installed on a remote host.
  final AcpExecutableProbe executableProbe;

  /// Optional interactive command that opens a real terminal so the user can
  /// complete this provider's own authentication flow.
  ///
  /// This is intentionally a plain terminal command rather than an
  /// automated login: MonkeySSH never captures or stores third-party
  /// credentials.
  final AcpLaunchCommand? terminalAuthCommand;

  /// Optional interactive command that unlocks the host OS keychain when this
  /// provider reports a locked credential store (`keychainLocked`).
  final AcpLaunchCommand? keychainUnlockCommand;

  /// Pinned npx command that runs the adapter without installing it.
  ///
  /// A launch no longer offers it: a missing adapter is installed the way
  /// Agent Management installs it. It stays an approved launch, and its
  /// executable tells a launch whether the host has npm.
  final AcpLaunchCommand? adapterFallbackCommand;

  /// Optional capability for discovering and selecting isolated CLI profiles.
  final AcpLaunchProfileSupport? launchProfileSupport;

  /// Optional shell statements run before this provider's argv on a POSIX host.
  final String? posixLaunchPreamble;

  /// Optional PowerShell statements run before this provider's argv on a
  /// Windows host.
  final String? windowsLaunchPreamble;

  /// Optional check, run before a native launch, that the installed CLI
  /// includes its ACP server.
  final AcpSupportCheck? supportCheck;

  /// Environment variables every launch of this provider sets when the host
  /// has not already set them, on POSIX and Windows alike.
  ///
  /// They apply to the installed adapter and to [adapterFallbackCommand],
  /// after the user's profile is sourced, so a value the user exported wins.
  final Map<String, String> defaultLaunchEnvironment;

  /// Optional hook translating a legacy adapter session ID before resuming on
  /// this provider's current ACP server.
  final AcpLegacyResumeSessionIdResolver? resolveLegacyResumeSessionId;

  /// Whether [executable] resolves to this provider's direct CLI binary rather
  /// than a standalone ACP adapter executable (and therefore accepts global
  /// CLI flags such as YOLO arguments ahead of its ACP entrypoint).
  bool usesDirectCliExecutable(String executable) {
    final name = normalizeCommandBasename(
      executable.replaceAll(r'\', '/').split('/').last,
    );
    if (name == null) return false;
    final identity = agentDescriptorFor(tool).identity;
    if (identity.acpAdapterCommandNames.any(
      (adapter) => adapter.toLowerCase() == name,
    )) {
      return false;
    }
    return executableProbe.candidateExecutableNames.any(
      (candidate) => candidate.toLowerCase() == name,
    );
  }

  @override
  bool get isCustom => false;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBuiltinProvider &&
          id == other.id &&
          label == other.label &&
          tool == other.tool &&
          telemetryCategory == other.telemetryCategory &&
          launchCommand == other.launchCommand &&
          executableProbe == other.executableProbe &&
          terminalAuthCommand == other.terminalAuthCommand &&
          keychainUnlockCommand == other.keychainUnlockCommand &&
          adapterFallbackCommand == other.adapterFallbackCommand &&
          launchProfileSupport == other.launchProfileSupport &&
          posixLaunchPreamble == other.posixLaunchPreamble &&
          windowsLaunchPreamble == other.windowsLaunchPreamble &&
          supportCheck == other.supportCheck &&
          _mapEquality.equals(
            defaultLaunchEnvironment,
            other.defaultLaunchEnvironment,
          ) &&
          resolveLegacyResumeSessionId == other.resolveLegacyResumeSessionId;

  @override
  int get hashCode => Object.hash(
    id,
    label,
    tool,
    telemetryCategory,
    launchCommand,
    executableProbe,
    terminalAuthCommand,
    keychainUnlockCommand,
    adapterFallbackCommand,
    launchProfileSupport,
    posixLaunchPreamble,
    windowsLaunchPreamble,
    supportCheck,
    _mapEquality.hash(defaultLaunchEnvironment),
    resolveLegacyResumeSessionId,
  );

  @override
  String toString() => 'AcpBuiltinProvider(id: $id, label: $label)';
}

/// Returns whether [command] is an app-approved launch for [provider].
///
/// Besides the exact pinned fallback, this accepts only an absolute executable
/// path resolved from the remote host whose basename matches a declared probe
/// alias and whose arguments exactly match the corresponding bundled command.
/// Shell aliases, functions, relative paths, and changed arguments are rejected.
bool isApprovedAcpBuiltinLaunchOverride(
  AcpBuiltinProvider provider,
  AcpLaunchCommand command,
) {
  if (command == provider.adapterFallbackCommand) return true;
  final executableName = _resolvedAcpExecutableName(command.executable);
  if (executableName == null) return false;

  final baseArguments = provider.launchCommand.arguments;
  var launchArgumentsApproved =
      provider.launchProfileSupport?.matches(
        command.arguments,
        baseArguments,
      ) ??
      _listEquality.equals(command.arguments, baseArguments);
  final tool = provider.tool;
  final usesTerminalExecutable = provider.usesDirectCliExecutable(
    command.executable,
  );
  if (!launchArgumentsApproved && usesTerminalExecutable) {
    String? profile;
    final profileSupport = provider.launchProfileSupport;
    if (profileSupport != null &&
        command.arguments.length >= 2 &&
        command.arguments.first == profileSupport.profileOption &&
        isValidAcpLaunchProfileName(command.arguments[1])) {
      profile = command.arguments[1];
    }
    final expected = <String>[
      ...buildAgentGlobalLaunchArguments(
        tool,
        startInYoloMode: true,
        launchProfile: profile,
        quoteProfileForShell: false,
        acpEntrypoint: true,
      ),
      ...baseArguments,
    ];
    launchArgumentsApproved = _listEquality.equals(command.arguments, expected);
  }
  if (launchArgumentsApproved &&
      provider.executableProbe.candidateExecutableNames.any(
        (candidate) => candidate.toLowerCase() == executableName,
      )) {
    return true;
  }

  final fallback = provider.adapterFallbackCommand;
  return fallback != null &&
      _listEquality.equals(command.arguments, fallback.arguments) &&
      fallback.executable.toLowerCase() == executableName;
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
  if (!startInYoloMode ||
      !provider.usesDirectCliExecutable(command.executable)) {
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
        provider.tool,
        startInYoloMode: true,
        launchProfile: profile,
        quoteProfileForShell: false,
        acpEntrypoint: true,
      ),
      ...provider.launchCommand.arguments,
    ],
  );
}

String? _resolvedAcpExecutableName(String executable) {
  final normalized = executable.replaceAll(r'\', '/');
  final isAbsolute =
      normalized.startsWith('/') ||
      RegExp('^[A-Za-z]:/').hasMatch(normalized) ||
      normalized.startsWith('//');
  if (!isAbsolute) return null;
  var name = normalized.split('/').last.toLowerCase();
  name = name.replaceFirst(RegExp(r'\.(?:exe|cmd|bat|ps1|com)$'), '');
  return name.isEmpty ? null : name;
}

AcpBuiltinProvider _builtinProvider({
  required AgentLaunchTool tool,
  required AcpLaunchCommand launchCommand,
  List<String> requiredExecutableNames = const [],
  Map<String, String> executableOverrideEnvironmentVariables = const {},
  AcpLaunchCommand? terminalAuthCommand,
  AcpLaunchCommand? keychainUnlockCommand,
  AcpLaunchCommand? adapterFallbackCommand,
  String? posixLaunchPreamble,
  String? windowsLaunchPreamble,
  AcpSupportCheck? supportCheck,
  Map<String, String> defaultLaunchEnvironment = const <String, String>{},
  AcpLegacyResumeSessionIdResolver? resolveLegacyResumeSessionId,
}) {
  final descriptor = agentDescriptorFor(tool);
  final identity = descriptor.identity;
  return AcpBuiltinProvider(
    id: identity.acpProviderId,
    tool: tool,
    telemetryCategory: identity.acpTelemetryCategory,
    label: identity.effectiveAcpLabel,
    launchCommand: launchCommand,
    executableProbe: AcpExecutableProbe(
      candidateExecutableNames: identity.acpCandidateExecutableNames,
      requiredExecutableNames: requiredExecutableNames,
      executableOverrideEnvironmentVariables:
          executableOverrideEnvironmentVariables,
    ),
    terminalAuthCommand: terminalAuthCommand,
    keychainUnlockCommand: keychainUnlockCommand,
    adapterFallbackCommand: adapterFallbackCommand,
    launchProfileSupport: descriptor.launchProfile,
    posixLaunchPreamble: posixLaunchPreamble,
    windowsLaunchPreamble: windowsLaunchPreamble,
    supportCheck: supportCheck,
    defaultLaunchEnvironment: defaultLaunchEnvironment,
    resolveLegacyResumeSessionId: resolveLegacyResumeSessionId,
  );
}

// agy-acp kept its own session IDs in this host-side file. The CLI's
// built-in ACP server loads the conversation ID from the binding instead.
Future<String?> _resolveAntigravityLegacyResumeSessionId(
  String sessionId, {
  required AcpRemoteHostFileReader readHostFile,
}) async {
  try {
    final bytes = await readHostFile(
      '.agy-acp-state/sessions.json',
      maxBytes: 4 * 1024 * 1024,
    );
    final Object? store = jsonDecode(utf8.decode(bytes));
    if (store case {'sessions': final Map<String, Object?> sessions}) {
      final entry = AcpJson.object(sessions[sessionId]);
      if (entry != null) {
        // The old adapter assigned an ID before the first prompt. With no
        // conversation yet, reopen that empty chat as a new native session.
        if (entry.containsKey('conversationId') &&
            entry['conversationId'] == null) {
          return null;
        }
        final conversationId = AcpJson.identifier(entry, 'conversationId');
        if (conversationId != null && conversationId.isNotEmpty) {
          return conversationId;
        }
      }
    }
  } on Object {
    // A host using native ACP may have no adapter state file.
  }
  return sessionId;
}

/// Built-in Copilot CLI ACP provider.
final acpCopilotCliProvider = _builtinProvider(
  tool: AgentLaunchTool.copilotCli,
  launchCommand: AcpLaunchCommand(
    executable: 'copilot',
    // --no-auto-update also skips newer versions already downloaded by
    // Copilot. Let the CLI choose the same version as a terminal launch.
    arguments: const ['--acp'],
  ),
  // Explicitly runs Copilot CLI's own sign-in flow rather than an ambiguous
  // bare interactive session.
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'copilot',
    arguments: const ['login'],
  ),
);

/// Built-in Claude Agent SDK ACP provider.
final acpClaudeAgentProvider = _builtinProvider(
  tool: AgentLaunchTool.claudeCode,
  launchCommand: AcpLaunchCommand(executable: 'claude-agent-acp'),
  posixLaunchPreamble: _claudePosixPreamble,
  windowsLaunchPreamble: _claudeWindowsPreamble,
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'claude',
    arguments: const ['/login'],
  ),
  adapterFallbackCommand: AcpLaunchCommand(
    executable: 'npx',
    arguments: const ['--yes', '@agentclientprotocol/claude-agent-acp@0.100.0'],
  ),
);

// Probe from the adapter's environment after profile sourcing and launch
// overrides. A standalone command without a MonkeyMux bridge skips it.
// Mirrored in remote/monkeymux/orchestrator_acp_control.go.
const _claudePosixPreamble =
    r'if [ -n "${MONKEYMUX_CLAUDE_PROBE:-}" ]; '
    r'then __flClaude=$("$MONKEYMUX_CLAUDE_PROBE" acp claude-probe </dev/null 2>/dev/null) || __flClaude=; '
    r'[ -z "$__flClaude" ] || export CLAUDE_CODE_EXECUTABLE="$__flClaude"; '
    'unset __flClaude MONKEYMUX_CLAUDE_PROBE MONKEYMUX_CLAUDE_DIR; fi; ';
const _claudeWindowsPreamble =
    r'if($env:MONKEYMUX_CLAUDE_PROBE){ $__flClaude=& $env:MONKEYMUX_CLAUDE_PROBE acp claude-probe; '
    r'if($__flClaude){ $env:CLAUDE_CODE_EXECUTABLE=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($__flClaude)) }; '
    r'$env:MONKEYMUX_CLAUDE_PROBE=$null; '
    r'$env:MONKEYMUX_CLAUDE_DIR=$null };';

/// Built-in Codex ACP provider.
final acpCodexProvider = _builtinProvider(
  tool: AgentLaunchTool.codex,
  launchCommand: AcpLaunchCommand(executable: 'codex-acp'),
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'codex',
    arguments: const ['login', '--device-auth'],
  ),
  adapterFallbackCommand: AcpLaunchCommand(
    executable: 'npx',
    arguments: const ['--yes', '@agentclientprotocol/codex-acp@2.5.0'],
  ),
  posixLaunchPreamble: _codexPosixExecutablePreamble,
  windowsLaunchPreamble: _codexWindowsExecutablePreamble,
  // Prefer device-code or API-key sign-in over SSH. NO_BROWSER hides
  // the host browser login in codex-acp. A host override still wins.
  defaultLaunchEnvironment: const {'NO_BROWSER': '1'},
);

// codex-acp bundles its own Codex, which can lag the host CLI's model catalog.
// Resolve the host CLI before npm changes PATH. Keep explicit overrides and
// leave CODEX_PATH unset on adapter-only hosts so the bundled CLI still works.
// The MonkeyMux orchestrator mirrors these in orchestrator_acp_control.go.
const _codexPosixExecutablePreamble =
    r'if [ -n "${CODEX_PATH+x}" ]; then export CODEX_PATH; else '
    // Ignore shell functions, aliases and relative entries such as the project.
    r'__flDirs="${PATH-}:"; while [ -n "$__flDirs" ]; do '
    r'__flDir=${__flDirs%%:*}; __flDirs=${__flDirs#*:}; '
    r'case "$__flDir" in /*) ;; *) continue;; esac; '
    r'__flCodex="${__flDir%/}/codex"; '
    r'[ -f "$__flCodex" ] && [ -x "$__flCodex" ] || continue; '
    r'export CODEX_PATH="$__flCodex"; break; '
    'done; unset __flDirs __flDir __flCodex; fi; ';

// Node can run the npm .cmd shim via cross-spawn, but not its .ps1 sibling.
const _codexWindowsExecutablePreamble =
    r'if($null -eq $env:CODEX_PATH){ '
    r'$__flCodex=Get-Command codex -CommandType Application -ErrorAction SilentlyContinue|Select-Object -First 1; '
    r'if($null -ne $__flCodex){ $env:CODEX_PATH=$__flCodex.Path } };';

/// Built-in OpenCode ACP provider.
final acpOpenCodeProvider = _builtinProvider(
  tool: AgentLaunchTool.openCode,
  launchCommand: AcpLaunchCommand(
    executable: 'opencode',
    arguments: const ['acp'],
  ),
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'opencode',
    arguments: const ['auth', 'login'],
  ),
);

/// Built-in Cursor Agent native ACP provider.
final acpCursorAgentProvider = _builtinProvider(
  tool: AgentLaunchTool.cursorAgent,
  launchCommand: AcpLaunchCommand(
    executable: 'cursor-agent',
    arguments: const ['acp'],
  ),
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'cursor-agent',
    arguments: const ['login'],
  ),
  keychainUnlockCommand: AcpLaunchCommand(
    executable: 'monkeymux',
    arguments: const ['cursor-agent-auth'],
  ),
);

/// Built-in Antigravity ACP provider.
final acpAntigravityProvider = _builtinProvider(
  tool: AgentLaunchTool.antigravity,
  // The CLI's own prompt stays open while swarm workers run. The legacy
  // adapter infers completion by polling the coordinator's conversation.
  launchCommand: AcpLaunchCommand(executable: 'agy', arguments: const ['acp']),
  terminalAuthCommand: AcpLaunchCommand(executable: 'agy'),
  // Older agy versions can interpret an unknown subcommand as a prompt. Read
  // the top-level help to check for ACP without starting an interactive turn.
  supportCheck: AcpHelpOutputSupportCheck(
    arguments: const ['--help'],
    requiredOutputPattern: RegExp(r'^\s*acp[ \t]+', multiLine: true),
    missingMessage:
        'Install or update Antigravity CLI on this host to use its built-in '
        'ACP server.',
    probeFailedMessage:
        'Could not check Antigravity CLI on this host. Try again to start '
        'native chat.',
    postInstallMissingMessage:
        'The install finished, but the Antigravity CLI on this host still has '
        'no built-in ACP server.',
  ),
  resolveLegacyResumeSessionId: _resolveAntigravityLegacyResumeSessionId,
);

/// Built-in Hermes ACP provider.
final acpHermesProvider = _builtinProvider(
  tool: AgentLaunchTool.hermes,
  launchCommand: AcpLaunchCommand(
    executable: 'hermes',
    arguments: const ['acp'],
  ),
  terminalAuthCommand: AcpLaunchCommand(executable: 'hermes'),
  // `hermes acp` needs the optional `acp` extra, which a plain pip, pipx or
  // uv install of hermes-agent leaves out; Hermes's own installer includes it.
  supportCheck: const AcpPythonExtraSupportCheck(
    arguments: ['acp', '--check'],
    missingMessage:
        'Hermes on this host was installed without its ACP packages, so '
        'native chat cannot start.',
    distribution: 'hermes-agent',
    extra: 'acp',
    selfInstallArguments: ['pm', 'install', '--extra', 'acp'],
  ),
);

/// Built-in OpenClaw ACP provider.
final acpOpenClawProvider = _builtinProvider(
  tool: AgentLaunchTool.openclaw,
  launchCommand: AcpLaunchCommand(
    executable: 'openclaw',
    arguments: const ['acp'],
  ),
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'openclaw',
    arguments: const ['tui'],
  ),
);

/// Built-in Grok Build ACP provider.
final acpGrokBuildProvider = _builtinProvider(
  tool: AgentLaunchTool.grokBuild,
  launchCommand: AcpLaunchCommand(
    executable: 'grok',
    arguments: const ['agent', 'stdio'],
  ),
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'grok',
    arguments: const ['login', '--device-auth'],
  ),
);

/// Muse Code uses a separate community adapter; `muse serve` speaks MSP.
final acpMuseCodeProvider = _builtinProvider(
  tool: AgentLaunchTool.museCode,
  launchCommand: AcpLaunchCommand(executable: 'muse-code-acp'),
  requiredExecutableNames: const ['muse'],
  executableOverrideEnvironmentVariables: const {
    'muse': _museExecutableVariable,
  },
  terminalAuthCommand: AcpLaunchCommand(
    executable: 'muse',
    arguments: const ['login'],
  ),
  adapterFallbackCommand: AcpLaunchCommand(
    executable: 'npx',
    arguments: const ['--yes', '@bex-co/muse-code-acp@0.11.0'],
  ),
  windowsLaunchPreamble: _museWindowsExecutablePreamble,
);

const _museExecutableVariable = 'MUSE_CODE_EXECUTABLE';

// Node's spawn cannot execute the official muse.cmd shim without a shell.
// Resolve the launcher's selected native binary for the adapter's subprocess.
// Preserve explicit overrides and never run the updater while opening chat.
const _museWindowsExecutablePreamble =
    r'if([string]::IsNullOrWhiteSpace($env:MUSE_CODE_EXECUTABLE)){ '
    r'$__flMuse=Get-Command muse -CommandType Application,ExternalScript -ErrorAction SilentlyContinue|Select-Object -First 1; '
    r'if($null -ne $__flMuse){ '
    r'$__flMusePath=$__flMuse.Source; '
    r"if([IO.Path]::GetExtension($__flMusePath) -eq '.exe'){ "
    r'$env:MUSE_CODE_EXECUTABLE=$__flMusePath '
    '}else{ '
    r'$__flMuseDir=Split-Path -Parent $__flMusePath; '
    r"$__flMuseVersionFile=Join-Path $__flMuseDir '.muse-version'; "
    r'if(Test-Path -LiteralPath $__flMuseVersionFile -PathType Leaf){ '
    r'$__flMuseVersion=[IO.File]::ReadAllText($__flMuseVersionFile).Trim(); '
    r"if($__flMuseVersion -match '^\d+\.\d+\.\d+-R\d+(\.\d+)?$'){ "
    r'$__flMuseBinary=Join-Path $__flMuseDir ("muse-bin-"+$__flMuseVersion+".exe"); '
    r'if(Test-Path -LiteralPath $__flMuseBinary -PathType Leaf){ '
    r'$env:MUSE_CODE_EXECUTABLE=$__flMuseBinary '
    '}}}}}; '
    r'if([string]::IsNullOrWhiteSpace($env:MUSE_CODE_EXECUTABLE)){ '
    "throw 'Muse native executable was not found. Install or update Muse Code in Agent Management.' "
    '}};';

/// Built-in Pi ACP provider.
final acpPiProvider = _builtinProvider(
  tool: AgentLaunchTool.pi,
  launchCommand: AcpLaunchCommand(executable: 'pi-acp'),
  adapterFallbackCommand: AcpLaunchCommand(
    executable: 'npx',
    arguments: const ['--yes', 'pi-acp@0.0.34'],
  ),
);

/// All built-in ACP providers bundled with the app, in display order.
final acpBuiltinProviders = List<AcpBuiltinProvider>.unmodifiable([
  acpCopilotCliProvider,
  acpClaudeAgentProvider,
  acpCodexProvider,
  acpOpenCodeProvider,
  acpCursorAgentProvider,
  acpAntigravityProvider,
  acpPiProvider,
  acpHermesProvider,
  acpOpenClawProvider,
  acpGrokBuildProvider,
  acpMuseCodeProvider,
]);

/// An ACP provider available to launch: one bundled with the app or one the
/// user defined.
sealed class AcpProvider {
  /// Stable identifier for this provider.
  String get id;

  /// Human-readable display label.
  String get label;

  /// The launch command that would be used to start this provider.
  AcpLaunchCommand get launchCommand;

  /// Whether the user defined this provider rather than the app bundling it.
  bool get isCustom;
}

/// Deprecation helpers shared across built-in and custom [AcpProvider]s.
extension AcpProviderDeprecation on AcpProvider {
  /// Whether this provider represents a deprecated built-in agent.
  bool get isDeprecated => switch (this) {
    AcpBuiltinProvider(:final tool) => tool.isDeprecated,
    AcpCustomProviderDefinition() => false,
  };

  /// Short deprecation message for this provider, or `null`.
  String? get deprecationNotice => switch (this) {
    AcpBuiltinProvider(:final tool) => tool.deprecationNotice,
    AcpCustomProviderDefinition() => null,
  };
}
