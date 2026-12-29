// Generated POSIX and PowerShell fragments intentionally mix raw and interpolated strings.
// ignore_for_file: missing_whitespace_between_adjacent_strings, use_raw_strings

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../models/agent_catalog.dart';
import '../models/agent_changelog.dart';
import '../models/agent_runtime_info.dart';
import '../models/agent_usage.dart';
import '../models/agent_version.dart';
import '../models/monetization.dart';
import '../models/terminal_transcript.dart';
import 'acp_executable_probe.dart';
import 'agent_runtime_cache.dart';
import 'agent_session_discovery_service.dart';
import 'agent_usage_parser.dart';
import 'agent_usage_posix_command.dart';
import 'agent_usage_windows_command.dart';
import 'diagnostics_log_service.dart';
import 'monetization_service.dart';
import 'monkeymux_service.dart';
import 'settings_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

export '../models/agent_version.dart';

String _posixVersionRunner({int versionTimeoutSeconds = 5}) =>
    r'''
__fl_agent_version() {
  if command -v timeout >/dev/null 2>&1; then
    timeout __VERSION_TIMEOUT__ "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout __VERSION_TIMEOUT__ "$@"
  elif command -v perl >/dev/null 2>&1; then
    perl -e '$t=shift; alarm $t; exec @ARGV' __VERSION_TIMEOUT__ "$@"
  else
    return 124
  fi
}
'''
        .replaceAll('__VERSION_TIMEOUT__', '$versionTimeoutSeconds');
// Isolate native commands so a hung executable cannot block the remaining rows.
const _windowsVersionRunner = r'''
function ConvertTo-AgentLiteral([string]$Value) {
  return "'" + [regex]::Replace($Value, '[\u0027\u2018\u2019\u201a\u201b]', '$0$0') + "'";
}
function Invoke-AgentProbe([string]$Script) {
  $script:__flProbeFailure = $null;
  $process = New-Object System.Diagnostics.Process;
  $process.StartInfo.FileName = 'powershell.exe';
  $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Script));
  $process.StartInfo.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded;
  $process.StartInfo.UseShellExecute = $false;
  $process.StartInfo.CreateNoWindow = $true;
  $process.StartInfo.RedirectStandardOutput = $true;
  $process.StartInfo.RedirectStandardError = $true;
  try {
    if (!$process.Start()) { return };
    $stdout = $process.StandardOutput.ReadToEndAsync();
    $stderr = $process.StandardError.ReadToEndAsync();
    if (!$process.WaitForExit(5000)) {
      # Kill descendants before their PowerShell parent so hung CLIs cannot
      # survive repeated probes. Kill(bool) is unavailable in PowerShell 5.1.
      try { & taskkill.exe /PID $process.Id /T /F *> $null } catch {};
      if (!$process.HasExited) {
        try { $process.Kill() } catch {};
      };
      return;
    };
    if ($process.ExitCode -eq 0) { $stdout.Result } else {
      # Bounded failure diagnostics, kept apart from successful version output.
      $failure = [string]$stdout.Result + [string]$stderr.Result;
      $script:__flProbeFailure = $failure.Substring(0, [Math]::Min($failure.Length, 4096));
    };
  } finally { $process.Dispose() };
}
''';

// ACP executables may start a protocol server even with --version. Read the
// package behind their launcher instead, including Bun and custom npm prefixes.
const _agentPackageVersionScript = '''
const fs = require('fs');
const path = require('path');
let dir = path.dirname(fs.realpathSync(process.argv[1]));
const name = process.argv[2];
while (true) {
  for (const root of [dir, path.join(dir, 'node_modules', name)]) {
    try {
      const pkg = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
      if (pkg.name === name && typeof pkg.version === 'string') {
        console.log(pkg.version);
        process.exit(0);
      }
    } catch {}
  }
  if (path.dirname(dir) === dir) break;
  dir = path.dirname(dir);
}
''';

// Official release metadata is read as data. Never execute downloaded
// installers.
const _jsonVersionPattern = '"version"[[:space:]]*:[[:space:]]*"[^"]+"';
// Hermes's own installer and `hermes update` follow the latest release.
// Since 0.21.6 its source no longer spells out the version.
const _hermesVersionLookup = (
  url: 'https://api.github.com/repos/NousResearch/hermes-agent/releases/latest',
  pattern: '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"',
);
const _grokVersionLookup = (
  url: 'https://x.ai/cli/unified/latest',
  pattern: r'^[0-9]+\.[0-9]+\.[0-9]+[-+0-9A-Za-z.]*',
);
const _grokWindowsVersionUrl = 'https://x.ai/cli/unified/latest-windows';
const _grokUnifiedBinaryPathSubstrings = <String>[
  '/.grok/',
  r'\.grok\',
  '/agent-host',
  r'\agent-host',
];
final _grokUnifiedVersionOutputPattern = RegExp(
  r'^grok\b',
  caseSensitive: false,
);
const _cursorDeprecationMessage =
    'Cursor CLI is now Grok Build. Install Grok Build or run '
    '`cursor-agent update --channel grok` to migrate.';
const _openCodeLegacyInstallation = (
  belowVersion: '2.0.0',
  message: 'OpenCode 2 uses a new package. Install it from https://opencode.ai/v2/docs, then re-check.',
);

const _claudeChangelog = AgentChangelogSource.gitHubFile(
  'anthropics/claude-code',
);
const _copilotChangelog = AgentChangelogSource.gitHubFile(
  'github/copilot-cli',
  path: 'changelog.md',
);
// The repository's changelog file only links to its GitHub releases, which are
// mostly alphas and take megabytes to list.
const _codexChangelog = AgentChangelogSource(
  url: 'https://developers.openai.com/codex/changelog/rss.xml',
  page: 'https://developers.openai.com/codex/changelog',
  format: AgentChangelogFormat.rss,
  titlePattern: r'^Codex CLI Release: v?(\d\S*)$',
);
const _openCodeChangelog = AgentChangelogSource.gitHubFile(
  'anomalyco/opencode',
);
const _antigravityChangelog = AgentChangelogSource.gitHubFile(
  'google-antigravity/antigravity-cli',
);
const _piChangelog = AgentChangelogSource.gitHubFile(
  'earendil-works/pi',
  path: 'packages/coding-agent/CHANGELOG.md',
);
const _hermesChangelog = AgentChangelogSource.gitHubReleases(
  'NousResearch/hermes-agent',
);
const _openClawChangelog = AgentChangelogSource.gitHubFile(
  'openclaw/openclaw',
  format: AgentChangelogFormat.markdownIndex,
);
const _grokChangelog = AgentChangelogSource(
  url: 'https://grok.com/product/build/changelog/rss.xml',
  page: 'https://grok.com/product/build/changelog',
  format: AgentChangelogFormat.rss,
  titlePattern: r'^Grok Build v?(\d\S*)$',
);
const _museChangelog = AgentChangelogSource(
  url: 'https://dev.meta.ai/docs/muse-code/changelog.md',
  page: 'https://dev.meta.ai/docs/muse-code/changelog',
);
const _claudeAcpChangelog = AgentChangelogSource.gitHubFile(
  'agentclientprotocol/claude-agent-acp',
);
const _codexAcpChangelog = AgentChangelogSource.gitHubFile(
  'agentclientprotocol/codex-acp',
);
const _piAcpChangelog = AgentChangelogSource.gitHubReleases('svkozak/pi-acp');
const _museAcpChangelog = AgentChangelogSource.gitHubFile(
  'bex-co/muse-code-acp',
);

({String url, String pattern})? _fallbackVersionLookup(
  AgentRuntimeDefinition definition, {
  required bool windows,
}) {
  if (definition.deprecated) return null;
  final official = definition.officialVersionLookup;
  if (official != null) {
    final url = windows && definition.windowsOfficialVersionUrl != null
        ? definition.windowsOfficialVersionUrl!
        : official.url;
    return (url: url, pattern: official.pattern);
  }
  return definition.registry == AgentPackageRegistry.npm &&
          definition.packageName != null
      ? (
          url:
              'https://registry.npmjs.org/${Uri.encodeComponent(definition.packageName!)}/latest',
          pattern: _jsonVersionPattern,
        )
      : null;
}

// Cursor's version command can fail while the login keychain is locked. Its
// official installer puts the release version in the launcher's symlink target.
const _posixCursorVersionFallback = r'''
if [ -z "$version_output" ]; then
  version_output=$(readlink "$resolved" 2>/dev/null | sed -nE 's@.*/cursor-agent/versions/([^/]+)/.*@\1@p')
fi;
''';

final String _defaultPathExport = remoteFastPathPrefix;

/// Startup files whose PATH the host scripts take, in login order. The
/// last is the interactive file of the user's shell, if bash or zsh.
const _profileFiles = [
  r'"$HOME/.profile"',
  r'"$HOME/.bash_profile"',
  r'"$HOME/.zprofile"',
  r'"$__fl_rc"',
];

/// Sources [_profileFiles] from [index] on, each inside the subshell of the
/// one before, so a later file still sees what an earlier one exported (a
/// `.zshrc` that builds on `$HOMEBREW_PREFIX` from `.zprofile`), and prints
/// the resulting PATH.
///
/// A missing file is skipped. A file that ends its subshell early (POSIX sh
/// leaves on a syntax error, such as zsh syntax in `.zshrc`, and a file may
/// `exit` or `exec` another shell) prints nothing, and the files after it
/// then run without it, so one bad file never drops the others. Startup
/// files read `/dev/null`, so one that waits for input cannot stall.
String _profileSourcing([int index = 0]) {
  const printPath = r'printf "%s" "$PATH"';
  if (index == _profileFiles.length) return printPath;
  final file = _profileFiles[index];
  final rest = _profileSourcing(index + 1);
  return '__fl_p=\$( [ -n $file ] && [ -r $file ] && '
      '. $file >/dev/null 2>&1 </dev/null; $rest ); '
      r'if [ -n "$__fl_p" ]; then printf "%s" "$__fl_p"; '
      'else $rest; fi';
}

final String _profilePrefix = [
  _defaultPathExport,
  r'__fl_rc=; case "${SHELL##*/}" in zsh) __fl_rc="$HOME/.zshrc";; ',
  r'bash) __fl_rc="$HOME/.bashrc";; esac; ',
  // The result starts from the current PATH, so it already holds every
  // earlier entry and is exported as is.
  '__fl_profile_path=\$( set +e; ${_profileSourcing()} ); ',
  r'[ -n "$__fl_profile_path" ] && export PATH="$__fl_profile_path"; ',
  'unset __fl_rc __fl_p __fl_profile_path; ',
  remoteZshLoginPathPrefix,
  remoteFallbackPathPrefix,
].join();

/// The login PATH setup above, for other host scripts that must find tools
/// installed through profile files (Homebrew, `~/.local/bin`, nix).
final String remoteProfilePathPrefix = _profilePrefix;

/// The user's own login PATH: the profile files read from the exec channel's
/// PATH, without the tool directories [_defaultPathExport] adds, then
/// Homebrew and the system directories at the end. An installer that picks
/// the first suitable bin directory on PATH then picks one the user's shell
/// searches.
final String _userPathPrefix = [
  r'__fl_rc=; case "${SHELL##*/}" in zsh) __fl_rc="$HOME/.zshrc";; ',
  r'bash) __fl_rc="$HOME/.bashrc";; esac; ',
  '__fl_profile_path=\$( set +e; ${_profileSourcing()} ); ',
  r'[ -n "$__fl_profile_path" ] && export PATH="$__fl_profile_path"; ',
  'unset __fl_rc __fl_p __fl_profile_path; ',
  remoteZshLoginPathPrefix,
  remoteSystemPathPrefix,
].join();
const _pathMarker = '__monkeyssh_agent_path__=';
const _envPathMarker = '__monkeyssh_agent_env_path__=';
const _platformMarker = '__monkeyssh_agent_platform__=';
const _npmCustomMarker = '__monkeyssh_agent_npm_custom__=';
const _versionMarker = '__monkeyssh_agent_version__=';
const _repairMarker = '__monkeyssh_agent_repair__';
// Version-probe failure output of a package installed with skipped scripts.
const _skippedPostinstallPattern =
    'postinstall (script )?(was )?not run|--ignore-scripts';
const _runtimeMarker = '__monkeyssh_agent_runtime__=';
const _runtimeEndMarker = '__monkeyssh_agent_runtime_end__';
const _sourceMarker = '__monkeyssh_agent_source__=';
const _latestMarker = '__monkeyssh_agent_latest__=';
const _installedMarker = '__monkeyssh_agent_installed__=';

AgentRuntimeDefinition _cliRuntime(
  AgentLaunchTool tool, {
  List<String>? executableNames,
  AgentPackageRegistry? registry,
  String? packageName,
  List<String> packageExtras = const [],
  String? homebrewFormula,
  String? posixInstallerUrl,
  AgentInstallerShell posixInstallerShell = AgentInstallerShell.bash,
  String? windowsInstallerUrl,
  String? wingetId,
  Map<String, String> installerEnvironment = const {},
  bool installerPicksBinFromPath = false,
  List<String> selfUpdateArguments = const [],
  int? backgroundUpdateExitCode,
  Map<String, String> versionEnvironment = const {},
  Map<String, String> updateEnvironment = const {},
  Map<String, String> syncUpdateEnvironment = const {},
  String? posixVersionFallback,
  String? repairScript,
  ({String url, String pattern})? officialVersionLookup,
  String? windowsOfficialVersionUrl,
  bool latestVersionUrlPlatformSuffix = false,
  String? installerUpgradeBelowVersion,
  ({String belowVersion, String message})? legacyInstallation,
  ({String marker, String source})? installerLayout,
  ({String lastVersion, String installMethod})? retiredRegistry,
  Set<String> selfManagedInstallMethods = const <String>{},
  String? deprecationMessage,
  List<String> rejectedResolvedPathSubstrings = const <String>[],
  RegExp? rejectedVersionOutputPattern,
  AgentChangelogSource? changelog,
}) {
  final identity = agentDescriptorFor(tool).identity;
  return AgentRuntimeDefinition(
    id: 'cli:${identity.usageId}',
    label: identity.label,
    kind: AgentRuntimeKind.cli,
    tool: tool,
    executableNames: executableNames ?? identity.candidateCommandNames,
    registry: registry,
    packageName: packageName,
    packageExtras: packageExtras,
    homebrewFormula: homebrewFormula,
    posixInstallerUrl: posixInstallerUrl,
    posixInstallerShell: posixInstallerShell,
    windowsInstallerUrl: windowsInstallerUrl,
    wingetId: wingetId,
    installerEnvironment: installerEnvironment,
    installerPicksBinFromPath: installerPicksBinFromPath,
    selfUpdateArguments: selfUpdateArguments,
    backgroundUpdateExitCode: backgroundUpdateExitCode,
    versionEnvironment: versionEnvironment,
    updateEnvironment: updateEnvironment,
    syncUpdateEnvironment: syncUpdateEnvironment,
    posixVersionFallback: posixVersionFallback,
    repairScript: repairScript,
    officialVersionLookup: officialVersionLookup,
    windowsOfficialVersionUrl: windowsOfficialVersionUrl,
    latestVersionUrlPlatformSuffix: latestVersionUrlPlatformSuffix,
    installerUpgradeBelowVersion: installerUpgradeBelowVersion,
    legacyInstallation: legacyInstallation,
    installerLayout: installerLayout,
    retiredRegistry: retiredRegistry,
    selfManagedInstallMethods: selfManagedInstallMethods,
    deprecated: identity.isDeprecated,
    deprecationMessage: deprecationMessage ?? identity.deprecationNotice,
    rejectedResolvedPathSubstrings: rejectedResolvedPathSubstrings,
    rejectedVersionOutputPattern: rejectedVersionOutputPattern,
    changelog: changelog,
  );
}

AgentRuntimeDefinition _sharedAcpRuntime(AgentLaunchTool tool) {
  final identity = agentDescriptorFor(tool).identity;
  final cli = _cliRuntimeByTool[tool]!;
  return AgentRuntimeDefinition(
    id: 'acp:${identity.usageId}',
    label: '${identity.label} ACP',
    kind: AgentRuntimeKind.acpAdapter,
    tool: tool,
    executableNames: cli.executableNames,
    registry: cli.registry,
    packageName: cli.packageName,
    packageExtras: cli.packageExtras,
    homebrewFormula: cli.homebrewFormula,
    posixInstallerUrl: cli.posixInstallerUrl,
    posixInstallerShell: cli.posixInstallerShell,
    windowsInstallerUrl: cli.windowsInstallerUrl,
    wingetId: cli.wingetId,
    installerEnvironment: cli.installerEnvironment,
    sharesCliInstallation: true,
    deprecated: cli.deprecated,
    deprecationMessage: cli.deprecationMessage,
    rejectedResolvedPathSubstrings: cli.rejectedResolvedPathSubstrings,
    rejectedVersionOutputPattern: cli.rejectedVersionOutputPattern,
  );
}

AgentRuntimeDefinition _standaloneAcpRuntime(
  AgentLaunchTool tool, {
  required AgentPackageRegistry registry,
  required String packageName,
  required AgentChangelogSource changelog,
}) {
  final identity = agentDescriptorFor(tool).identity;
  return AgentRuntimeDefinition(
    id: 'acp:${identity.usageId}',
    label: '${identity.label} ACP',
    kind: AgentRuntimeKind.acpAdapter,
    tool: tool,
    executableNames: identity.acpCandidateExecutableNames,
    registry: registry,
    packageName: packageName,
    changelog: changelog,
  );
}

/// Supported remote coding-agent CLIs.
final List<AgentRuntimeDefinition> agentCliRuntimeDefinitions =
    List<AgentRuntimeDefinition>.unmodifiable([
      _cliRuntime(
        AgentLaunchTool.claudeCode,
        registry: AgentPackageRegistry.npm,
        packageName: '@anthropic-ai/claude-code',
        posixInstallerUrl: 'https://claude.ai/install.sh',
        windowsInstallerUrl: 'https://claude.ai/install.ps1',
        selfUpdateArguments: const ['update'],
        changelog: _claudeChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.copilotCli,
        registry: AgentPackageRegistry.npm,
        packageName: '@github/copilot',
        posixInstallerUrl: 'https://gh.io/copilot-install',
        wingetId: 'GitHub.Copilot',
        selfUpdateArguments: const ['update'],
        changelog: _copilotChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.codex,
        registry: AgentPackageRegistry.npm,
        packageName: '@openai/codex',
        posixInstallerUrl: 'https://chatgpt.com/codex/install.sh',
        posixInstallerShell: AgentInstallerShell.sh,
        windowsInstallerUrl: 'https://chatgpt.com/codex/install.ps1',
        selfUpdateArguments: const ['update'],
        changelog: _codexChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.openCode,
        registry: AgentPackageRegistry.npm,
        packageName: '@opencode/cli',
        // V2 publishes a Bash installer. On native Windows its npm package
        // selects the right binary for the host CPU.
        posixInstallerUrl: 'https://opencode.ai/v2/install',
        homebrewFormula: 'opencode-v2',
        selfUpdateArguments: const ['upgrade'],
        repairScript: _openCodeRepairScript,
        legacyInstallation: _openCodeLegacyInstallation,
        changelog: _openCodeChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.antigravity,
        posixInstallerUrl: 'https://antigravity.google/cli',
        windowsInstallerUrl: 'https://antigravity.google/cli/install.ps1',
        selfUpdateArguments: const ['update'],
        officialVersionLookup: (
          url: 'https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/',
          pattern: _jsonVersionPattern,
        ),
        latestVersionUrlPlatformSuffix: true,
        changelog: _antigravityChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.cursorAgent,
        executableNames: agentDescriptorFor(AgentLaunchTool.cursorAgent)
            .identity
            .acpCandidateExecutableNames,
        posixVersionFallback: _posixCursorVersionFallback,
        deprecationMessage: _cursorDeprecationMessage,
        rejectedResolvedPathSubstrings: _grokUnifiedBinaryPathSubstrings,
        rejectedVersionOutputPattern: _grokUnifiedVersionOutputPattern,
      ),
      _cliRuntime(
        AgentLaunchTool.pi,
        // npm installations are still detected and updated in place. New
        // installations use the pi.dev installer, which pins every dependency
        // and migrates an npm installation it finds.
        registry: AgentPackageRegistry.npm,
        packageName: '@earendil-works/pi-coding-agent',
        posixInstallerUrl: 'https://pi.dev/install.sh',
        windowsInstallerUrl: 'https://pi.dev/install.ps1',
        // It links `pi` into the first of ~/.local/bin, ~/bin and a few others
        // on PATH, else into Homebrew's bin, else into ~/.pi/agent/bin, and
        // edits no profile without a terminal.
        installerPicksBinFromPath: true,
        // `pi update` updates both kinds of installation to the release pi.dev
        // reports, which can trail npm's latest tag.
        selfUpdateArguments: const ['update', '--self'],
        officialVersionLookup: (
          url: 'https://pi.dev/api/latest-version',
          pattern: _jsonVersionPattern,
        ),
        // The installer's launcher, `~/.pi/agent/bin/pi`, runs a pinned
        // release from `~/.pi/agent/install/releases/<version>`.
        installerLayout: (
          marker: 'install/managed-install.json',
          source: 'Pi installer',
        ),
        changelog: _piChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.hermes,
        // pipx installations are still detected. New installations use the
        // official installer: a git checkout that `hermes update` keeps
        // current, with every extra native chat needs (`hermes acp` needs
        // `acp`).
        registry: AgentPackageRegistry.pipx,
        packageName: 'hermes-agent',
        packageExtras: const ['acp'],
        posixInstallerUrl: 'https://hermes-agent.nousresearch.com/install.sh',
        windowsInstallerUrl:
            'https://hermes-agent.nousresearch.com/install.ps1',
        // Homebrew core packages Hermes too; `hermes update` refuses that copy.
        homebrewFormula: 'hermes-agent',
        selfUpdateArguments: const ['update', '--yes'],
        officialVersionLookup: _hermesVersionLookup,
        // PyPI stopped at 0.19.0 and `hermes update` refuses a pip install.
        // Its `--version` reports `Install method: pip` or `git`.
        retiredRegistry: (lastVersion: '0.19.0', installMethod: 'pip'),
        // A git checkout updates itself, whatever formula Homebrew also lists.
        selfManagedInstallMethods: const {'git'},
        changelog: _hermesChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.openclaw,
        // npm installations are still detected and repaired. New installations
        // use the official installer, which also brings in a Node.js new enough
        // for OpenClaw (24.22.1+ or 26.12.1+ since 2026.10.9) where npm would
        // install a CLI the host's Node cannot start.
        registry: AgentPackageRegistry.npm,
        packageName: 'openclaw',
        posixInstallerUrl: 'https://openclaw.ai/install.sh',
        windowsInstallerUrl: 'https://openclaw.ai/install.ps1',
        installerEnvironment: const {
          'OPENCLAW_NO_ONBOARD': '1',
          'OPENCLAW_NO_PROMPT': '1',
        },
        selfUpdateArguments: const ['update', '--yes'],
        // Since 2026.9.5, an update handed to a managed Gateway's background
        // helper exits 75: accepted and still running.
        backgroundUpdateExitCode: 75,
        changelog: _openClawChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.grokBuild,
        posixInstallerUrl: 'https://x.ai/cli/unified/install.sh',
        windowsInstallerUrl: 'https://x.ai/cli/unified/install.ps1',
        selfUpdateArguments: const ['update'],
        officialVersionLookup: _grokVersionLookup,
        windowsOfficialVersionUrl: _grokWindowsVersionUrl,
        // Legacy Grok CLI 1.x stays on the old `stable` channel when running
        // `grok update`. Upgrading through the unified installer migrates 1.x
        // installs to 2.x and writes `[cli.channels.unified]` in config.toml so
        // later updates run `grok update` natively.
        installerUpgradeBelowVersion: '2.0.0',
        changelog: _grokChangelog,
      ),
      _cliRuntime(
        AgentLaunchTool.museCode,
        posixInstallerUrl: 'https://dev.meta.ai/install.sh',
        windowsInstallerUrl: 'https://dev.meta.ai/install.ps1',
        homebrewFormula: 'muse-code',
        officialVersionLookup: (
          url: 'https://api.meta.ai/muse-code/channels/muse-stable',
          pattern: _jsonVersionPattern,
        ),
        versionEnvironment: const {'MUSE_NO_AUTO_UPDATE': '1'},
        // Muse's launcher owns updates. Force its documented synchronous update
        // path against the resolved installation rather than installing a
        // second copy.
        syncUpdateEnvironment: const {
          'MUSE_SYNC_UPDATE': '1',
          'MUSE_NO_AUTO_UPDATE': '0',
        },
        changelog: _museChangelog,
      ),
    ]);

final Map<AgentLaunchTool, AgentRuntimeDefinition> _cliRuntimeByTool =
    Map.unmodifiable({
      for (final definition in agentCliRuntimeDefinitions)
        ?definition.tool: definition,
    });

/// Supported built-in ACP adapters.
final List<AgentRuntimeDefinition> agentAcpRuntimeDefinitions =
    List<AgentRuntimeDefinition>.unmodifiable([
      _sharedAcpRuntime(AgentLaunchTool.copilotCli),
      _standaloneAcpRuntime(
        AgentLaunchTool.claudeCode,
        registry: AgentPackageRegistry.npm,
        packageName: '@agentclientprotocol/claude-agent-acp',
        changelog: _claudeAcpChangelog,
      ),
      _standaloneAcpRuntime(
        AgentLaunchTool.codex,
        registry: AgentPackageRegistry.npm,
        packageName: '@agentclientprotocol/codex-acp',
        changelog: _codexAcpChangelog,
      ),
      _sharedAcpRuntime(AgentLaunchTool.openCode),
      _sharedAcpRuntime(AgentLaunchTool.cursorAgent),
      _sharedAcpRuntime(AgentLaunchTool.antigravity),
      _standaloneAcpRuntime(
        AgentLaunchTool.pi,
        registry: AgentPackageRegistry.npm,
        packageName: 'pi-acp',
        changelog: _piAcpChangelog,
      ),
      _sharedAcpRuntime(AgentLaunchTool.hermes),
      _sharedAcpRuntime(AgentLaunchTool.openclaw),
      _sharedAcpRuntime(AgentLaunchTool.grokBuild),
      _standaloneAcpRuntime(
        AgentLaunchTool.museCode,
        registry: AgentPackageRegistry.npm,
        packageName: '@bex-co/muse-code-acp',
        changelog: _museAcpChangelog,
      ),
    ]);

/// ACP adapters that require an installation separate from their agent CLI.
final agentStandaloneAcpRuntimeDefinitions =
    List<AgentRuntimeDefinition>.unmodifiable(
      agentAcpRuntimeDefinitions.where(
        (definition) => !definition.sharesCliInstallation,
      ),
    );

/// All runtimes that need a distinct management row.
final agentRuntimeDefinitions = List<AgentRuntimeDefinition>.unmodifiable([
  ...agentCliRuntimeDefinitions,
  ...agentStandaloneAcpRuntimeDefinitions,
]);

/// Returns the CLI runtime definition for [tool], if registered.
AgentRuntimeDefinition? agentCliRuntimeDefinitionForTool(
  AgentLaunchTool tool,
) => _cliRuntimeByTool[tool];

/// Returns the runtime definition whose installed version matches the process
/// launched for built-in ACP [providerId], or `null` for custom providers.
AgentRuntimeDefinition? agentAcpRuntimeDefinitionForProviderId(
  String providerId,
) {
  final tool = agentToolForBuiltinAcpProviderId(providerId);
  if (tool == null) return null;
  for (final definition in agentAcpRuntimeDefinitions) {
    if (definition.tool != tool) continue;
    return definition.sharesCliInstallation
        ? _cliRuntimeByTool[tool]
        : definition;
  }
  return _cliRuntimeByTool[tool];
}

// Repair the package behind the detected launcher, not a different npm prefix.
// Bun and npm installations can coexist, with Bun's broken shim first on PATH.
const _openCodeRepairScript = '''
const fs = require('fs');
const path = require('path');
const cp = require('child_process');
const launcher = fs.realpathSync(process.argv[1]);
let dir = path.dirname(launcher);
let root;
while (true) {
  const candidates = [dir];
  if (process.platform === 'win32') {
    for (const name of ['@opencode/cli', '@opencode-ai/cli', 'opencode-ai']) {
      candidates.push(path.join(dir, 'node_modules', name));
    }
  }
  for (const candidate of candidates) {
    try {
      const pkg = JSON.parse(fs.readFileSync(path.join(candidate, 'package.json'), 'utf8'));
      if (['@opencode/cli', '@opencode-ai/cli', 'opencode-ai'].includes(pkg.name) && fs.existsSync(path.join(candidate, 'postinstall.mjs'))) {
        root = candidate;
        break;
      }
    } catch {}
  }
  if (root || path.dirname(dir) === dir) break;
  dir = path.dirname(dir);
}
if (!root) {
  console.error('Cannot locate the OpenCode package behind the detected launcher. Reinstall it with its original package manager.');
  process.exit(1);
}
const result = cp.spawnSync(process.execPath, [path.join(root, 'postinstall.mjs')], {
  cwd: root, stdio: 'inherit', windowsHide: true,
});
process.exit(result.status === null ? 1 : result.status);
''';

/// Builds the remote install or update command for [definition].
String? buildAgentInstallCommand(
  AgentRuntimeDefinition definition, {
  required bool windows,
  required bool update,
  bool repair = false,
  String? detectionSource,
  String? executablePath,
  String? installedVersion,
}) {
  if (definition.deprecated) return null;
  // A legacy installation's updater targets the old package (OpenCode V1 ->
  // opencode-ai). Keep it intact until the user installs the new package.
  final legacy = definition.legacyInstallation;
  if (update &&
      installedVersion != null &&
      legacy != null &&
      compareAgentVersions(installedVersion, legacy.belowVersion) < 0) {
    return null;
  }
  // Neither the retired registry nor the agent's own updater can move an
  // installation the registry owns forward; the user replaces it instead.
  if (update &&
      definition.retiredRegistry != null &&
      _retiredRegistrySources(definition).contains(detectionSource)) {
    return null;
  }
  final repairScript = definition.repairScript;
  if (repair && repairScript != null && executablePath != null) {
    if (windows) {
      return buildCompactWindowsPowerShellCommand(
        '$powerShellProfilePathPreamble& node -e '
        '${powerShellSingleQuote(repairScript)} '
        '${powerShellSingleQuote(executablePath)}; exit \u0024LASTEXITCODE',
        plainTextOutput: true,
      );
    }
    return '${_profilePrefix}node -e ${shellEscapePosix(repairScript)} '
        '${shellEscapePosix(executablePath)}';
  }
  final installerUrl = windows
      ? definition.windowsInstallerUrl
      : definition.posixInstallerUrl;
  final upgradeThroughInstaller =
      update &&
      !repair &&
      installerUrl != null &&
      definition.installerUpgradeBelowVersion != null &&
      installedVersion != null &&
      compareAgentVersions(
            installedVersion,
            definition.installerUpgradeBelowVersion!,
          ) <
          0;
  if (upgradeThroughInstaller) {
    return _buildOfficialAgentInstallerCommand(
      definition,
      installerUrl,
      windows: windows,
    );
  }
  if (update &&
      definition.launcherOwnsUpdates &&
      detectionSource != 'Homebrew') {
    if (executablePath == null) return null;
    final arguments = definition.versionArguments;
    if (windows) {
      return buildCompactWindowsPowerShellCommand(
        '$powerShellProfilePathPreamble'
        '${_powerShellEnvironment(definition.syncUpdateEnvironment)}'
        '& ${powerShellSingleQuote(executablePath)} ${arguments.join(' ')}; '
        r'exit $LASTEXITCODE',
        plainTextOutput: true,
      );
    }
    return '$_profilePrefix${_posixEnvironment(definition.syncUpdateEnvironment)}'
        '${shellEscapePosix(executablePath)} ${arguments.join(' ')}';
  }
  // Homebrew owns the files of a copy it installed, and some updaters refuse
  // one (`hermes update`).
  final formula = definition.homebrewFormula;
  final homebrewCopy = detectionSource == 'Homebrew' && formula != null;
  if (update &&
      executablePath != null &&
      definition.supportsSelfUpdate &&
      !homebrewCopy) {
    if (windows) {
      final executable = powerShellSingleQuote(executablePath);
      final arguments = definition.selfUpdateArguments
          .map(powerShellSingleQuote)
          .join(' ');
      return buildCompactWindowsPowerShellCommand(
        '$powerShellProfilePathPreamble& $executable $arguments; exit \u0024LASTEXITCODE',
        plainTextOutput: true,
      );
    }
    final environment = definition.updateEnvironment.isEmpty
        ? ''
        : 'env ${_posixEnvironment(definition.updateEnvironment)}';
    return '$_profilePrefix$environment${shellEscapePosix(executablePath)} '
        '${definition.selfUpdateArguments.map(shellEscapePosix).join(' ')}';
  }
  if (update && detectionSource == 'PATH') return null;
  if (update && homebrewCopy) {
    return windows
        ? null
        : '$_profilePrefix brew upgrade ${shellEscapePosix(formula)}';
  }
  // Repairs and updates without a resolved launcher must not replace a
  // known package-manager installation with a second copy.
  final useRegistry =
      definition.registry != null &&
      (repair ||
          (update && detectionSource == _registrySource(definition.registry)));
  if (installerUrl != null && !useRegistry) {
    return _buildOfficialAgentInstallerCommand(
      definition,
      installerUrl,
      windows: windows,
    );
  }
  final wingetId = definition.wingetId;
  if (windows && wingetId != null && !update && !repair) {
    return buildCompactWindowsPowerShellCommand(
      '$powerShellProfilePathPreamble'
      r"$ErrorActionPreference='Stop';"
      '& winget install --id ${powerShellSingleQuote(wingetId)} --exact '
      '--source winget --silent --disable-interactivity; '
      r'exit $LASTEXITCODE',
      plainTextOutput: true,
    );
  }
  final package = definition.packageName;
  if (package == null) return null;
  // pipx upgrade and reinstall take the installed name; install commands take
  // the spec so a package's extras come with it.
  final spec = definition.installPackageSpec!;
  // pipx reinstall keeps the spec an installation was made with, so it cannot
  // add extras an older install left out. Repair those by reinstalling from
  // the spec instead.
  final pipxRepairsFromSpec = definition.packageExtras.isNotEmpty;
  if (windows) {
    final quotedPackage = powerShellSingleQuote(package);
    final quotedSpec = powerShellSingleQuote(spec);
    final quotedLatest = powerShellSingleQuote('$package@latest');
    // npm 12 skips a global package's own install scripts unless
    // --allow-scripts names it; --ignore-scripts=false no longer covers them.
    // Older npm runs them anyway and at most warns about the unknown option.
    final allowScripts = powerShellSingleQuote('--allow-scripts=$package');
    final script = switch (definition.registry) {
      AgentPackageRegistry.npm => [
        powerShellProfilePathPreamble,
        if (repair) ...[
          '& npm uninstall -g $quotedPackage;',
          r'if($LASTEXITCODE -ne 0){exit $LASTEXITCODE};',
        ],
        '& npm install -g --foreground-scripts --ignore-scripts=false $allowScripts $quotedLatest;',
        r'exit $LASTEXITCODE',
      ].join(),
      AgentPackageRegistry.pipx => [
        powerShellProfilePathPreamble,
        'if(Get-Command pipx -ErrorAction SilentlyContinue){',
        if (repair && pipxRepairsFromSpec)
          '& pipx install --force $quotedSpec;'
        else if (repair)
          '& pipx reinstall $quotedPackage;'
        else if (update)
          '& pipx upgrade $quotedPackage;'
        else
          '& pipx install $quotedSpec;',
        r'if($LASTEXITCODE -eq 0){exit 0}};',
        if (repair)
          '& py -m pip install --user --upgrade --force-reinstall $quotedSpec;'
        else if (update)
          '& py -m pip install --user --upgrade $quotedSpec;'
        else
          '& py -m pip install --user $quotedSpec;',
        r'exit $LASTEXITCODE',
      ].join(),
      null => null,
    };
    return script == null
        ? null
        : buildCompactWindowsPowerShellCommand(script, plainTextOutput: true);
  }
  final npmInstall =
      'npm install -g --foreground-scripts --ignore-scripts=false '
      '${shellEscapePosix('--allow-scripts=$package')} ${shellEscapePosix(package)}@latest';
  return switch (definition.registry) {
    AgentPackageRegistry.npm =>
      repair
          ? '$_profilePrefix npm uninstall -g ${shellEscapePosix(package)} && $npmInstall'
          : '$_profilePrefix $npmInstall',
    AgentPackageRegistry.pipx =>
      repair
          ? '$_profilePrefix ${pipxRepairsFromSpec ? 'pipx install --force ${shellEscapePosix(spec)}' : 'pipx reinstall ${shellEscapePosix(package)}'} || python3 -m pip install --user --upgrade --force-reinstall ${shellEscapePosix(spec)}'
          : update
          ? '$_profilePrefix pipx upgrade ${shellEscapePosix(package)} || python3 -m pip install --user --upgrade ${shellEscapePosix(spec)}'
          : '$_profilePrefix pipx install ${shellEscapePosix(spec)} || python3 -m pip install --user ${shellEscapePosix(spec)}',
    null => null,
  };
}

/// Time limits for remote agent probes and commands.
@immutable
class AgentProbeTimeouts {
  /// Creates time limits with the production defaults.
  const AgentProbeTimeouts({
    this.batchProbe = const Duration(seconds: 20),
    this.metadataProbe = const Duration(seconds: 30),
    this.metadataProbeBase = const Duration(seconds: 20),
    this.metadataProbePerBatch = const Duration(seconds: 10),
    this.usageProbe = const Duration(seconds: 14),
    this.usageReset = const Duration(seconds: 32),
    this.install = const Duration(seconds: 18),
    this.defaultRun = const Duration(seconds: 15),
  });

  /// Base timeout for a batch of runtime probes. Each version command is
  /// capped at five seconds on the host, so the rest of this budget is for
  /// the login profile, which a slow or busy host can take seconds to load.
  final Duration batchProbe;

  /// Timeout for one group of registry metadata probes.
  final Duration metadataProbe;

  /// Base of the batched registry-metadata timeout, which grows by
  /// [metadataProbePerBatch] for every four installed runtimes.
  final Duration metadataProbeBase;

  /// Extra timeout added to [metadataProbeBase] for every four installed
  /// runtimes in a batched registry-metadata probe.
  final Duration metadataProbePerBatch;

  /// Timeout for a usage probe.
  final Duration usageProbe;

  /// Covers preflight and claim (Codex 12 + 12s, Claude 8 + 18s) and startup.
  final Duration usageReset;

  /// Timeout for an install-related probe.
  final Duration install;

  /// Default command and exec-channel opening timeout.
  final Duration defaultRun;
}

/// Inspects and manages coding-agent runtimes over non-interactive SSH exec.
class AgentManagementService {
  /// Creates the service.
  AgentManagementService(
    this._discovery, {
    required Future<bool> Function() canManageAgents,
    MonkeyMuxService? monkeyMux,
    SettingsService? settings,
    http.Client? httpClient,
    DateTime Function()? now,
    AgentProbeTimeouts timeouts = const AgentProbeTimeouts(),
  }) : _timeouts = timeouts,
       _canManageAgents = canManageAgents,
       _monkeyMux = monkeyMux,
       _settings = settings,
       _now = now ?? DateTime.now {
    _latestVersionCache = AgentLatestVersionCache(
      lookupResolver: _fallbackVersionLookup,
      client: httpClient,
      now: _now,
    );
    if (_settings != null) {
      _diskHydrationFuture = _hydrateDiskSnapshots();
      unawaited(_diskHydrationFuture);
    }
  }

  final AgentProbeTimeouts _timeouts;
  final Future<bool> Function() _canManageAgents;
  final MonkeyMuxService? _monkeyMux;
  final SettingsService? _settings;
  final DateTime Function() _now;
  late final AgentLatestVersionCache _latestVersionCache;
  final _runningInstallations = Expando<Set<String>>();
  final _bypassLatestCacheOnce = Expando<bool>();
  Future<void>? _diskHydrationFuture;
  Future<void> _persistHostSnapshotsFuture = Future<void>.value();
  int _persistHostSnapshotsGeneration = 0;

  // Matches MonkeyMux's server-side runCommandTimeout (20s). Short probes fit
  // on the workspace control channel directly without opening an SSH session;
  // longer or partial-output probes stay on SSH exec and fall back to
  // MonkeyMux only if the SSH server refuses another session channel.
  static const _monkeyMuxRunCommandTimeout = Duration(seconds: 20);

  static const _updateCheckTtl = Duration(minutes: 15);
  static const _installedVersionTtl = Duration(seconds: 60);
  static const _resolvedPathTtl = Duration(minutes: 15);
  static const _maxRuntimeCacheEntries = 32;
  static const _usageSnapshotTtl = Duration(hours: 1);

  final AgentSessionDiscoveryService _discovery;
  final Map<int, ({DateTime checkedAt, List<AgentRuntimeInfo> runtimes})>
  _runtimeCache = {};
  final Map<(int, String), ({DateTime checkedAt, String? version})>
  _installedVersionCache = {};
  final Map<(int, String), ({int revision, Future<String?> future})>
  _inFlightInstalledVersionProbes = {};
  final StreamController<({int connectionId, Map<String, String?> versions})>
  _installedVersionsController =
      StreamController<
        ({int connectionId, Map<String, String?> versions})
      >.broadcast();

  /// Emits normalized installed versions (or `null` when a confirmed probe
  /// finds an executable removed or unparseable) whenever a runtime probe or
  /// update refreshes one or more runtimes on a connection.
  Stream<({int connectionId, Map<String, String?> versions})>
  get installedVersionsStream => _installedVersionsController.stream;
  final Map<int, AgentHostRuntimeSnapshot> _hostRuntimeCache = {};
  final Map<
    (int, String),
    ({
      String executablePath,
      String? versionOutput,
      AgentMetadataSnapshot ownership,
    })
  >
  _ownershipCache = {};
  final Map<int, Set<void Function(List<AgentRuntimeInfo>)>>
  _discoveryProgressListeners = {};
  final _resolvedPathCache = Expando<({DateTime at, String path})>();
  final _probeRevisions = Expando<int>();
  final Map<
    int,
    ({
      int revision,
      Future<List<AgentRuntimeInfo>> future,
      List<void Function(List<AgentRuntimeInfo>)> discoveryListeners,
      List<AgentRuntimeInfo>? discovered,
    })
  >
  _inFlightUpdateChecks = {};
  final Map<
    int,
    ({
      SshSession session,
      String selection,
      List<bool Function()> observers,
      List<void Function(Map<String, AgentUsage>)> updateListeners,
      Map<String, AgentUsage>? latestPartial,
      Future<Map<String, AgentUsage>> future,
    })
  >
  _inFlightUsageChecks = {};
  final Map<
    int,
    ({
      SshSession session,
      DateTime at,
      Map<String, String> paths,
      Map<String, String?> versions,
      Map<String, AgentUsage> values,
      Map<String, Set<DateTime>> refreshedResets,
    })
  >
  _usageCache = {};

  // Cooldowns contain no quota values or account identifiers. They survive a
  // reconnect to the same saved host; quota snapshots themselves stay session-bound.
  final _usageCooldowns =
      <(int, String), ({DateTime checkedAt, DateTime retryAt, int attempts})>{};

  AgentUsage? _activeUsageCooldown(SshSession session, String id) {
    _usageCooldowns.removeWhere(
      (_, entry) =>
          _now().difference(entry.retryAt) >= const Duration(hours: 1),
    );
    final held = _usageCooldowns[(session.hostId, id)];
    if (held == null || !held.retryAt.isAfter(_now())) return null;
    return AgentUsage(
      status: AgentUsageStatus.rateLimited,
      checkedAt: held.checkedAt,
      retryAt: held.retryAt,
    );
  }

  AgentUsage _rememberUsageCooldown(
    SshSession session,
    String id,
    AgentUsage usage,
  ) {
    final key = (session.hostId, id);
    if (!usage.isRateLimited) {
      if (usage.status == AgentUsageStatus.available &&
          !usage.notices.any(
            (notice) => notice.status != AgentUsageStatus.notReported,
          )) {
        _usageCooldowns.remove(key);
      }
      return usage;
    }
    final previous = _usageCooldowns[key];
    final attempts = (previous?.attempts ?? 0) >= 4
        ? 4
        : (previous?.attempts ?? 0) + 1;
    var retryAt = _now().add(agentUsageThrottleBackoff(attempts));
    if (usage.retryAt?.isAfter(retryAt) ?? false) retryAt = usage.retryAt!;
    if (previous?.retryAt.isAfter(retryAt) ?? false) {
      retryAt = previous!.retryAt;
    }
    _usageCooldowns.remove(key);
    if (_usageCooldowns.length >=
        _maxRuntimeCacheEntries * agentCliRuntimeDefinitions.length) {
      _usageCooldowns.remove(_usageCooldowns.keys.first);
    }
    _usageCooldowns[key] = (
      checkedAt: usage.checkedAt ?? _now(),
      retryAt: retryAt,
      attempts: attempts,
    );
    return usage.withRetryAt(retryAt);
  }

  /// Number of retained connection snapshots.
  @visibleForTesting
  int get cachedConnectionCount => _runtimeCache.length;

  /// Waits for any in-flight disk snapshot hydration to finish.
  Future<void> ensureDiskCacheLoaded() =>
      _diskHydrationFuture ?? Future<void>.value();

  /// Streams incremental discovery snapshots while a batch probe is running
  /// on [session].
  Stream<List<AgentRuntimeInfo>>? watchDiscoveryProgress(SshSession session) =>
      Stream<List<AgentRuntimeInfo>>.multi((controller) {
        void listener(List<AgentRuntimeInfo> partial) {
          if (!controller.isClosed) {
            controller.add(partial);
          }
        }

        final listeners = _discoveryProgressListeners.putIfAbsent(
          session.connectionId,
          () => <void Function(List<AgentRuntimeInfo>)>{},
        )..add(listener);
        controller.onCancel = () {
          listeners.remove(listener);
          if (listeners.isEmpty) {
            _discoveryProgressListeners.remove(session.connectionId);
          }
        };
      }, isBroadcast: true);

  static String _endpointFingerprint(SshSession session) =>
      buildAgentHostEndpointFingerprint(
        hostId: session.hostId,
        config: session.config,
        remoteIsWindows: session.remoteIsWindows,
      );

  Future<void> _hydrateDiskSnapshots() async {
    final settings = _settings;
    if (settings == null) return;
    try {
      final stored = await settings.getJson(SettingKeys.agentRuntimeSnapshots);
      final loaded = deserializeAllHostRuntimeSnapshots(
        stored,
        agentRuntimeDefinitions,
        now: _now(),
      );
      for (final entry in loaded.entries) {
        if (!_hostRuntimeCache.containsKey(entry.key)) {
          _hostRuntimeCache[entry.key] = entry.value;
        }
      }
      _trimHostRuntimeCache();
    } on Object {
      // Corrupt or unavailable disk cache falls back to live probing.
    }
  }

  void _trimHostRuntimeCache({int maxEntries = agentMaxPersistedHosts}) {
    while (_hostRuntimeCache.length > maxEntries) {
      int? oldestKey;
      DateTime? oldestTime;
      for (final entry in _hostRuntimeCache.entries) {
        if (oldestTime == null || entry.value.checkedAt.isBefore(oldestTime)) {
          oldestKey = entry.key;
          oldestTime = entry.value.checkedAt;
        }
      }
      if (oldestKey == null) break;
      _hostRuntimeCache.remove(oldestKey);
    }
  }

  void _schedulePersistHostSnapshots() {
    final settings = _settings;
    if (settings == null) return;
    final generation = ++_persistHostSnapshotsGeneration;
    _persistHostSnapshotsFuture = _persistHostSnapshotsFuture
        .then((_) async {
          await ensureDiskCacheLoaded();
          if (generation != _persistHostSnapshotsGeneration) return;
          final payload = serializeAllHostRuntimeSnapshots(_hostRuntimeCache);
          await settings.setJson(SettingKeys.agentRuntimeSnapshots, payload);
        })
        .catchError((Object _) {});
  }

  void _rememberHostSnapshot(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    required DateTime checkedAt,
  }) {
    if (runtimes.isEmpty ||
        runtimes.every(
          (runtime) =>
              runtime.status == AgentRuntimeStatus.failed ||
              runtime.status == AgentRuntimeStatus.checking,
        )) {
      return;
    }
    final hostId = session.hostId;
    _hostRuntimeCache.remove(hostId);
    _trimHostRuntimeCache(maxEntries: agentMaxPersistedHosts - 1);
    _hostRuntimeCache[hostId] = (
      checkedAt: checkedAt,
      endpointFingerprint: _endpointFingerprint(session),
      runtimes: List.unmodifiable(runtimes),
    );
    _schedulePersistHostSnapshots();
  }

  static String? _normalizedUsageVersion(String? version) =>
      version != null && version.isNotEmpty ? version : null;

  void _emitDiscoveryProgress(
    SshSession session,
    List<AgentRuntimeDefinition> definitions,
    Map<String, AgentProbeSnapshot> streamedSnapshots, {
    required int expectedRevision,
  }) {
    if (_probeRevision(session) != expectedRevision) {
      return;
    }
    final listeners = _discoveryProgressListeners[session.connectionId];
    if (listeners == null || listeners.isEmpty) {
      return;
    }
    final partial = _holdBackgroundUpdates(session, [
      for (final definition in definitions)
        if (streamedSnapshots[definition.id] case final snapshot?)
          _resolveRuntimeInfo(definition, snapshot)
        else
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.checking,
          ),
    ]);
    for (final listener in List.of(listeners)) {
      listener(partial);
    }
  }

  /// The last full probe of [session] and any quotas read for it, while both
  /// are fresh enough to show. Falls back to the last persisted snapshot for
  /// `session.hostId` and the matching SSH endpoint across reconnects and
  /// restarts (with empty quotas so quota snapshots remain session-bound).
  ({List<AgentRuntimeInfo> runtimes, Map<String, AgentUsage> usage})?
  cachedState(SshSession session) {
    _pruneRuntimeCache();
    final cached = _runtimeCache[session.connectionId];
    final hasUsableConnectionRows =
        cached != null &&
        cached.runtimes.isNotEmpty &&
        cached.runtimes.any(
          (runtime) =>
              runtime.status != AgentRuntimeStatus.failed &&
              runtime.status != AgentRuntimeStatus.checking,
        );
    if (!hasUsableConnectionRows) {
      final hostCached = _hostRuntimeCache[session.hostId];
      if (hostCached != null) {
        if (_now().difference(hostCached.checkedAt) >=
            agentHostRuntimeSnapshotMaxAge) {
          _hostRuntimeCache.remove(session.hostId);
        } else if (hostCached.endpointFingerprint ==
            _endpointFingerprint(session)) {
          return (
            runtimes: List.unmodifiable(
              _holdBackgroundUpdates(session, hostCached.runtimes),
            ),
            usage: const {},
          );
        }
      }
      if (cached == null) return null;
    }
    final snapshot = _usageCache[session.connectionId];
    final sameSession =
        snapshot != null && identical(snapshot.session, session);
    // Any agent's read moves the entry's timestamp and carries the others
    // forward, so judge each quota by its own read time. A cooldown that is
    // still running stays worth showing, as it does in the cache prune.
    bool current(AgentUsage usage) {
      final checkedAt = usage.checkedAt;
      return (checkedAt != null &&
              _now().difference(checkedAt) < _usageSnapshotTtl) ||
          (usage.retryAt?.isAfter(_now()) ?? false);
    }

    return (
      runtimes: List.unmodifiable(
        _holdBackgroundUpdates(session, cached.runtimes),
      ),
      usage: {
        if (sameSession)
          for (final runtime in cached.runtimes)
            if (runtime.definition.usageId case final id?
                when runtime.executablePath != null &&
                    snapshot.paths[id] == runtime.executablePath &&
                    snapshot.versions[id] ==
                        _normalizedUsageVersion(runtime.installedVersion))
              if (snapshot.values[id] case final usage? when current(usage))
                runtime.definition.id: usage,
      },
    );
  }

  int _probeRevision(SshSession session) => _probeRevisions[session] ?? 0;

  int _bumpProbeRevision(SshSession session) {
    final next = _probeRevision(session) + 1;
    _probeRevisions[session] = next;
    return next;
  }

  /// Clears the cached POSIX login PATH, native chat executables, package
  /// ownership cache, and upstream version reuse for [session], advancing its
  /// probe revision so in-flight probes from before the change are neither
  /// reused nor allowed to write back stale snapshots.
  void invalidateResolvedPath(SshSession session) {
    _resolvedPathCache[session] = null;
    invalidateAcpRemoteExecutables(session);
    _bypassLatestCacheOnce[session] = true;
    _ownershipCache.removeWhere((key, _) => key.$1 == session.connectionId);
    _installedVersionCache.removeWhere(
      (key, _) => key.$1 == session.connectionId,
    );
    _bumpProbeRevision(session);
  }

  String? _cachedResolvedPath(SshSession session) {
    // Only cache PATH on POSIX: `_profilePrefix` extracts only PATH from a
    // subshell, whereas Windows PowerShell profiles can set other `$env:*`
    // variables (such as `NPM_CONFIG_REGISTRY` or `CLAUDE_CONFIG_DIR`).
    if (session.remoteIsWindows) return null;
    final cached = _resolvedPathCache[session];
    if (cached == null) return null;
    if (_now().difference(cached.at) >= _resolvedPathTtl) {
      _resolvedPathCache[session] = null;
      return null;
    }
    return cached.path;
  }

  void _rememberResolvedPath(
    SshSession session,
    String output, {
    required int expectedRevision,
  }) {
    if (session.remoteIsWindows ||
        _probeRevision(session) != expectedRevision) {
      return;
    }
    final path = _extractResolvedPath(output);
    if (path != null) {
      _resolvedPathCache[session] = (at: _now(), path: path);
    }
  }

  /// Returns cached update information or probes the active host.
  /// Periodic checks bypass the cache with [forceRefresh], but share in-flight work.
  Future<List<AgentRuntimeInfo>> checkForUpdates(
    SshSession session, {
    bool forceRefresh = false,
  }) async {
    if (!await _canManageAgents()) return const [];
    _pruneRuntimeCache();
    final cached = _runtimeCache[session.connectionId];
    if (!forceRefresh && cached != null) {
      return _holdBackgroundUpdates(session, cached.runtimes);
    }
    final revision = _probeRevision(session);
    final existing = _inFlightUpdateChecks[session.connectionId];
    if (existing != null && existing.revision == revision) {
      return existing.future;
    }

    final listeners = <void Function(List<AgentRuntimeInfo>)>[];
    late final Future<List<AgentRuntimeInfo>> check;
    check =
        _inspectAll(
          session,
          priority: SshExecPriority.low,
          expectedRevision: revision,
          onDiscovered: (discovered) {
            final current = _inFlightUpdateChecks[session.connectionId];
            if (current != null && identical(current.future, check)) {
              _inFlightUpdateChecks[session.connectionId] = (
                revision: revision,
                future: check,
                discoveryListeners: current.discoveryListeners,
                discovered: discovered,
              );
              for (final listener in List.of(current.discoveryListeners)) {
                listener(discovered);
              }
            }
          },
        ).whenComplete(() {
          if (identical(
            _inFlightUpdateChecks[session.connectionId]?.future,
            check,
          )) {
            _inFlightUpdateChecks.remove(session.connectionId);
          }
        });
    _inFlightUpdateChecks[session.connectionId] = (
      revision: revision,
      future: check,
      discoveryListeners: listeners,
      discovered: null,
    );
    return check;
  }

  /// Invalidates session discovery and probes every supported runtime.
  Future<List<AgentRuntimeInfo>> refreshAll(
    SshSession session, {
    void Function(List<AgentRuntimeInfo>)? onDiscovered,
  }) async {
    if (!await _canManageAgents()) return const [];
    final revision = _probeRevision(session);
    final inFlight = _inFlightUpdateChecks[session.connectionId];
    if (inFlight != null) {
      if (inFlight.revision == revision) {
        if (onDiscovered != null) {
          if (inFlight.discovered case final discovered?) {
            onDiscovered(discovered);
          } else {
            inFlight.discoveryListeners.add(onDiscovered);
          }
        }
        try {
          final result = await inFlight.future;
          if (_probeRevision(session) == revision &&
              result.isNotEmpty &&
              !result.every(
                (runtime) => runtime.status == AgentRuntimeStatus.failed,
              )) {
            _invalidateUsageRuntime(session);
            _discovery.invalidateSession(session);
            return _holdBackgroundUpdates(session, result);
          }
        } on Object {
          // A stale background failure must not abort an explicit refresh.
        }
      } else {
        try {
          await inFlight.future;
        } on Object {
          // Wait out superseded background work before starting a fresh probe.
        }
      }
    }
    _invalidateUsageRuntime(session);
    _discovery.invalidateSession(session);
    return _inspectAll(
      session,
      expectedRevision: _probeRevision(session),
      onDiscovered: onDiscovered,
    );
  }

  Future<List<AgentRuntimeInfo>> _inspectAll(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.normal,
    int? expectedRevision,
    void Function(List<AgentRuntimeInfo>)? onDiscovered,
  }) async {
    final revision = expectedRevision ?? _probeRevision(session);
    final definitions = agentRuntimeDefinitions;
    List<AgentRuntimeInfo> failure(String message) {
      final failed = [
        for (final definition in definitions)
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.failed,
            message: message,
          ),
      ];
      // One failed probe must not replace what an earlier one found: the
      // manager and the update check keep that until it expires.
      _pruneRuntimeCache();
      final known = _runtimeCache[session.connectionId]?.runtimes;
      return known != null &&
              known.any(
                (runtime) => runtime.status != AgentRuntimeStatus.failed,
              )
          ? failed
          : _cacheRuntimes(session, failed, expectedRevision: revision);
    }

    final definitionById = {
      for (final definition in definitions) definition.id: definition,
    };
    final bypassLatestCache = _bypassLatestCacheOnce[session] ?? false;
    _bypassLatestCacheOnce[session] = null;
    final latestMaxAge = bypassLatestCache ? Duration.zero : null;

    String? detectedPlatform;
    bool? detectedCustomNpm;
    final streamedSnapshots = <String, AgentProbeSnapshot>{};
    final startedLocalFetches = <String, Future<Map<String, String>>>{};
    final batchLineBuffer = StringBuffer();
    var discardingBatchLine = false;
    const maxBatchLineLength = 32768;
    String? activeId;
    String? activePath;
    String? activeVersion;
    var activeNeedsRepair = false;

    void maybeStartLocalFetch(AgentRuntimeDefinition definition) {
      if (!_latestVersionCache.isEnabled) return;
      if (definition.deprecated) return;
      if (_probeRevision(session) != revision) return;
      if (startedLocalFetches.containsKey(definition.id)) return;
      if (definition.latestVersionUrlPlatformSuffix &&
          (detectedPlatform == null || detectedPlatform!.isEmpty)) {
        return;
      }
      final isPublicNpm =
          definition.registry == AgentPackageRegistry.npm &&
          definition.officialVersionLookup == null;
      if (isPublicNpm && detectedCustomNpm != false) return;
      startedLocalFetches[definition.id] = _latestVersionCache.resolve(
        [definition],
        customNpmConfig: detectedCustomNpm ?? true,
        windows: session.remoteIsWindows,
        platform: detectedPlatform,
        maxAge: latestMaxAge,
      );
    }

    void startEligibleLocalFetches() {
      if (!_latestVersionCache.isEnabled) return;
      for (final entry in streamedSnapshots.entries) {
        if (entry.value.executablePath == null) continue;
        final def = definitionById[entry.key];
        if (def != null && !_isRejectedProbeSnapshot(def, entry.value)) {
          maybeStartLocalFetch(def);
        }
      }
    }

    void handleBatchLine(String rawLine) {
      final line = rawLine.trim();
      if (line.startsWith(_platformMarker)) {
        final value = line.substring(_platformMarker.length).trim();
        if (value.isNotEmpty) {
          detectedPlatform = value;
          startEligibleLocalFetches();
        }
        return;
      }
      if (line.startsWith(_npmCustomMarker)) {
        final value = line.substring(_npmCustomMarker.length).trim();
        if (value == '0' || value == '1') {
          detectedCustomNpm = value == '1';
          startEligibleLocalFetches();
        }
        return;
      }
      if (line.startsWith(_runtimeMarker)) {
        activeId = line.substring(_runtimeMarker.length);
        activePath = null;
        activeVersion = null;
        activeNeedsRepair = false;
      } else if (activeId != null && line.startsWith(_pathMarker)) {
        activePath = line.substring(_pathMarker.length).trim();
      } else if (activeId != null && line.startsWith(_versionMarker)) {
        activeVersion = line.substring(_versionMarker.length).trim();
      } else if (activeId != null && line == _repairMarker) {
        activeNeedsRepair = true;
      } else if (activeId != null && line == _runtimeEndMarker) {
        final id = activeId!;
        final snapshot = AgentProbeSnapshot(
          executablePath: activePath == null || activePath!.isEmpty
              ? null
              : activePath,
          versionOutput: activeVersion == null || activeVersion!.isEmpty
              ? null
              : activeVersion,
          needsRepair: activeNeedsRepair,
        );
        streamedSnapshots[id] = snapshot;
        activeId = null;
        if (snapshot.executablePath != null) {
          final def = definitionById[id];
          if (def != null && !_isRejectedProbeSnapshot(def, snapshot)) {
            maybeStartLocalFetch(def);
          }
        }
        _emitDiscoveryProgress(
          session,
          definitions,
          streamedSnapshots,
          expectedRevision: revision,
        );
      }
    }

    void handleBatchChunk(String chunk) {
      var start = 0;
      while (start < chunk.length) {
        final newline = chunk.indexOf('\n', start);
        if (newline < 0) {
          if (!discardingBatchLine) {
            if (batchLineBuffer.length + (chunk.length - start) >
                maxBatchLineLength) {
              batchLineBuffer.clear();
              discardingBatchLine = true;
            } else {
              batchLineBuffer.write(chunk.substring(start));
            }
          }
          break;
        }
        if (discardingBatchLine) {
          discardingBatchLine = false;
          start = newline + 1;
          continue;
        }
        final segment = chunk.substring(start, newline);
        start = newline + 1;
        if (batchLineBuffer.length + segment.length > maxBatchLineLength) {
          batchLineBuffer.clear();
          continue;
        }
        final line = batchLineBuffer.isEmpty
            ? segment
            : (batchLineBuffer..write(segment)).toString();
        batchLineBuffer.clear();
        handleBatchLine(line);
      }
    }

    final AgentRuntimeActionResult batch;
    try {
      batch = await _run(
        session,
        buildAgentBatchProbeCommand(
          definitions,
          windows: session.remoteIsWindows,
          resolvedPath: _cachedResolvedPath(session),
        ),
        priority: priority,
        onStdoutChunk: handleBatchChunk,
        timeout:
            _timeouts.batchProbe +
            Duration(
              seconds: session.remoteIsWindows
                  ? ((definitions.length + 3) ~/ 4) * 6
                  : 0,
            ),
      );
    } on Object catch (error) {
      return failure(_probeFailureMessage(error));
    }
    _rememberResolvedPath(session, batch.output, expectedRevision: revision);
    final snapshots = parseAgentBatchProbeOutput(batch.output);
    // Every agent prints a record, installed or not. A command that printed
    // none did not run, which is not the same as finding nothing installed.
    if (snapshots.isEmpty) {
      return failure('The host did not run the check. Try again.');
    }
    detectedPlatform ??= _extractMarkerValue(batch.output, _platformMarker);
    detectedCustomNpm ??= _extractBoolMarkerValue(
      batch.output,
      _npmCustomMarker,
    );
    // Fail closed if the host omitted the npm-config marker so private npm
    // registries are never bypassed for public npmjs.org.
    final customNpm = detectedCustomNpm ?? true;

    final installedDefinitions = definitions
        .where((definition) {
          final snapshot = snapshots[definition.id];
          return !definition.deprecated &&
              snapshot != null &&
              snapshot.executablePath != null &&
              !_isRejectedProbeSnapshot(definition, snapshot);
        })
        .toList(growable: false);
    onDiscovered?.call(
      _holdBackgroundUpdates(session, [
        for (final definition in definitions)
          _resolveRuntimeInfo(
            definition,
            snapshots[definition.id] ?? const AgentProbeSnapshot(),
          ),
      ]),
    );
    var metadata = <String, AgentMetadataSnapshot>{};
    if (installedDefinitions.isNotEmpty) {
      final localLatest = <String, String>{};
      if (_latestVersionCache.isEnabled) {
        final remainingForLocal = <AgentRuntimeDefinition>[
          for (final definition in installedDefinitions)
            if (!startedLocalFetches.containsKey(definition.id)) definition,
        ];
        if (remainingForLocal.isNotEmpty) {
          startedLocalFetches['__remaining__'] = _latestVersionCache.resolve(
            remainingForLocal,
            customNpmConfig: customNpm,
            windows: session.remoteIsWindows,
            platform: detectedPlatform,
            maxAge: latestMaxAge,
          );
        }
        if (startedLocalFetches.isNotEmpty) {
          final batches = await Future.wait(startedLocalFetches.values);
          for (final map in batches) {
            localLatest.addAll(map);
          }
        }
      }

      final remoteLatestIds = <String>{
        for (final definition in installedDefinitions)
          if (!localLatest.containsKey(definition.id)) definition.id,
      };
      final remoteMetadataDefinitions = <AgentRuntimeDefinition>[
        for (final definition in installedDefinitions)
          if (_needsRemoteOwnership(
                session,
                definition,
                snapshots[definition.id],
              ) ||
              remoteLatestIds.contains(definition.id))
            definition,
      ];

      var remoteMetadata = <String, AgentMetadataSnapshot>{};
      if (remoteMetadataDefinitions.isNotEmpty) {
        try {
          final metadataOutput = await _run(
            session,
            buildAgentMetadataProbeCommand(
              remoteMetadataDefinitions,
              windows: session.remoteIsWindows,
              resolvedPath: _cachedResolvedPath(session),
              includeLatestIds: _latestVersionCache.isEnabled
                  ? remoteLatestIds
                  : null,
            ),
            priority: priority,
            timeout:
                _timeouts.metadataProbeBase +
                _timeouts.metadataProbePerBatch *
                    ((remoteMetadataDefinitions.length + 3) ~/ 4),
            keepPartialOutputOnTimeout: true,
          );
          remoteMetadata = parseAgentMetadataProbeOutput(metadataOutput.output);
        } on Object {
          // Registry metadata is best-effort; installed tools remain visible.
        }
      }

      metadata = _mergeMetadataSnapshots(
        session,
        installedDefinitions,
        snapshots: snapshots,
        remoteMetadata: remoteMetadata,
        localLatest: localLatest,
        customNpm: customNpm,
        platform: detectedPlatform,
        expectedRevision: revision,
      );
    }
    final runtimes = [
      for (final definition in definitions)
        _resolveRuntimeInfo(
          definition,
          snapshots[definition.id] ?? const AgentProbeSnapshot(),
          metadata: metadata[definition.id],
        ),
    ];
    return _holdBackgroundUpdates(
      session,
      _cacheRuntimes(session, runtimes, expectedRevision: revision),
    );
  }

  bool _needsRemoteOwnership(
    SshSession session,
    AgentRuntimeDefinition definition,
    AgentProbeSnapshot? snapshot,
  ) {
    if (definition.registry == null &&
        definition.homebrewFormula == null &&
        definition.installerLayout == null) {
      return false;
    }
    if (!_latestVersionCache.isEnabled) return true;
    if (snapshot == null || snapshot.executablePath == null) return true;
    final cached = _ownershipCache[(session.connectionId, definition.id)];
    if (cached == null) return true;
    return cached.executablePath != snapshot.executablePath ||
        cached.versionOutput != snapshot.versionOutput;
  }

  Map<String, AgentMetadataSnapshot> _mergeMetadataSnapshots(
    SshSession session,
    List<AgentRuntimeDefinition> installedDefinitions, {
    required Map<String, AgentProbeSnapshot> snapshots,
    required Map<String, AgentMetadataSnapshot> remoteMetadata,
    required Map<String, String> localLatest,
    required bool customNpm,
    required String? platform,
    required int expectedRevision,
  }) {
    final merged = <String, AgentMetadataSnapshot>{};
    final canCache = _probeRevision(session) == expectedRevision;
    for (final definition in installedDefinitions) {
      final id = definition.id;
      final remote = remoteMetadata[id];
      final snap = snapshots[id];
      final cachedOwnership = _ownershipCache[(session.connectionId, id)];
      final ownershipMatches =
          cachedOwnership != null &&
          snap != null &&
          cachedOwnership.executablePath == snap.executablePath &&
          cachedOwnership.versionOutput == snap.versionOutput;
      final detectionSource =
          remote?.detectionSource ??
          (ownershipMatches ? cachedOwnership.ownership.detectionSource : null);
      final installedVersionOutput =
          remote?.installedVersionOutput ??
          (ownershipMatches
              ? cachedOwnership.ownership.installedVersionOutput
              : null);
      final latestVersionOutput =
          localLatest[id] ?? remote?.latestVersionOutput;

      if (canCache &&
          _latestVersionCache.isEnabled &&
          snap?.executablePath != null &&
          remote?.detectionSource != null) {
        if (_ownershipCache.length >=
            _maxRuntimeCacheEntries * agentRuntimeDefinitions.length) {
          _ownershipCache.removeWhere(
            (key, _) => !_runtimeCache.containsKey(key.$1),
          );
        }
        _ownershipCache[(session.connectionId, id)] = (
          executablePath: snap!.executablePath!,
          versionOutput: snap.versionOutput,
          ownership: AgentMetadataSnapshot(
            detectionSource: remote!.detectionSource,
            installedVersionOutput: remote.installedVersionOutput,
          ),
        );
      }
      if (canCache &&
          _latestVersionCache.isEnabled &&
          remote?.latestVersionOutput != null &&
          (!customNpm || definition.officialVersionLookup != null)) {
        _latestVersionCache.remember(
          definition,
          remote!.latestVersionOutput!,
          windows: session.remoteIsWindows,
          platform: platform,
        );
      }

      if (detectionSource != null ||
          installedVersionOutput != null ||
          latestVersionOutput != null) {
        merged[id] = AgentMetadataSnapshot(
          detectionSource: detectionSource,
          installedVersionOutput: installedVersionOutput,
          latestVersionOutput: latestVersionOutput,
        );
      }
    }
    return merged;
  }

  void _pruneRuntimeCache() {
    final now = _now();
    _runtimeCache.removeWhere(
      (_, entry) => now.difference(entry.checkedAt) >= _updateCheckTtl,
    );
    _installedVersionCache.removeWhere(
      (_, entry) => now.difference(entry.checkedAt) >= _installedVersionTtl,
    );
  }

  /// Returns the cached installed version of [definition] on [session], or
  /// `null` when unknown or expired.
  String? cachedInstalledVersion(
    SshSession session,
    AgentRuntimeDefinition definition,
  ) {
    final now = _now();
    final key = (session.connectionId, definition.id);
    final direct = _installedVersionCache[key];
    if (direct != null &&
        now.difference(direct.checkedAt) < _installedVersionTtl) {
      return direct.version;
    }
    _pruneRuntimeCache();
    final cached = _runtimeCache[session.connectionId];
    if (cached != null) {
      for (final runtime in cached.runtimes) {
        if (runtime.definition.id == definition.id) {
          return parseAgentVersion(runtime.installedVersion ?? '');
        }
      }
    }
    return null;
  }

  /// Probes the locally installed version of a single [definition] on
  /// [session] without querying external package registries.
  ///
  /// Safe to call for all users (not gated on Pro Agent Management). Concurrent
  /// calls for the same connection and runtime share one remote probe.
  Future<String?> probeInstalledVersion(
    SshSession session,
    AgentRuntimeDefinition definition, {
    bool forceRefresh = false,
    SshExecPriority priority = SshExecPriority.low,
  }) async {
    final key = (session.connectionId, definition.id);
    var nextForceRefresh = forceRefresh;
    for (var attempt = 0; attempt < 3; attempt++) {
      final revision = _probeRevision(session);
      if (!nextForceRefresh) {
        final now = _now();
        final cached = _installedVersionCache[key];
        if (cached != null &&
            now.difference(cached.checkedAt) < _installedVersionTtl) {
          return cached.version;
        }
        final inFlight = _inFlightInstalledVersionProbes[key];
        if (inFlight != null && inFlight.revision == revision) {
          final result = await inFlight.future;
          if (_probeRevision(session) == revision) {
            return result;
          }
          nextForceRefresh = false;
          continue;
        }
      }
      late final Future<String?> probe;
      probe = () async {
        try {
          final probeOutput = await _run(
            session,
            buildAgentBatchProbeCommand(
              [definition],
              windows: session.remoteIsWindows,
              resolvedPath: _cachedResolvedPath(session),
            ),
            priority: priority,
            timeout: _timeouts.batchProbe,
          );
          _rememberResolvedPath(
            session,
            probeOutput.output,
            expectedRevision: revision,
          );
          final snapshot = parseAgentBatchProbeOutput(
            probeOutput.output,
          )[definition.id];
          if (snapshot == null) return null;
          final rejected = _isRejectedProbeSnapshot(definition, snapshot);
          final version = rejected || snapshot.executablePath == null
              ? null
              : parseAgentVersion(snapshot.versionOutput ?? '');
          if (_probeRevision(session) == revision) {
            _recordInstalledVersion(
              session.connectionId,
              definition.id,
              version,
            );
          }
          return version;
        } on Object {
          return null;
        } finally {
          if (identical(_inFlightInstalledVersionProbes[key]?.future, probe)) {
            _inFlightInstalledVersionProbes.remove(key);
          }
        }
      }();
      _inFlightInstalledVersionProbes[key] = (
        revision: revision,
        future: probe,
      );
      final result = await probe;
      if (_probeRevision(session) == revision) {
        return result;
      }
      // `invalidateResolvedPath` advanced the session revision while this
      // probe was pending (for example an update finished and published a
      // verified version). Re-check the post-invalidation cache or re-probe
      // against the current revision rather than returning a stale result.
      nextForceRefresh = false;
    }
    final cached = _installedVersionCache[key];
    if (cached != null &&
        _now().difference(cached.checkedAt) < _installedVersionTtl) {
      return cached.version;
    }
    return null;
  }

  void _recordInstalledVersion(
    int connectionId,
    String definitionId,
    String? version,
  ) {
    final normalized = version == null ? null : parseAgentVersion(version);
    _installedVersionCache[(connectionId, definitionId)] = (
      checkedAt: _now(),
      version: normalized,
    );
    if (!_installedVersionsController.isClosed) {
      _installedVersionsController.add((
        connectionId: connectionId,
        versions: Map<String, String?>.unmodifiable({definitionId: normalized}),
      ));
    }
  }

  void _emitInstalledVersionsFromRuntimes(
    int connectionId,
    List<AgentRuntimeInfo> runtimes,
  ) {
    final checkedAt = _now();
    final versions = <String, String?>{};
    for (final runtime in runtimes) {
      if (runtime.status == AgentRuntimeStatus.checking ||
          runtime.status == AgentRuntimeStatus.failed) {
        continue;
      }
      final normalized = parseAgentVersion(runtime.installedVersion ?? '');
      _installedVersionCache[(connectionId, runtime.definition.id)] = (
        checkedAt: checkedAt,
        version: normalized,
      );
      versions[runtime.definition.id] = normalized;
    }
    if (versions.isNotEmpty && !_installedVersionsController.isClosed) {
      _installedVersionsController.add((
        connectionId: connectionId,
        versions: Map<String, String?>.unmodifiable(versions),
      ));
    }
  }

  List<AgentRuntimeInfo> _cacheRuntimes(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    required int expectedRevision,
  }) {
    if (_probeRevision(session) != expectedRevision) return runtimes;
    _pruneRuntimeCache();
    _runtimeCache.remove(session.connectionId);
    if (_runtimeCache.length >= _maxRuntimeCacheEntries) {
      _runtimeCache.remove(_runtimeCache.keys.first);
    }
    final checkedAt = _now();
    _runtimeCache[session.connectionId] = (
      checkedAt: checkedAt,
      runtimes: runtimes,
    );
    _rememberHostSnapshot(session, runtimes, checkedAt: checkedAt);
    _emitInstalledVersionsFromRuntimes(session.connectionId, runtimes);
    return runtimes;
  }

  /// Probes one runtime and checks its package registry for a newer version.
  Future<AgentRuntimeInfo> inspect(
    SshSession session,
    AgentRuntimeDefinition definition, {
    SshExecPriority priority = SshExecPriority.normal,
    bool preferVersionCommand = false,
  }) async {
    if (!await _canManageAgents()) {
      return AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.unavailable,
        message: 'Agent Management requires MonkeySSH Pro.',
      );
    }
    if (definition.kind == AgentRuntimeKind.cli && definition.tool != null) {
      _invalidateUsageRuntime(session, tool: definition.tool);
    }
    final revision = _probeRevision(session);
    try {
      final probeOutput = await _run(
        session,
        buildAgentBatchProbeCommand(
          [definition],
          windows: session.remoteIsWindows,
          resolvedPath: _cachedResolvedPath(session),
          preferVersionCommand: preferVersionCommand,
        ),
        priority: priority,
        timeout: _timeouts.batchProbe,
      );
      _rememberResolvedPath(
        session,
        probeOutput.output,
        expectedRevision: revision,
      );
      final snapshot = parseAgentBatchProbeOutput(
        probeOutput.output,
      )[definition.id];
      // Every agent prints a record, installed or not. Missing output means the
      // remote probe did not run, not that the agent was uninstalled.
      if (snapshot == null) {
        return AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.failed,
          message: 'The host did not run the check. Try again.',
        );
      }
      AgentMetadataSnapshot? metadata;
      if (!definition.deprecated &&
          snapshot.executablePath != null &&
          !_isRejectedProbeSnapshot(definition, snapshot)) {
        final platform = _extractMarkerValue(
          probeOutput.output,
          _platformMarker,
        );
        final customNpm =
            _extractBoolMarkerValue(probeOutput.output, _npmCustomMarker) ??
            true;
        final bypassLatest = _bypassLatestCacheOnce[session] ?? false;
        _bypassLatestCacheOnce[session] = null;
        final localLatest = _latestVersionCache.isEnabled
            ? await _latestVersionCache.resolve(
                [definition],
                customNpmConfig: customNpm,
                windows: session.remoteIsWindows,
                platform: platform,
                maxAge: bypassLatest ? Duration.zero : null,
              )
            : const <String, String>{};
        final remoteLatestIds = <String>{
          if (!localLatest.containsKey(definition.id)) definition.id,
        };
        final needsRemote =
            _needsRemoteOwnership(session, definition, snapshot) ||
            remoteLatestIds.isNotEmpty;
        var remoteMetadata = <String, AgentMetadataSnapshot>{};
        if (needsRemote) {
          try {
            final metadataOutput = await _run(
              session,
              buildAgentMetadataProbeCommand(
                [definition],
                windows: session.remoteIsWindows,
                resolvedPath: _cachedResolvedPath(session),
                includeLatestIds: _latestVersionCache.isEnabled
                    ? remoteLatestIds
                    : null,
              ),
              priority: priority,
              timeout: _timeouts.metadataProbe,
              keepPartialOutputOnTimeout: true,
            );
            remoteMetadata = parseAgentMetadataProbeOutput(
              metadataOutput.output,
            );
          } on Object {
            // Registry failures must not erase a working executable's version.
          }
        }
        metadata = _mergeMetadataSnapshots(
          session,
          [definition],
          snapshots: {definition.id: snapshot},
          remoteMetadata: remoteMetadata,
          localLatest: localLatest,
          customNpm: customNpm,
          platform: platform,
          expectedRevision: revision,
        )[definition.id];
      }
      return _resolveRuntimeInfo(definition, snapshot, metadata: metadata);
    } on Object catch (error) {
      return AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.failed,
        message: _probeFailureMessage(error),
      );
    }
  }

  AgentRuntimeInfo _resolveRuntimeInfo(
    AgentRuntimeDefinition definition,
    AgentProbeSnapshot snapshot, {
    AgentMetadataSnapshot? metadata,
  }) {
    final rejected = _isRejectedProbeSnapshot(definition, snapshot);
    final path = rejected ? null : snapshot.executablePath;
    var installed = rejected
        ? null
        : parseAgentVersion(snapshot.versionOutput ?? '');
    if (path == null) {
      return AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.notInstalled,
        message: definition.deprecated
            ? definition.deprecationMessage
            : definition.supportsManagedInstall
            ? null
            : 'Install this tool using its official installer.',
      );
    }
    if (snapshot.needsRepair) {
      return AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.needsRepair,
        executablePath: path,
        detectionSource: _detectionSourceFromPath(path),
        managedByPackageManager: definition.supportsManagedInstall,
        message: 'Required setup scripts did not run. Repair the installation before launching this agent.',
      );
    }
    var source = metadata?.detectionSource ?? _detectionSourceFromPath(path);
    installed ??= parseAgentVersion(metadata?.installedVersionOutput ?? '');
    if (definition.deprecated) {
      return AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: installed,
        executablePath: path,
        detectionSource: source,
        message: definition.deprecationMessage,
      );
    }
    // The source names the running copy, not whatever a retired registry
    // still lists.
    final retiredSource = _retiredRegistrySource(
      definition,
      source: source,
      installed: installed,
      versionOutput: snapshot.versionOutput,
    );
    if (retiredSource != null) {
      source = retiredSource;
    } else if (definition.retiredRegistry != null &&
        source == _registrySource(definition.registry)) {
      source = _detectionSourceFromPath(path);
    } else if (source == 'Homebrew' &&
        definition.selfManagedInstallMethods.contains(
          _installMethodPattern
              .firstMatch(snapshot.versionOutput ?? '')
              ?.group(1),
        )) {
      source = _detectionSourceFromPath(path);
    }
    final latest = parseAgentVersion(metadata?.latestVersionOutput ?? '');
    final hasUpdate =
        installed != null &&
        latest != null &&
        compareAgentVersions(installed, latest) < 0;
    final legacy = definition.legacyInstallation;
    final isLegacyInstallation =
        legacy != null &&
        installed != null &&
        compareAgentVersions(installed, legacy.belowVersion) < 0;
    final retired = retiredSource != null;
    final managed =
        !isLegacyInstallation &&
        !retired &&
        (definition.supportsSelfUpdate ||
            definition.launcherOwnsUpdates ||
            source == 'Homebrew' ||
            source == 'npm global' ||
            source == 'pipx');
    return AgentRuntimeInfo(
      definition: definition,
      status: hasUpdate
          ? AgentRuntimeStatus.updateAvailable
          : AgentRuntimeStatus.installed,
      installedVersion: installed,
      latestVersion: latest,
      executablePath: path,
      detectionSource: source,
      managedByPackageManager: managed,
      message: hasUpdate && !managed
          ? isLegacyInstallation
                ? legacy.message
                : retired
                ? _retiredRegistryMessage(definition, retiredSource, path)
                : 'Update this PATH installation with its original installer, then re-check.'
          : null,
    );
  }

  final _usageRuntimeCache =
      Expando<
        Map<AgentLaunchTool, ({DateTime at, AgentRuntimeInfo runtime})>
      >();

  final _usageRuntimeRevisions = Expando<Map<AgentLaunchTool, Object>>();

  void _invalidateUsageRuntime(SshSession session, {AgentLaunchTool? tool}) {
    if (tool == null) {
      _usageRuntimeCache[session] = null;
      _usageRuntimeRevisions[session] = null;
    } else {
      _usageRuntimeCache[session]?.remove(tool);
      final revisions = _usageRuntimeRevisions[session] ??= {};
      revisions[tool] = Object();
    }
  }

  /// Reads one installed CLI's account allowances without update/registry checks.
  /// [shouldContinue] prevents a quota read after an abandoned path probe.
  Future<AgentUsage?> readUsageForTool(
    SshSession session,
    AgentLaunchTool tool, {
    bool Function()? shouldContinue,
    bool forceRefresh = false,
  }) async {
    bool current() => shouldContinue?.call() ?? true;
    if (!current() || !await _canManageAgents() || !current()) return null;
    final definition = agentCliRuntimeDefinitions
        .where((item) => item.tool == tool)
        .firstOrNull;
    final usageId = definition?.usageId;
    if (definition == null || usageId == null) return null;
    final cooldown = _activeUsageCooldown(session, usageId);
    if (cooldown != null) {
      // A multi-provider response can contain usable quotas alongside a
      // throttled account. Retain that same-session snapshot without probing;
      // ring projection still enforces its original age and reset deadlines.
      final snapshot = _usageCache[session.connectionId];
      final usage = identical(snapshot?.session, session)
          ? snapshot?.values[usageId]
          : null;
      return (usage?.isRateLimited ?? false)
          ? usage!.withRetryAt(cooldown.retryAt!)
          : cooldown;
    }
    final cache = _usageRuntimeCache[session] ??= {};
    final revisions = _usageRuntimeRevisions[session] ??= {};
    final revision = revisions.putIfAbsent(tool, Object.new);
    bool runtimeCurrent() =>
        current() &&
        identical(_usageRuntimeRevisions[session], revisions) &&
        identical(revisions[tool], revision);
    var runtime = cache[tool];
    if (runtime == null || _now().difference(runtime.at) >= _updateCheckTtl) {
      final pathRevision = _probeRevision(session);
      final AgentRuntimeActionResult result;
      try {
        result = await _run(
          session,
          buildAgentBatchProbeCommand(
            [definition],
            windows: session.remoteIsWindows,
            resolvedPath: _cachedResolvedPath(session),
          ),
          priority: SshExecPriority.low,
          timeout: _timeouts.usageProbe,
          shouldContinue: runtimeCurrent,
        );
      } on _UsageReadCancelled {
        return null;
      }
      if (!runtimeCurrent()) return null;
      _rememberResolvedPath(
        session,
        result.output,
        expectedRevision: pathRevision,
      );
      final snapshot = parseAgentBatchProbeOutput(result.output)[definition.id];
      // A failed/incomplete probe is not proof that the CLI is absent.
      if (!result.succeeded || snapshot == null) return null;
      final rejected = _isRejectedProbeSnapshot(definition, snapshot);
      final path = rejected ? null : snapshot.executablePath;
      final installed = AgentRuntimeInfo(
        definition: definition,
        status: path == null
            ? AgentRuntimeStatus.notInstalled
            : AgentRuntimeStatus.installed,
        installedVersion: rejected
            ? null
            : parseAgentVersion(snapshot.versionOutput ?? ''),
        executablePath: path,
      );
      runtime = (at: _now(), runtime: installed);
      cache[tool] = runtime;
    }
    if (!runtimeCurrent()) return null;
    final usage = await _readUsageWhenCurrent(
      session,
      [runtime.runtime],
      shouldContinue: runtimeCurrent,
      forceRefresh: forceRefresh,
    );
    return runtimeCurrent() ? usage[definition.id] : null;
  }

  // Serialize against reads (including rings) so a pre-reset response cannot
  // repopulate the cache after a credit has been redeemed.
  final _usageResets = <int, Completer<void>>{};

  // When a credit was last spent, by host and usage reader.
  final _usageResetAt = <(int, String), DateTime>{};

  /// Whether usage of [tool] on [session]'s host that was reported at
  /// [reportedAt] predates a reset redeemed here, and so no longer applies.
  bool usagePredatesReset(
    SshSession session,
    AgentLaunchTool tool,
    DateTime reportedAt,
  ) {
    final usageId = agentDescriptorFor(tool).identity.usageId;
    final resetAt = _usageResetAt[(session.hostId, usageId)];
    return resetAt != null && !reportedAt.isAfter(resetAt);
  }

  /// Redeems the confirmed credit only on the connection and executable
  /// which produced the offer. The host independently checks the credit again.
  Future<AgentResetOutcome> consumeUsageReset(
    SshSession session,
    String usageId,
    String key,
  ) async {
    if (usageId != 'codex' && usageId != 'claude') {
      return AgentResetOutcome.changed;
    }
    final id = session.connectionId;
    if (_usageResets.containsKey(id)) return AgentResetOutcome.changed;
    final done = _usageResets[id] = Completer<void>();
    try {
      await _inFlightUsageChecks[id]?.future;
      final cached = _usageCache[id];
      final executable = cached?.paths[usageId];
      final usage = cached?.values[usageId];
      if (cached == null ||
          !identical(cached.session, session) ||
          executable == null ||
          usage == null ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(key) ||
          !agentUsageResets(
            usageId,
            usage,
            _now(),
          ).any((reset) => reset.key == key) ||
          _activeUsageCooldown(session, usageId) != null ||
          !await _canManageAgents()) {
        return AgentResetOutcome.changed;
      }
      final probe = await _loadUsageProbeBundle();
      final agents = {usageId: executable};
      final versions = <String, String>{usageId: ?cached.versions[usageId]};
      // Never use the cached-probe retry path for a write.
      final command = session.remoteIsWindows
          ? buildWindowsAgentUsageCommand(
              agents,
              resetKey: key,
              versions: versions,
            )
          : _posixPathPrefix(_cachedResolvedPath(session)) +
                buildPosixAgentUsageCommand(
                  "process.env.MONKEYSSH_USAGE_PROBE='1';eval(Buffer.from('${probe.source}','base64').toString())",
                  agents,
                  resetKey: key,
                  versions: versions,
                );
      final result = await _run(
        session,
        command,
        input: session.remoteIsWindows
            ? Uint8List.fromList(utf8.encode('${probe.source}\n'))
            : null,
        timeout: _timeouts.usageReset,
        stdoutOnlyOutput: true,
        shouldContinue: () => identical(_usageCache[id], cached),
      );
      final outcome =
          AgentResetOutcome.values
              .where(
                (outcome) =>
                    result.output.trim() ==
                    '__monkeyssh_reset__=${outcome.name}',
              )
              .firstOrNull ??
          AgentResetOutcome.unknown;
      if (outcome == AgentResetOutcome.cooldown) {
        _rememberUsageCooldown(
          session,
          usageId,
          AgentUsage(status: AgentUsageStatus.rateLimited, checkedAt: _now()),
        );
      }
      return outcome;
    } on Object {
      return AgentResetOutcome.unknown;
    } finally {
      // A lost response can still mean success. Re-read rather than assuming
      // that the old balance is safe to use or subtracting a credit locally.
      final cached = _usageCache[id];
      if (cached != null && identical(cached.session, session)) {
        cached.values.remove(usageId);
      }
      _usageResetAt[(session.hostId, usageId)] = _now();
      _usageResets.remove(id);
      done.complete();
    }
  }

  /// Reads quotas requested by the manager or a visible Pro usage-ring icon.
  /// Never runs as part of version checks. Credentials remain on the host.
  ///
  /// A quota read within [agentUsageRefreshInterval] is returned as it was.
  /// [forceRefresh] is for a refresh the user asked for: it reads again
  /// anything older than [agentUsageForcedRefreshInterval], and still waits
  /// out a provider's rate limit.
  ///
  /// When [onUpdate] is provided, cached results and streaming SSH responses
  /// are delivered per agent as each provider finishes.
  Future<Map<String, AgentUsage>> readUsage(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    bool forceRefresh = false,
    bool Function()? shouldContinue,
    void Function(Map<String, AgentUsage>)? onUpdate,
  }) => _readUsageWhenCurrent(
    session,
    runtimes,
    forceRefresh: forceRefresh,
    shouldContinue: shouldContinue,
    onUpdate: onUpdate,
  );

  Future<Map<String, AgentUsage>> _readUsageWhenCurrent(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    bool forceRefresh = false,
    bool Function()? shouldContinue,
    void Function(Map<String, AgentUsage>)? onUpdate,
  }) async {
    bool current() => shouldContinue?.call() ?? true;
    if (!current() || !await _canManageAgents() || !current()) return const {};
    final snapshot = runtimes
        .where((runtime) => runtime.definition.kind == AgentRuntimeKind.cli)
        .toList();
    final selectedRows = [
      for (final runtime in snapshot)
        if (runtime.status == AgentRuntimeStatus.installed ||
            runtime.status == AgentRuntimeStatus.updateAvailable)
          jsonEncode([
            runtime.definition.id,
            runtime.executablePath,
            _normalizedUsageVersion(runtime.installedVersion),
          ]),
    ]..sort();
    // A forced read must not settle for an unforced one already in flight.
    final selection = jsonEncode([forceRefresh, ...selectedRows]);
    void Function(Map<String, AgentUsage>)? guardedListener;
    if (onUpdate != null) {
      var latestSeq = 0;
      guardedListener = (partial) {
        if (!current()) return;
        final seq = ++latestSeq;
        unawaited(
          _canManageAgents().then((allowed) {
            if (!allowed || !current() || seq != latestSeq) return;
            onUpdate(partial);
          }),
        );
      };
    }
    while (true) {
      if (!current() || !await _canManageAgents() || !current()) {
        return const {};
      }
      if (_usageResets[session.connectionId] case final reset?) {
        await reset.future;
        continue;
      }
      final existing = _inFlightUsageChecks[session.connectionId];
      if (existing == null) break;
      if (identical(existing.session, session) &&
          existing.selection == selection) {
        // A dismissed ring must not cancel another visible consumer's request.
        existing.observers.add(current);
        if (guardedListener != null) {
          existing.updateListeners.add(guardedListener);
          if (existing.latestPartial case final partial?) {
            guardedListener(partial);
          }
        }
        final result = await existing.future;
        return current() && await _canManageAgents() && current()
            ? result
            : const {};
      }
      await existing.future;
      if (!current()) return const {};
    }
    final observers = <bool Function()>[current];
    final updateListeners = <void Function(Map<String, AgentUsage>)>[
      ?guardedListener,
    ];
    bool requested() => observers.any((observer) => observer());
    Map<String, AgentUsage>? latestPartial;
    late final Future<Map<String, AgentUsage>> check;
    var registered = false;
    void notifyPartial(Map<String, AgentUsage> partial) {
      final copy = Map<String, AgentUsage>.unmodifiable(partial);
      latestPartial = copy;
      if (registered) {
        final currentEntry = _inFlightUsageChecks[session.connectionId];
        if (currentEntry != null && identical(currentEntry.future, check)) {
          _inFlightUsageChecks[session.connectionId] = (
            session: currentEntry.session,
            selection: currentEntry.selection,
            observers: currentEntry.observers,
            updateListeners: currentEntry.updateListeners,
            latestPartial: copy,
            future: check,
          );
        }
      }
      if (updateListeners.isEmpty) return;
      for (final listener in List.of(updateListeners)) {
        listener(copy);
      }
    }

    check =
        _readUsage(
          session,
          snapshot,
          forceRefresh: forceRefresh,
          shouldContinue: requested,
          onPartialUpdate: notifyPartial,
        ).whenComplete(() {
          if (identical(
            _inFlightUsageChecks[session.connectionId]?.future,
            check,
          )) {
            _inFlightUsageChecks.remove(session.connectionId);
          }
        });
    _inFlightUsageChecks[session.connectionId] = (
      session: session,
      selection: selection,
      observers: observers,
      updateListeners: updateListeners,
      latestPartial: latestPartial,
      future: check,
    );
    registered = true;
    final result = await check;
    // Dispatched reads still cache useful responses and cooldowns, but cancelled
    // callers receive no result and cannot publish it into a different window.
    return current() && await _canManageAgents() && current()
        ? result
        : const {};
  }

  static String? _cachedUsageProbeSource;
  static String? _cachedUsageProbeSha256;

  // What each connection has learned about the probe copy in the host's cache.
  // Unset means that an earlier connection may have left one, so it is tried.
  final _usageProbeCopies = Expando<_UsageProbeCopy>();

  Future<({String source, String sha256Hex})> _loadUsageProbeBundle() async {
    final cachedSource = _cachedUsageProbeSource;
    final cachedSha = _cachedUsageProbeSha256;
    if (cachedSource != null && cachedSha != null) {
      return (source: cachedSource, sha256Hex: cachedSha);
    }
    final script = await rootBundle.loadString(
      'assets/scripts/agent_usage_probe.cjs',
    );
    final scriptBytes = utf8.encode(script);
    final source = base64.encode(scriptBytes);
    final sha256Hex = sha256.convert(scriptBytes).toString();
    _cachedUsageProbeSource = source;
    _cachedUsageProbeSha256 = sha256Hex;
    return (source: source, sha256Hex: sha256Hex);
  }

  String _buildCachedPosixUsageCommand({
    required String sha256Hex,
    required Map<String, String> agents,
    Map<String, String> versions = const {},
    String? resolvedPath,
  }) =>
      '${_posixPathPrefix(resolvedPath)}${buildCachedPosixAgentUsageCommand(sha256Hex: sha256Hex, agents: agents, versions: versions)}';

  String _buildBootstrapPosixUsageCommand({
    required String source,
    required String sha256Hex,
    required Map<String, String> agents,
    Map<String, String> versions = const {},
    String? resolvedPath,
  }) =>
      '${_posixPathPrefix(resolvedPath)}${buildBootstrapPosixAgentUsageCommand(source: source, sha256Hex: sha256Hex, agents: agents, versions: versions)}';

  Future<Map<String, AgentUsage>> _readUsage(
    SshSession session,
    List<AgentRuntimeInfo> runtimes, {
    required bool forceRefresh,
    required bool Function() shouldContinue,
    void Function(Map<String, AgentUsage>)? onPartialUpdate,
  }) async {
    final selected = <String, String>{};
    final selectedVersions = <String, String>{};
    final usageIdToRuntimeId = <String, String>{};
    final refreshIntervals = <String, Duration>{};
    final result = <String, AgentUsage>{};
    for (final runtime in runtimes) {
      if (runtime.status != AgentRuntimeStatus.installed &&
          runtime.status != AgentRuntimeStatus.updateAvailable) {
        continue;
      }
      final id = runtime.definition.usageId;
      if (id != null && runtime.executablePath != null) {
        selected[id] = runtime.executablePath!;
        final installedVersion = runtime.installedVersion;
        if (installedVersion != null && installedVersion.isNotEmpty) {
          selectedVersions[id] = installedVersion;
        }
        usageIdToRuntimeId[id] = runtime.definition.id;
        refreshIntervals[id] = forceRefresh
            ? agentUsageForcedRefreshInterval
            : agentUsageRefreshInterval(runtime.definition.tool);
      }
      result[runtime.definition.id] = AgentUsage(
        status: id == null
            ? AgentUsageStatus.unsupported
            : AgentUsageStatus.unavailable,
      );
    }
    if (selected.isEmpty) return result;
    _usageCache.removeWhere(
      (_, entry) =>
          _now().difference(entry.at) >= _usageSnapshotTtl &&
          !entry.values.values.any(
            (usage) => usage.retryAt?.isAfter(_now()) ?? false,
          ),
    );
    final snapshot = _usageCache[session.connectionId];
    final cached = identical(snapshot?.session, session) ? snapshot : null;
    final parsed = <String, AgentUsage>{};
    final pending = <String, String>{};
    final refreshedResets = <String, Set<DateTime>>{};
    for (final entry in selected.entries) {
      final cachedMatches =
          cached != null &&
          cached.paths[entry.key] == entry.value &&
          cached.versions[entry.key] == selectedVersions[entry.key];
      final usage = cachedMatches ? cached.values[entry.key] : null;
      final checkedAt = usage?.checkedAt;
      final cooldown = _activeUsageCooldown(session, entry.key);
      if (cooldown != null) {
        parsed[entry.key] = (usage?.isRateLimited ?? false)
            ? usage!.withRetryAt(cooldown.retryAt!)
            : cooldown;
        continue;
      }
      final refreshed = refreshedResets[entry.key] = {
        if (usage != null) ...?cached?.refreshedResets[entry.key],
      };
      final passedResets = {
        for (final window in usage?.windows ?? <AgentUsageWindow>[])
          if (window.resetsAt != null && !window.resetsAt!.isAfter(_now()))
            window.resetsAt!,
      };
      // Retaining other agents must not retain an unbounded history of resets.
      refreshed.removeWhere((reset) => !passedResets.contains(reset));
      final resetPassed = passedResets.difference(refreshed).isNotEmpty;
      final reusable =
          usage != null &&
          checkedAt != null &&
          ((usage.isRateLimited && (usage.retryAt?.isAfter(_now()) ?? false)) ||
              (usage.status == AgentUsageStatus.available &&
                  !usage.isRateLimited &&
                  !usage.notices.any(
                    (notice) => notice.status != AgentUsageStatus.notReported,
                  ) &&
                  _now().difference(checkedAt) < refreshIntervals[entry.key]! &&
                  !resetPassed));
      if (reusable) {
        parsed[entry.key] = usage;
      } else {
        pending[entry.key] = entry.value;
        // Recheck each elapsed reset once, even if it was already stale when
        // first reported. Repeated stale responses must not cause a retry loop.
        refreshed.addAll(passedResets);
      }
    }
    if (pending.isEmpty) {
      return _mapUsageToRuntimes(runtimes, result, selected, parsed);
    }
    if (onPartialUpdate != null) {
      final ready = <String, AgentUsage>{
        for (final runtime in runtimes)
          if (result[runtime.definition.id]?.status ==
              AgentUsageStatus.unsupported)
            runtime.definition.id: result[runtime.definition.id]!,
        for (final entry in parsed.entries)
          ?usageIdToRuntimeId[entry.key]: entry.value,
      };
      if (ready.isNotEmpty) onPartialUpdate(ready);
    }
    try {
      if (!shouldContinue()) throw const _UsageReadCancelled();
      final probe = await _loadUsageProbeBundle();
      if (!shouldContinue()) throw const _UsageReadCancelled();
      final source = probe.source;
      final sha256Hex = probe.sha256Hex;
      final resolvedPath = _cachedResolvedPath(session);
      final pendingVersions = <String, String>{
        for (final id in pending.keys) id: ?selectedVersions[id],
      };
      final tryHostCopy =
          !session.remoteIsWindows &&
          _usageProbeCopies[session] != _UsageProbeCopy.unusable;
      final command = session.remoteIsWindows
          ? buildWindowsAgentUsageCommand(pending, versions: pendingVersions)
          : tryHostCopy
          ? _buildCachedPosixUsageCommand(
              sha256Hex: sha256Hex,
              agents: pending,
              versions: pendingVersions,
              resolvedPath: resolvedPath,
            )
          : _buildBootstrapPosixUsageCommand(
              source: source,
              sha256Hex: sha256Hex,
              agents: pending,
              versions: pendingVersions,
              resolvedPath: resolvedPath,
            );
      final streamedValues = <String, AgentUsage>{};
      final lineBuffer = StringBuffer();
      var discardingOversizedLine = false;
      const maxUsageLineLength = 65536;
      void handleStdoutChunk(String chunk) {
        var start = 0;
        var updated = false;
        while (start < chunk.length) {
          final newline = chunk.indexOf('\n', start);
          if (newline < 0) {
            if (!discardingOversizedLine) {
              if (lineBuffer.length + (chunk.length - start) >
                  maxUsageLineLength) {
                lineBuffer.clear();
                discardingOversizedLine = true;
              } else {
                lineBuffer.write(chunk.substring(start));
              }
            }
            break;
          }
          if (discardingOversizedLine) {
            discardingOversizedLine = false;
            start = newline + 1;
            continue;
          }
          final segment = chunk.substring(start, newline);
          start = newline + 1;
          if (lineBuffer.length + segment.length > maxUsageLineLength) {
            lineBuffer.clear();
            continue;
          }
          final line = lineBuffer.isEmpty
              ? segment
              : (lineBuffer..write(segment)).toString();
          lineBuffer.clear();
          if (!line.startsWith('__monkeyssh_usage__=')) continue;
          final parsedLine = parseAgentUsageOutput(line, checkedAt: _now());
          for (final entry in parsedLine.entries) {
            if (!pending.containsKey(entry.key) ||
                streamedValues.containsKey(entry.key)) {
              continue;
            }
            final remembered = _rememberUsageCooldown(
              session,
              entry.key,
              entry.value,
            );
            streamedValues[entry.key] = remembered;
            parsed[entry.key] = remembered;
            updated = true;
          }
        }
        if (updated && onPartialUpdate != null) {
          onPartialUpdate({
            for (final runtime in runtimes)
              if (result[runtime.definition.id]?.status ==
                  AgentUsageStatus.unsupported)
                runtime.definition.id: result[runtime.definition.id]!,
            for (final entry in parsed.entries)
              ?usageIdToRuntimeId[entry.key]: entry.value,
          });
        }
      }

      var response = await _run(
        session,
        command,
        input: session.remoteIsWindows
            ? Uint8List.fromList(utf8.encode('$source\n'))
            : null,
        timeout: _timeouts.install,
        keepPartialOutputOnTimeout: true,
        shouldContinue: shouldContinue,
        stdoutOnlyOutput: true,
        onStdoutChunk: handleStdoutChunk,
      );
      if (tryHostCopy &&
          response.output.contains(posixAgentUsageCacheMissMarker)) {
        // Missing straight after an upload: this host cannot keep a copy, for
        // example because its home is read-only. Stop asking for one.
        final unusable = _usageProbeCopies[session] == _UsageProbeCopy.uploaded;
        if (unusable) _usageProbeCopies[session] = _UsageProbeCopy.unusable;
        if (!shouldContinue()) throw const _UsageReadCancelled();
        lineBuffer.clear();
        discardingOversizedLine = false;
        response = await _run(
          session,
          _buildBootstrapPosixUsageCommand(
            source: source,
            sha256Hex: sha256Hex,
            agents: pending,
            versions: pendingVersions,
            resolvedPath: resolvedPath,
          ),
          timeout: _timeouts.install,
          keepPartialOutputOnTimeout: true,
          shouldContinue: shouldContinue,
          stdoutOnlyOutput: true,
          onStdoutChunk: handleStdoutChunk,
        );
        if (!unusable && response.output.contains('__monkeyssh_usage__=')) {
          _usageProbeCopies[session] = _UsageProbeCopy.uploaded;
        }
      } else if (tryHostCopy &&
          response.output.contains('__monkeyssh_usage__=')) {
        // The copy works. If it disappears later, upload it again.
        _usageProbeCopies[session] = null;
      }
      final rawValues = parseAgentUsageOutput(
        response.output,
        checkedAt: _now(),
      );
      final values = <String, AgentUsage>{
        for (final entry in rawValues.entries)
          if (pending.containsKey(entry.key))
            entry.key:
                streamedValues[entry.key] ??
                _rememberUsageCooldown(session, entry.key, entry.value),
      };
      parsed.addAll(values);
      for (final entry in values.entries) {
        DiagnosticsLogService.instance.debug(
          'agent.usage',
          'agent_result',
          fields: {
            'connectionId': session.connectionId,
            // The parser accepts only built-in agent IDs and status enums.
            'agentId': entry.key,
            'status': entry.value.status.name,
            'windowCount': entry.value.windows.length,
            'noticeCount': entry.value.notices.length,
          },
        );
      }
      DiagnosticsLogService.instance.debug(
        'agent.usage',
        'check_complete',
        fields: {
          'connectionId': session.connectionId,
          'windows': session.remoteIsWindows,
          'requestedCount': pending.length,
          'resultCount': values.length,
          'exitCode': response.exitCode,
          for (final status in AgentUsageStatus.values)
            '${status.name}Count': values.values
                .where((value) => value.status == status)
                .length,
        },
      );
    } on _UsageReadCancelled {
      return const {};
    } on Object {
      DiagnosticsLogService.instance.debug(
        'agent.usage',
        'check_failed',
        fields: {
          'connectionId': session.connectionId,
          'windows': session.remoteIsWindows,
          'requestedCount': pending.length,
        },
      );
      // No raw provider or authentication errors enter diagnostics or UI.
    }
    for (final id in selected.keys) {
      parsed.putIfAbsent(
        id,
        () =>
            AgentUsage(status: AgentUsageStatus.unavailable, checkedAt: _now()),
      );
    }
    if (_usageCache.length >= _maxRuntimeCacheEntries) {
      _usageCache.remove(_usageCache.keys.first);
    }
    _usageCache[session.connectionId] = (
      session: session,
      at: _now(),
      // A ring reads one agent; the manager reads many. Preserve unrelated
      // snapshots and their reset markers instead of erasing their cooldowns.
      paths: {...?cached?.paths, ...selected},
      versions: {
        ...?cached?.versions,
        for (final id in selected.keys) id: selectedVersions[id],
      },
      values: {...?cached?.values, ...parsed},
      refreshedResets: {...?cached?.refreshedResets, ...refreshedResets},
    );
    return _mapUsageToRuntimes(runtimes, result, selected, parsed);
  }

  Map<String, AgentUsage> _mapUsageToRuntimes(
    List<AgentRuntimeInfo> runtimes,
    Map<String, AgentUsage> result,
    Map<String, String> selected,
    Map<String, AgentUsage> parsed,
  ) {
    for (final runtime in runtimes) {
      if (!result.containsKey(runtime.definition.id)) continue;
      final id = runtime.definition.usageId;
      if (selected.containsKey(id)) {
        result[runtime.definition.id] =
            parsed[id] ??
            AgentUsage(status: AgentUsageStatus.unavailable, checkedAt: _now());
      }
    }
    return result;
  }

  /// Installs or updates [definition], forwarding command output as it arrives.
  Future<AgentRuntimeActionResult> installOrUpdate(
    SshSession session,
    AgentRuntimeDefinition definition, {
    required bool update,
    AgentRuntimeInfo? current,
    ValueChanged<String>? onOutput,
  }) async {
    if (!await _canManageAgents()) {
      return const AgentRuntimeActionResult(
        succeeded: false,
        output: 'Agent Management requires MonkeySSH Pro.',
      );
    }
    // A reopened manager has its own view model. Protect the complete action,
    // including verification and automatic repair, from a second mutation of
    // the same installation through that new screen.
    final running = _runningInstallations[session] ??= <String>{};
    if (_pendingBackgroundUpdates(session).containsKey(definition.id)) {
      return AgentRuntimeActionResult(
        succeeded: false,
        output:
            '${definition.label} is still finishing its last update in the background. Tap Re-check to see it.',
      );
    }
    if (!running.add(definition.id)) {
      return AgentRuntimeActionResult(
        succeeded: false,
        output:
            'An installation or update for ${definition.label} is already running. Wait for it to finish, then tap Re-check.',
      );
    }
    try {
      final result = await _installOrUpdate(
        session,
        definition,
        update: update,
        current: current,
        onOutput: onOutput,
      );
      if (result.finishingInBackground && current != null) {
        (_backgroundUpdates[session] ??= {})[definition.id] = (
          at: _now(),
          runtime: AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: current.installedVersion,
            executablePath: current.executablePath,
            detectionSource: current.detectionSource,
            managedByPackageManager: current.managedByPackageManager,
            message:
                '${definition.label} is finishing its update in the '
                'background. Re-check in a minute to see the new version.',
          ),
        );
      }
      return result;
    } finally {
      running.remove(definition.id);
    }
  }

  // Updates an agent accepted and is finishing in the background (OpenClaw
  // exit 75). A probe meanwhile can find the installation half replaced and
  // offer Install, so probes keep the row as it was, with a note, until
  // Re-check, until a probe shows a different installed version, or for
  // [_backgroundUpdateHold] at most. The service keeps them per session, not
  // the screen, so a reopened Agent Management screen holds them too.
  final _backgroundUpdates =
      Expando<Map<String, ({DateTime at, AgentRuntimeInfo runtime})>>();
  static const _backgroundUpdateHold = Duration(minutes: 10);

  Map<String, ({DateTime at, AgentRuntimeInfo runtime})>
  _pendingBackgroundUpdates(SshSession session) {
    final pending = _backgroundUpdates[session];
    if (pending == null) return const {};
    pending.removeWhere(
      (_, entry) => _now().difference(entry.at) >= _backgroundUpdateHold,
    );
    return pending;
  }

  /// Stops holding [definition]'s row for an update finishing in the
  /// background, so the next probe shows the installation as it is.
  void releaseBackgroundUpdate(
    SshSession session,
    AgentRuntimeDefinition definition,
  ) {
    _backgroundUpdates[session]?.remove(definition.id);
  }

  List<AgentRuntimeInfo> _holdBackgroundUpdates(
    SshSession session,
    List<AgentRuntimeInfo> fresh,
  ) {
    final pending = _pendingBackgroundUpdates(session);
    if (pending.isEmpty) return fresh;
    for (final runtime in fresh) {
      final held = pending[runtime.definition.id]?.runtime;
      if (held != null &&
          (runtime.status == AgentRuntimeStatus.installed ||
              runtime.status == AgentRuntimeStatus.updateAvailable) &&
          runtime.installedVersion != null &&
          runtime.installedVersion != held.installedVersion) {
        pending.remove(runtime.definition.id);
      }
    }
    return [
      for (final runtime in fresh)
        pending[runtime.definition.id]?.runtime ?? runtime,
    ];
  }

  Future<AgentRuntimeActionResult> _installOrUpdate(
    SshSession session,
    AgentRuntimeDefinition definition, {
    required bool update,
    AgentRuntimeInfo? current,
    ValueChanged<String>? onOutput,
  }) async {
    final command = buildAgentInstallCommand(
      definition,
      windows: session.remoteIsWindows,
      update: update,
      repair: current?.status == AgentRuntimeStatus.needsRepair,
      detectionSource: current?.detectionSource,
      executablePath: current?.executablePath,
      installedVersion: current?.installedVersion,
    );
    if (command == null) {
      return const AgentRuntimeActionResult(
        succeeded: false,
        output: 'No safe automatic installer is available for this tool. Use its official installation instructions, then tap Re-check.',
      );
    }
    final repairing = current?.status == AgentRuntimeStatus.needsRepair;
    DiagnosticsLogService.instance.info(
      'agent.management',
      'action_start',
      fields: {
        'connectionId': session.connectionId,
        'agentId': definition.id,
        'update': update,
        'repair': repairing,
        'registry': definition.registry?.name ?? 'none',
      },
    );
    late AgentRuntimeActionResult result;
    AgentRuntimeInfo? verifiedRuntime;
    final pathBefore = _cachedResolvedPath(session);
    try {
      result = await _run(
        session,
        command,
        onOutput: onOutput,
        unlimitedTimeout: true,
      );
      // An installer may have added a new bin directory to login profiles;
      // bump the session revision so older probes cannot overwrite fresh state.
      invalidateResolvedPath(session);
      // An accepted background update may be replacing the installation
      // right now, so a check at this point proves nothing either way.
      final acceptedInBackground =
          update &&
          result.exitCode != null &&
          result.exitCode == definition.backgroundUpdateExitCode;
      if (acceptedInBackground) {
        final message =
            '\n${definition.label} accepted the update and is finishing it '
            'in the background. Tap Re-check in a minute to see the new '
            'version. Running the update again will not speed it up.\n';
        onOutput?.call(message);
        result = AgentRuntimeActionResult(
          succeeded: true,
          exitCode: result.exitCode,
          output: '${result.output}$message',
          finishingInBackground: true,
        );
      }
      if (result.succeeded &&
          !acceptedInBackground &&
          definition.kind == AgentRuntimeKind.cli) {
        var verified = await inspect(
          session,
          definition,
          preferVersionCommand: true,
        );
        // An updater can leave its package's postinstall scripts pending.
        // Finish setup on the newly detected launcher, not the old path or a
        // different global package installation.
        if (update &&
            !repairing &&
            definition.repairScript != null &&
            verified.status == AgentRuntimeStatus.needsRepair) {
          final repairCommand = buildAgentInstallCommand(
            definition,
            windows: session.remoteIsWindows,
            update: false,
            repair: true,
            executablePath: verified.executablePath,
          );
          if (repairCommand != null) {
            DiagnosticsLogService.instance.info(
              'agent.management',
              'action_auto_repair',
              fields: {
                'connectionId': session.connectionId,
                'agentId': definition.id,
              },
            );
            final message =
                '\nRequired setup scripts did not run. Repairing ${definition.label} automatically.\n';
            onOutput?.call(message);
            late final AgentRuntimeActionResult repairResult;
            try {
              repairResult = await _run(
                session,
                repairCommand,
                onOutput: onOutput,
                unlimitedTimeout: true,
              );
            } on Object catch (error) {
              repairResult = AgentRuntimeActionResult(
                succeeded: false,
                output: 'Required setup could not be completed. $error',
              );
            }
            result = AgentRuntimeActionResult(
              succeeded: repairResult.succeeded,
              exitCode: repairResult.exitCode,
              output: '${result.output}$message${repairResult.output}',
            );
            if (repairResult.succeeded) {
              verified = await inspect(
                session,
                definition,
                preferVersionCommand: true,
              );
            }
          }
        }
        final healthy =
            result.succeeded &&
            (verified.status == AgentRuntimeStatus.installed ||
                verified.status == AgentRuntimeStatus.updateAvailable) &&
            verified.installedVersion != null;
        DiagnosticsLogService.instance.info(
          'agent.management',
          'action_verification',
          fields: {
            'connectionId': session.connectionId,
            'agentId': definition.id,
            'status': verified.status.name,
            'hasVersion': verified.installedVersion != null,
            'success': healthy,
          },
        );
        if (healthy) {
          // Only reuse single-row in-place updates when PATH did not change;
          // a newly added bin directory could expose other supported tools.
          final pathAfter = _cachedResolvedPath(session);
          if (session.remoteIsWindows ||
              pathBefore == null ||
              pathAfter == pathBefore) {
            verifiedRuntime = verified;
          }
        } else {
          result = AgentRuntimeActionResult(
            succeeded: false,
            exitCode: result.exitCode,
            output:
                '${result.output}\nThe command finished, but '
                '${definition.label} could not be verified. '
                '${verified.message ?? 'Re-check the detected installation before launching it.'}',
          );
        }
      }

      // The result dialog is plain text. Play the assembled update and repair
      // output through a terminal, since escapes can cross SSH packets and a
      // spinner's redraws should read as its last frame, not every frame.
      result = AgentRuntimeActionResult(
        succeeded: result.succeeded,
        exitCode: result.exitCode,
        output: TerminalTranscript.render(result.output),
        finishingInBackground: result.finishingInBackground,
        verifiedRuntime: verifiedRuntime,
      );
      DiagnosticsLogService.instance.info(
        'agent.management',
        'action_complete',
        fields: {
          'connectionId': session.connectionId,
          'agentId': definition.id,
          'update': update,
          'repair': repairing,
          'success': result.succeeded,
          'exitCode': result.exitCode ?? -1,
        },
      );
    } on Object catch (error) {
      invalidateResolvedPath(session);
      DiagnosticsLogService.instance.warning(
        'agent.management',
        'action_failed',
        fields: {
          'connectionId': session.connectionId,
          'agentId': definition.id,
          'update': update,
          'repair': repairing,
          'errorType': error.runtimeType,
        },
      );
      rethrow;
    } finally {
      if (definition.kind == AgentRuntimeKind.cli && definition.tool != null) {
        _invalidateUsageRuntime(session, tool: definition.tool);
      }
    }
    if (verifiedRuntime != null) {
      final cached = _runtimeCache[session.connectionId];
      if (cached != null) {
        final updated = [
          for (final entry in cached.runtimes)
            if (entry.definition.id == definition.id)
              verifiedRuntime
            else
              entry,
        ];
        _runtimeCache[session.connectionId] = (
          checkedAt: cached.checkedAt,
          runtimes: updated,
        );
        _rememberHostSnapshot(session, updated, checkedAt: cached.checkedAt);
      } else if (_hostRuntimeCache[session.hostId] case final hostCached?
          when hostCached.endpointFingerprint ==
              _endpointFingerprint(session)) {
        final updated = [
          for (final entry in hostCached.runtimes)
            if (entry.definition.id == definition.id)
              verifiedRuntime
            else
              entry,
        ];
        _rememberHostSnapshot(session, updated, checkedAt: _now());
      }
      _recordInstalledVersion(
        session.connectionId,
        definition.id,
        verifiedRuntime.installedVersion,
      );
    } else {
      _runtimeCache.remove(session.connectionId);
      _installedVersionCache.remove((session.connectionId, definition.id));
    }
    _discovery.invalidateSession(session);
    return result;
  }

  Future<AgentRuntimeActionResult> _runViaMonkeyMux(
    SshSession session,
    String workspace,
    String command, {
    required Duration timeout,
    required SshExecPriority priority,
    String? stdin,
    ValueChanged<String>? onOutput,
    ValueChanged<String>? onStdoutChunk,
    bool stdoutOnlyOutput = false,
    bool streamOutput = false,
    bool keepPartialOutputOnTimeout = false,
    bool useServerOptions = false,
    bool Function()? shouldContinue,
  }) async {
    if (shouldContinue != null &&
        (!shouldContinue() || !await _canManageAgents() || !shouldContinue())) {
      throw const _UsageReadCancelled();
    }
    final streamedSoFar = StringBuffer();
    try {
      // When the server enforces [timeout], allow headroom so its reply (and
      // any partial output) can arrive before the client times out locally.
      final clientTimeout = useServerOptions || streamOutput
          ? timeout + const Duration(seconds: 5)
          : timeout;
      final result = streamOutput
          ? await _monkeyMux!
                .runStreamingClientCommand(
                  session,
                  workspace,
                  command,
                  priority: priority,
                  stdin: useServerOptions ? stdin : null,
                  timeout: useServerOptions ? timeout : null,
                  keepPartialOutputOnTimeout:
                      useServerOptions && keepPartialOutputOnTimeout,
                  stdoutOnly: stdoutOnlyOutput,
                  onStdoutChunk: (chunk) {
                    streamedSoFar.write(chunk);
                    onOutput?.call(chunk);
                    onStdoutChunk?.call(chunk);
                  },
                  onStderrChunk: (chunk) {
                    if (!stdoutOnlyOutput) streamedSoFar.write(chunk);
                    onOutput?.call(chunk);
                  },
                )
                .timeout(clientTimeout)
          : await _monkeyMux!
                .runClientCommand(
                  session,
                  workspace,
                  command,
                  priority: priority,
                  stdin: useServerOptions ? stdin : null,
                  timeout: useServerOptions ? timeout : null,
                  keepPartialOutputOnTimeout:
                      useServerOptions && keepPartialOutputOnTimeout,
                )
                .timeout(clientTimeout);
      if (result.timedOut && !keepPartialOutputOnTimeout) {
        throw TimeoutException('MonkeyMux command timed out', timeout);
      }
      if (!streamOutput && onOutput != null && result.output.isNotEmpty) {
        onOutput(result.output);
      }
      final exitCode = result.exitCode;
      return AgentRuntimeActionResult(
        succeeded: !result.timedOut && (exitCode == null || exitCode == 0),
        output: result.output.trim(),
        exitCode: exitCode,
      );
    } on TimeoutException {
      if (keepPartialOutputOnTimeout) {
        return AgentRuntimeActionResult(
          succeeded: false,
          output: streamedSoFar.toString().trim(),
        );
      }
      rethrow;
    }
  }

  Future<bool> _supportsMonkeyMuxRunOptions(
    SshSession session,
    String workspace, {
    required Duration timeout,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return false;
    try {
      return await monkeyMux
          .supportsRunCommandOptions(session, workspace)
          .timeout(timeout);
    } on Object {
      return false;
    }
  }

  Future<bool> _supportsMonkeyMuxRunStream(
    SshSession session,
    String workspace, {
    required Duration timeout,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return false;
    try {
      return await monkeyMux
          .supportsRunCommandStream(session, workspace)
          .timeout(timeout);
    } on Object {
      return false;
    }
  }

  Future<bool> _supportsWindowsRawRunCommand(
    SshSession session,
    String workspace, {
    required Duration timeout,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return false;
    try {
      return await monkeyMux
          .supportsWindowsRawRunCommand(session, workspace)
          .timeout(timeout);
    } on Object {
      return false;
    }
  }

  Future<AgentRuntimeActionResult> _run(
    SshSession session,
    String command, {
    ValueChanged<String>? onOutput,
    ValueChanged<String>? onStdoutChunk,
    bool stdoutOnlyOutput = false,
    Duration? timeout,
    bool unlimitedTimeout = false,
    bool keepPartialOutputOnTimeout = false,
    Uint8List? input,
    SshExecPriority priority = SshExecPriority.normal,
    bool Function()? shouldContinue,
  }) async {
    final runTimeout = unlimitedTimeout
        ? null
        : timeout ?? _timeouts.defaultRun;
    final workspace = MonkeyMuxService.workspaceName(session);
    final hasMonkeyMux =
        _monkeyMux != null && workspace != null && runTimeout != null;
    final needsWindowsRawCmd = session.remoteIsWindows && command.contains('"');
    final canUseMonkeyMux =
        hasMonkeyMux &&
        (!needsWindowsRawCmd ||
            await _supportsWindowsRawRunCommand(
              session,
              workspace,
              timeout: runTimeout,
            ));
    final needsRunOptions =
        input != null ||
        keepPartialOutputOnTimeout ||
        (runTimeout != null && runTimeout > _monkeyMuxRunCommandTimeout);
    if (canUseMonkeyMux && onOutput == null) {
      if (onStdoutChunk != null &&
          await _supportsMonkeyMuxRunStream(
            session,
            workspace,
            timeout: runTimeout,
          )) {
        return _runViaMonkeyMux(
          session,
          workspace,
          command,
          timeout: runTimeout,
          priority: priority,
          stdin: input != null
              ? utf8.decode(input, allowMalformed: true)
              : null,
          onStdoutChunk: onStdoutChunk,
          stdoutOnlyOutput: stdoutOnlyOutput,
          streamOutput: true,
          keepPartialOutputOnTimeout: keepPartialOutputOnTimeout,
          useServerOptions: true,
          shouldContinue: shouldContinue,
        );
      }
      if (!needsRunOptions) {
        return _runViaMonkeyMux(
          session,
          workspace,
          command,
          timeout: runTimeout,
          priority: priority,
          shouldContinue: shouldContinue,
        );
      }
      if (await _supportsMonkeyMuxRunOptions(
        session,
        workspace,
        timeout: runTimeout,
      )) {
        return _runViaMonkeyMux(
          session,
          workspace,
          command,
          timeout: runTimeout,
          priority: priority,
          stdin: input != null
              ? utf8.decode(input, allowMalformed: true)
              : null,
          keepPartialOutputOnTimeout: keepPartialOutputOnTimeout,
          useServerOptions: true,
          shouldContinue: shouldContinue,
        );
      }
    }
    final canFallbackToLegacyMonkeyMux = canUseMonkeyMux && input == null;
    try {
      return await session.runQueuedExec(() async {
        if (shouldContinue != null &&
            (!shouldContinue() ||
                !await _canManageAgents() ||
                !shouldContinue())) {
          throw const _UsageReadCancelled();
        }
        final exec = await openSshExec(
          session.execute(command),
          runTimeout ?? _timeouts.defaultRun,
        );
        var finished = false;
        try {
          final output = StringBuffer();
          void addStdout(String chunk) {
            output.write(chunk);
            onOutput?.call(chunk);
            onStdoutChunk?.call(chunk);
          }

          void addStderr(String chunk) {
            if (!stdoutOnlyOutput) output.write(chunk);
            onOutput?.call(chunk);
          }

          final stdout = exec.stdout
              .cast<List<int>>()
              .transform(const Utf8Decoder(allowMalformed: true))
              .forEach(addStdout);
          final stderr = exec.stderr
              .cast<List<int>>()
              .transform(const Utf8Decoder(allowMalformed: true))
              .forEach(addStderr);
          if (input != null) exec.stdin.add(input);
          final completion = Future.wait<void>([
            stdout,
            stderr,
            exec.done,
            if (input != null) exec.stdin.close(),
          ]);
          if (runTimeout == null) {
            await completion;
            finished = true;
          } else {
            try {
              await completion.timeout(runTimeout);
              finished = true;
            } on TimeoutException {
              if (!keepPartialOutputOnTimeout) rethrow;
            }
          }
          final exitCode = exec.exitCode;
          return AgentRuntimeActionResult(
            succeeded: exitCode == null || exitCode == 0,
            output: output.toString().trim(),
            exitCode: exitCode,
          );
        } finally {
          if (finished) {
            exec.close();
          } else {
            // EOF alone does not release a channel whose process ignores stdin.
            // Send CHANNEL_CLOSE when abandoning a failed or timed-out probe.
            exec.channel.destroy();
          }
        }
      }, priority: priority);
    } on SSHChannelOpenError {
      if (!canFallbackToLegacyMonkeyMux) rethrow;
      DiagnosticsLogService.instance.debug(
        'agent.management',
        'exec_fallback_monkeymux',
        fields: {'connectionId': session.connectionId},
      );
      return _runViaMonkeyMux(
        session,
        workspace,
        command,
        timeout: runTimeout,
        priority: priority,
        onOutput: onOutput,
        keepPartialOutputOnTimeout: keepPartialOutputOnTimeout,
        shouldContinue: shouldContinue,
      );
    }
  }
}

/// What a failed probe shows on its row. A timeout says so in plain words
/// instead of the exception's own text.
String _probeFailureMessage(Object error) => error is TimeoutException
    ? 'The host took too long to answer. Check the connection, then try again.'
    : error.toString();

class _UsageReadCancelled implements Exception {
  const _UsageReadCancelled();
}

enum _UsageProbeCopy {
  /// Uploaded on this connection and not read back yet.
  uploaded,

  /// Missing after an upload, so every read on this connection uploads.
  unusable,
}

/// Parsed executable and version output for one runtime probe.
class AgentProbeSnapshot {
  /// Creates a probe snapshot.
  const AgentProbeSnapshot({
    this.executablePath,
    this.versionOutput,
    this.needsRepair = false,
  });

  /// Resolved remote executable path.
  final String? executablePath;

  /// Raw normalized output from the runtime's version command.
  final String? versionOutput;

  /// Whether the executable reports that required install scripts were skipped.
  final bool needsRepair;
}

/// Package ownership and latest-version output for one runtime.
class AgentMetadataSnapshot {
  /// Creates a metadata snapshot.
  const AgentMetadataSnapshot({
    this.detectionSource,
    this.installedVersionOutput,
    this.latestVersionOutput,
  });

  /// Package manager that owns the installed executable.
  final String? detectionSource;

  /// Installed package version reported by the owning package manager.
  final String? installedVersionOutput;

  /// Raw output from the upstream version lookup.
  final String? latestVersionOutput;
}

/// Parses marker-delimited package ownership and latest-version output.
Map<String, AgentMetadataSnapshot> parseAgentMetadataProbeOutput(
  String output,
) {
  final snapshots = <String, AgentMetadataSnapshot>{};
  String? id;
  String? source;
  String? installed;
  String? latest;
  void save() {
    if (id == null) return;
    snapshots[id] = AgentMetadataSnapshot(
      detectionSource: source == null || source.isEmpty ? null : source,
      installedVersionOutput: installed == null || installed.isEmpty
          ? null
          : installed,
      latestVersionOutput: latest == null || latest.isEmpty ? null : latest,
    );
  }

  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.startsWith(_runtimeMarker)) {
      save();
      id = line.substring(_runtimeMarker.length);
      source = null;
      installed = null;
      latest = null;
    } else if (id != null && line.startsWith(_sourceMarker)) {
      source = line.substring(_sourceMarker.length).trim();
    } else if (id != null && line.startsWith(_installedMarker)) {
      installed = line.substring(_installedMarker.length).trim();
    } else if (id != null && line.startsWith(_latestMarker)) {
      latest = line.substring(_latestMarker.length).trim();
    } else if (id != null && line == _runtimeEndMarker) {
      save();
      id = null;
    }
  }
  save();
  return snapshots;
}

/// Parses the marker-delimited output from [buildAgentBatchProbeCommand].
Map<String, AgentProbeSnapshot> parseAgentBatchProbeOutput(String output) {
  final snapshots = <String, AgentProbeSnapshot>{};
  String? id;
  String? path;
  String? version;
  var needsRepair = false;
  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.startsWith(_runtimeMarker)) {
      if (id != null) {
        snapshots[id] = AgentProbeSnapshot(
          executablePath: path == null || path.isEmpty ? null : path,
          versionOutput: version == null || version.isEmpty ? null : version,
          needsRepair: needsRepair,
        );
      }
      id = line.substring(_runtimeMarker.length);
      path = null;
      version = null;
      needsRepair = false;
    } else if (id != null && line.startsWith(_pathMarker)) {
      path = line.substring(_pathMarker.length).trim();
    } else if (id != null && line.startsWith(_versionMarker)) {
      version = line.substring(_versionMarker.length).trim();
    } else if (id != null && line == _repairMarker) {
      needsRepair = true;
    } else if (id != null && line == _runtimeEndMarker) {
      snapshots[id] = AgentProbeSnapshot(
        executablePath: path == null || path.isEmpty ? null : path,
        versionOutput: version == null || version.isEmpty ? null : version,
        needsRepair: needsRepair,
      );
      id = null;
    }
  }
  return snapshots;
}

String _posixPathPrefix(String? resolvedPath) =>
    resolvedPath != null &&
        resolvedPath.isNotEmpty &&
        !resolvedPath.contains('\n') &&
        !resolvedPath.contains('\r')
    ? 'export PATH=${shellEscapePosix(resolvedPath)}; '
    : _profilePrefix;

String? _extractResolvedPath(String output) =>
    _extractMarkerValue(output, _envPathMarker, trim: false);

String? _extractMarkerValue(String output, String marker, {bool trim = true}) {
  for (final rawLine in const LineSplitter().convert(output)) {
    if (!rawLine.startsWith(marker)) continue;
    final rawValue = rawLine.substring(marker.length);
    final value = trim ? rawValue.trim() : rawValue;
    if (value.isNotEmpty &&
        !value.contains('\x00') &&
        !value.contains('\r') &&
        !value.contains('\n')) {
      return value;
    }
  }
  return null;
}

bool? _extractBoolMarkerValue(String output, String marker) {
  final value = _extractMarkerValue(output, marker);
  if (value == '1') return true;
  if (value == '0') return false;
  return null;
}

// Reads top-level `name` and string `version` from each candidate global npm
// package.json in one bounded Node process (run in parallel with network
// lookups) so nested keys like `scripts.version` can never misreport a version.
const _npmPackageVersionsScript = '''
const fs = require('fs');
const path = require('path');
const dirs = process.argv[1].split(':').filter(Boolean);
for (const pair of process.argv.slice(2)) {
  const sep = pair.indexOf('=');
  const id = pair.slice(0, sep);
  const pkg = pair.slice(sep + 1);
  for (const dir of dirs) {
    try {
      const data = JSON.parse(fs.readFileSync(path.join(dir, pkg, 'package.json'), 'utf8'));
      if (data && data.name === pkg && typeof data.version === 'string' && data.version) {
        console.log(id + '=' + data.version);
        break;
      }
    } catch {}
  }
}
''';

// Runspaces work on Windows PowerShell 5.1 without extra modules. Each worker
// returns a complete record so markers from different agents never interleave;
// WaitAny flushes each record as soon as its worker finishes.
String _windowsParallelRecords(
  List<String> records, {
  String maxRunspacesExpr = '4',
}) {
  final count = records.isEmpty ? 1 : records.length;
  final scripts = records
      .map(
        (record) => powerShellSingleQuote(
          r'param($__flNpmGlobal, $__flPipxGlobal, $__flNpmDirs, $__flCustomNpmReg); '
          r"$ErrorActionPreference='SilentlyContinue'; $ProgressPreference='SilentlyContinue';"
          '$_windowsVersionRunner'
          r'$__flOut=New-Object System.Text.StringBuilder; '
          '$record'
          r'$__flOut.ToString();',
        ),
      )
      .join(',');
  return '\$__flMaxRs=[Math]::Min($count,[Math]::Max(1,($maxRunspacesExpr))); '
      r'$__flPool=[RunspaceFactory]::CreateRunspacePool(1,$__flMaxRs); $__flPool.Open(); '
      r'$__flJobs=@(); $__flPending=[Collections.Generic.List[object]]::new(); '
      r'$__flOutStream=[Console]::OpenStandardOutput(); try { '
      'foreach (\$__flScript in @($scripts)) { '
      r'$__flWorker=[PowerShell]::Create(); $__flWorker.RunspacePool=$__flPool; '
      r'[void]$__flWorker.AddScript($__flScript).AddArgument($__flNpmGlobal).AddArgument($__flPipxGlobal).AddArgument($__flNpmDirs).AddArgument($__flCustomNpmReg); '
      r'$__flEntry=@{Worker=$__flWorker; Handle=$__flWorker.BeginInvoke()}; '
      r'$__flJobs+=$__flEntry; [void]$__flPending.Add($__flEntry) }; '
      r'while ($__flPending.Count -gt 0) { '
      r'$__flDone=-1; '
      r'for ($__flIdx=0; $__flIdx -lt $__flPending.Count; $__flIdx++) { '
      r'if ($__flPending[$__flIdx].Handle.IsCompleted) { $__flDone=$__flIdx; break } }; '
      r'if ($__flDone -lt 0) { '
      r'$__flWait=[Threading.WaitHandle[]]@($__flPending | ForEach-Object { $_.Handle.AsyncWaitHandle }); '
      r'[void][Threading.WaitHandle]::WaitAny($__flWait, 100); continue }; '
      r'$__flJob=$__flPending[$__flDone]; $__flPending.RemoveAt($__flDone); '
      r'try { foreach ($__flRecord in $__flJob.Worker.EndInvoke($__flJob.Handle)) { '
      r'$__flBytes=[Text.Encoding]::UTF8.GetBytes([string]$__flRecord); '
      r'$__flOutStream.Write($__flBytes,0,$__flBytes.Length); $__flOutStream.Flush() } } catch {} } '
      r'} finally { foreach ($__flJob in $__flJobs) { $__flJob.Worker.Dispose() }; $__flPool.Dispose() };';
}

String _windowsRecordStart(AgentRuntimeDefinition definition) =>
    r'[void]$__flOut.AppendLine('
    '${powerShellSingleQuote('$_runtimeMarker${definition.id}')});';

final _windowsRecordEnd =
    r'[void]$__flOut.AppendLine('
    '${powerShellSingleQuote(_runtimeEndMarker)});';

/// Emits `__monkeyssh_agent_platform__` and `__monkeyssh_agent_npm_custom__`
/// on POSIX without spawning `npm` or performing any network I/O.
String _posixHostEnvironmentProbe() =>
    r'__fl_os=$(uname -s 2>/dev/null | tr "[:upper:]" "[:lower:]"); '
    r'__fl_arch=$(uname -m 2>/dev/null); '
    r'case "$__fl_arch" in x86_64) __fl_arch=amd64;; aarch64) __fl_arch=arm64;; esac; '
    r'if [ -n "$__fl_os" ] && [ -n "$__fl_arch" ]; then '
    r'__fl_platform="${__fl_os}_${__fl_arch}"; '
    r'if [ "$__fl_os" = linux ] && ldd --version 2>&1 | grep -qi musl; then __fl_platform="${__fl_platform}_musl"; fi; '
    'printf ${shellEscapePosix('$_platformMarker%s\\n')} "\$__fl_platform"; fi; '
    r'__fl_npm_bin=$(command -v npm 2>/dev/null || true); '
    r'__fl_npm_p=; [ -n "$__fl_npm_bin" ] && __fl_npm_p="${__fl_npm_bin%/bin/*}"; '
    '__fl_npm_override=; __fl_custom_npm_reg=; '
    r'[ -n "${NPM_CONFIG_USERCONFIG:-}${npm_config_userconfig:-}${NPM_CONFIG_GLOBALCONFIG:-}${npm_config_globalconfig:-}" ] && __fl_npm_override=1; '
    r'__fl_npm_prefix="${NPM_CONFIG_PREFIX:-${npm_config_prefix:-}}"; '
    r'if [ -z "$__fl_npm_override" ] && [ -z "$__fl_npm_prefix" ]; then '
    r'for __fl_rc_file in "$HOME/.npmrc" ${__fl_npm_p:+"$__fl_npm_p/etc/npmrc"} /etc/npmrc; do '
    r'[ -r "$__fl_rc_file" ] || continue; '
    '__fl_npm_prefix=\$(sed -nE ${shellEscapePosix(r'''s/^[[:space:]]*prefix[[:space:]]*=[[:space:]]*["']?([^"']+)["']?[[:space:]]*$/\1/p''')} "\$__fl_rc_file" 2>/dev/null | head -n 1 | sed ${shellEscapePosix(r's/[[:space:]]*$//')}); '
    r'[ -n "$__fl_npm_prefix" ] && break; done; fi; '
    r'if [ -n "$__fl_npm_prefix" ]; then '
    r'case "$__fl_npm_prefix" in '
    r'"~") __fl_npm_prefix="$HOME";; '
    r'"~/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\~/}";; '
    r'''"\${HOME}/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\$\{HOME\}/}";; '''
    r'''"\$HOME/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\$HOME/}";; '''
    'esac; '
    r'case "$__fl_npm_prefix" in *\$*) __fl_custom_npm_reg=1;; esac; fi; '
    r'[ -n "$__fl_npm_override" ] && __fl_custom_npm_reg=1; '
    r'[ -n "${NPM_CONFIG_TAG:-}${npm_config_tag:-}${NPM_CONFIG_PROXY:-}${npm_config_proxy:-}${NPM_CONFIG_HTTPS_PROXY:-}${npm_config_https_proxy:-}" ] && __fl_custom_npm_reg=1; '
    r'case "${NPM_CONFIG_REGISTRY:-${npm_config_registry:-}}" in '
    '""|https://registry.npmjs.org|https://registry.npmjs.org/|http://registry.npmjs.org|http://registry.npmjs.org/) ;; '
    '*) __fl_custom_npm_reg=1 ;; esac; '
    'if [ -z "\$__fl_custom_npm_reg" ] && env 2>/dev/null | grep -Eiq ${shellEscapePosix('^npm_config_@[^=]*registry=')}; then '
    '__fl_custom_npm_reg=1; fi; '
    r'if [ -z "$__fl_custom_npm_reg" ]; then '
    r'for __fl_rc_file in "$HOME/.npmrc" ${__fl_npm_prefix:+"$__fl_npm_prefix/etc/npmrc"} ${__fl_npm_p:+"$__fl_npm_p/etc/npmrc"} /etc/npmrc; do '
    r'[ -r "$__fl_rc_file" ] || continue; '
    'if grep -E ${shellEscapePosix('^[[:space:]]*(@[^:]+:)?registry[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null | grep -Eivq ${shellEscapePosix(r'''^[[:space:]]*(@[^:]+:)?registry[[:space:]]*=[[:space:]]*["']?https?://registry\.npmjs\.org/?["']?[[:space:]]*$''')}; then '
    '__fl_custom_npm_reg=1; break; fi; '
    'if grep -Eiq ${shellEscapePosix('^[[:space:]]*(proxy|https-proxy)[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null; then '
    '__fl_custom_npm_reg=1; break; fi; '
    'if grep -E ${shellEscapePosix('^[[:space:]]*tag[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null | grep -Eivq ${shellEscapePosix(r'''^[[:space:]]*tag[[:space:]]*=[[:space:]]*["']?latest["']?[[:space:]]*$''')}; then '
    '__fl_custom_npm_reg=1; break; fi; '
    'done; fi; '
    'printf ${shellEscapePosix('$_npmCustomMarker%s\\n')} "\${__fl_custom_npm_reg:-0}"; ';

/// Discovers npm configuration paths and effective prefix on Windows without
/// spawning `npm`, appending `<prefix>\etc\npmrc` to `$__flNpmRcFiles` when
/// resolved or marking `$__flNpmPrefixUnresolved` when it cannot be evaluated.
String _windowsNpmConfigDiscoveryPreamble() =>
    r'$__flNpmCmd = Get-Command npm -ErrorAction SilentlyContinue | Select-Object -First 1; '
    r'$__flNpmBinDir = if ($__flNpmCmd) { Split-Path -Parent $__flNpmCmd.Source } else { $null }; '
    r'$__flNpmOverride = [bool]($env:NPM_CONFIG_USERCONFIG -or $env:npm_config_userconfig -or $env:NPM_CONFIG_GLOBALCONFIG -or $env:npm_config_globalconfig); '
    r'$__flNpmPrefix = $null; $__flNpmPrefixUnresolved = $false; '
    r'$__flNpmRcFiles = @(); '
    r'if ($env:USERPROFILE) { $__flNpmRcFiles += (Join-Path $env:USERPROFILE ".npmrc") }; '
    r'if ($env:APPDATA) { $__flNpmRcFiles += (Join-Path $env:APPDATA "npm\etc\npmrc") }; '
    r'if ($__flNpmBinDir) { $__flNpmRcFiles += (Join-Path $__flNpmBinDir "etc\npmrc"); $__flNpmRcFiles += (Join-Path $__flNpmBinDir "npmrc") }; '
    r'if ($env:ProgramData) { $__flNpmRcFiles += (Join-Path $env:ProgramData "npm\npmrc") }; '
    r'if (!$__flNpmOverride) { '
    r'$__flNpmPrefix = if ($env:NPM_CONFIG_PREFIX) { $env:NPM_CONFIG_PREFIX } elseif ($env:npm_config_prefix) { $env:npm_config_prefix } else { $null }; '
    r'if (!$__flNpmPrefix) { '
    r'foreach ($__flRc in $__flNpmRcFiles) { '
    r'if ($__flRc -and (Test-Path -LiteralPath $__flRc -PathType Leaf -ErrorAction SilentlyContinue)) { '
    r'foreach ($__flRcLine in (Get-Content -LiteralPath $__flRc -ErrorAction SilentlyContinue)) { '
    r'''if ($__flRcLine -match '^\s*prefix\s*=\s*(.+)$') { $__flNpmPrefix = $Matches[1].Trim().Trim("'" + '"'); break } } '''
    r'if ($__flNpmPrefix) { break } } } }; '
    r'if ($__flNpmPrefix) { '
    r'if ($env:USERPROFILE -and $__flNpmPrefix -eq "~") { $__flNpmPrefix = $env:USERPROFILE } '
    r'''elseif ($env:USERPROFILE -and $__flNpmPrefix -match '^~[/\\](.*)$') { $__flNpmPrefix = Join-Path $env:USERPROFILE $Matches[1] }; '''
    r'''if ($__flNpmPrefix -match '[\$%]' -or $__flNpmPrefix -match '^~($|[/\\])') { $__flNpmPrefixUnresolved = $true } '''
    'else { '
    r'''try { $__flPrefixRc = Join-Path $__flNpmPrefix 'etc\npmrc'; if ($__flNpmRcFiles -notcontains $__flPrefixRc) { $__flNpmRcFiles += $__flPrefixRc } } catch { $__flNpmPrefixUnresolved = $true } } } }; ''';

/// Sets `$__flCustomNpmReg = $true` when environment variables, unresolved
/// prefix configuration, or any discovered npmrc file selects a non-default
/// registry, tag, or proxy.
String _windowsCustomNpmRegistryCheck() =>
    r'if ($__flNpmOverride -or $__flNpmPrefixUnresolved -or $env:NPM_CONFIG_TAG -or $env:npm_config_tag -or $env:NPM_CONFIG_PROXY -or $env:npm_config_proxy -or $env:NPM_CONFIG_HTTPS_PROXY -or $env:npm_config_https_proxy) { $__flCustomNpmReg = $true }; '
    r'$__flRegEnv = if ($env:NPM_CONFIG_REGISTRY) { $env:NPM_CONFIG_REGISTRY } elseif ($env:npm_config_registry) { $env:npm_config_registry } else { "" }; '
    r'''if ($__flRegEnv -and ($__flRegEnv -notmatch '^https?://registry\.npmjs\.org/?$')) { $__flCustomNpmReg = $true }; '''
    r'''if (!$__flCustomNpmReg -and @(Get-ChildItem Env: | Where-Object { $_.Name -match '^npm_config_@.*registry$' }).Count -gt 0) { $__flCustomNpmReg = $true }; '''
    r'if (!$__flCustomNpmReg) { '
    r'foreach ($__flRc in $__flNpmRcFiles) { '
    r'if ($__flRc -and (Test-Path -LiteralPath $__flRc -PathType Leaf -ErrorAction SilentlyContinue)) { '
    r'foreach ($__flRcLine in (Get-Content -LiteralPath $__flRc -ErrorAction SilentlyContinue)) { '
    r'''if ($__flRcLine -match '^\s*(@[^:]+:)?registry\s*=\s*(.+)$') { $v = $Matches[2].Trim().Trim("'" + '"'); if ($v -notmatch '^https?://registry\.npmjs\.org/?$') { $__flCustomNpmReg = $true; break } } '''
    r'''elseif ($__flRcLine -match '^\s*(tag|proxy|https-proxy)\s*=\s*(.+)$') { $v = $Matches[2].Trim().Trim("'" + '"'); if ($Matches[1] -ne 'tag' -or $v -ne 'latest') { $__flCustomNpmReg = $true; break } } } '''
    r'if ($__flCustomNpmReg) { break } } } }; ';

/// Emits `__monkeyssh_agent_platform__` and `__monkeyssh_agent_npm_custom__`
/// on Windows without spawning `npm` or performing any network I/O.
String _windowsHostEnvironmentProbe() =>
    r'$__flArch=("$env:PROCESSOR_ARCHITECTURE").ToLower(); '
    r'if($env:PROCESSOR_ARCHITEW6432){$__flArch=$env:PROCESSOR_ARCHITEW6432.ToLower()}; '
    r'$__flCustomNpmReg=$false; '
    '${_windowsNpmConfigDiscoveryPreamble()}'
    '${_windowsCustomNpmRegistryCheck()}'
    '\$__flHdr=[Text.Encoding]::UTF8.GetBytes(${powerShellSingleQuote('${_platformMarker}windows_')}+\$__flArch+"`n"+${powerShellSingleQuote(_npmCustomMarker)}+\$(if(\$__flCustomNpmReg){"1"}else{"0"})+"`n"); '
    r'$__flHdrStream=[Console]::OpenStandardOutput(); $__flHdrStream.Write($__flHdr,0,$__flHdr.Length); $__flHdrStream.Flush(); ';

/// Builds one remote command that probes every [definition].
String buildAgentBatchProbeCommand(
  List<AgentRuntimeDefinition> definitions, {
  required bool windows,
  int versionTimeoutSeconds = 5,
  String? resolvedPath,
  bool preferVersionCommand = false,
}) {
  if (windows) {
    final records = [
      for (final definition in definitions)
        _windowsRecordStart(definition) +
            _buildWindowsProbeBody(definition) +
            _windowsRecordEnd,
    ];
    // Cap concurrent PowerShell child processes by host CPU count (2..8) so
    // low-core VMs do not push `--version` probes past the 5s per-CLI timeout.
    return buildCompactWindowsPowerShellCommand(
      '$powerShellProfilePathPreamble'
      '${_windowsHostEnvironmentProbe()}'
      '${_windowsParallelRecords(records, maxRunspacesExpr: '[Math]::Min(8,[Math]::Max(2,[Environment]::ProcessorCount))')}',
    );
  }

  final command = StringBuffer(
    _posixVersionRunner(versionTimeoutSeconds: versionTimeoutSeconds),
  );
  if (resolvedPath == null) {
    // Only emit the PATH marker when PATH has no CR or LF so a legal multiline
    // PATH is never truncated and cached incompletely.
    command.write(
      r'__fl_nl=$(printf "\n_"); __fl_nl=${__fl_nl%_}; '
      r'__fl_cr=$(printf "\r"); '
      r'case "$PATH" in *"$__fl_nl"*|*"$__fl_cr"*) ;; '
      '*) printf ${shellEscapePosix('$_envPathMarker%s\\n')} "\$PATH";; esac; ',
    );
  }
  command.write(_posixHostEnvironmentProbe());
  if (definitions.length <= 1) {
    for (final definition in definitions) {
      command
        ..write('printf ${shellEscapePosix('$_runtimeMarker%s\\n')} ')
        ..write('${shellEscapePosix(definition.id)}; ')
        ..write(
          _buildPosixProbeBody(
            definition,
            preferVersionCommand: preferVersionCommand,
          ),
        )
        ..write('; printf ${shellEscapePosix('$_runtimeEndMarker\\n')}; ');
    }
    return '${_posixPathPrefix(resolvedPath)}sh -c ${shellEscapePosix(command.toString())}';
  }
  command
    ..write(
      r'__fl_probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/monkeyssh-agent.XXXXXX") || exit 1; ',
    )
    ..write('{ ');
  for (var index = 0; index < definitions.length; index += 1) {
    final definition = definitions[index];
    command
      ..write('( ( printf ${shellEscapePosix('$_runtimeMarker%s\\n')} ')
      ..write('${shellEscapePosix(definition.id)}; ')
      ..write(
        _buildPosixProbeBody(
          definition,
          preferVersionCommand: preferVersionCommand,
        ),
      )
      ..write('; printf ${shellEscapePosix('$_runtimeEndMarker\\n')}; ) ')
      ..write('> "\$__fl_probe_dir/$index" 2>&1; ')
      ..write('printf "$index\\n" ) & ');
  }
  command.write(
    'wait 2>/dev/null || true; } | '
    'while IFS= read -r __fl_idx; do '
    r'case "$__fl_idx" in ""|*[!0-9]*) continue;; esac; '
    r'[ -f "$__fl_probe_dir/$__fl_idx" ] && cat -- "$__fl_probe_dir/$__fl_idx"; '
    'done; '
    r'rm -rf -- "$__fl_probe_dir"; ',
  );
  return '${_posixPathPrefix(resolvedPath)}sh -c ${shellEscapePosix(command.toString())}';
}

/// Builds one remote command for package ownership and upstream versions.
///
/// When [includeLatestIds] is provided, only definitions whose IDs are in
/// [includeLatestIds] execute remote latest-version lookups; all other
/// definitions perform host-local package ownership detection only.
String buildAgentMetadataProbeCommand(
  List<AgentRuntimeDefinition> definitions, {
  required bool windows,
  String? resolvedPath,
  Set<String>? includeLatestIds,
}) {
  bool needsLatest(AgentRuntimeDefinition definition) =>
      includeLatestIds == null || includeLatestIds.contains(definition.id);
  final hasNpm = definitions.any(
    (definition) =>
        definition.registry == AgentPackageRegistry.npm &&
        definition.packageName != null,
  );
  final hasPipx = definitions.any(
    (definition) =>
        definition.registry == AgentPackageRegistry.pipx &&
        definition.packageName != null,
  );
  final hasNpmLatest = definitions.any(
    (definition) =>
        needsLatest(definition) &&
        definition.registry == AgentPackageRegistry.npm &&
        definition.packageName != null &&
        definition.officialVersionLookup == null,
  );

  if (windows) {
    // Keep `$__flNpmGlobal =` at the top even for empty lists (cleanup tests
    // slice up to it), while avoiding spawning npm/pipx unless needed.
    final body =
        StringBuffer('$powerShellProfilePathPreamble$_windowsVersionRunner')
          ..write(r'$__flNpmGlobal = $null; $__flPipxGlobal = $null; ')
          ..write(r'$__flNpmDirs = @(); $__flCustomNpmReg = $false; ')
          ..write(
            'try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}; ',
          );
    if (hasNpm || hasNpmLatest) {
      // Collect effective npmrc files (including `<prefix>\etc\npmrc`) and
      // detect config overrides once so both global package lookup and
      // registry selection honor npm configuration.
      body.write(_windowsNpmConfigDiscoveryPreamble());
    }
    if (hasNpm) {
      // Locate npm's global node_modules directly (<5ms) before falling back
      // to `npm list -g --depth=0` (~1.5-3s).
      body.write(
        r'if (!$__flNpmOverride) { '
        r'if ($__flNpmPrefix) { '
        r'if (!$__flNpmPrefixUnresolved) { '
        r'$__flPrefNm = Join-Path $__flNpmPrefix "node_modules"; '
        r'if (Test-Path -LiteralPath $__flPrefNm -PathType Container -ErrorAction SilentlyContinue) { $__flNpmDirs = @($__flPrefNm) } } } '
        'else { '
        r'if ($__flNpmBinDir) { '
        r'$__flAppNpm = if ($env:APPDATA) { Join-Path $env:APPDATA "npm\node_modules" } else { $null }; '
        r'$__flDirNpm = Join-Path $__flNpmBinDir "node_modules"; '
        r'if ($__flAppNpm -and (Test-Path -LiteralPath $__flAppNpm -PathType Container -ErrorAction SilentlyContinue)) { $__flNpmDirs += $__flAppNpm }; '
        r'if ((Test-Path -LiteralPath (Join-Path $__flDirNpm "npm") -PathType Container -ErrorAction SilentlyContinue) -and ($__flNpmDirs -notcontains $__flDirNpm)) { $__flNpmDirs += $__flDirNpm } } } }; '
        r'''if ($__flNpmDirs.Count -eq 0) { $__flNpmGlobal = Invoke-AgentProbe '& npm list -g --depth=0 2>$null' }; ''',
      );
    }
    if (hasNpmLatest) {
      body.write(_windowsCustomNpmRegistryCheck());
    }
    if (hasPipx) {
      body.write(
        r"$__flPipxGlobal = Invoke-AgentProbe '& pipx list --short 2>$null';",
      );
    }
    final records = <String>[];
    final preamble = body.toString();
    for (final definition in definitions) {
      body.clear();
      final package = definition.packageName;
      body
        ..write(
          r'[void]$__flOut.AppendLine('
          '${powerShellSingleQuote('$_runtimeMarker${definition.id}')});',
        )
        ..write(r'$__flLatest=$null;$__flInstalled=$null;');
      final layout = definition.installerLayout;
      if (layout != null) {
        body.write(_windowsInstallerLayoutSource(definition, layout));
      }
      final official = needsLatest(definition)
          ? _fallbackVersionLookup(definition, windows: true)
          : null;
      String? httpLookup;
      if (official != null) {
        final pattern = official.pattern.replaceAll('[[:space:]]', r'\s');
        var uri = powerShellSingleQuote(official.url);
        final suffixSetup = definition.latestVersionUrlPlatformSuffix
            ? r'$__flArch = $env:PROCESSOR_ARCHITECTURE.ToLower();'
                  r'if($env:PROCESSOR_ARCHITEW6432){$__flArch = $env:PROCESSOR_ARCHITEW6432.ToLower()};'
            : '';
        if (definition.latestVersionUrlPlatformSuffix) {
          uri = "($uri + 'windows_' + \$__flArch + '.json')";
        }
        httpLookup =
            'if([string]::IsNullOrWhiteSpace(\$__flLatest)){$suffixSetup try{'
            '\$__flRelease=(Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri $uri -ErrorAction Stop).Content;'
            'if(\$__flRelease -match ${powerShellSingleQuote(pattern)}){\$__flLatest=\$Matches[0]}'
            '}catch{}};';
      }
      if (package != null && definition.registry == AgentPackageRegistry.npm) {
        final needle = powerShellSingleQuote('$package@');
        final relPkg = powerShellSingleQuote(package.replaceAll('/', r'\'));
        final quotedPkg = powerShellSingleQuote(package);
        body.write(
          '${layout == null ? r'$__flManaged=$false;' : ''}'
          r'if(!$__flManaged){'
          r'if($__flNpmDirs.Count -gt 0){'
          'foreach(\$__flNmDir in \$__flNpmDirs){'
          '\$__flPj=Join-Path (Join-Path \$__flNmDir $relPkg) \'package.json\';'
          r'if(Test-Path -LiteralPath $__flPj -PathType Leaf){'
          'try{\$__flPkg=Get-Content -LiteralPath \$__flPj -Raw | ConvertFrom-Json;'
          'if(\$__flPkg.name -eq $quotedPkg -and \$__flPkg.version -is [string] -and \$__flPkg.version){'
          '[void]\$__flOut.AppendLine(${powerShellSingleQuote('$_sourceMarker npm global')});'
          r'$__flInstalled=$__flPkg.version;break}}catch{}}}}'
          'else{'
          '\$__flNeedle=$needle;'
          r'$__flLine=($__flNpmGlobal -split "`n" | Where-Object { $_.Contains($__flNeedle) } | Select-Object -First 1);'
          r'if($null -ne $__flLine){'
          '[void]\$__flOut.AppendLine(${powerShellSingleQuote('$_sourceMarker npm global')});'
          r'$__flInstalled=$__flLine.Substring($__flLine.IndexOf($__flNeedle)+$__flNeedle.Length).Split(" ")[0]}}};',
        );
        if (needsLatest(definition)) {
          if (definition.officialVersionLookup == null) {
            final npmView =
                '\$__flLatest=Invoke-AgentProbe ${powerShellSingleQuote('& npm view ${powerShellSingleQuote(package)} version --fetch-retries=0 --fetch-timeout=2500 2>\$null; exit \$LASTEXITCODE')};';
            // Prefer direct registry HTTP only when default public npm settings
            // are active. When a custom registry/tag/proxy is configured, query
            // `npm view` only and never leak package names to public npmjs.org.
            body.write(
              'if(\$__flCustomNpmReg){$npmView}'
              'else{${httpLookup ?? ''}if([string]::IsNullOrWhiteSpace(\$__flLatest)){$npmView}};',
            );
          } else if (httpLookup != null) {
            body.write(httpLookup);
          }
        }
      } else if (package != null &&
          definition.registry == AgentPackageRegistry.pipx) {
        final needle = powerShellSingleQuote(package);
        body.write(
          '\$__flNeedle=$needle;'
          r'$__flLine=($__flPipxGlobal -split "`n" | Where-Object { $_.Contains($__flNeedle) } | Select-Object -First 1);'
          r'if($null -ne $__flLine){'
          '[void]\$__flOut.AppendLine(${powerShellSingleQuote('$_sourceMarker pipx')});'
          r'$__flInstalled=($__flLine.Trim() -split "\s+")[1]};',
        );
        if (needsLatest(definition) &&
            definition.officialVersionLookup == null) {
          body.write(
            '\$__flLatest=Invoke-AgentProbe ${powerShellSingleQuote('& py -m pip index versions ${powerShellSingleQuote(package)} --retries 0 --timeout 3 2>\$null; exit \$LASTEXITCODE')};',
          );
        }
        if (httpLookup != null) body.write(httpLookup);
      } else if (httpLookup != null) {
        body.write(httpLookup);
      }
      body
        ..write(
          'if(\$null -ne \$__flInstalled){[void]\$__flOut.AppendLine('
          '${powerShellSingleQuote(_installedMarker)} + \$__flInstalled)};',
        )
        ..write(
          'if(\$null -ne \$__flLatest){[void]\$__flOut.AppendLine('
          '${powerShellSingleQuote(_latestMarker)} + \$__flLatest)};',
        )
        ..write(
          r'[void]$__flOut.AppendLine('
          '${powerShellSingleQuote(_runtimeEndMarker)});',
        );
      records.add(body.toString());
    }
    return buildCompactWindowsPowerShellCommand(
      '$preamble'
      r'$__flMetaRs = if ($__flCustomNpmReg) { 4 } else { 12 }; '
      '${_windowsParallelRecords(records, maxRunspacesExpr: r'$__flMetaRs')}',
    );
  }

  final command =
      StringBuffer(
          '${_posixPathPrefix(resolvedPath)}\n${_posixVersionRunner()}',
        )
        ..write(
          r'__fl_meta_dir=$(mktemp -d "${TMPDIR:-/tmp}/monkeyssh-meta.XXXXXX") || exit 1; ',
        )
        ..write(
          '__fl_npm_dirs=; __fl_npm_fast=; __fl_custom_npm_reg=; __fl_have_curl=; '
          'command -v curl >/dev/null 2>&1 && __fl_have_curl=1; ',
        );
  if (hasNpm || hasNpmLatest) {
    command.write(
      r'__fl_npm_bin=$(command -v npm 2>/dev/null || true); '
      r'__fl_npm_p=; [ -n "$__fl_npm_bin" ] && __fl_npm_p="${__fl_npm_bin%/bin/*}"; '
      '__fl_npm_override=; '
      r'[ -n "${NPM_CONFIG_USERCONFIG:-}${npm_config_userconfig:-}${NPM_CONFIG_GLOBALCONFIG:-}${npm_config_globalconfig:-}" ] && __fl_npm_override=1; ',
    );
  }
  if (hasNpm) {
    // Resolve npm's global node_modules directory in <1ms and read top-level
    // package.json versions in one Node call run in parallel with curl, falling
    // back to `npm list -g --depth=0` whenever config overrides or non-standard
    // layouts are present.
    final npmPairs = [
      for (final definition in definitions)
        if (definition.registry == AgentPackageRegistry.npm &&
            definition.packageName != null)
          shellEscapePosix('${definition.id}=${definition.packageName!}'),
    ].join(' ');
    command.write(
      r'__fl_npm_prefix="${NPM_CONFIG_PREFIX:-${npm_config_prefix:-}}"; '
      r'if [ -z "$__fl_npm_override" ]; then '
      r'if [ -z "$__fl_npm_prefix" ]; then '
      r'for __fl_rc_file in "$HOME/.npmrc" ${__fl_npm_p:+"$__fl_npm_p/etc/npmrc"} /etc/npmrc; do '
      r'[ -r "$__fl_rc_file" ] || continue; '
      '__fl_npm_prefix=\$(sed -nE ${shellEscapePosix(r'''s/^[[:space:]]*prefix[[:space:]]*=[[:space:]]*["']?([^"']+)["']?[[:space:]]*$/\1/p''')} "\$__fl_rc_file" 2>/dev/null | head -n 1 | sed ${shellEscapePosix(r's/[[:space:]]*$//')}); '
      r'[ -n "$__fl_npm_prefix" ] && break; '
      'done; fi; '
      r'if [ -n "$__fl_npm_prefix" ]; then '
      // Escape tilde in parameter removal so bash/dash/zsh strip literal `~/`.
      r'case "$__fl_npm_prefix" in '
      r'"~") __fl_npm_prefix="$HOME";; '
      r'"~/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\~/}";; '
      r'''"\${HOME}/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\$\{HOME\}/}";; '''
      r'''"\$HOME/"*) __fl_npm_prefix="$HOME/${__fl_npm_prefix#\$HOME/}";; '''
      'esac; '
      r'case "$__fl_npm_prefix" in *\$*) __fl_custom_npm_reg=1;; *) '
      r'[ -d "$__fl_npm_prefix/lib/node_modules" ] && __fl_npm_dirs="$__fl_npm_prefix/lib/node_modules";; '
      'esac; '
      'elif [ -n "\$__fl_npm_p" ] && [ -d "\$__fl_npm_p/lib/node_modules/npm" ]; then '
      r'__fl_npm_dirs="$__fl_npm_p/lib/node_modules"; '
      r'if [ "$__fl_npm_p" = "/usr" ] && [ -d "/usr/local/lib/node_modules" ]; then '
      r'__fl_npm_dirs="/usr/local/lib/node_modules:$__fl_npm_dirs"; '
      'fi; fi; fi; '
      r'if [ -n "$__fl_npm_dirs" ] && command -v node >/dev/null 2>&1; then '
      '__fl_npm_fast=1; '
      '__fl_agent_version node -e ${shellEscapePosix(_npmPackageVersionsScript)} "\$__fl_npm_dirs" $npmPairs > "\$__fl_meta_dir/npm_fast" 2>/dev/null & '
      'else '
      r'__fl_agent_version npm list -g --depth=0 > "$__fl_meta_dir/npm" 2>/dev/null & '
      'fi; ',
    );
  }
  if (hasNpmLatest) {
    command.write(
      r'[ -n "$__fl_npm_override" ] && __fl_custom_npm_reg=1; '
      r'[ -n "${NPM_CONFIG_TAG:-}${npm_config_tag:-}${NPM_CONFIG_PROXY:-}${npm_config_proxy:-}${NPM_CONFIG_HTTPS_PROXY:-}${npm_config_https_proxy:-}" ] && __fl_custom_npm_reg=1; '
      r'case "${NPM_CONFIG_REGISTRY:-${npm_config_registry:-}}" in '
      '""|https://registry.npmjs.org|https://registry.npmjs.org/|http://registry.npmjs.org|http://registry.npmjs.org/) ;; '
      '*) __fl_custom_npm_reg=1 ;; esac; '
      'if [ -z "\$__fl_custom_npm_reg" ] && env 2>/dev/null | grep -Eiq ${shellEscapePosix('^npm_config_@[^=]*registry=')}; then '
      '__fl_custom_npm_reg=1; fi; '
      r'if [ -z "$__fl_custom_npm_reg" ]; then '
      r'for __fl_rc_file in "$HOME/.npmrc" ${__fl_npm_prefix:+"$__fl_npm_prefix/etc/npmrc"} ${__fl_npm_p:+"$__fl_npm_p/etc/npmrc"} /etc/npmrc; do '
      r'[ -r "$__fl_rc_file" ] || continue; '
      'if grep -E ${shellEscapePosix('^[[:space:]]*(@[^:]+:)?registry[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null | grep -Eivq ${shellEscapePosix(r'''^[[:space:]]*(@[^:]+:)?registry[[:space:]]*=[[:space:]]*["']?https?://registry\.npmjs\.org/?["']?[[:space:]]*$''')}; then '
      '__fl_custom_npm_reg=1; break; fi; '
      'if grep -Eiq ${shellEscapePosix('^[[:space:]]*(proxy|https-proxy)[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null; then '
      '__fl_custom_npm_reg=1; break; fi; '
      'if grep -E ${shellEscapePosix('^[[:space:]]*tag[[:space:]]*=')} "\$__fl_rc_file" 2>/dev/null | grep -Eivq ${shellEscapePosix(r'''^[[:space:]]*tag[[:space:]]*=[[:space:]]*["']?latest["']?[[:space:]]*$''')}; then '
      '__fl_custom_npm_reg=1; break; fi; '
      'done; fi; ',
    );
  }
  if (hasPipx) {
    command.write(
      r'__fl_agent_version pipx list --short > "$__fl_meta_dir/pipx" 2>/dev/null & ',
    );
  }
  // Launch all upstream latest-version requests in parallel with any package
  // ownership reads; throttle in waves of 4 when using `npm view` (custom
  // registry or no curl).
  var latestLaunched = 0;
  for (final (index, definition) in definitions.indexed) {
    if (!needsLatest(definition)) continue;
    final package = definition.packageName;
    final official = _fallbackVersionLookup(definition, windows: false);
    String? curlSnippet;
    if (official != null) {
      final buf = StringBuffer();
      var uri = shellEscapePosix(official.url);
      if (definition.latestVersionUrlPlatformSuffix) {
        buf.write(
          r'__fl_os=$(uname -s | tr "[:upper:]" "[:lower:]"); '
          r'__fl_arch=$(uname -m); '
          r'case "$__fl_arch" in x86_64) __fl_arch=amd64;; aarch64) __fl_arch=arm64;; esac; '
          r'__fl_platform="$__fl_os"_"$__fl_arch"; '
          r'if [ "$__fl_os" = linux ] && ldd --version 2>&1 | grep -qi musl; then __fl_platform="${__fl_platform}_musl"; fi; ',
        );
        uri = '$uri"\$__fl_platform.json"';
      }
      buf.write(
        '__fl_latest=\$(curl -fsSL --max-time 5 $uri 2>/dev/null | '
        'grep -Eo ${shellEscapePosix(official.pattern)} | head -n 1); ',
      );
      curlSnippet = buf.toString();
    }
    command.write('( __fl_latest=; ');
    if (package != null &&
        definition.registry == AgentPackageRegistry.npm &&
        definition.officialVersionLookup == null) {
      final npmView =
          '__fl_latest=\$(__fl_agent_version npm view ${shellEscapePosix(package)} version '
          '--fetch-retries=0 --fetch-timeout=2500 2>/dev/null | head -n 1); ';
      // When custom npm config (registry, tag, proxy) is active, query `npm
      // view` only so private mirrors are never bypassed for public npmjs.org.
      command.write(
        'if [ -n "\$__fl_custom_npm_reg" ]; then $npmView'
        'else '
        '${curlSnippet ?? ''}'
        'if [ -z "\$__fl_latest" ]; then $npmView fi; '
        'fi; ',
      );
    } else if (package != null &&
        definition.registry == AgentPackageRegistry.pipx &&
        definition.officialVersionLookup == null) {
      command.write(
        '__fl_latest=\$(__fl_agent_version python3 -m pip index versions ${shellEscapePosix(package)} 2>/dev/null | head -n 1); ',
      );
      if (curlSnippet != null) {
        command.write('if [ -z "\$__fl_latest" ]; then $curlSnippet fi; ');
      }
    } else if (curlSnippet != null) {
      command.write(curlSnippet);
    }
    command.write(
      '[ -n "\$__fl_latest" ] && printf ${shellEscapePosix(r'%s\n')} "\$__fl_latest"; '
      ') > "\$__fl_meta_dir/latest.$index" 2>/dev/null & ',
    );
    latestLaunched += 1;
    if (latestLaunched % 4 == 0) {
      command.write(
        r'if [ -n "$__fl_custom_npm_reg" ] || [ -z "$__fl_have_curl" ]; then wait; fi; ',
      );
    }
  }
  command.write('wait; ');
  if (hasNpm) {
    command.write(
      r'__fl_npm_global=; [ -f "$__fl_meta_dir/npm" ] && __fl_npm_global=$(cat "$__fl_meta_dir/npm"); '
      r'__fl_npm_fast_out=; [ -f "$__fl_meta_dir/npm_fast" ] && __fl_npm_fast_out=$(cat "$__fl_meta_dir/npm_fast"); ',
    );
  }
  if (hasPipx) {
    command.write(
      r'__fl_pipx_global=; [ -f "$__fl_meta_dir/pipx" ] && __fl_pipx_global=$(cat "$__fl_meta_dir/pipx"); ',
    );
  }
  for (final (index, definition) in definitions.indexed) {
    final package = definition.packageName;
    final formula = definition.homebrewFormula;
    command
      ..write('printf ${shellEscapePosix('$_runtimeMarker%s\\n')} ')
      ..write('${shellEscapePosix(definition.id)}; ')
      ..write('__fl_source=; __fl_installed=; __fl_line=; ');
    if (definition.installerLayout case final layout?) {
      command.write(_posixInstallerLayoutSource(definition, layout));
    }
    if (formula != null) {
      // A Homebrew formula or cask owns the copy only when the running
      // executable resolves into its Cellar keg or Caskroom directory (Muse
      // ships as a cask). Extracting the version from that path avoids a
      // ~2s `brew list --versions` invocation.
      final quotedFormula = shellEscapePosix(formula);
      command.write(
        'if [ -z "\$__fl_source" ] && command -v brew >/dev/null 2>&1; then '
        '${_posixResolvedLauncher(definition)}'
        'case "\$__fl_launcher" in '
        '*/Cellar/$quotedFormula/*) '
        '__fl_source=${shellEscapePosix('Homebrew')}; '
        '__fl_after=\u0024{__fl_launcher#*/Cellar/$quotedFormula/}; '
        '__fl_installed=\u0024{__fl_after%%/*};; '
        '*/Caskroom/$quotedFormula/*) '
        '__fl_source=${shellEscapePosix('Homebrew')}; '
        '__fl_after=\u0024{__fl_launcher#*/Caskroom/$quotedFormula/}; '
        '__fl_installed=\u0024{__fl_after%%/*};; '
        'esac; fi; ',
      );
    }
    if (package != null && definition.registry == AgentPackageRegistry.npm) {
      command.write(
        'if [ -z "\$__fl_source" ]; then '
        'if [ -n "\$__fl_npm_fast" ]; then '
        '__fl_line=\$(printf ${shellEscapePosix(r'%s\n')} "\$__fl_npm_fast_out" | '
        'grep -F -- ${shellEscapePosix('${definition.id}=')} | head -n 1); '
        'if [ -n "\$__fl_line" ]; then '
        '__fl_source=${shellEscapePosix('npm global')}; '
        '__fl_installed=\u0024{__fl_line#*=}; '
        'fi; '
        'else '
        '__fl_line=\$(printf ${shellEscapePosix(r'%s\n')} "\$__fl_npm_global" | '
        'grep -F -- ${shellEscapePosix('$package@')} | head -n 1); '
        'if [ -n "\$__fl_line" ]; then '
        '__fl_source=${shellEscapePosix('npm global')}; '
        '__fl_prefix=${shellEscapePosix('$package@')}; '
        '__fl_installed=\u0024{__fl_line##*"\$__fl_prefix"}; '
        '__fl_installed=\u0024{__fl_installed%% *}; '
        'fi; fi; fi; ',
      );
    } else if (package != null &&
        definition.registry == AgentPackageRegistry.pipx) {
      command.write(
        'if [ -z "\$__fl_source" ]; then '
        '__fl_line=\$(printf ${shellEscapePosix(r'%s\n')} "\$__fl_pipx_global" | '
        'grep -F -- ${shellEscapePosix(package)} | head -n 1); '
        'if [ -n "\$__fl_line" ]; then '
        '__fl_source=${shellEscapePosix('pipx')}; '
        '__fl_installed=\$(printf ${shellEscapePosix(r'%s\n')} "\$__fl_line" | awk ${shellEscapePosix('{print \u00242}')}); '
        'fi; fi; ',
      );
    }
    command
      ..write(
        needsLatest(definition)
            ? '__fl_latest=\$(cat "\$__fl_meta_dir/latest.$index" 2>/dev/null); '
            : '__fl_latest=; ',
      )
      ..write(
        '[ -n "\$__fl_source" ] && printf ${shellEscapePosix('$_sourceMarker%s\\n')} "\$__fl_source"; ',
      )
      ..write(
        '[ -n "\$__fl_installed" ] && printf ${shellEscapePosix('$_installedMarker%s\\n')} "\$__fl_installed"; ',
      )
      ..write(
        '[ -n "\$__fl_latest" ] && printf ${shellEscapePosix('$_latestMarker%s\\n')} "\$__fl_latest"; ',
      )
      ..write('printf ${shellEscapePosix('$_runtimeEndMarker\\n')}; ');
  }
  command.write(r'rm -rf "$__fl_meta_dir"; ');
  return command.toString();
}

bool _isRejectedProbeSnapshot(
  AgentRuntimeDefinition definition,
  AgentProbeSnapshot snapshot,
) {
  final path = snapshot.executablePath;
  if (path != null && definition.rejectedResolvedPathSubstrings.isNotEmpty) {
    final normalizedPath = path.toLowerCase();
    for (final substring in definition.rejectedResolvedPathSubstrings) {
      if (normalizedPath.contains(substring.toLowerCase())) {
        return true;
      }
    }
  }
  final versionPattern = definition.rejectedVersionOutputPattern;
  final versionOutput = snapshot.versionOutput?.trim();
  if (versionPattern != null &&
      versionOutput != null &&
      versionOutput.isNotEmpty &&
      versionPattern.hasMatch(versionOutput)) {
    return true;
  }
  return false;
}

String _windowsCandidateResolution(AgentRuntimeDefinition definition) {
  if (definition.rejectedResolvedPathSubstrings.isEmpty) {
    return r'$__flCommand=Get-Command $__flName -ErrorAction SilentlyContinue | Select-Object -First 1;'
        r'if($null -eq $__flCommand){continue};';
  }
  final needles = definition.rejectedResolvedPathSubstrings
      .map(powerShellSingleQuote)
      .join(',');
  return r'$__flCommand=$null;'
      r'foreach($__flCand in @(Get-Command -Name $__flName -All -CommandType Application,ExternalScript -ErrorAction SilentlyContinue)){'
      r'if($null -eq $__flCand){continue};'
      r'$__flProbePath=$__flCand.Source;'
      r'if([string]::IsNullOrWhiteSpace($__flProbePath)){continue};'
      r'try{$__flCur=[IO.Path]::GetFullPath($__flProbePath);'
      r'for($__flHop=0;$__flHop -lt 16;$__flHop++){'
      r'$__flIt=Get-Item -LiteralPath $__flCur -Force;'
      r"if($__flIt.LinkType -ne 'SymbolicLink'){break};"
      r'$__flTg=@($__flIt.Target)[0];if(-not $__flTg){break};'
      r'$__flCur=[IO.Path]::GetFullPath([IO.Path]::Combine((Split-Path $__flCur -Parent),$__flTg))};'
      r'$__flProbePath=$__flProbePath + "|" + $__flCur}catch{};'
      r'$__flSkip=$false;'
      'foreach(\$__flBad in @($needles)){'
      r'if($__flProbePath.IndexOf($__flBad,[StringComparison]::OrdinalIgnoreCase) -ge 0){$__flSkip=$true;break}};'
      r'if($__flSkip){continue};'
      r'$__flCommand=$__flCand;break};'
      r'if($null -eq $__flCommand){continue};';
}

String _posixCandidateResolution(AgentRuntimeDefinition definition) {
  final posixPatterns = definition.rejectedResolvedPathSubstrings
      .where((entry) => !entry.contains(r'\'))
      .map((entry) => '*$entry*')
      .toList(growable: false);
  if (posixPatterns.isEmpty) {
    return r'resolved=$(command -v "$candidate" 2>/dev/null || true); '
        r'[ -z "$resolved" ] && continue; ';
  }
  final casePatterns = posixPatterns.join('|');
  return 'resolved=; '
      r'if [ -n "$PATH" ]; then '
      r'__fl_dirs="$PATH:"; '
      r'while [ -n "$__fl_dirs" ]; do '
      r'__fl_dir=${__fl_dirs%%:*}; __fl_dirs=${__fl_dirs#*:}; '
      r'[ -z "$__fl_dir" ] && __fl_dir=.; '
      r'__fl_cand="${__fl_dir%/}/$candidate"; '
      r'[ -f "$__fl_cand" ] && [ -x "$__fl_cand" ] || continue; '
      r'__fl_real="$__fl_cand"; __fl_hops=0; '
      r'while [ -L "$__fl_real" ] && [ "$__fl_hops" -lt 16 ]; do '
      r'__fl_link=$(readlink "$__fl_real" 2>/dev/null) || break; '
      r'case "$__fl_link" in /*) __fl_real="$__fl_link";; *) __fl_real="${__fl_real%/*}/$__fl_link";; esac; '
      r'__fl_hops=$((__fl_hops + 1)); done; '
      'case "\$__fl_cand:\$__fl_real" in $casePatterns) continue;; esac; '
      r'resolved="$__fl_cand"; break; '
      'done; fi; '
      r'[ -z "$resolved" ] && continue; ';
}

String _buildWindowsProbeBody(AgentRuntimeDefinition definition) {
  final quotedNames = definition.executableNames
      .map(powerShellSingleQuote)
      .join(',');
  return [
    '\$__flNames=@($quotedNames);',
    r'foreach($__flName in $__flNames){',
    _windowsCandidateResolution(definition),
    '[void]\$__flOut.AppendLine(${powerShellSingleQuote(_pathMarker)} + \$__flCommand.Source);',
    if (definition.kind == AgentRuntimeKind.cli) ...[
      r'''$__flScript = '& ' + (ConvertTo-AgentLiteral $__flCommand.Source) + ' ' ''',
      '+ ${powerShellSingleQuote(definition.versionArguments.map(powerShellSingleQuote).join(' '))} + ${powerShellSingleQuote(r'; exit $LASTEXITCODE')};',
      if (definition.versionEnvironment.isNotEmpty)
        '\$__flScript = ${powerShellSingleQuote(_powerShellEnvironment(definition.versionEnvironment))} + \$__flScript;',
      r'$__flVersion = Invoke-AgentProbe $__flScript;',
      'if(\$__flVersion){[void]\$__flOut.AppendLine(${powerShellSingleQuote(_versionMarker)} + ((\$__flVersion -split "`r?`n" | Select-Object -First 4) -join " "))}',
      'elseif(\$__flProbeFailure -match ${powerShellSingleQuote(_skippedPostinstallPattern)}){[void]\$__flOut.AppendLine(${powerShellSingleQuote(_repairMarker)})};',
    ] else if (definition.packageName != null &&
        definition.registry == AgentPackageRegistry.npm) ...[
      // Read the package.json behind the launcher directly in PowerShell to
      // avoid spawning a child PowerShell + Node process per ACP adapter.
      r'$__flVersion=$null;try{$__flCur=[IO.Path]::GetFullPath($__flCommand.Source);',
      r'for($__flHop=0;$__flHop -lt 16;$__flHop++){$__flIt=Get-Item -LiteralPath $__flCur -Force;',
      r"if($__flIt.LinkType -ne 'SymbolicLink'){break};",
      r'$__flTg=@($__flIt.Target)[0];if(-not $__flTg){break};',
      r'$__flCur=[IO.Path]::GetFullPath([IO.Path]::Combine((Split-Path $__flCur -Parent),$__flTg))};',
      r'$__flDir=Split-Path $__flCur -Parent;',
      '\$__flPkgName=${powerShellSingleQuote(definition.packageName!)};',
      '\$__flRelPkg=${powerShellSingleQuote(definition.packageName!.replaceAll('/', r'\'))};',
      r'while($__flDir){',
      r'foreach($__flRoot in @($__flDir,(Join-Path (Join-Path $__flDir "node_modules") $__flRelPkg))){',
      r'$__flPj=Join-Path $__flRoot "package.json";',
      r'if(Test-Path -LiteralPath $__flPj -PathType Leaf){',
      r'try{$__flPk=Get-Content -LiteralPath $__flPj -Raw | ConvertFrom-Json;',
      r'if($__flPk.name -eq $__flPkgName -and $__flPk.version -is [string] -and $__flPk.version){$__flVersion=$__flPk.version;break}}catch{}}};',
      r'if($__flVersion){break};$__flParent=Split-Path $__flDir -Parent;if($__flParent -eq $__flDir){break};$__flDir=$__flParent}}catch{};',
      '''if(!\$__flVersion){\$__flScript = ${powerShellSingleQuote('& node -e ${powerShellSingleQuote(_agentPackageVersionScript)} ')} + (ConvertTo-AgentLiteral \$__flCommand.Source) + ${powerShellSingleQuote(' ${powerShellSingleQuote(definition.packageName!)}; exit \$LASTEXITCODE')};\$__flVersion = Invoke-AgentProbe \$__flScript};''',
      'if(\$__flVersion){[void]\$__flOut.AppendLine(${powerShellSingleQuote(_versionMarker)} + \$__flVersion.Trim())};',
    ],
    'break}',
  ].join();
}

String _buildPosixProbeBody(
  AgentRuntimeDefinition definition, {
  bool preferVersionCommand = false,
}) {
  final candidates = definition.executableNames.map(shellEscapePosix).join(' ');
  final versionArguments = definition.versionArguments
      .map(shellEscapePosix)
      .join(' ');
  final versionEnvironment = definition.versionEnvironment.isEmpty
      ? ''
      : 'env ${_posixEnvironment(definition.versionEnvironment)}';
  final fallback = definition.posixVersionFallback ?? '';
  final versionProbe = definition.kind == AgentRuntimeKind.cli
      ? 'version_output=; '
            // On routine discovery, try any symlink-based version hint (Cursor)
            // before spawning the CLI. Post-install verification runs the
            // binary first so a broken executable cannot pass on symlink alone.
            '${preferVersionCommand ? '' : fallback}'
            'if [ -z "\$version_output" ]; then '
            '__fl_version_file=\$(mktemp "\u0024{TMPDIR:-/tmp}/monkeyssh-version.XXXXXX" 2>/dev/null || true); '
            'if [ -n "\$__fl_version_file" ]; then '
            'if __fl_agent_version $versionEnvironment"\$resolved" $versionArguments >"\$__fl_version_file" 2>&1; then '
            'version_output=\$(head -n 4 "\$__fl_version_file" | tr ${shellEscapePosix(r'\r\n')} ${shellEscapePosix('  ')}); '
            'elif grep -Eiq ${shellEscapePosix(_skippedPostinstallPattern)} "\$__fl_version_file"; then '
            'printf ${shellEscapePosix('$_repairMarker\n')}; '
            'fi; '
            'rm -f "\$__fl_version_file"; '
            'fi; fi; '
            '${preferVersionCommand ? fallback : ''}'
            'printf ${shellEscapePosix('$_versionMarker%s\\n')} "\$version_output"; '
      : definition.packageName != null &&
            definition.registry == AgentPackageRegistry.npm
      ? 'version_output=\$(__fl_agent_version node -e ${shellEscapePosix(_agentPackageVersionScript)} "\$resolved" ${shellEscapePosix(definition.packageName!)} 2>/dev/null); '
            'printf ${shellEscapePosix('$_versionMarker%s\\n')} "\$version_output"; '
      : '';
  final candidateResolution = _posixCandidateResolution(definition);
  return 'for candidate in $candidates; do '
      '$candidateResolution'
      'printf ${shellEscapePosix('$_pathMarker%s\\n')} "\$resolved"; '
      '$versionProbe'
      'break; done';
}

// The line Hermes's `--version` prints for the running copy.
final _installMethodPattern = RegExp(r'Install method: (\S+)');

/// Sources of a copy installed from [definition]'s retired registry: its
/// package manager, or plain pip, which pipx installs through.
Set<String> _retiredRegistrySources(AgentRuntimeDefinition definition) => {
  ?_registrySource(definition.registry),
  if (definition.registry == AgentPackageRegistry.pipx) 'pip',
};

/// The install source of the running copy when [definition]'s retired
/// registry installed it, or null (see
/// [AgentRuntimeDefinition.retiredRegistry]).
String? _retiredRegistrySource(
  AgentRuntimeDefinition definition, {
  required String source,
  required String? installed,
  required String? versionOutput,
}) {
  final retired = definition.retiredRegistry;
  final registrySource = _registrySource(definition.registry);
  if (retired == null || registrySource == null) return null;
  final method = _installMethodPattern
      .firstMatch(versionOutput ?? '')
      ?.group(1);
  if (method != null) {
    if (method != retired.installMethod) return null;
    // Without a pipx listing, a pip-installed copy came from pip itself.
    return source == registrySource ||
            definition.registry != AgentPackageRegistry.pipx
        ? registrySource
        : 'pip';
  }
  return source == registrySource &&
          installed != null &&
          compareAgentVersions(installed, retired.lastVersion) <= 0
      ? registrySource
      : null;
}

String _retiredRegistryMessage(
  AgentRuntimeDefinition definition,
  String source,
  String path,
) {
  final package = definition.packageName;
  final registryName = _registryDisplayName(definition.registry);
  final retired =
      '${definition.label} stopped publishing to $registryName at '
      '${definition.retiredRegistry!.lastVersion}, so this $source '
      'installation cannot update.';
  final reinstall = 're-check and install ${definition.label} again.';
  final uninstall = _registryUninstallCommand(
    definition.registry,
    package: package,
    source: source,
  );
  if (uninstall != null) {
    return '$retired Run `$uninstall` on the host (settings '
        'stay), then $reinstall';
  }
  final alternatives = _fallbackRegistryUninstallCommands(
    definition.registry,
    package: package,
    windows: path.contains(r'\'),
  );
  if (alternatives.isEmpty) {
    return '$retired Uninstall it on the host (settings stay), then $reinstall';
  }
  return '$retired Remove it with the tool that installed it, such as '
      '${alternatives.map((command) => '`$command`').join(' or ')} '
      '(settings stay), then $reinstall';
}

String _registryDisplayName(AgentPackageRegistry? registry) =>
    switch (registry) {
      AgentPackageRegistry.npm => 'npm',
      AgentPackageRegistry.pipx => 'PyPI',
      null => 'its package registry',
    };

String? _registryUninstallCommand(
  AgentPackageRegistry? registry, {
  required String? package,
  required String source,
}) {
  if (package == null) return null;
  return switch (registry) {
    AgentPackageRegistry.npm when source == 'npm global' =>
      'npm uninstall -g $package',
    AgentPackageRegistry.pipx when source == 'pipx' =>
      'pipx uninstall $package',
    _ => null,
  };
}

List<String> _fallbackRegistryUninstallCommands(
  AgentPackageRegistry? registry, {
  required String? package,
  required bool windows,
}) {
  if (package == null) return const [];
  return switch (registry) {
    AgentPackageRegistry.pipx => [
      '${windows ? 'py' : 'python3'} -m pip uninstall $package',
      'uv tool uninstall $package',
    ],
    AgentPackageRegistry.npm => ['npm uninstall -g $package'],
    null => const [],
  };
}

/// Install source the metadata probe reports for [registry]'s installations.
String? _registrySource(AgentPackageRegistry? registry) => switch (registry) {
  AgentPackageRegistry.npm => 'npm global',
  AgentPackageRegistry.pipx => 'pipx',
  null => null,
};

String _detectionSourceFromPath(String path) {
  final normalized = path.toLowerCase();
  if (normalized.contains('/.cargo/')) return 'Cargo';
  return 'PATH';
}

/// Sets `__fl_source` when the first of [definition]'s executables on PATH is
/// an installer-managed launcher (see
/// [AgentRuntimeDefinition.installerLayout]).
String _posixInstallerLayoutSource(
  AgentRuntimeDefinition definition,
  ({String marker, String source}) layout,
) =>
    '${_posixResolvedLauncher(definition)}'
    r'case "$__fl_launcher" in */bin/*) '
    'if [ -f "\${__fl_launcher%/bin/*}"${shellEscapePosix('/${layout.marker}')} ]; then '
    '__fl_source=${shellEscapePosix(layout.source)}; fi;; esac; ';

/// Sets `__fl_launcher` to the physical path of the first of [definition]'s
/// executables on PATH. Symlinks are followed by hand, as the launchers do,
/// because `readlink -f` is not portable; each hop takes the physical
/// directory, so a symlinked `bin` directory resolves too.
String _posixResolvedLauncher(AgentRuntimeDefinition definition) =>
    '__fl_launcher=; for __fl_name in '
    '${definition.executableNames.map(shellEscapePosix).join(' ')}; do '
    r'__fl_launcher=$(command -v "$__fl_name" 2>/dev/null) && break; done; '
    r'__fl_hops=0; while [ -n "$__fl_launcher" ] && [ "$__fl_hops" -lt 16 ]; do '
    r'__fl_dir=$(CDPATH= cd -P "${__fl_launcher%/*}" 2>/dev/null && pwd -P) || break; '
    r'__fl_launcher=$__fl_dir/${__fl_launcher##*/}; '
    r'[ -L "$__fl_launcher" ] || break; '
    r'__fl_link=$(readlink "$__fl_launcher") || break; '
    r'case "$__fl_link" in /*) __fl_launcher=$__fl_link;; '
    r'*) __fl_launcher=$__fl_dir/$__fl_link;; esac; '
    r'__fl_hops=$((__fl_hops + 1)); done; ';

/// PowerShell form of [_posixInstallerLayoutSource]: sets `$__flManaged` when
/// the first executable found, after following file symlinks, is
/// `<root>\bin\<name>` beside the marker.
String _windowsInstallerLayoutSource(
  AgentRuntimeDefinition definition,
  ({String marker, String source}) layout,
) =>
    '\$__flManaged=\$false;'
    'foreach(\$__flName in @(${definition.executableNames.map(powerShellSingleQuote).join(',')})){'
    r'$__flCommand=Get-Command $__flName -ErrorAction SilentlyContinue | Select-Object -First 1;'
    r'if($null -eq $__flCommand){continue};'
    r'try{$__flPath=[IO.Path]::GetFullPath($__flCommand.Source);'
    // PowerShell 5.1 returns Target as an array, 7 as a string.
    r'for($__flHop=0;$__flHop -lt 16;$__flHop++){'
    r'$__flItem=Get-Item -LiteralPath $__flPath -Force;'
    r"if($__flItem.LinkType -ne 'SymbolicLink'){break};"
    r'$__flTarget=@($__flItem.Target)[0];if(-not $__flTarget){break};'
    r'$__flPath=[IO.Path]::GetFullPath([IO.Path]::Combine((Split-Path $__flPath -Parent),$__flTarget))};'
    r'$__flBin=Split-Path $__flPath -Parent;'
    r"if((Split-Path $__flBin -Leaf) -eq 'bin'){"
    '\$__flManaged=Test-Path -LiteralPath (Join-Path (Split-Path \$__flBin -Parent) '
    '${powerShellSingleQuote(layout.marker.replaceAll('/', r'\'))})}}catch{};break};'
    'if(\$__flManaged){[void]\$__flOut.AppendLine('
    '${powerShellSingleQuote('$_sourceMarker${layout.source}')})};';

/// `K=V K2=V2 ` assignments for a POSIX command prefix. Keys are identifiers
/// and values plain tokens, so no quoting is needed.
String _posixEnvironment(Map<String, String> environment) =>
    environment.entries.map((entry) => '${entry.key}=${entry.value} ').join();

String _powerShellEnvironment(Map<String, String> environment) => environment
    .entries
    .map((entry) => '\$env:${entry.key}=${powerShellSingleQuote(entry.value)};')
    .join();

// Download completely before execution: a failed download must never run a
// partial installer or look successful because the receiving shell exited zero.
String _buildOfficialAgentInstallerCommand(
  AgentRuntimeDefinition definition,
  String url, {
  required bool windows,
}) {
  final environment = definition.installerEnvironment;
  if (windows) {
    return buildCompactWindowsPowerShellCommand(
      '$powerShellProfilePathPreamble'
      '${_powerShellEnvironment(environment)}'
      r"$ErrorActionPreference='Stop';"
      r"$__flFile=Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString()+'.ps1');"
      r'$__flCode=1;try {'
      'Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri ${powerShellSingleQuote(url)} -OutFile \$__flFile;'
      // Isolate installer exit/strict-mode changes and provide a real script path.
      r'& powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -File $__flFile;'
      r'$__flCode=$LASTEXITCODE;'
      r'} catch {[Console]::Error.WriteLine($_.Exception.Message)} '
      r'finally {Remove-Item -LiteralPath $__flFile -Force -ErrorAction SilentlyContinue};'
      r'exit $__flCode',
      plainTextOutput: true,
    );
  }
  final script =
      r'__fl_file=$(mktemp "${TMPDIR:-/tmp}/monkeyssh-install.XXXXXX") || exit 1; '
      'if curl -fLsS --connect-timeout 15 --max-time 60 ${shellEscapePosix(url)} -o "\$__fl_file"; then '
      '${definition.posixInstallerShell.name} '
      r'"$__fl_file"; __fl_code=$?; else __fl_code=$?; fi; '
      r'rm -f "$__fl_file"; exit "$__fl_code"';
  final run =
      '${_posixEnvironment(environment)}sh -c ${shellEscapePosix(script)}';
  // Probes add ~/.local/bin and ~/.opencode/bin. Installers that see these
  // temporary additions can skip configuring the user's actual shell.
  if (!definition.installerPicksBinFromPath) return '$_userPathPrefix$run';
  final targetBinary = definition.executableNames.first;
  // Debian and Ubuntu profiles add ~/.local/bin only once it exists, so it
  // exists while they are read and is removed again if nothing went in.
  return r'__fl_new_bin=; [ -d "$HOME/.local/bin" ] || '
      r'{ mkdir -p "$HOME/.local/bin" 2>/dev/null && __fl_new_bin=1; }; '
      '( $_userPathPrefix'
      // With neither a home bin directory on the user's PATH nor a Homebrew
      // bin the installer would take (writable, holding `brew` and no target
      // binary yet), it would use a directory no PATH lists, where the app
      // cannot find it either. ~/.local/bin is better then. `sh` splits PATH
      // the same way under every login shell.
      r"__fl_brew=$(sh -c 'IFS=:; for d in $PATH; do "
      r'[ -n "$d" ] && [ -x "$d/brew" ] && [ -w "$d" ] && '
      '[ ! -e "\$d/$targetBinary" ] && [ ! -L "\$d/$targetBinary" ] && { echo 1; break; }; '
      "done'); "
      r'[ -n "$__fl_brew" ] || export PATH="$PATH:$HOME/.local/bin"; '
      '$run ); __fl_code=\$?; '
      r'[ -z "$__fl_new_bin" ] || rmdir "$HOME/.local/bin" 2>/dev/null; '
      r'(exit "$__fl_code")';
}

/// Provider for [AgentManagementService].
final agentManagementServiceProvider = Provider<AgentManagementService>((ref) {
  final httpClient = http.Client();
  ref.onDispose(httpClient.close);
  return AgentManagementService(
    ref.watch(agentSessionDiscoveryServiceProvider),
    monkeyMux: ref.watch(monkeyMuxServiceProvider),
    settings: ref.watch(settingsServiceProvider),
    httpClient: httpClient,
    canManageAgents: () => ref.mounted
        ? ref
              .read(monetizationServiceProvider)
              .canUseFeature(MonetizationFeature.agentManagement)
        : Future.value(false),
  );
});
