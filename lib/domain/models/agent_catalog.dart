import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'command_names.dart';

/// ID prefix shared by every built-in ACP provider.
const kAgentBuiltinAcpProviderIdPrefix = 'builtin:';

/// Stable identifiers for built-in ACP providers.
abstract final class AcpBuiltinProviderIds {
  /// GitHub Copilot CLI.
  static const copilotCli = '${kAgentBuiltinAcpProviderIdPrefix}copilot-cli';

  /// Claude Code ACP adapter.
  static const claudeAgent =
      '${kAgentBuiltinAcpProviderIdPrefix}claude-agent-acp';

  /// Codex ACP adapter.
  static const codex = '${kAgentBuiltinAcpProviderIdPrefix}codex-acp';

  /// OpenCode CLI.
  static const openCode = '${kAgentBuiltinAcpProviderIdPrefix}opencode';

  /// Cursor Agent's native ACP server.
  static const cursorAgent =
      '${kAgentBuiltinAcpProviderIdPrefix}cursor-agent-acp';

  /// Antigravity CLI's built-in ACP server.
  static const antigravity =
      '${kAgentBuiltinAcpProviderIdPrefix}antigravity-acp';

  /// Pi's standalone ACP adapter.
  static const pi = '${kAgentBuiltinAcpProviderIdPrefix}pi-acp';

  /// Community ACP adapter for Meta Muse Code.
  static const museCode = '${kAgentBuiltinAcpProviderIdPrefix}muse-code';

  /// xAI Grok Build's official ACP stdio server.
  static const grokBuild = '${kAgentBuiltinAcpProviderIdPrefix}grok-build';

  /// Nous Research Hermes ACP server.
  static const hermes = '${kAgentBuiltinAcpProviderIdPrefix}hermes-acp';

  /// OpenClaw ACP server.
  static const openClaw = '${kAgentBuiltinAcpProviderIdPrefix}openclaw-acp';
}

/// Minimum adapter versions required before steering with host-owned idle
/// fallback is safe to advertise.
///
/// Mirrors `steeringMinVersions` in `docs/agent-contract.json` and
/// `remote/monkeymux/agent_registry.go`.
const kAgentAcpSteeringMinVersions = <String, String>{
  '@agentclientprotocol/codex-acp': '2.4.0',
  '@agentclientprotocol/claude-agent-acp': '0.64.0',
};

/// Known upstream provider keys emitted by the Pi multi-provider quota probe,
/// mapped to their display prefix.
///
/// Mirrors `piUsageProviders` in `docs/agent-contract.json` and
/// `remote/monkeymux/main.go`.
const kPiUsageProviders = <String, String>{
  'anthropic': 'Anthropic',
  'openai': 'OpenAI',
  'openai-codex': 'OpenAI Codex',
  'github-copilot': 'GitHub Copilot',
  'google-antigravity': 'Google Antigravity',
  'google-gemini-cli': 'Google Gemini',
  'openrouter': 'OpenRouter',
  'nous': 'Nous',
};

/// Pi model providers whose scoped quota windows follow the standard
/// `5 hours` / `Weekly` account-wide layout.
const kPiAccountWindowProviders = <String>{
  'anthropic',
  'openai',
  'openai-codex',
};

/// Supported coding-agent CLIs for host-scoped launch presets, sessions,
/// ACP providers, usage rings, and remote multiplexer metadata.
enum AgentLaunchTool {
  /// Anthropic Claude Code.
  claudeCode,

  /// GitHub Copilot CLI.
  copilotCli,

  /// OpenAI Codex CLI.
  codex,

  /// OpenCode CLI.
  openCode,

  /// Antigravity CLI.
  antigravity,

  /// Cursor Agent CLI.
  cursorAgent,

  /// Pi coding agent CLI.
  pi,

  /// Nous Research Hermes agent CLI.
  hermes,

  /// OpenClaw terminal UI.
  openclaw,

  /// xAI Grok Build CLI.
  grokBuild,

  /// Meta Muse Code CLI.
  museCode;

  /// Stable UI order for launch pickers and discovery provider rows.
  ///
  /// Keep this explicit so adding an enum value does not silently reshuffle
  /// product UI. New tools should be appended here when they ship.
  static const List<AgentLaunchTool> uiDisplayOrder = [
    claudeCode,
    copilotCli,
    codex,
    openCode,
    antigravity,
    cursorAgent,
    pi,
    hermes,
    openclaw,
    grokBuild,
    museCode,
  ];

  /// Active (non-deprecated) tools in [uiDisplayOrder], for new-setup pickers.
  static const List<AgentLaunchTool> activeDisplayOrder = [
    claudeCode,
    copilotCli,
    codex,
    openCode,
    antigravity,
    pi,
    hermes,
    openclaw,
    grokBuild,
    museCode,
  ];
}

/// How an agent stores isolated launch profiles on the remote host.
enum AgentLaunchProfileDiscoveryKind {
  /// Named profiles are child directories below an agent state root.
  nestedProfileDirectories,

  /// Named profiles are sibling home directories with a stable basename prefix.
  homeDirectoryPrefix,
}

/// Pure-domain launch profile discovery and CLI flag metadata for an agent.
@immutable
final class AgentLaunchProfileConfig {
  /// Creates immutable launch-profile metadata.
  const AgentLaunchProfileConfig({
    required this.discoveryKind,
    this.homeDirectoryPrefix,
    this.profileHomeEnvironmentVariable,
    this.defaultProfileHomeDirectory,
    this.nestedProfilesDirectory,
    this.activeProfileFile,
    this.profileOption = '--profile',
    this.shortProfileOption,
    this.defaultProfileArgument,
  });

  /// Strategy used to enumerate profiles.
  final AgentLaunchProfileDiscoveryKind discoveryKind;

  /// Directory basename prefix used by
  /// [AgentLaunchProfileDiscoveryKind.homeDirectoryPrefix].
  final String? homeDirectoryPrefix;

  /// Optional environment variable overriding the agent state root.
  final String? profileHomeEnvironmentVariable;

  /// State-root directory below the user's home when no override is set.
  final String? defaultProfileHomeDirectory;

  /// Child directory containing named profiles.
  final String? nestedProfilesDirectory;

  /// Optional state-root file containing the active profile name.
  final String? activeProfileFile;

  /// Global CLI option placed before the agent subcommand.
  final String profileOption;

  /// Optional short alias for [profileOption] (for example `-p` on Hermes).
  final String? shortProfileOption;

  /// Explicit argument selecting the base profile, or `null` when omitting the
  /// option is the only way to select it.
  final String? defaultProfileArgument;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AgentLaunchProfileConfig &&
          discoveryKind == other.discoveryKind &&
          homeDirectoryPrefix == other.homeDirectoryPrefix &&
          profileHomeEnvironmentVariable ==
              other.profileHomeEnvironmentVariable &&
          defaultProfileHomeDirectory == other.defaultProfileHomeDirectory &&
          nestedProfilesDirectory == other.nestedProfilesDirectory &&
          activeProfileFile == other.activeProfileFile &&
          profileOption == other.profileOption &&
          shortProfileOption == other.shortProfileOption &&
          defaultProfileArgument == other.defaultProfileArgument;

  @override
  int get hashCode => Object.hash(
    discoveryKind,
    homeDirectoryPrefix,
    profileHomeEnvironmentVariable,
    defaultProfileHomeDirectory,
    nestedProfilesDirectory,
    activeProfileFile,
    profileOption,
    shortProfileOption,
    defaultProfileArgument,
  );
}

/// Returns whether [name] can safely be passed as one exact profile argument.
bool isValidAgentLaunchProfileName(String name) =>
    name.isNotEmpty &&
    name.length <= 128 &&
    !name.contains(RegExp(r'[\x00-\x1f\x7f/\\]'));

/// Canonical identity, command, path, and cross-boundary naming metadata for
/// one supported coding agent.
@immutable
final class AgentIdentitySpec {
  /// Creates an immutable [AgentIdentitySpec].
  const AgentIdentitySpec({
    required this.tool,
    required this.wireId,
    required this.usageId,
    required this.handoffId,
    required this.acpProviderId,
    required this.label,
    required this.pushLabel,
    required this.acpTelemetryCategory,
    required this.commandName,
    required this.candidateCommandNames,
    required this.acpCandidateExecutableNames,
    required this.titleAliases,
    required this.stateDirectorySubpaths,
    this.legacyLabels = const <String>[],
    this.launchArguments = const <String>[],
    this.acpAdapterCommandNames = const <String>[],
    this.binaryNamePattern,
    this.versionOutputPattern,
    this.supportsSessionDiscovery = true,
    this.posixPathEntries = const <String>[],
    this.windowsLocalAppDataSubdirs = const <String>[],
    this.preserveResolvedExecutablePath = false,
    this.deprecatedReplacement,
    this.deprecationNotice,
  });

  /// Canonical Dart enum identity.
  final AgentLaunchTool tool;

  /// Canonical wire identifier shared with MonkeyMux and push payloads.
  final String wireId;

  /// Identifier used in quota probes, runtime IDs (`cli:<id>` / `acp:<id>`),
  /// cooldowns, and usage caches.
  final String usageId;

  /// Short identifier used by agent handoff tools.
  final String handoffId;

  /// Built-in ACP provider identifier (`builtin:...`).
  final String acpProviderId;

  /// Canonical human-readable display label.
  final String label;

  /// Push notification display label (must match iOS NotificationServiceExtension).
  final String pushLabel;

  /// Display labels earlier app versions used for this agent (e.g.
  /// `'Claude Agent'`), which hosts may still report. Never shown.
  final List<String> legacyLabels;

  /// Coarse snake_case telemetry category for built-in ACP sessions.
  final String acpTelemetryCategory;

  /// Canonical CLI command used to launch this agent.
  final String commandName;

  /// Subcommand arguments required immediately after [commandName] to open
  /// this agent's interactive terminal UI.
  final List<String> launchArguments;

  /// Candidate CLI command names in preferred probe order.
  ///
  /// Kept strict so generic words like `agent` cannot falsely match arbitrary
  /// terminal windows.
  final List<String> candidateCommandNames;

  /// Executable names probed and approved for ACP launches (may include
  /// ACP-only aliases such as Cursor's `agent` or standalone adapters like
  /// `claude-agent-acp`).
  final List<String> acpCandidateExecutableNames;

  /// Standalone ACP adapter executables recognized as belonging to this agent.
  final List<String> acpAdapterCommandNames;

  /// Optional pattern matching generated native binary names (e.g. Muse's
  /// `muse-bin-<version>`).
  final RegExp? binaryNamePattern;

  /// Optional agent-specific `--version` parser pattern whose first capture
  /// group extracts the canonical release string before generic semver parsing.
  final RegExp? versionOutputPattern;

  /// Lowercased terminal title aliases that identify or echo this agent.
  final List<String> titleAliases;

  /// Whether cwd-scoped recent session discovery supports this agent.
  final bool supportsSessionDiscovery;

  /// Home-relative state directories that should not be treated as a user
  /// project working directory when scoping session discovery.
  final List<String> stateDirectorySubpaths;

  /// Agent-specific POSIX `PATH` entries prepended for remote probes.
  final List<String> posixPathEntries;

  /// Agent-specific subdirectories under `%LOCALAPPDATA%` added to Windows
  /// remote probe `Path`.
  final List<String> windowsLocalAppDataSubdirs;

  /// Whether this tool's command name can be shadowed on `PATH` by another
  /// agent's alias (for example Grok Build 2.0's `cursor-agent` shim), so
  /// terminal launches and resumes must preserve the resolved absolute path.
  final bool preserveResolvedExecutablePath;

  /// Replacement agent when this tool has been deprecated upstream, or `null`
  /// for active tools.
  final AgentLaunchTool? deprecatedReplacement;

  /// Short deprecation message shown wherever a deprecated tool still appears.
  final String? deprecationNotice;

  /// Whether this tool is deprecated and hidden from new-setup pickers unless
  /// already installed or selected.
  bool get isDeprecated => deprecatedReplacement != null;

  /// Whether this tool requires host executable resolution before rendering
  /// launch or resume commands (multiple candidate command names, a preferred
  /// candidate differing from [commandName], or [preserveResolvedExecutablePath]).
  bool get needsExecutableProbe =>
      preserveResolvedExecutablePath ||
      candidateCommandNames.length > 1 ||
      (candidateCommandNames.isNotEmpty &&
          candidateCommandNames.first != commandName);

  /// Matching discovered-session provider label, or `null` when unsupported.
  String? get discoveredSessionToolName =>
      supportsSessionDiscovery ? label : null;
}

/// Declarative YOLO launch, conflict-stripping, and switch-detection rules for
/// one coding agent.
@immutable
final class AgentYoloSpec {
  /// Creates an immutable [AgentYoloSpec].
  const AgentYoloSpec({
    this.arguments = const <String>[],
    this.acpArgumentsOverride,
    this.environment = const <String, String>{},
    this.permissiveFlags = const <String>[],
    this.valuedOptions = const <String, Set<String>>{},
  });

  /// Empty YOLO specification for agents with no safe startup YOLO switch.
  static const none = AgentYoloSpec();

  /// CLI arguments that enable YOLO mode for interactive launches.
  final List<String> arguments;

  /// Optional override for arguments placed before the ACP entrypoint.
  final List<String>? acpArgumentsOverride;

  /// Environment variables required to enable YOLO mode.
  final Map<String, String> environment;

  /// Bare flags that enable permissive mode and conflict with managed YOLO
  /// flags (stripped from user additional arguments when YOLO mode is active).
  final List<String> permissiveFlags;

  /// Valued options stripped from user additional arguments when YOLO mode is
  /// active, mapped to the set of values that count as permissive on their own
  /// (empty set when the option conflicts with YOLO mode but has no permissive
  /// value).
  final Map<String, Set<String>> valuedOptions;

  /// Whether this agent supports launching directly into YOLO mode.
  bool get supported => arguments.isNotEmpty || environment.isNotEmpty;

  /// YOLO arguments accepted ahead of this agent's ACP entrypoint.
  List<String> get acpArguments => acpArgumentsOverride ?? arguments;

  /// Compiled regular expressions matching options stripped in YOLO mode.
  List<RegExp> buildConflictPatterns() => [
    for (final option in valuedOptions.keys) _valuedOptionPattern(option),
    for (final flag in permissiveFlags) _bareFlagPattern(flag),
  ];
}

/// Declarative session resume, restore-continue, and launch-argv extraction
/// rules for one coding agent.
@immutable
final class AgentResumeSpec {
  /// Creates an immutable [AgentResumeSpec].
  const AgentResumeSpec({
    required this.resumeFlag,
    required this.sessionIdArgPatterns,
    this.continueArguments,
    this.continueResumeArguments,
  });

  /// Primary CLI flag or subcommand that accepts a session ID.
  final String resumeFlag;

  /// Arguments appended by MonkeyMux restore when continuing the most recent
  /// session in a directory, or `null` when restore only resumes by ID.
  final List<String>? continueArguments;

  /// Optional override used when `buildAgentResumeCommand` receives the
  /// synthetic `_continue` sentinel on an agent whose [continueArguments] is
  /// `null` (for example Muse's `resume --last`).
  final List<String>? continueResumeArguments;

  /// Patterns matching a session ID passed on this agent's command line.
  final List<RegExp> sessionIdArgPatterns;

  /// Builds the resume arguments for [sessionId] using [quoteArg] for the ID.
  List<String> buildArguments(
    String sessionId, {
    required String Function(String) quoteArg,
  }) {
    if (sessionId == '_continue') {
      final continueArgs = continueResumeArguments ?? continueArguments;
      if (continueArgs != null) {
        return continueArgs;
      }
    }
    return [resumeFlag, quoteArg(sessionId)];
  }

  /// Extracts a session ID from a launch or resume command line, ignoring
  /// flag-like tokens (such as `--last`).
  String? extractSessionId(String? value) {
    final command = value?.trim();
    if (command == null || command.isEmpty) return null;
    for (final pattern in sessionIdArgPatterns) {
      final match = pattern.firstMatch(command);
      if (match == null) continue;
      for (var index = 1; index <= match.groupCount; index++) {
        final candidate = match.group(index)?.trim();
        if (candidate != null &&
            candidate.isNotEmpty &&
            !candidate.startsWith('-')) {
          return candidate;
        }
      }
    }
    return null;
  }
}

/// How tmux theme refreshes notify an interactive agent pane to re-query
/// terminal foreground/background colors.
enum AgentTmuxThemeRefreshMode {
  /// Send a focus-in report.
  focusIn,

  /// Send a focus-out then focus-in transition.
  focusTransition,

  /// Do not inject synthetic focus escapes.
  none,
}

/// Strategy used to project an agent's quota windows onto icon usage rings.
sealed class AgentUsageRingStrategy {
  /// Creates a ring strategy.
  const AgentUsageRingStrategy();
}

/// Standard 5-hour / weekly account-wide quota pair.
final class AccountWindowsRingStrategy extends AgentUsageRingStrategy {
  /// Creates an [AccountWindowsRingStrategy].
  const AccountWindowsRingStrategy();
}

/// Single named quota window (for example Grok Build's `Included credits` or
/// `Weekly limit` / `Monthly limit`).
final class NamedWindowRingStrategy extends AgentUsageRingStrategy {
  /// Creates a [NamedWindowRingStrategy] matching [windowLabel] and any
  /// [alternateLabels].
  const NamedWindowRingStrategy(
    this.windowLabel, {
    this.alternateLabels = const <String>{},
  });

  /// Primary quota window label projected onto the ring.
  final String windowLabel;

  /// Additional quota window labels accepted for the same ring.
  final Set<String> alternateLabels;

  /// Whether [label] matches this ring strategy.
  bool matches(String label) =>
      label == windowLabel || alternateLabels.contains(label);
}

/// All uniquely labeled quota groups, sorted stably.
final class AllGroupSegmentsRingStrategy extends AgentUsageRingStrategy {
  /// Creates an [AllGroupSegmentsRingStrategy].
  const AllGroupSegmentsRingStrategy();
}

/// Multi-provider quota windows prefixed by `<ProviderLabel> · <WindowLabel>`
/// and scoped to the session's active model provider.
final class MultiProviderScopedRingStrategy extends AgentUsageRingStrategy {
  /// Creates a [MultiProviderScopedRingStrategy].
  const MultiProviderScopedRingStrategy({
    required this.providerLabels,
    required this.accountWindowProviders,
  });

  /// Known provider keys mapped to the probe's display prefix.
  final Map<String, String> providerLabels;

  /// Provider keys whose scoped windows use the 5-hour / Weekly pair.
  final Set<String> accountWindowProviders;
}

/// No numerical ring projection.
final class NoUsageRingsStrategy extends AgentUsageRingStrategy {
  /// Creates a [NoUsageRingsStrategy].
  const NoUsageRingsStrategy();
}

/// Quota refresh and icon-ring projection configuration for one coding agent.
@immutable
final class AgentUsageSpec {
  /// Creates an immutable [AgentUsageSpec].
  const AgentUsageSpec({
    this.refreshInterval = const Duration(minutes: 5),
    this.ringStrategy = const NoUsageRingsStrategy(),
    this.supportsModelProvider = false,
  });

  /// How long a quota read is reused before polling the provider again.
  final Duration refreshInterval;

  /// How reported quota windows project onto icon usage rings.
  final AgentUsageRingStrategy ringStrategy;

  /// Whether this agent's usage rings are scoped by an active model provider
  /// reported by the session (for example `provider/model`).
  final bool supportsModelProvider;
}

/// Complete domain descriptor for one supported coding agent.
@immutable
final class AgentDescriptor {
  /// Creates an immutable [AgentDescriptor].
  const AgentDescriptor({
    required this.identity,
    required this.yolo,
    required this.resume,
    required this.tmuxThemeRefreshMode,
    required this.usage,
    this.launchProfile,
  });

  /// Canonical identity, command, title, and path metadata.
  final AgentIdentitySpec identity;

  /// Optional isolated launch-profile configuration.
  final AgentLaunchProfileConfig? launchProfile;

  /// YOLO flags, environment variables, conflict patterns, and switch rules.
  final AgentYoloSpec yolo;

  /// Session resume, continue-restore, and argv session-ID extraction rules.
  final AgentResumeSpec resume;

  /// How tmux theme refreshes nudge this agent's interactive TUI.
  final AgentTmuxThemeRefreshMode tmuxThemeRefreshMode;

  /// Quota refresh interval and usage-ring projection strategy.
  final AgentUsageSpec usage;

  /// Shorthand for [AgentIdentitySpec.tool].
  AgentLaunchTool get tool => identity.tool;
}

/// Presentation and core metadata helpers on [AgentLaunchTool], backed by
/// [agentDescriptorFor].
extension AgentLaunchToolPresentation on AgentLaunchTool {
  /// Canonical domain descriptor for this tool.
  AgentDescriptor get descriptor => agentDescriptorFor(this);

  /// Human-readable label for this tool.
  String get label => descriptor.identity.label;

  /// Shell command used to launch this tool.
  String get commandName => descriptor.identity.commandName;

  /// Subcommand arguments required to open this tool's interactive terminal
  /// UI, inserted immediately after [commandName].
  List<String> get launchArguments => descriptor.identity.launchArguments;

  /// All candidate command names that can refer to this tool.
  List<String> get candidateCommandNames =>
      descriptor.identity.candidateCommandNames;

  /// Whether this tool has multiple candidate command names (or a preferred
  /// candidate that differs from [commandName]), so launches and resumes
  /// should probe the host for the binary that is actually installed (for
  /// example `opencode2` versus `opencode`, or `github-copilot` versus
  /// `copilot`) instead of assuming the canonical name.
  bool get needsExecutableProbe => descriptor.identity.needsExecutableProbe;

  /// Matching discovered-session provider name, if this tool supports recent
  /// session discovery.
  String? get discoveredSessionToolName =>
      descriptor.identity.discoveredSessionToolName;

  /// Arguments that make a launch of this tool continue its most recent
  /// session in the working directory instead of starting a new one; `null`
  /// when the app only resumes this tool's sessions by id.
  List<String>? get continueArguments => descriptor.resume.continueArguments;

  /// Whether this tool exposes isolated launch profiles.
  bool get supportsLaunchProfiles => descriptor.launchProfile != null;

  /// Whether this tool supports launching directly into YOLO mode.
  bool get supportsYoloMode => descriptor.yolo.supported;

  /// Command-line arguments that enable YOLO mode for this tool.
  List<String> get yoloArguments => descriptor.yolo.arguments;

  /// YOLO arguments accepted ahead of this tool's ACP entrypoint.
  List<String> get acpYoloArguments => descriptor.yolo.acpArguments;

  /// Environment variables that enable YOLO mode for this tool.
  Map<String, String> get yoloEnvironment => descriptor.yolo.environment;

  /// Whether this tool is deprecated upstream.
  bool get isDeprecated => descriptor.identity.isDeprecated;

  /// Replacement agent when this tool is deprecated, or `null`.
  AgentLaunchTool? get deprecatedReplacement =>
      descriptor.identity.deprecatedReplacement;

  /// Short deprecation message for this tool, or `null`.
  String? get deprecationNotice => descriptor.identity.deprecationNotice;
}

// Shared regexes for resume argv extraction and binary/version matching.
final _resumeFlagPattern = RegExp(
  r'''(?<!\S)--resume(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _resumeSubcommandPattern = RegExp(
  r'''(?<!\S)resume\s+(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _sessionFlagPattern = RegExp(
  r'''(?<!\S)--session(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _conversationFlagPattern = RegExp(
  r'''(?<!\S)--conversation(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _sessionIdFlagPattern = RegExp(
  r'''(?<!\S)--session-id(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _shortResumeFlagPattern = RegExp(
  r'''(?<!\S)-r\s+(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _resumeOrLoadFlagPattern = RegExp(
  r'''(?<!\S)--(?:resume|load)(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))''',
);
final _museNativeBinaryPattern = RegExp(
  r'^muse-bin-\d+\.\d+\.\d+-r\d+(?:\.\d+)?$',
);
final _museVersionOutputPattern = RegExp(
  r'Muse Code [^\r\n]*\((\d+\.\d+\.\d+-R\d+(?:\.\d+)?)\)',
);
final _grokUnifiedBinaryPattern = RegExp(r'^agent-host(?:-[0-9].*)?$');

RegExp _bareFlagPattern(String name) =>
    RegExp('(?<!\\S)${RegExp.escape(name)}(?=\\s|\$)');

RegExp _valuedOptionPattern(String name) => RegExp(
  '(?<!\\S)${RegExp.escape(name)}(?:=|\\s+)'
  r"""(?:"[^"]*"|'[^']*'|\S+)""",
);

final _claudeDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.claudeCode,
    wireId: 'claude',
    usageId: 'claude',
    handoffId: 'claude',
    acpProviderId: AcpBuiltinProviderIds.claudeAgent,
    label: 'Claude Code',
    pushLabel: 'Claude Code',
    legacyLabels: ['Claude Agent'],
    acpTelemetryCategory: 'claude_agent',
    commandName: 'claude',
    candidateCommandNames: ['claude', 'claude-code'],
    acpCandidateExecutableNames: ['claude-agent-acp'],
    acpAdapterCommandNames: ['claude-agent-acp'],
    titleAliases: ['claude', 'claude code'],
    stateDirectorySubpaths: ['.claude'],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--dangerously-skip-permissions'],
    permissiveFlags: ['--dangerously-skip-permissions'],
    valuedOptions: {
      '--permission-mode': {'bypassPermissions'},
    },
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--resume',
    sessionIdArgPatterns: [_resumeFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.focusTransition,
  usage: const AgentUsageSpec(
    refreshInterval: Duration(minutes: 10),
    ringStrategy: AccountWindowsRingStrategy(),
  ),
);

final _copilotDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.copilotCli,
    wireId: 'copilot',
    usageId: 'copilot',
    handoffId: 'copilot',
    acpProviderId: AcpBuiltinProviderIds.copilotCli,
    label: 'Copilot CLI',
    pushLabel: 'Copilot',
    acpTelemetryCategory: 'copilot_cli',
    commandName: 'copilot',
    candidateCommandNames: ['copilot', 'github-copilot'],
    acpCandidateExecutableNames: ['copilot', 'github-copilot'],
    titleAliases: ['copilot', 'copilot cli', 'github copilot'],
    stateDirectorySubpaths: ['.copilot'],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--yolo'],
    permissiveFlags: [
      '--allow-all',
      '--yolo',
      '--allow-all-tools',
      '--allow-all-paths',
      '--allow-all-urls',
    ],
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--resume',
    sessionIdArgPatterns: [_resumeFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.focusIn,
  usage: const AgentUsageSpec(),
);

final _codexDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.codex,
    wireId: 'codex',
    usageId: 'codex',
    handoffId: 'codex',
    acpProviderId: AcpBuiltinProviderIds.codex,
    label: 'Codex',
    pushLabel: 'Codex',
    acpTelemetryCategory: 'codex',
    commandName: 'codex',
    candidateCommandNames: ['codex', 'codex-cli'],
    acpCandidateExecutableNames: ['codex-acp'],
    acpAdapterCommandNames: ['codex-acp'],
    titleAliases: ['codex'],
    stateDirectorySubpaths: ['.codex'],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--yolo'],
    permissiveFlags: [
      '--full-auto',
      '--yolo',
      '--dangerously-bypass-approvals-and-sandbox',
    ],
    valuedOptions: {
      '--approval-mode': {'never'},
      '--ask-for-approval': {'never'},
      '-a': {'never'},
      '--sandbox': {'danger-full-access'},
      '-s': {'danger-full-access'},
    },
  ),
  resume: AgentResumeSpec(
    resumeFlag: 'resume',
    sessionIdArgPatterns: [_resumeSubcommandPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.focusIn,
  usage: const AgentUsageSpec(ringStrategy: AccountWindowsRingStrategy()),
);

final _openCodeDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.openCode,
    wireId: 'opencode',
    usageId: 'opencode',
    handoffId: 'opencode',
    acpProviderId: AcpBuiltinProviderIds.openCode,
    label: 'OpenCode',
    pushLabel: 'OpenCode',
    acpTelemetryCategory: 'opencode',
    commandName: 'opencode',
    candidateCommandNames: ['opencode2', 'opencode', 'open-code'],
    acpCandidateExecutableNames: ['opencode2', 'opencode', 'open-code'],
    titleAliases: ['opencode', 'open code'],
    stateDirectorySubpaths: ['.local/share/opencode'],
    posixPathEntries: [r'$HOME/.opencode/bin'],
  ),
  // OpenCode 2 defines `--auto` only on its interactive command, so
  // `opencode --auto acp` prints help and exits. A native session still starts
  // in YOLO mode because MonkeySSH auto-approves ACP permission requests.
  yolo: const AgentYoloSpec(
    arguments: ['--auto'],
    acpArgumentsOverride: [],
    environment: {'OPENCODE_PERMISSION': '{"*":"allow"}'},
    permissiveFlags: ['--auto', '--yolo', '--dangerously-skip-permissions'],
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--session',
    continueArguments: const ['--continue'],
    sessionIdArgPatterns: [_sessionFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.focusTransition,
  usage: const AgentUsageSpec(),
);

final _antigravityDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.antigravity,
    wireId: 'antigravity',
    usageId: 'antigravity',
    handoffId: 'antigravity',
    acpProviderId: AcpBuiltinProviderIds.antigravity,
    label: 'Antigravity',
    pushLabel: 'Antigravity',
    acpTelemetryCategory: 'antigravity',
    commandName: 'agy',
    candidateCommandNames: ['agy', 'antigravity', 'antigravity-cli'],
    acpCandidateExecutableNames: ['agy', 'antigravity', 'antigravity-cli'],
    acpAdapterCommandNames: ['antigravity-acp', 'agy-acp'],
    titleAliases: ['agy', 'antigravity'],
    stateDirectorySubpaths: [
      '.antigravity',
      '.antigravitycli',
      '.agy',
      '.agycli',
      '.gemini',
    ],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--dangerously-skip-permissions'],
    permissiveFlags: ['--dangerously-skip-permissions'],
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--conversation',
    continueArguments: const ['--continue'],
    sessionIdArgPatterns: [_conversationFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.focusTransition,
  usage: const AgentUsageSpec(ringStrategy: AllGroupSegmentsRingStrategy()),
);

final _cursorAgentDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.cursorAgent,
    wireId: 'cursor-agent',
    usageId: 'cursor',
    handoffId: 'cursor',
    acpProviderId: AcpBuiltinProviderIds.cursorAgent,
    label: 'Cursor Agent',
    pushLabel: 'Cursor Agent',
    acpTelemetryCategory: 'cursor_agent',
    commandName: 'cursor-agent',
    candidateCommandNames: ['cursor-agent'],
    acpCandidateExecutableNames: ['cursor-agent', 'agent'],
    acpAdapterCommandNames: ['cursor-acp', 'cursor-agent-acp'],
    titleAliases: ['cursor agent', 'cursor-agent', 'cursor cli'],
    stateDirectorySubpaths: ['.cursor'],
    preserveResolvedExecutablePath: true,
    deprecatedReplacement: AgentLaunchTool.grokBuild,
    deprecationNotice: 'Cursor CLI is now Grok Build. Switch to Grok Build.',
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--force'],
    permissiveFlags: ['--force', '--yolo', '-f'],
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--resume',
    continueArguments: const ['--continue'],
    sessionIdArgPatterns: [_resumeFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(),
);

final _piDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.pi,
    wireId: 'pi',
    usageId: 'pi',
    handoffId: 'pi',
    acpProviderId: AcpBuiltinProviderIds.pi,
    label: 'Pi',
    pushLabel: 'Pi',
    acpTelemetryCategory: 'pi',
    commandName: 'pi',
    candidateCommandNames: ['pi'],
    acpCandidateExecutableNames: ['pi-acp'],
    acpAdapterCommandNames: ['pi-acp'],
    titleAliases: ['pi', 'π'],
    stateDirectorySubpaths: ['.pi'],
  ),
  // Pi has no approval layer to bypass: it acts with the invoking user's
  // permissions, so there is no startup YOLO flag.
  yolo: AgentYoloSpec.none,
  resume: AgentResumeSpec(
    resumeFlag: '--session',
    continueArguments: const ['--continue'],
    sessionIdArgPatterns: [_sessionFlagPattern, _sessionIdFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(
    refreshInterval: Duration(minutes: 10),
    ringStrategy: MultiProviderScopedRingStrategy(
      providerLabels: kPiUsageProviders,
      accountWindowProviders: kPiAccountWindowProviders,
    ),
    supportsModelProvider: true,
  ),
);

final _hermesDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.hermes,
    wireId: 'hermes',
    usageId: 'hermes',
    handoffId: 'hermes',
    acpProviderId: AcpBuiltinProviderIds.hermes,
    label: 'Hermes',
    pushLabel: 'Hermes',
    acpTelemetryCategory: 'hermes',
    commandName: 'hermes',
    candidateCommandNames: ['hermes', 'hermes-agent'],
    acpCandidateExecutableNames: ['hermes', 'hermes-agent'],
    titleAliases: ['hermes', 'hermes agent'],
    stateDirectorySubpaths: ['.hermes'],
  ),
  launchProfile: const AgentLaunchProfileConfig(
    discoveryKind: AgentLaunchProfileDiscoveryKind.nestedProfileDirectories,
    profileHomeEnvironmentVariable: 'HERMES_HOME',
    defaultProfileHomeDirectory: '.hermes',
    nestedProfilesDirectory: 'profiles',
    activeProfileFile: 'active_profile',
    shortProfileOption: '-p',
    defaultProfileArgument: 'default',
  ),
  yolo: const AgentYoloSpec(arguments: ['--yolo'], permissiveFlags: ['--yolo']),
  resume: AgentResumeSpec(
    resumeFlag: '--resume',
    continueArguments: const ['--continue'],
    sessionIdArgPatterns: [_resumeFlagPattern, _shortResumeFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(),
);

final _openclawDescriptor = AgentDescriptor(
  identity: const AgentIdentitySpec(
    tool: AgentLaunchTool.openclaw,
    wireId: 'openclaw',
    usageId: 'openclaw',
    handoffId: 'openclaw',
    acpProviderId: AcpBuiltinProviderIds.openClaw,
    label: 'OpenClaw',
    pushLabel: 'OpenClaw',
    acpTelemetryCategory: 'openclaw',
    commandName: 'openclaw',
    launchArguments: ['tui'],
    candidateCommandNames: ['openclaw'],
    acpCandidateExecutableNames: ['openclaw'],
    titleAliases: ['openclaw', 'openclaw tui'],
    // OpenClaw persists sessions in a per-agent SQLite store that has no
    // reliable working directory, so it cannot back the cwd-scoped picker.
    supportsSessionDiscovery: false,
    stateDirectorySubpaths: ['.openclaw'],
  ),
  launchProfile: const AgentLaunchProfileConfig(
    discoveryKind: AgentLaunchProfileDiscoveryKind.homeDirectoryPrefix,
    homeDirectoryPrefix: '.openclaw-',
  ),
  // OpenClaw's YOLO preset is a persisted `openclaw exec-policy` mutation,
  // not a per-launch flag, so there is nothing safe to pass here.
  yolo: AgentYoloSpec.none,
  // OpenClaw reattaches to its default `main` session key on its own.
  resume: AgentResumeSpec(
    resumeFlag: '--session',
    continueArguments: const [],
    sessionIdArgPatterns: [_sessionFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(),
);

final _grokBuildDescriptor = AgentDescriptor(
  identity: AgentIdentitySpec(
    tool: AgentLaunchTool.grokBuild,
    wireId: 'grok',
    usageId: 'grok',
    handoffId: 'grok',
    acpProviderId: AcpBuiltinProviderIds.grokBuild,
    label: 'Grok Build',
    pushLabel: 'Grok',
    acpTelemetryCategory: 'grok_build',
    commandName: 'grok',
    candidateCommandNames: const ['grok'],
    acpCandidateExecutableNames: const ['grok'],
    binaryNamePattern: _grokUnifiedBinaryPattern,
    titleAliases: const ['grok', 'grok build'],
    stateDirectorySubpaths: const ['.grok'],
    posixPathEntries: const [r'$HOME/.grok/bin'],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--yolo'],
    permissiveFlags: [
      '--always-approve',
      '--yolo',
      '--dangerously-skip-permissions',
      '--force',
      '-f',
    ],
    valuedOptions: {
      '--permission-mode': {'bypassPermissions'},
    },
  ),
  resume: AgentResumeSpec(
    resumeFlag: '--resume',
    continueArguments: const ['--resume'],
    sessionIdArgPatterns: [_resumeOrLoadFlagPattern, _shortResumeFlagPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(
    ringStrategy: NamedWindowRingStrategy(
      'Included credits',
      alternateLabels: {'Weekly limit', 'Monthly limit'},
    ),
  ),
);

final _museCodeDescriptor = AgentDescriptor(
  identity: AgentIdentitySpec(
    tool: AgentLaunchTool.museCode,
    wireId: 'muse',
    usageId: 'muse',
    handoffId: 'muse',
    acpProviderId: AcpBuiltinProviderIds.museCode,
    label: 'Muse Code',
    pushLabel: 'Muse Code',
    acpTelemetryCategory: 'muse_code',
    commandName: 'muse',
    candidateCommandNames: const ['muse'],
    acpCandidateExecutableNames: const ['muse-code-acp'],
    acpAdapterCommandNames: const ['muse-code-acp'],
    binaryNamePattern: _museNativeBinaryPattern,
    versionOutputPattern: _museVersionOutputPattern,
    titleAliases: const ['muse', 'muse code'],
    stateDirectorySubpaths: const ['.local/share/muse'],
    windowsLocalAppDataSubdirs: const [r'Programs\muse'],
  ),
  yolo: const AgentYoloSpec(
    arguments: ['--yolo'],
    permissiveFlags: [
      '--yolo',
      '--disable-approval',
      '--disable-sandbox',
      '--trust-workspace',
    ],
    valuedOptions: {
      '--approval-mode': {},
      '--permission-profile': {},
      '--approval-judge': {},
      '--sandbox-network': {},
    },
  ),
  resume: AgentResumeSpec(
    resumeFlag: 'resume',
    continueResumeArguments: const ['resume', '--last'],
    sessionIdArgPatterns: [_resumeSubcommandPattern],
  ),
  tmuxThemeRefreshMode: AgentTmuxThemeRefreshMode.none,
  usage: const AgentUsageSpec(ringStrategy: AccountWindowsRingStrategy()),
);

/// Returns the canonical [AgentDescriptor] for [tool].
///
/// Exhaustive over [AgentLaunchTool] so adding a new agent cannot compile
/// without registering its descriptor here.
AgentDescriptor agentDescriptorFor(AgentLaunchTool tool) => switch (tool) {
  AgentLaunchTool.claudeCode => _claudeDescriptor,
  AgentLaunchTool.copilotCli => _copilotDescriptor,
  AgentLaunchTool.codex => _codexDescriptor,
  AgentLaunchTool.openCode => _openCodeDescriptor,
  AgentLaunchTool.antigravity => _antigravityDescriptor,
  AgentLaunchTool.cursorAgent => _cursorAgentDescriptor,
  AgentLaunchTool.pi => _piDescriptor,
  AgentLaunchTool.hermes => _hermesDescriptor,
  AgentLaunchTool.openclaw => _openclawDescriptor,
  AgentLaunchTool.grokBuild => _grokBuildDescriptor,
  AgentLaunchTool.museCode => _museCodeDescriptor,
};

/// All built-in agent descriptors in [AgentLaunchTool.uiDisplayOrder].
final List<AgentDescriptor> agentCatalog = List<AgentDescriptor>.unmodifiable([
  for (final tool in AgentLaunchTool.uiDisplayOrder) agentDescriptorFor(tool),
]);

final Map<String, AgentDescriptor> _descriptorsByStorageName = Map.unmodifiable(
  {for (final descriptor in agentCatalog) descriptor.tool.name: descriptor},
);

final Map<String, AgentDescriptor> _descriptorsByWireId = Map.unmodifiable({
  for (final descriptor in agentCatalog) descriptor.identity.wireId: descriptor,
});

final Map<String, AgentDescriptor> _descriptorsByUsageId = Map.unmodifiable({
  for (final descriptor in agentCatalog)
    descriptor.identity.usageId: descriptor,
});

final Map<String, AgentDescriptor> _descriptorsByHandoffId = Map.unmodifiable({
  for (final descriptor in agentCatalog)
    descriptor.identity.handoffId: descriptor,
});

final Map<String, AgentDescriptor> _descriptorsByAcpProviderId =
    Map.unmodifiable({
      for (final descriptor in agentCatalog)
        descriptor.identity.acpProviderId: descriptor,
    });

final Map<String, AgentDescriptor> _descriptorsByLabel = Map.unmodifiable({
  for (final descriptor in agentCatalog) ...{
    descriptor.identity.label: descriptor,
    for (final legacyLabel in descriptor.identity.legacyLabels)
      legacyLabel: descriptor,
  },
});

final Map<String, AgentDescriptor> _descriptorsByCommandName = Map.unmodifiable(
  {
    for (final descriptor in agentCatalog) ...{
      for (final name in descriptor.identity.candidateCommandNames)
        name: descriptor,
      for (final name in descriptor.identity.acpAdapterCommandNames)
        name: descriptor,
    },
  },
);

final _leadingCdCommandPattern = RegExp(
  r'''^cd\s+(?:"[^"]*"|'[^']*'|\S+)\s*&&\s*''',
);
final _leadingEnvironmentAssignmentPattern = RegExp(
  r'''^[A-Za-z_][A-Za-z0-9_]*=(?:"(?:[^"\\]|\\.)*"|'[^']*'|\S+)\s+''',
);
final _whitespacePattern = RegExp(r'\s+');

String? _readLeadingShellToken(String value) {
  final trimmed = value.trimLeft();
  if (trimmed.isEmpty) return null;
  final quote = trimmed.codeUnitAt(0);
  if (quote == 0x22 || quote == 0x27) {
    final end = trimmed.indexOf(String.fromCharCode(quote), 1);
    if (end > 1) {
      return trimmed.substring(1, end);
    }
  }
  return trimmed.split(_whitespacePattern).first;
}

/// Resolves an [AgentDescriptor] from its persisted [AgentLaunchTool.name].
AgentDescriptor? agentDescriptorForStorageName(String? name) {
  final normalized = name?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByStorageName[normalized];
}

/// Resolves an [AgentDescriptor] from its canonical MonkeyMux/push wire ID.
AgentDescriptor? agentDescriptorForWireId(String? wireId) {
  final normalized = wireId?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByWireId[normalized];
}

/// Resolves an [AgentDescriptor] from its quota-probe / runtime usage ID.
AgentDescriptor? agentDescriptorForUsageId(String? usageId) {
  final normalized = usageId?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByUsageId[normalized];
}

/// Resolves an [AgentDescriptor] from its short handoff ID.
AgentDescriptor? agentDescriptorForHandoffId(String? handoffId) {
  final normalized = handoffId?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByHandoffId[normalized];
}

/// Resolves an [AgentDescriptor] from a built-in ACP provider ID.
///
/// Returns `null` for custom and unrecognized provider IDs.
AgentDescriptor? agentDescriptorForAcpProviderId(String? providerId) {
  final normalized = providerId?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByAcpProviderId[normalized];
}

/// Resolves an [AgentDescriptor] from its current or legacy display label.
AgentDescriptor? agentDescriptorForLabel(String? label) {
  final normalized = label?.trim();
  if (normalized == null || normalized.isEmpty) return null;
  return _descriptorsByLabel[normalized];
}

/// Replaces a legacy label of the built-in agent [acpProviderId] in [value]
/// with its current one, keeping any launch profile suffix (` · Work`).
///
/// Bridges and windows started by an earlier app version keep the label they
/// were created with. Values of custom providers are returned unchanged.
String currentAgentLabel(String value, {required String? acpProviderId}) {
  final identity = agentDescriptorForAcpProviderId(acpProviderId)?.identity;
  if (identity == null) return value;
  for (final legacyLabel in identity.legacyLabels) {
    if (value == legacyLabel || value.startsWith('$legacyLabel · ')) {
      return '${identity.label}${value.substring(legacyLabel.length)}';
    }
  }
  return value;
}

final _grokExecutableSuffixPattern = RegExp(r'\.(?:exe|cmd|bat)$');
final _leadingPathPrefixPattern = RegExp(r'^(?:[A-Za-z]:[\\/]|/|~/)');
final _additionalCommandArgumentPattern = RegExp(
  r'\s+(?:[A-Za-z]:[\\/]|/|~/|[.-])',
);

bool _matchesGrokUnifiedBinaryPath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || trimmed.contains('\n') || trimmed.contains('\r')) {
    return false;
  }
  final normalized = trimmed.replaceAll(r'\', '/').toLowerCase();
  String base;
  if (normalized.contains('/.grok/downloads/')) {
    base = normalized.split('/.grok/downloads/').last;
    if (base.contains('/')) return false;
    return _grokUnifiedBinaryPattern.hasMatch(
      base.replaceFirst(_grokExecutableSuffixPattern, ''),
    );
  }
  if (normalized.startsWith('.grok/downloads/')) {
    base = normalized.substring('.grok/downloads/'.length);
    if (base.contains('/')) return false;
    return _grokUnifiedBinaryPattern.hasMatch(
      base.replaceFirst(_grokExecutableSuffixPattern, ''),
    );
  }
  if (normalized.contains('/.grok/bin/')) {
    base = normalized.split('/.grok/bin/').last;
  } else if (normalized.startsWith('.grok/bin/')) {
    base = normalized.substring('.grok/bin/'.length);
  } else {
    return false;
  }
  if (base.contains('/')) return false;
  final clean = base.replaceFirst(_grokExecutableSuffixPattern, '');
  return clean == 'grok' ||
      clean == 'agent' ||
      clean == 'cursor-agent' ||
      _grokUnifiedBinaryPattern.hasMatch(clean);
}

bool _isGrokUnifiedCommandPath(String? commandName) {
  final trimmed = commandName?.trim();
  if (trimmed == null || trimmed.isEmpty) return false;
  final token = _readLeadingShellToken(trimmed);
  if (token != null && _matchesGrokUnifiedBinaryPath(token)) {
    return true;
  }
  return _leadingPathPrefixPattern.hasMatch(trimmed) &&
      !_additionalCommandArgumentPattern.hasMatch(trimmed) &&
      _matchesGrokUnifiedBinaryPath(trimmed);
}

/// Resolves an [AgentDescriptor] from a command or binary name.
///
/// Accepts a bare executable (`claude`), a full path
/// (`/opt/homebrew/bin/codex`), or a command token with trailing arguments.
AgentDescriptor? agentDescriptorForCommandName(String? commandName) {
  if (_isGrokUnifiedCommandPath(commandName)) {
    return _grokBuildDescriptor;
  }
  final normalized = normalizeCommandBasename(commandName);
  if (normalized == null) return null;
  final direct = _descriptorsByCommandName[normalized];
  if (direct != null) return direct;
  return agentCatalog.firstWhereOrNull(
    (descriptor) =>
        descriptor.identity.binaryNamePattern?.hasMatch(normalized) ?? false,
  );
}

/// Resolves an [AgentDescriptor] from a full shell command line, stripping
/// leading `cd ... &&` prefixes and environment assignments.
AgentDescriptor? agentDescriptorForCommandText(String? command) {
  var normalized = command?.trim() ?? '';
  if (normalized.isEmpty) return null;

  while (true) {
    final cdMatch = _leadingCdCommandPattern.firstMatch(normalized);
    if (cdMatch == null) break;
    normalized = normalized.substring(cdMatch.end).trimLeft();
  }

  while (true) {
    final assignmentMatch = _leadingEnvironmentAssignmentPattern.firstMatch(
      normalized,
    );
    if (assignmentMatch == null) break;
    normalized = normalized.substring(assignmentMatch.end).trimLeft();
  }

  return agentDescriptorForCommandName(_readLeadingShellToken(normalized));
}

/// Resolves an [AgentDescriptor] from window or remote metadata that may carry
/// a wire ID, executable name, or full command line.
AgentDescriptor? agentDescriptorForMetadata(String? value) =>
    agentDescriptorForWireId(value) ??
    agentDescriptorForCommandName(value) ??
    agentDescriptorForCommandText(value);

/// Resolves a supported agent CLI from its persisted enum [name].
AgentLaunchTool? agentLaunchToolFromStorageName(String? name) =>
    agentDescriptorForStorageName(name)?.tool;

/// Resolves a supported agent CLI from a command or binary name.
///
/// The input may be a bare executable (`claude`), a full path
/// (`/opt/homebrew/bin/codex`), or a command token with trailing arguments.
AgentLaunchTool? agentLaunchToolForCommandName(String? commandName) =>
    agentDescriptorForCommandName(commandName)?.tool;

/// Resolves a supported agent CLI from a full shell command.
///
/// This accepts commands with environment assignments, paths, and arguments
/// because tmux can expose wrapper commands rather than a bare executable.
AgentLaunchTool? agentLaunchToolForCommandText(String? command) =>
    agentDescriptorForCommandText(command)?.tool;

/// Resolves the terminal-agent identity for a built-in ACP provider ID without
/// depending on `acp_provider.dart`.
AgentLaunchTool? agentToolForBuiltinAcpProviderId(String? providerId) =>
    agentDescriptorForAcpProviderId(providerId)?.tool;

/// Distinct agent-specific POSIX `PATH` entries in [agentCatalog] order.
final List<String> agentPosixPathEntries = List<String>.unmodifiable({
  for (final descriptor in agentCatalog)
    ...descriptor.identity.posixPathEntries,
});

/// Distinct agent-specific `%LOCALAPPDATA%` subdirectories for Windows remote
/// probes in [agentCatalog] order.
final List<String> agentWindowsLocalAppDataSubdirs = List<String>.unmodifiable({
  for (final descriptor in agentCatalog)
    ...descriptor.identity.windowsLocalAppDataSubdirs,
});

/// All supported quota-probe usage IDs derived from [agentCatalog].
final Set<String> agentSupportedUsageIds = Set<String>.unmodifiable({
  for (final descriptor in agentCatalog) descriptor.identity.usageId,
});

/// Push notification labels keyed by MonkeyMux wire agent ID, derived from
/// [agentCatalog].
final Map<String, String> agentPushLabels = Map<String, String>.unmodifiable({
  for (final descriptor in agentCatalog)
    descriptor.identity.wireId: descriptor.identity.pushLabel,
});

/// All home-relative agent state directory subpaths across [agentCatalog].
final List<String> agentStateDirectorySubpaths = List<String>.unmodifiable({
  for (final descriptor in agentCatalog)
    ...descriptor.identity.stateDirectorySubpaths,
});
