import 'agent_catalog.dart';
import 'agent_changelog.dart';

/// Type of remote coding-agent runtime managed by MonkeySSH.
enum AgentRuntimeKind {
  /// Interactive coding-agent command-line tool.
  cli,

  /// Agent Control Protocol provider adapter.
  acpAdapter,
}

/// Current installation and update state of a remote runtime.
enum AgentRuntimeStatus {
  /// A remote probe is running.
  checking,

  /// The runtime is installed and no newer version is known.
  installed,

  /// The registry reports a newer version.
  updateAvailable,

  /// No candidate executable was found.
  notInstalled,

  /// An executable exists, but its required installation setup is incomplete.
  needsRepair,

  /// The runtime cannot run on the remote platform.
  unavailable,

  /// The remote probe failed.
  failed,
}

/// Package registry used to install and check a runtime.
enum AgentPackageRegistry {
  /// npm global package registry.
  npm,

  /// Isolated Python application installed through pipx.
  pipx,
}

/// Static metadata for a supported coding-agent CLI or ACP adapter.
class AgentRuntimeDefinition {
  /// Creates runtime metadata.
  const AgentRuntimeDefinition({
    required this.id,
    required this.label,
    required this.kind,
    required this.executableNames,
    this.tool,
    this.registry,
    this.packageName,
    this.packageExtras = const [],
    this.homebrewFormula,
    this.posixInstallerUrl,
    this.windowsInstallerUrl,
    this.installerEnvironment = const {},
    this.installerPicksBinFromPath = false,
    this.selfUpdateArguments = const [],
    this.backgroundUpdateExitCode,
    this.versionEnvironment = const {},
    this.syncUpdateEnvironment = const {},
    this.posixVersionFallback,
    this.repairScript,
    this.officialVersionLookup,
    this.windowsOfficialVersionUrl,
    this.latestVersionUrlPlatformSuffix = false,
    this.installerUpgradeBelowVersion,
    this.legacyInstallation,
    this.installerLayout,
    this.retiredRegistry,
    this.selfManagedInstallMethods = const <String>{},
    this.deprecated = false,
    this.deprecationMessage,
    this.rejectedResolvedPathSubstrings = const <String>[],
    this.rejectedVersionOutputPattern,
    this.changelog,
  });

  /// Creates the metadata of [tool]'s own command-line tool.
  AgentRuntimeDefinition.cli(
    AgentLaunchTool this.tool, {
    List<String>? executableNames,
    this.registry,
    this.packageName,
    this.packageExtras = const [],
    this.homebrewFormula,
    this.posixInstallerUrl,
    this.windowsInstallerUrl,
    this.installerEnvironment = const {},
    this.installerPicksBinFromPath = false,
    this.selfUpdateArguments = const [],
    this.backgroundUpdateExitCode,
    this.versionEnvironment = const {},
    this.syncUpdateEnvironment = const {},
    this.posixVersionFallback,
    this.repairScript,
    this.officialVersionLookup,
    this.windowsOfficialVersionUrl,
    this.latestVersionUrlPlatformSuffix = false,
    this.installerUpgradeBelowVersion,
    this.legacyInstallation,
    this.installerLayout,
    this.retiredRegistry,
    this.selfManagedInstallMethods = const <String>{},
    String? deprecationMessage,
    this.rejectedResolvedPathSubstrings = const <String>[],
    this.rejectedVersionOutputPattern,
    this.changelog,
  }) : id = 'cli:${agentDescriptorFor(tool).identity.usageId}',
       label = agentDescriptorFor(tool).identity.label,
       kind = AgentRuntimeKind.cli,
       executableNames =
           executableNames ??
           agentDescriptorFor(tool).identity.candidateCommandNames,
       deprecated = agentDescriptorFor(tool).identity.isDeprecated,
       deprecationMessage =
           deprecationMessage ??
           agentDescriptorFor(tool).identity.deprecationNotice;

  /// Stable runtime identifier.
  final String id;

  /// User-facing runtime label.
  final String label;

  /// Whether this is a CLI or an ACP adapter.
  final AgentRuntimeKind kind;

  /// Agent identity used for the shared icon.
  final AgentLaunchTool? tool;

  /// Executable names checked on the remote PATH, in priority order.
  final List<String> executableNames;

  /// Registry used for latest-version checks and installation.
  final AgentPackageRegistry? registry;

  /// Registry package name.
  final String? packageName;

  /// Optional extras installed with [packageName].
  final List<String> packageExtras;

  /// [packageName] with its [packageExtras], as an installer accepts it.
  String? get installPackageSpec {
    final package = packageName;
    if (package == null || packageExtras.isEmpty) return package;
    return '$package[${packageExtras.join(',')}]';
  }

  /// Homebrew formula used when an existing installation resolves to Homebrew.
  final String? homebrewFormula;

  /// Official bootstrap script for macOS and Linux hosts (run with Bash).
  final String? posixInstallerUrl;

  /// Official PowerShell bootstrap script for native Windows hosts.
  final String? windowsInstallerUrl;

  /// Environment applied to the official installer (for example to skip
  /// interactive onboarding, which an SSH exec channel cannot answer).
  final Map<String, String> installerEnvironment;

  /// Whether the POSIX installer links its command into the first suitable
  /// directory on PATH. It then runs with the user's own login PATH, without
  /// the directories the app adds for its probes, so it picks one the user's
  /// shell searches too.
  final bool installerPicksBinFromPath;

  /// Arguments for the CLI's own non-interactive updater.
  final List<String> selfUpdateArguments;

  /// Exit status with which the updater reports that it accepted the update
  /// and is finishing it in the background. That is not a failure, and the
  /// update must not be retried.
  final int? backgroundUpdateExitCode;

  /// Whether this runtime has a built-in updater.
  bool get supportsSelfUpdate => selfUpdateArguments.isNotEmpty;

  /// Environment applied to the version probe (for example to keep a launcher
  /// from updating itself while it is only asked for its version).
  final Map<String, String> versionEnvironment;

  /// Environment that makes the launcher's own version probe perform a
  /// synchronous update. When set, the launcher owns updates: MonkeySSH runs
  /// `<executable> --version` with this environment instead of
  /// installing a second copy.
  final Map<String, String> syncUpdateEnvironment;

  /// Shell snippet that fills `version_output` when the version command
  /// prints nothing (for example from an installer symlink).
  final String? posixVersionFallback;

  /// Node script that finishes a half-installed npm package, invoked with the
  /// detected executable path. Runtimes with a script are auto-repaired after
  /// an update leaves them in [AgentRuntimeStatus.needsRepair].
  final String? repairScript;

  /// Official release metadata read as data for latest-version checks.
  final ({String url, String pattern})? officialVersionLookup;

  /// Optional Windows-specific URL overriding [officialVersionLookup]'s URL
  /// (for example Grok Build's `latest-windows` pointer, which advances only
  /// after Windows signing finishes).
  final String? windowsOfficialVersionUrl;

  /// Whether [officialVersionLookup] is a manifest directory that needs the
  /// remote `<os>_<arch>.json` platform file appended.
  final bool latestVersionUrlPlatformSuffix;

  /// Installed versions below this threshold update through the official
  /// installer instead of [selfUpdateArguments] so major-version channel
  /// migrations (such as Grok Build 1.x to unified 2.x) succeed in place.
  final String? installerUpgradeBelowVersion;

  /// Installed versions below [belowVersion] cannot be updated in place; the
  /// user is shown [message] instead.
  final ({String belowVersion, String message})? legacyInstallation;

  /// Layout of an installation the agent's own installer manages: the
  /// executable resolves, through any symlinks, to `<root>/bin/<name>` and
  /// `<root>/<marker>` exists. Such an installation is reported as [source]
  /// rather than as a package-manager installation.
  final ({String marker, String source})? installerLayout;

  /// Set when [registry] stopped receiving this agent's releases at
  /// `lastVersion`. A copy installed from it cannot update in place; the user
  /// is told to uninstall it and install again with the official installer.
  /// A copy whose version output has an `Install method: <installMethod>`
  /// line came from the registry (through pipx or plain pip); another method
  /// came from elsewhere, whatever the registry still lists. Without that
  /// line, a registry listing counts only for a copy no newer than
  /// `lastVersion`.
  final ({String lastVersion, String installMethod})? retiredRegistry;

  /// Values reported on an `Install method: <method>` line that identify a
  /// self-managed installation (for example Hermes's `git` checkout), which
  /// overrides a stale Homebrew formula listing so the CLI updates itself.
  final Set<String> selfManagedInstallMethods;

  /// Whether this runtime is deprecated upstream and should no longer be
  /// offered for new installs or automatic updates.
  final bool deprecated;

  /// User-facing deprecation and migration note shown when a deprecated
  /// runtime is still installed.
  final String? deprecationMessage;

  /// Case-insensitive substrings in a resolved executable or symlink target
  /// path that prove the binary belongs to another agent (for example Grok
  /// Build 2.0's `agent` / `cursor-agent` symlinks into `.grok/bin/agent-host`).
  final List<String> rejectedResolvedPathSubstrings;

  /// Pattern matched against version output that proves a detected binary
  /// belongs to another agent rather than this runtime.
  final RegExp? rejectedVersionOutputPattern;

  /// Public release notes, when the agent publishes them.
  final AgentChangelogSource? changelog;

  /// Whether the launcher performs its own updates (see
  /// [syncUpdateEnvironment]).
  bool get launcherOwnsUpdates => syncUpdateEnvironment.isNotEmpty;

  /// Key of this runtime in usage probes, cooldowns, and the usage cache.
  ///
  /// The CLI and ACP definitions of one agent share the same key.
  String? get usageId =>
      tool == null ? null : agentDescriptorFor(tool!).identity.usageId;

  /// Whether MonkeySSH can install or update this runtime automatically.
  bool get supportsManagedInstall =>
      !deprecated &&
      ((registry != null && packageName != null) ||
          posixInstallerUrl != null ||
          windowsInstallerUrl != null);
}

/// Probe result for one runtime on the active remote host.
class AgentRuntimeInfo {
  /// Creates a runtime probe result.
  const AgentRuntimeInfo({
    required this.definition,
    required this.status,
    this.installedVersion,
    this.latestVersion,
    this.executablePath,
    this.detectionSource,
    this.managedByPackageManager = false,
    this.message,
  });

  /// Runtime metadata.
  final AgentRuntimeDefinition definition;

  /// Current state.
  final AgentRuntimeStatus status;

  /// Installed version, when detected.
  final String? installedVersion;

  /// Latest registry version, when available.
  final String? latestVersion;

  /// Resolved executable path.
  final String? executablePath;

  /// Human-readable detection source.
  final String? detectionSource;

  /// Whether install or update can preserve the detected package manager.
  final bool managedByPackageManager;

  /// Probe or action detail safe to show to the user.
  final String? message;

  /// Whether a newer version is available.
  bool get hasUpdate => status == AgentRuntimeStatus.updateAvailable;
}

/// Updates advertised on this host. Until visibility loads, do not offer a
/// batch that could include a hidden CLI or its adapter.
Iterable<AgentRuntimeInfo> visibleAgentUpdates(
  Iterable<AgentRuntimeInfo> runtimes,
  Set<AgentLaunchTool>? hiddenTools,
) => hiddenTools == null
    ? const []
    : runtimes.where(
        (runtime) =>
            runtime.hasUpdate && !hiddenTools.contains(runtime.definition.tool),
      );

/// Result of an install or update command.
class AgentRuntimeActionResult {
  /// Creates an action result.
  const AgentRuntimeActionResult({
    required this.succeeded,
    required this.output,
    this.exitCode,
    this.finishingInBackground = false,
    this.verifiedRuntime,
  });

  /// Whether the remote command exited successfully.
  final bool succeeded;

  /// Combined stdout and stderr.
  final String output;

  /// Remote process exit code, when reported.
  final int? exitCode;

  /// Whether the updater accepted the update and is still finishing it in
  /// the background (see [AgentRuntimeDefinition.backgroundUpdateExitCode]).
  /// A probe meanwhile can catch the installation half replaced.
  final bool finishingInBackground;

  /// Fresh runtime state verified right after the action completed, when
  /// available, so the caller can update that row without re-probing every
  /// other agent on the host.
  final AgentRuntimeInfo? verifiedRuntime;
}
