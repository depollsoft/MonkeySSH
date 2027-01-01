import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_authentication.dart';
import '../models/acp_background_work.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_permission_policy.dart';
import '../models/acp_provider.dart';
import '../models/acp_timeline.dart';
import '../models/acp_writer_lease.dart';
import '../models/agent_catalog.dart';
import '../models/command_names.dart';
import '../models/monkeymux_acp_bridge.dart';
import '../models/terminal_chat_bridge.dart';
import 'acp_auth_browser_service.dart';
import 'acp_device_label.dart';
import 'acp_history_load_worker.dart';
import 'acp_transport.dart';
import 'background_ingest_pace.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_acp_input_log.dart';
import 'monkeymux_installer_service.dart';
import 'monkeymux_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'user_engagement.dart';
import 'windows_remote_powershell.dart';

export '../models/monkeymux_acp_bridge.dart' show isValidMonkeyMuxAcpBridgeId;

/// Lease tracking an in-flight ACP handshake frame that carries a per-host
/// `orchestratorMcp` policy flag.
///
/// Callers must invoke [complete] once the frame has been transmitted and its
/// handshake settles (accepted, rejected, timed out, or closed), or [cancel]
/// if the handshake is aborted before anything is written to the wire.
final class OrchestratorMcpHandshakeLease {
  /// Creates a policy handshake lease.
  OrchestratorMcpHandshakeLease({
    required bool? enabled,
    this.unverified = false,
    void Function()? onComplete,
    void Function()? onCancel,
  }) : enabled = unverified ? false : enabled,
       _onComplete = onComplete,
       _onCancel = onCancel;

  /// A failed check denies access even on peers that only read the boolean.
  OrchestratorMcpHandshakeLease.unverified()
    : this(enabled: false, unverified: true);

  /// Whether the saved preference could not be verified.
  final bool unverified;

  /// Resolved per-host workspace orchestrator policy to include in the frame,
  /// or `null` when the frame should omit `orchestratorMcp`.
  final bool? enabled;

  void Function()? _onComplete;
  void Function()? _onCancel;

  /// Marks a transmitted policy-bearing handshake as settled. Safe to call
  /// more than once.
  void complete() {
    final callback = _onComplete;
    _onComplete = null;
    _onCancel = null;
    callback?.call();
  }

  /// Releases a lease that was aborted before transmitting any frame. Safe to
  /// call more than once.
  void cancel() {
    final callback = _onCancel;
    _onComplete = null;
    _onCancel = null;
    callback?.call();
  }
}

/// Acquires an [OrchestratorMcpHandshakeLease] immediately before transmitting
/// a policy-bearing ACP frame (such as `hello` or `start_acp_bridge`).
typedef OrchestratorMcpHandshakeAcquirer =
    Future<OrchestratorMcpHandshakeLease> Function();

const _metadataMaxBytes = 64 * 1024;
const _helperErrorStderrMaxBytes = 4 * 1024;
const _maxBridgeListEntries = 1024;
const _helperTimeout = Duration(seconds: 15);
const _defaultLegacyStopWaitTimeout = Duration(seconds: 5);
const _defaultLegacyStopWaitPollInterval = Duration(milliseconds: 100);
const _acpBridgeStopTimeoutMessage = 'ACP bridge did not stop';

/// How the error starts with which a bridge refuses a hello when it could not
/// save the workspace orchestrator policy the hello carried. A reason that
/// names a path on the host follows, so it is never logged.
const _acpBridgePolicyNotSavedMessage =
    'failed to update orchestrator MCP policy';
const _wireInputByteBudget = 32 * 1024;
const _wireInputTimeBudget = Duration(milliseconds: 4);

/// Work per turn while output is taken in as background work.
const _backgroundWireInputTimeBudget = Duration(milliseconds: 2);

/// Pause after each background turn, which leaves most of every frame free
/// for the UI.
const _backgroundWireInputPause = Duration(milliseconds: 8);

/// Output per background turn. Large enough that the time budget, not this,
/// ends a turn on a fast device: the foreground's 32 KiB with a pause after
/// each turn would hold background ingest near 3 MiB/s, below what an agent
/// can replay, and the bridge detaches a client its output backs up behind.
const _backgroundWireInputByteBudget = 128 * 1024;

/// Flow credit a background history load on a worker returns per pause. It
/// bounds how fast the server sends, and so how much this isolate decrypts.
const _backgroundHistoryCreditBytes = 32 * 1024;

/// Bridge capability advertising live `open_url` browser-redirect frames.
const monkeyMuxAcpOpenUrlCapability = 'open_url';

/// Bridge capability advertising primed `monkeyssh/session/setup` snapshots.
const monkeyMuxAcpSessionSetupCapability = 'session_setup';

/// JSON-RPC notification method carrying bridge-primed session setup snapshots.
const monkeyMuxAcpSessionSetupMethod = 'monkeyssh/session/setup';

/// OSC payload prefix emitted by the interactive sign-in terminal's browser
/// shim (`\x1b]777;monkeyssh-auth-url;<nonce>;<url>\x07`).
const acpSignInBrowserOscPrefix = '777;monkeyssh-auth-url;';

final _commandHashPattern = RegExp(r'^[a-f0-9]{64}$');
final _environmentNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
final _browserNoncePattern = RegExp(r'^[A-Za-z0-9_-]{16,128}$');

/// Provides persistent MonkeyMux ACP bridge lifecycle operations.
final monkeyMuxAcpBridgeServiceProvider = Provider<MonkeyMuxAcpBridgeService>(
  (ref) => MonkeyMuxAcpBridgeService(
    installer: ref.watch(monkeyMuxInstallerServiceProvider),
    monkeyMuxService: ref.watch(monkeyMuxServiceProvider),
  ),
);

/// Builds the exact approved provider argv as one remote shell command.
///
/// POSIX uses the app's established profile/PATH prefix. Windows uses the
/// established encoded PowerShell convention so every argv element remains a
/// separate literal even when the login shell is `cmd.exe`.
///
/// [environment] overrides are applied after profile sourcing, so they win
/// over same-named variables from the base launch environment. Names must be
/// portable identifiers; values are quoted literally. The built-in provider's
/// [AcpBuiltinProvider.defaultLaunchEnvironment] follows and fills only the
/// variables still unset. [workingDirectory] is entered best-effort before the
/// provider starts.
String buildMonkeyMuxAcpProviderCommand(
  List<String> launchArgv, {
  required bool isWindows,
  String? providerId,
  Map<String, String> environment = const <String, String>{},
  String? workingDirectory,
}) {
  final builtinProvider = providerId == null
      ? null
      : acpBuiltinProviderForId(providerId);
  final defaultEnvironment =
      builtinProvider?.defaultLaunchEnvironment ?? const <String, String>{};
  if (launchArgv.isEmpty ||
      launchArgv.first.trim().isEmpty ||
      launchArgv.any((value) => value.contains('\u0000')) ||
      (workingDirectory?.contains('\u0000') ?? false) ||
      [...environment.entries, ...defaultEnvironment.entries].any(
        (entry) =>
            !_environmentNamePattern.hasMatch(entry.key) ||
            entry.value.contains('\u0000'),
      )) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
      'The approved provider launch arguments are invalid.',
    );
  }
  final cwd = workingDirectory?.trim();
  final hasCwd = cwd != null && cwd.isNotEmpty;
  const executableVariable = r'$__flAcpExe';
  const argumentsVariable = r'$__flAcpArgs';
  const argumentsSplat = '@__flAcpArgs';
  final windowsScript = [
    // Probe and launch must see the same profile-managed PATH. Without this,
    // detection can find an npm/fnm/asdf command that the provider process
    // immediately fails to resolve.
    powerShellProfilePathPreamble,
    _windowsBrowserShimPreamble,
    if (hasCwd)
      'Set-Location -LiteralPath ${powerShellSingleQuote(cwd)} -ErrorAction SilentlyContinue;',
    for (final entry in environment.entries)
      '\$env:${entry.key}=${powerShellSingleQuote(entry.value)};',
    // Windows cannot hold an empty variable, so null means unset.
    for (final MapEntry(:key, :value) in defaultEnvironment.entries)
      'if(\$null -eq \$env:$key){ \$env:$key=${powerShellSingleQuote(value)} };',
    r"$ErrorActionPreference='Stop';",
    ?builtinProvider?.windowsLaunchPreamble,
    _windowsTerminalProgramPreamble,
    '$executableVariable=${powerShellSingleQuote(launchArgv.first)};',
    '$argumentsVariable=@(',
    launchArgv.skip(1).map(powerShellSingleQuote).join(','),
    ');',
    '& $executableVariable $argumentsSplat;',
    r'if($null -ne $LASTEXITCODE){exit $LASTEXITCODE}',
  ].join();
  final command = isWindows
      ? buildCompactWindowsPowerShellCommand(windowsScript)
      : '$remoteProfileSourcingPrefix'
            '$_browserShimPreamble'
            '${hasCwd ? 'cd -- ${shellEscapePosix(cwd)} 2>/dev/null; ' : ''}'
            '$_terminalProgramPreamble'
            '${environment.entries.map((entry) => 'export ${entry.key}=${shellEscapePosix(entry.value)}; ').join()}'
            // A value the user set, even an empty one, is kept. A profile
            // can set it without `export`, so export it either way.
            '${defaultEnvironment.entries.map((entry) => '[ -n "\${${entry.key}+x}" ] || ${entry.key}=${shellEscapePosix(entry.value)}; export ${entry.key}; ').join()}'
            '${builtinProvider?.posixLaunchPreamble ?? ''}'
            'exec ${launchArgv.map(shellEscapePosix).join(' ')}';
  if (utf8.encode(command).length > 8192) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
      'The approved provider launch command is too large.',
    );
  }
  return command;
}

/// Explains why a custom agent's [label] and [argv] cannot launch exactly on
/// a Windows host, or returns `null` when they can.
///
/// Besides the argument and label rules, the provider command must stay in
/// the encoded form: a long one switches to a compact `-Command "…"` form
/// whose double quotes Windows PowerShell 5.1 would split when it passes the
/// command to the MonkeyMux helper.
String? acpWindowsCustomLaunchProblem({
  required String label,
  required List<String> argv,
  String? providerId,
}) {
  if (argv.isEmpty) return null;
  final argumentProblem = acpWindowsLaunchArgumentProblem(
    AcpLaunchCommand(executable: argv.first, arguments: argv.sublist(1)),
  );
  if (argumentProblem != null) return argumentProblem;
  final labelProblem = acpWindowsLabelProblem(label);
  if (labelProblem != null) return labelProblem;
  try {
    if (buildMonkeyMuxAcpProviderCommand(
      argv,
      isWindows: true,
      providerId: providerId,
    ).contains('"')) {
      return 'This command is too long to launch on a Windows host. Shorten '
          'the command or its arguments.';
    }
  } on MonkeyMuxAcpBridgeException {
    return 'This command is too long to launch on a Windows host.';
  }
  return null;
}

/// Builds the interactive login command for an ACP `terminal` auth method.
///
/// Reuses the exact bridge launch construction (profile/PATH prefix, literal
/// argv quoting) so the login runs the same configured agent program with the
/// method's arguments appended and its environment applied on top. POSIX
/// hosts run it under the same shell MonkeyMux uses for the provider: the
/// user's `$SHELL` when it is a POSIX shell, otherwise `/bin/sh`.
///
/// When [browserNonce] is supplied, wraps the login with a temporary private
/// `$BROWSER`/`open`/`xdg-open` shim that emits a nonce-authenticated OSC
/// sequence to the controlling PTY so sign-in URLs open on the user's device
/// instead of on the remote host, and cleans up the shim directory on exit.
String buildAcpTerminalAuthCommand(
  AcpTerminalAuthLaunch launch, {
  required bool isWindows,
  String? browserNonce,
}) {
  if (browserNonce != null && !_browserNoncePattern.hasMatch(browserNonce)) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
      'The browser sign-in nonce is invalid.',
    );
  }
  if (isWindows && browserNonce != null) {
    return _buildWindowsTerminalAuthCommandWithBrowserShim(
      launch,
      browserNonce: browserNonce,
    );
  }
  final providerCommand = buildMonkeyMuxAcpProviderCommand(
    launch.argv,
    isWindows: isWindows,
    providerId: launch.providerId,
    environment: launch.environment,
    workingDirectory: launch.workingDirectory,
  );
  if (isWindows) return providerCommand;
  final script = browserNonce == null
      ? providerCommand
      : _wrapPosixTerminalAuthWithBrowserShim(
          providerCommand,
          browserNonce: browserNonce,
        );
  return buildMonkeyMuxAcpPosixShellCommand(
    script,
    scriptName: 'monkeyssh-sign-in',
  );
}

String _wrapPosixTerminalAuthWithBrowserShim(
  String providerCommand, {
  required String browserNonce,
}) =>
    '''
__flAuthShimDir=\$(mktemp -d "\${TMPDIR:-/tmp}/monkeyssh-auth.XXXXXX" 2>/dev/null || true)
if [ -n "\$__flAuthShimDir" ] && [ -d "\$__flAuthShimDir" ]; then
  chmod 700 "\$__flAuthShimDir" 2>/dev/null || true
  cat <<'__MONKEYSSH_BROWSER_EOF__' > "\$__flAuthShimDir/monkeyssh-browser"
#!/bin/sh
__end=0
__skip=0
for __a do
  if [ "\$__skip" = 1 ]; then __skip=0; continue; fi
  if [ "\$__end" = 0 ]; then
    case "\$__a" in
      --) __end=1; continue ;;
      --args) break ;;
      -a|-b|-h|-o|-i|--env|--stdin|--stdout|--stderr) __skip=1; continue ;;
      -*) continue ;;
    esac
  fi
  case "\$__a" in
    http://*|https://*|HTTP://*|HTTPS://*)
      if [ -w /dev/tty ]; then
        printf '\\033]$acpSignInBrowserOscPrefix$browserNonce;%s\\007' "\$__a" > /dev/tty 2>/dev/null && exit 0
      fi
      printf '\\033]$acpSignInBrowserOscPrefix$browserNonce;%s\\007' "\$__a"
      exit 0
      ;;
  esac
done
exit 1
__MONKEYSSH_BROWSER_EOF__
  chmod 700 "\$__flAuthShimDir/monkeyssh-browser" 2>/dev/null || true
  for __n in open xdg-open sensible-browser x-www-browser gnome-open kde-open kde-open5 exo-open; do
    ln -sf "\$__flAuthShimDir/monkeyssh-browser" "\$__flAuthShimDir/\$__n" 2>/dev/null || true
  done
  export MONKEYMUX_ACP_BROWSER_DIR="\$__flAuthShimDir"
  export MONKEYMUX_ACP_BROWSER_BIN="\$__flAuthShimDir/monkeyssh-browser"
  export PATH="\$__flAuthShimDir:\$PATH"
  export BROWSER="\$__flAuthShimDir/monkeyssh-browser"
fi
trap '[ -n "\$__flAuthShimDir" ] && rm -rf -- "\$__flAuthShimDir" 2>/dev/null' EXIT INT TERM HUP
( $providerCommand )
__flStatus=\$?
[ -n "\$__flAuthShimDir" ] && rm -rf -- "\$__flAuthShimDir" 2>/dev/null || true
exit "\$__flStatus"''';

String _buildWindowsTerminalAuthCommandWithBrowserShim(
  AcpTerminalAuthLaunch launch, {
  required String browserNonce,
}) {
  // Validate arguments/environment via the standard builder first.
  buildMonkeyMuxAcpProviderCommand(
    launch.argv,
    isWindows: true,
    providerId: launch.providerId,
    environment: launch.environment,
    workingDirectory: launch.workingDirectory,
  );
  final builtinProvider = acpBuiltinProviderForId(launch.providerId);
  final defaultEnvironment =
      builtinProvider?.defaultLaunchEnvironment ?? const <String, String>{};
  final cwd = launch.workingDirectory.trim();
  final hasCwd = cwd.isNotEmpty;
  final shimPs1 =
      'foreach(\$a in \$args){\r\n'
      '  if(\$a -match \'^https?://\'){\r\n'
      '    [Console]::Write([char]27+\']$acpSignInBrowserOscPrefix$browserNonce;\'+\$a+[char]7)\r\n'
      '    exit 0\r\n'
      '  }\r\n'
      '}\r\n'
      'exit 1\r\n';
  const shimBat =
      '@echo off\r\n'
      'powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass '
      '-File "%~dp0monkeyssh-browser.ps1" %*\r\n';
  final windowsScript = [
    "\$__flAuthShimDir=Join-Path ([IO.Path]::GetTempPath()) ('monkeyssh-auth-$browserNonce');",
    r'New-Item -ItemType Directory -Path $__flAuthShimDir -Force | Out-Null;',
    r"$__flAuthShimPs1=Join-Path $__flAuthShimDir 'monkeyssh-browser.ps1';",
    '[IO.File]::WriteAllText(\$__flAuthShimPs1,${powerShellSingleQuote(shimPs1)},[Text.Encoding]::ASCII);',
    r"$__flAuthShimBin=Join-Path $__flAuthShimDir 'monkeyssh-browser.cmd';",
    '[IO.File]::WriteAllText(\$__flAuthShimBin,${powerShellSingleQuote(shimBat)},[Text.Encoding]::ASCII);',
    r'$env:MONKEYMUX_ACP_BROWSER_DIR=$__flAuthShimDir;',
    r'$env:MONKEYMUX_ACP_BROWSER_BIN=$__flAuthShimBin;',
    r'$env:BROWSER=$__flAuthShimBin;',
    'try{',
    powerShellProfilePathPreamble,
    _windowsBrowserShimPreamble,
    if (hasCwd)
      'Set-Location -LiteralPath ${powerShellSingleQuote(cwd)} -ErrorAction SilentlyContinue;',
    for (final entry in launch.environment.entries)
      '\$env:${entry.key}=${powerShellSingleQuote(entry.value)};',
    for (final MapEntry(:key, :value) in defaultEnvironment.entries)
      'if(\$null -eq \$env:$key){ \$env:$key=${powerShellSingleQuote(value)} };',
    r"$ErrorActionPreference='Stop';",
    ?builtinProvider?.windowsLaunchPreamble,
    _windowsTerminalProgramPreamble,
    '\$__flAcpExe=${powerShellSingleQuote(launch.argv.first)};',
    r'$__flAcpArgs=@(',
    launch.argv.skip(1).map(powerShellSingleQuote).join(','),
    ');',
    r'& $__flAcpExe @__flAcpArgs;',
    r'$__flCode=$LASTEXITCODE;',
    r'}finally{Remove-Item -LiteralPath $__flAuthShimDir -Recurse -Force -ErrorAction SilentlyContinue}',
    r'if($null -ne $__flCode){exit $__flCode}',
  ].join();
  return buildCompactWindowsPowerShellCommand(windowsScript);
}

/// Runs a POSIX [providerCommand] from [buildMonkeyMuxAcpProviderCommand]
/// over an SSH exec channel under the same shell MonkeyMux uses for the
/// provider: the user's `$SHELL` when it is a POSIX shell, otherwise
/// `/bin/sh`. The command line is built with
/// [buildMonkeyMuxLoginShellSafeCommand], so a login shell such as fish or
/// tcsh never parses the provider command.
String buildMonkeyMuxAcpPosixShellCommand(
  String providerCommand, {
  required String scriptName,
}) {
  const dispatcher =
      r'case "${SHELL##*/}" in sh|bash|zsh|ksh|dash) exec "$SHELL" -c "$1";; '
      r'esac; exec /bin/sh -c "$1"';
  return buildMonkeyMuxLoginShellSafeCommand([
    '/bin/sh',
    '-c',
    dispatcher,
    scriptName,
    providerCommand,
  ]);
}

// Text every common login shell (POSIX sh, bash, zsh, fish, csh/tcsh, rc)
// keeps unchanged inside single quotes.
final _loginShellPlainArgument = RegExp(r'^[A-Za-z0-9 _@%+=:,./-]+$');

// Decodes each argument marked with a leading `#` from octal escapes, then
// runs the decoded argv. It holds no quote, backslash or `!`, so every login
// shell passes it through unchanged inside single quotes.
const _loginShellDecoderScript =
    r'for a do shift; case $a in "#"*) a=$(printf "${a#?}."); a=${a%.};; '
    r'esac; set -- "$@" "$a"; done; exec "$@"';

/// Builds an SSH exec command line that runs [argv] exactly, whatever shell
/// the user logs in with.
///
/// sshd hands an exec command to the login shell, and not every login shell
/// follows POSIX quoting: fish treats `\'` and `\\` as escapes inside
/// single quotes, and csh-family shells expand `!` even there. Plain
/// arguments are passed single-quoted as before. Any other argument travels
/// as `#` followed by octal escapes, and a fixed `/bin/sh` script decodes it,
/// so the login shell only ever sees plain text, that script, and a
/// backslash followed by a digit.
String buildMonkeyMuxLoginShellSafeCommand(List<String> argv) {
  if (argv.isEmpty || argv.any((value) => value.contains('\u0000'))) {
    throw ArgumentError.value(argv, 'argv');
  }
  if (argv.every(_loginShellPlainArgument.hasMatch)) {
    return argv.map(shellEscapePosix).join(' ');
  }
  final encoded = argv.map(
    (value) => _loginShellPlainArgument.hasMatch(value)
        ? value
        : '#${utf8.encode(value).map((byte) => '\\${byte.toRadixString(8).padLeft(3, '0')}').join()}',
  );
  return "/bin/sh -c '$_loginShellDecoderScript' monkeyssh "
      "${encoded.map((value) => "'$value'").join(' ')}";
}

/// Reverses [buildMonkeyMuxLoginShellSafeCommand] for tests.
@visibleForTesting
List<String> decodeMonkeyMuxLoginShellSafeCommand(String command) {
  const prefix = "/bin/sh -c '$_loginShellDecoderScript' monkeyssh ";
  final encoded = command.startsWith(prefix);
  final body = encoded ? command.substring(prefix.length) : command;
  final tokens = <String>[];
  final current = StringBuffer();
  var inQuote = false;
  var started = false;
  for (var index = 0; index < body.length; index++) {
    final char = body[index];
    if (inQuote) {
      if (char == "'") {
        inQuote = false;
      } else {
        current.write(char);
      }
    } else if (char == "'") {
      inQuote = true;
      started = true;
    } else if (char == r'\' && index + 1 < body.length) {
      current.write(body[++index]);
      started = true;
    } else if (char == ' ') {
      if (started) tokens.add(current.toString());
      current.clear();
      started = false;
    } else {
      current.write(char);
      started = true;
    }
  }
  if (started) tokens.add(current.toString());
  if (!encoded) return tokens;
  return [
    for (final token in tokens)
      if (token.startsWith('#'))
        utf8.decode([
          for (final match in RegExp(r'\\([0-7]{3})').allMatches(token))
            int.parse(match.group(1)!, radix: 8),
        ])
      else
        token,
  ];
}

// Re-assert MonkeyMux's per-bridge browser shim ahead of any PATH or BROWSER
// edits made by user login profiles (including macOS path_helper in
// /etc/zprofile, which moves /usr/bin ahead of inherited PATH entries).
const _browserShimPreamble =
    r'[ -n "${MONKEYMUX_ACP_BROWSER_DIR-}" ] && export PATH="$MONKEYMUX_ACP_BROWSER_DIR:$PATH"; '
    r'[ -n "${MONKEYMUX_ACP_BROWSER_BIN-}" ] && export BROWSER="$MONKEYMUX_ACP_BROWSER_BIN"; ';
const _windowsBrowserShimPreamble =
    r'if(-not [string]::IsNullOrEmpty($env:MONKEYMUX_ACP_BROWSER_DIR)){ '
    r'$env:PATH="$env:MONKEYMUX_ACP_BROWSER_DIR;$env:PATH" }; '
    r'if(-not [string]::IsNullOrEmpty($env:MONKEYMUX_ACP_BROWSER_BIN)){ '
    r'$env:BROWSER=$env:MONKEYMUX_ACP_BROWSER_BIN };';

// Shells started by MonkeyMux over SSH usually have no TERM_PROGRAM. Some
// adapters stall without one: agy-acp drives agy through its own PTY, and agy
// opens by asking the terminal to identify itself (ESC [ > c), waiting for a
// reply the adapter never sends. Any value skips the query, and a value from
// the user's profile is kept.
const _terminalProgramPreamble =
    r'[ -n "${TERM_PROGRAM-}" ] || export TERM_PROGRAM=MonkeySSH; ';
const _windowsTerminalProgramPreamble =
    r'if([string]::IsNullOrEmpty($env:TERM_PROGRAM)){ '
    r"$env:TERM_PROGRAM='MonkeySSH' };";

const _acpExecutableProbeSeparator = '\u001f';
const _acpExecutableProbeOverrideMarker = 'override';

/// Result of parsing [buildMonkeyMuxAcpExecutableProbeCommand] or
/// [buildMonkeyMuxAcpWindowsExecutableProbeScript] output.
///
/// [paths] maps each resolved executable name to its absolute path on the
/// remote host. [overrides] contains the subset of keys in [paths] that must
/// keep their absolute path in terminal commands (either resolved from an
/// explicit environment override outside `PATH` or from a later `PATH` entry
/// shadowed by a rejected alias).
typedef AcpExecutableProbeResult = ({
  Map<String, String> paths,
  Set<String> overrides,
});

/// Printed last by the executable probe. Output without it came from a probe
/// that did not finish, so a name missing from it is not known to be absent.
const acpExecutableProbeCompleteMarker = '__monkeyssh_acp_probe_complete__';

/// Whether executable-probe [output] ends a probe that ran to completion.
bool acpExecutableProbeCompleted(String output) => output
    .split(RegExp(r'[\r\n]+'))
    .any((line) => line.trim() == acpExecutableProbeCompleteMarker);

const _cursorAliasNames = {'cursor-agent', 'agent'};

bool _isGrokUnifiedBinaryPath(String rawPath) {
  final normalized = rawPath.replaceAll(r'\', '/').toLowerCase();
  if (normalized.contains('/.grok/')) return true;
  final name = normalized.split('/').last;
  return name == 'agent-host' ||
      name == 'agent-host.exe' ||
      name.startsWith('agent-host-');
}

/// Builds a profile-aware POSIX probe for approved executable names.
///
/// The user's interactive shell is required for npm/nvm/asdf/mise installs
/// commonly exposed only from `.zshrc` or `.bashrc`. Only absolute external
/// command paths are emitted; aliases and shell functions are ignored.
/// [overrideVariables] maps an executable name to an environment variable
/// that, when set, names the executable to report instead of the PATH lookup.
String buildMonkeyMuxAcpExecutableProbeCommand(
  Iterable<String> executables, {
  Map<String, String> overrideVariables = const {},
}) {
  final names = _validatedExecutableProbeNames(executables);
  final overrides = _validatedExecutableOverrides(names, overrideVariables);
  final overrideChecks = overrides.entries.map((entry) {
    final variable = entry.value;
    return 'if [ "\$c" = ${entry.key} ] && [ -n "\${$variable:-}" ]; then '
        r'p_path="$p"; p=; '
        'if [ -f "\$$variable" ] && [ -x "\$$variable" ]; then '
        'p="\$$variable"; '
        r'if [ "$p" != "$p_path" ]; then '
        'o=$_acpExecutableProbeOverrideMarker; '
        'fi; fi; fi; ';
  }).join();
  final hasCursorAlias = names.any(_cursorAliasNames.contains);
  final pathLookup = hasCursorAlias
      ? r'if [ "$c" = cursor-agent ] || [ "$c" = agent ]; then '
            'p=; __fl_sh=; '
            r'if [ -n "$PATH" ]; then '
            r'__fl_d="$PATH:"; '
            r'while [ -n "$__fl_d" ]; do '
            r'__fl_dir=${__fl_d%%:*}; __fl_d=${__fl_d#*:}; '
            r'case "$__fl_dir" in /*) ;; *) continue;; esac; '
            r'__fl_cand="${__fl_dir%/}/$c"; '
            r'[ -f "$__fl_cand" ] && [ -x "$__fl_cand" ] || continue; '
            r'__fl_t="$__fl_cand"; __fl_h=0; '
            r'while [ -L "$__fl_t" ] && [ "$__fl_h" -lt 16 ]; do '
            r'__fl_l=$(readlink "$__fl_t" 2>/dev/null) || break; '
            r'case "$__fl_l" in /*) __fl_t="$__fl_l";; *) __fl_t="${__fl_t%/*}/$__fl_l";; esac; '
            r'__fl_h=$((__fl_h + 1)); done; '
            r'case "$__fl_cand:$__fl_t" in */.grok/*|*/agent-host|*/agent-host-*|*/agent-host:*) __fl_sh=1; continue;; esac; '
            r'p="$__fl_cand"; [ -n "$__fl_sh" ] && o='
            '$_acpExecutableProbeOverrideMarker; break; '
            'done; fi; '
            r'else p=$(command -v "$c" 2>/dev/null || true); fi; '
      : r'p=$(command -v "$c" 2>/dev/null || true); ';
  final overrideGrokGuard = overrides.keys.any(_cursorAliasNames.contains)
      ? r'if [ "$c" = cursor-agent ] || [ "$c" = agent ]; then '
            r'__fl_t="$p"; __fl_h=0; '
            r'while [ -L "$__fl_t" ] && [ "$__fl_h" -lt 16 ]; do '
            r'__fl_l=$(readlink "$__fl_t" 2>/dev/null) || break; '
            r'case "$__fl_l" in /*) __fl_t="$__fl_l";; *) __fl_t="${__fl_t%/*}/$__fl_l";; esac; '
            r'__fl_h=$((__fl_h + 1)); done; '
            r'case "$p:$__fl_t" in */.grok/*|*/agent-host|*/agent-host-*|*/agent-host:*) p=;; esac; '
            'fi; '
      : '';
  final inner =
      'for c in ${names.join(' ')}; do '
      'o=; '
      '$pathLookup'
      '$overrideChecks'
      '$overrideGrokGuard'
      r'case "$p" in /*) if [ -n "$o" ]; then printf "%s'
      '$_acpExecutableProbeSeparator'
      '%s'
      '$_acpExecutableProbeSeparator'
      r'%s\n" "$c" "$p" "$o"; else printf "%s'
      '$_acpExecutableProbeSeparator'
      r'%s\n" "$c" "$p"; fi;; esac; '
      'done; echo $acpExecutableProbeCompleteMarker';
  // Keep interactive environment overrides (e.g. CODEX_PATH) in scope.
  // zsh needs login startup too, as in remoteInteractivePathPrefix.
  final probe = shellEscapePosixArg(
    r'printf "\n"; '
    '$remoteFallbackPathPrefix$inner',
  );
  return '$remoteProfileEnvironmentPrefix'
      r'SH="${SHELL:-/bin/sh}"; '
      '__fl_probe=$probe; '
      r'case "${SH##*/}" in zsh) "$SH" -lic "$__fl_probe";; '
      r'*) "$SH" -ic "$__fl_probe";; esac </dev/null 2>/dev/null || true';
}

/// Builds the equivalent profile-aware Windows PowerShell probe.
String buildMonkeyMuxAcpWindowsExecutableProbeScript(
  Iterable<String> executables, {
  Map<String, String> overrideVariables = const {},
}) {
  final names = _validatedExecutableProbeNames(executables);
  final overrides = _validatedExecutableOverrides(names, overrideVariables);
  final quotedNames = names.map(powerShellSingleQuote).join(',');
  final separator = powerShellSingleQuote(_acpExecutableProbeSeparator);
  final overrideMarker = powerShellSingleQuote(
    _acpExecutableProbeOverrideMarker,
  );
  final hasCursorAlias = names.any(_cursorAliasNames.contains);
  final grokHelper = hasCursorAlias
      ? [
          r'function __flIsGrok($p){',
          r'$c=$p;try{$c=[IO.Path]::GetFullPath($p);',
          r'for($h=0;$h -lt 16;$h++){$i=Get-Item -LiteralPath $c -Force;',
          r"if($i.LinkType -ne 'SymbolicLink'){break};",
          r'$t=@($i.Target)[0];if(-not $t){break};',
          r'$c=[IO.Path]::GetFullPath([IO.Path]::Combine((Split-Path $c -Parent),$t))}}catch{};',
          r"return (($p + '|' + $c) -match '(?i)[\\/]\.grok[\\/]|[\\/]agent-host(?:[.-]|\||$)')};",
        ].join()
      : '';
  final defaultLookup = [
    r'$__flCmd=Get-Command -Name $__flName -CommandType Application,ExternalScript -ErrorAction SilentlyContinue|Select-Object -First 1;',
    r'if($__flCmd -eq $null){continue};',
    r'$__flPath=$__flCmd.Path;',
    r'if([string]::IsNullOrWhiteSpace($__flPath)){$__flPath=$__flCmd.Source};',
  ].join();
  final lookup = hasCursorAlias
      ? [
          r"if($__flName -eq 'cursor-agent' -or $__flName -eq 'agent'){",
          r"$__flPath='';$__flShadowed=$false;",
          r'foreach($__flCmd in @(Get-Command -Name $__flName -All -CommandType Application,ExternalScript -ErrorAction SilentlyContinue)){',
          r'if($null -eq $__flCmd){continue};',
          r'$__flCand=$__flCmd.Path;',
          r'if([string]::IsNullOrWhiteSpace($__flCand)){$__flCand=$__flCmd.Source};',
          r'if([string]::IsNullOrWhiteSpace($__flCand)){continue};',
          r'if(__flIsGrok $__flCand){$__flShadowed=$true;continue};',
          r"if($__flPath -ne ''){continue};",
          r"if($__flCand -match '\.ps1$'){",
          r"foreach($__flExt in @('.exe','.cmd','.bat')){",
          r"$__flAlt=$__flCand -replace '\.ps1$',$__flExt;",
          r'if((Test-Path -LiteralPath $__flAlt -PathType Leaf) -and -not (__flIsGrok $__flAlt)){',
          r'$__flCand=$__flAlt;break}}};',
          r'$__flPath=$__flCand;',
          r"if($__flShadowed -or $__flPath -notmatch '\.ps1$'){break}};",
          'if(\$__flPath -ne \'\' -and \$__flShadowed){\$__flSrc=$overrideMarker}',
          '}else{',
          defaultLookup,
          '};',
        ].join()
      : defaultLookup;
  final overrideClauses = overrides.entries.map((entry) {
    final variable = entry.value;
    return [
      'if(\$__flName -eq ${powerShellSingleQuote(entry.key)} -and ',
      '![string]::IsNullOrEmpty(\$env:$variable)){',
      'if(!(Test-Path -LiteralPath \$env:$variable -PathType Leaf)){continue};',
      '\$__flPath=\$env:$variable;',
      '\$__flSrc=$overrideMarker;',
      '}',
    ].join();
  }).toList();
  final overrideGrokGuard = overrides.keys.any(_cursorAliasNames.contains)
      ? r"if(($__flName -eq 'cursor-agent' -or $__flName -eq 'agent') -and (__flIsGrok $__flPath)){continue};"
      : '';
  final body = [
    powerShellProfilePathPreamble,
    if (grokHelper.isNotEmpty) grokHelper,
    '\$__flNames=@($quotedNames);',
    r'foreach($__flName in $__flNames){',
    r"$__flSrc='';",
    if (overrideClauses.isEmpty)
      lookup
    else
      '${overrideClauses.join('else')}else{$lookup};',
    r'if([string]::IsNullOrWhiteSpace($__flPath)){continue};',
    if (overrideGrokGuard.isNotEmpty) overrideGrokGuard,
    r"$__flPath=$__flPath -replace '\\','/';",
    '[void]\$__flOut.Append(\$__flName).Append($separator).Append(\$__flPath);',
    'if(\$__flSrc -ne \'\'){[void]\$__flOut.Append($separator).Append(\$__flSrc)};',
    r'[void]$__flOut.Append("`n");',
    '};',
    "[void]\$__flOut.Append('$acpExecutableProbeCompleteMarker').Append(\"`n\");",
  ].join();
  return powerShellUtf8OutputScript(body);
}

/// Parses executable-probe output into allowlisted absolute paths and the set
/// of executables resolved from an explicit environment override.
///
/// [dependencyNames] are presence checks, never adapter launch overrides. Their
/// executable basenames may differ when the provider supports an explicit path.
AcpExecutableProbeResult parseMonkeyMuxAcpExecutableProbeResult(
  String output,
  Iterable<String> requested, {
  Set<String> dependencyNames = const {},
}) {
  final allowed = _validatedExecutableProbeNames(requested).toSet();
  final resolved = <String, String>{};
  final overrides = <String>{};
  for (final line in output.split(RegExp(r'[\r\n]+'))) {
    final fields = line.trim().split(_acpExecutableProbeSeparator);
    final isOverride =
        fields.length == 3 && fields[2] == _acpExecutableProbeOverrideMarker;
    if ((fields.length != 2 && !isOverride) ||
        !allowed.contains(fields.first)) {
      continue;
    }
    final rawPath = fields[1];
    final path = rawPath.replaceAll(r'\', '/');
    if (!(path.startsWith('/') ||
        RegExp('^[A-Za-z]:/').hasMatch(path) ||
        path.startsWith('//'))) {
      continue;
    }
    final basename = normalizeCommandBasename(path.split('/').last);
    if (basename != fields.first.toLowerCase() &&
        !dependencyNames.contains(fields.first)) {
      continue;
    }
    if (_cursorAliasNames.contains(fields.first) &&
        _isGrokUnifiedBinaryPath(rawPath)) {
      continue;
    }
    resolved[fields.first] = rawPath;
    if (isOverride) {
      overrides.add(fields.first);
    } else {
      overrides.remove(fields.first);
    }
  }
  return (
    paths: Map.unmodifiable(resolved),
    overrides: Set.unmodifiable(overrides),
  );
}

/// Parses executable-probe output into allowlisted absolute paths.
///
/// [dependencyNames] are presence checks, never adapter launch overrides. Their
/// executable basenames may differ when the provider supports an explicit path.
Map<String, String> parseMonkeyMuxAcpExecutableProbeOutput(
  String output,
  Iterable<String> requested, {
  Set<String> dependencyNames = const {},
}) => parseMonkeyMuxAcpExecutableProbeResult(
  output,
  requested,
  dependencyNames: dependencyNames,
).paths;

const _acpSupportMarker = '__monkeyssh_acp_support__=';

/// What an ACP support check found.
enum AcpSupportStatus {
  /// The CLI can start its ACP server.
  supported,

  /// The CLI lacks its ACP server.
  missing,

  /// The check did not report a verdict.
  unknown,
}

/// Builds a remote command that runs [check] against the absolute
/// [executable] with the same profile and `PATH` as a provider launch.
String buildAcpSupportCheckCommand(
  AcpSupportCheck check,
  String executable, {
  required bool isWindows,
}) {
  _validateAcpSupportExecutable(executable);
  return switch (check) {
    AcpPythonExtraSupportCheck() =>
      isWindows
          ? buildWindowsPowerShellCommand(
              powerShellUtf8OutputScript(
                [
                  powerShellProfilePathPreamble,
                  '& ${_powerShellExecutable(executable)} ${check.arguments.map(powerShellSingleQuote).join(' ')} *> \$null;',
                  '[void]\$__flOut.Append(${powerShellSingleQuote(_acpSupportMarker)});',
                  r"if($LASTEXITCODE -eq 1){[void]$__flOut.Append('missing')}else{[void]$__flOut.Append('ready')};",
                ].join(),
              ),
            )
          : '$remoteProfileSourcingPrefix'
                // A startup file can turn on errexit, which would end the shell
                // at exit status 1 before the verdict is printed.
                'set +e; '
                '${shellEscapePosix(executable)} '
                '${check.arguments.map(shellEscapePosix).join(' ')} '
                '</dev/null >/dev/null 2>&1; '
                r'if [ $? -eq 1 ]; then v=missing; else v=ready; fi; '
                'printf "%s%s\\n" ${shellEscapePosix(_acpSupportMarker)} "\$v"',
    AcpHelpOutputSupportCheck() => buildMonkeyMuxAcpProviderCommand([
      executable,
      ...check.arguments,
    ], isWindows: isWindows),
  };
}

/// Parses [buildAcpSupportCheckCommand] output for exit-code verdict checks.
AcpSupportStatus parseAcpSupportCheckOutput(String output) {
  for (final line in output.split(RegExp(r'[\r\n]+'))) {
    switch (line.trim()) {
      case '${_acpSupportMarker}ready':
        return AcpSupportStatus.supported;
      case '${_acpSupportMarker}missing':
        return AcpSupportStatus.missing;
    }
  }
  return AcpSupportStatus.unknown;
}

/// Evaluates the remote command result of [check] into an [AcpSupportStatus].
AcpSupportStatus parseAcpSupportCheckResult(
  AcpSupportCheck check, {
  required String stdout,
  required String output,
  required int? exitCode,
}) => switch (check) {
  AcpPythonExtraSupportCheck() => parseAcpSupportCheckOutput(stdout),
  AcpHelpOutputSupportCheck(:final requiredOutputPattern) =>
    exitCode != 0
        ? AcpSupportStatus.unknown
        : requiredOutputPattern.hasMatch(output)
        ? AcpSupportStatus.supported
        : AcpSupportStatus.missing,
};

// Installs the requirements an extra declares into the running environment,
// leaving the distribution itself alone so an editable checkout stays one.
// Each keeps its other markers (Python version, platform) for pip or uv to
// evaluate; only the extra clause is dropped.
// Outside a venv the distribution can only be a user install (on PEP 668
// systems it was installed past the same guard), so the extra goes beside it.
// No double quotes: Windows PowerShell 5.1 mangles them in native arguments.
const _acpExtraInstallScript = r'''
import importlib.metadata as m, importlib.util, os, re, shutil, site, subprocess, sys
dist, extra = sys.argv[1:3]
tag = r'extra\s*==\s*[\x27\x22]' + re.escape(extra) + r'[\x27\x22]'
reqs = []
for text in m.requires(dist) or []:
    req, _, marker = text.partition(';')
    if not re.search(tag, marker):
        continue
    # Keep the other conditions for the installer to evaluate.
    rest = re.sub(r'\s*\band\s+' + tag + '|' + tag + r'\s*\band\s*|' + tag, '', marker).strip()
    reqs.append(req.strip() + ('; ' + rest if rest and 'extra' not in rest else ''))
if not reqs:
    sys.exit(f'{dist} {m.version(dist)} declares no {extra} extra.')
flags, env = [], dict(os.environ)
if sys.prefix == sys.base_prefix:
    if not str(m.distribution(dist).locate_file('')).startswith(site.getusersitepackages()):
        sys.exit(f'{dist} is installed system-wide; reinstall it with pipx.')
    flags, env['PIP_BREAK_SYSTEM_PACKAGES'] = ['--user'], '1'
if importlib.util.find_spec('pip'):
    command = [sys.executable, '-m', 'pip', 'install', *flags, *reqs]
elif not flags and shutil.which('uv'):
    command = ['uv', 'pip', 'install', '--python', sys.executable, *reqs]
else:
    sys.exit('Neither pip nor uv can install into ' + sys.executable)
print('+ ' + ' '.join(command), flush=True)
sys.exit(subprocess.call(command, env=env))
''';

/// Builds a remote command that installs [check]'s extra for the absolute
/// [executable], then reruns the check; it exits 0 only when the check passes.
///
/// The extra goes into the Python environment the executable runs from: the
/// venv its launcher resolves into (pip, pipx and uv installs), or the user
/// site of the interpreter in its shebang. Any other launcher, such as the
/// wrapper Hermes's installer writes, gets the CLI's own installer.
String buildAcpSupportRepairCommand(
  AcpSupportCheck check,
  String executable, {
  required bool isWindows,
}) {
  if (check is! AcpPythonExtraSupportCheck) {
    throw ArgumentError.value(
      check,
      'check',
      'Only Python-extra support checks have an in-place repair command.',
    );
  }
  _validateAcpSupportExecutable(executable);
  final extraArguments = [
    check.distribution,
    check.extra,
  ].map(isWindows ? powerShellSingleQuote : shellEscapePosix).join(' ');
  final selfInstall = check.selfInstallArguments;
  if (isWindows) {
    final exe = _powerShellExecutable(executable);
    final selfInstallArguments = selfInstall
        .map(powerShellSingleQuote)
        .join(' ');
    return buildCompactWindowsPowerShellCommand(
      [
        powerShellProfilePathPreamble,
        '\$__flExe=$exe;',
        r'$__flDir=Split-Path -Parent $__flExe;',
        r'$__flPy=$null;',
        r"if(Test-Path -LiteralPath (Join-Path (Split-Path -Parent $__flDir) 'pyvenv.cfg')){",
        r"$__flPy=Join-Path $__flDir 'python.exe'}",
        if (selfInstall.isNotEmpty) ...[
          "else{& \$__flExe $selfInstallArguments '--help' *> \$null;",
          'if(\$LASTEXITCODE -eq 0){& \$__flExe $selfInstallArguments}',
          "else{'Cannot find the Python environment that runs this program.';exit 1}};",
        ] else
          "else{'Cannot find the Python environment that runs this program.';exit 1};",
        'if(\$__flPy){& \$__flPy -c ${powerShellSingleQuote(_acpExtraInstallScript)} $extraArguments;',
        r'if($LASTEXITCODE -ne 0){exit $LASTEXITCODE}};',
        '& \$__flExe ${check.arguments.map(powerShellSingleQuote).join(' ')};',
        r'exit $LASTEXITCODE',
      ].join(),
      plainTextOutput: true,
    );
  }
  final selfInstallArguments = selfInstall.map(shellEscapePosix).join(' ');
  return '$remoteProfileSourcingPrefix'
      'set +e; e=${shellEscapePosix(executable)}; p=\$e; '
      // Follow the launcher's links to the script that pip, pipx or uv wrote.
      r'while [ -L "$p" ]; do l=$(readlink "$p"); '
      r'case $l in /*) p=$l;; *) p=${p%/*}/$l;; esac; done; '
      r'd=${p%/*}; py=; '
      r'if [ -f "$d/../pyvenv.cfg" ]; then py=$d/python; '
      '${selfInstall.isEmpty ? '' : 'elif "\$e" $selfInstallArguments --help >/dev/null 2>&1; then "\$e" $selfInstallArguments; '}'
      r"else py=$(sed -n '1s/^#![[:space:]]*//p' "
      r'"$p"); '
      r'py=${py##*/env }; py=${py%% *}; '
      r'case $py in *python*) ;; '
      r'*) echo "Cannot find the Python environment that runs $e."; exit 1;; esac; '
      'fi; '
      'if [ -n "\$py" ]; then "\$py" -c ${shellEscapePosix(_acpExtraInstallScript)} '
      '$extraArguments || exit 1; fi; '
      '"\$e" ${check.arguments.map(shellEscapePosix).join(' ')}';
}

void _validateAcpSupportExecutable(String executable) {
  if (executable.isEmpty || executable.contains('\u0000')) {
    throw ArgumentError.value(executable, 'executable');
  }
}

String _powerShellExecutable(String executable) =>
    powerShellSingleQuote(executable.replaceAll(r'\', '/'));

Map<String, String> _validatedExecutableOverrides(
  List<String> names,
  Map<String, String> overrideVariables,
) {
  if (overrideVariables.values.any(
    (variable) => !_environmentNamePattern.hasMatch(variable),
  )) {
    throw ArgumentError.value(overrideVariables, 'overrideVariables');
  }
  return {for (final name in names) name: ?overrideVariables[name]};
}

List<String> _validatedExecutableProbeNames(Iterable<String> executables) {
  final names = executables.toSet().toList()..sort();
  if (names.isEmpty ||
      names.any((name) => !RegExp(r'^[A-Za-z0-9._@+-]+$').hasMatch(name))) {
    throw ArgumentError.value(executables, 'executables');
  }
  return names;
}

/// Installs and controls persistent MonkeyMux ACP bridges over SSH.
final class MonkeyMuxAcpBridgeService {
  /// Creates a bridge service.
  ///
  /// [deviceLabel] tells other clients which device holds a chat's input; it
  /// defaults to [currentAcpDeviceLabel]. [clientToken] identifies this app
  /// process to the bridge so a reconnect reclaims its own lease; it defaults
  /// to a random value.
  MonkeyMuxAcpBridgeService({
    required MonkeyMuxInstallerService installer,
    MonkeyMuxService? monkeyMuxService,
    DiagnosticsLogger? diagnostics,
    String? deviceLabel,
    String? clientToken,
    Duration legacyStopWaitTimeout = _defaultLegacyStopWaitTimeout,
    Duration legacyStopWaitPollInterval = _defaultLegacyStopWaitPollInterval,
  }) : _installer = installer,
       _monkeyMuxService = monkeyMuxService,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance,
       _deviceLabel = deviceLabel,
       _clientToken = clientToken ?? _newClientToken(),
       _legacyStopWaitTimeout = legacyStopWaitTimeout,
       _legacyStopWaitPollInterval = legacyStopWaitPollInterval;

  final MonkeyMuxInstallerService _installer;
  final MonkeyMuxService? _monkeyMuxService;
  final DiagnosticsLogger _diagnostics;
  String? _deviceLabel;
  final String _clientToken;
  final Duration _legacyStopWaitTimeout;
  final Duration _legacyStopWaitPollInterval;

  String get _resolvedDeviceLabel => _deviceLabel ??= currentAcpDeviceLabel();

  // Attest to the store before turning the typed launch into shell text.
  // A custom invocation or a profile-scoped ID cannot be recovered with
  // the helper's default built-in launch.
  static bool _usesDefaultStore(String providerId, List<String> argv) {
    final builtin = acpBuiltinProviderForId(providerId);
    if (builtin == null ||
        builtin.launchProfileSupport != null ||
        argv.isEmpty) {
      return false;
    }
    final command = AcpLaunchCommand(
      executable: argv.first,
      arguments: argv.skip(1).toList(),
    );
    // A pinned package-runner fallback may need a download. Recovery
    // can only relaunch installed adapters.
    final fallback = builtin.adapterFallbackCommand;
    if (fallback != null && listEquals(command.arguments, fallback.arguments)) {
      return false;
    }
    return command == builtin.launchCommand ||
        isApprovedAcpBuiltinLaunchOverride(builtin, command) ||
        command ==
            applyAcpAgentLaunchSettings(
              provider: builtin,
              command: builtin.launchCommand,
              startInYoloMode: true,
            );
  }

  /// Starts a persistent bridge using the exact approved [launchArgv].
  ///
  /// When [replaceBridgeId] is provided, replaces that bridge in place inside
  /// the active MonkeyMux workspace instead of starting a separate bridge.
  ///
  /// [resumeSessionId] names the session the agent is started to load. The
  /// helper starts one agent for a session: a start that names one another
  /// bridge already runs is answered with that bridge
  /// ([MonkeyMuxAcpBridgeStartResult.existing]).
  Future<MonkeyMuxAcpBridgeStartResult> start({
    required SshSession session,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    bool? orchestratorMcp,
    OrchestratorMcpHandshakeAcquirer? orchestratorMcpHandshake,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? replaceBridgeId,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    final workspace = MonkeyMuxService.workspaceName(session);
    final resumeSession = _resumeSessionArgument(resumeSessionId);
    _validateLaunch(providerId, providerLabel, cwd);
    if (replaceBridgeId != null) {
      _validateBridgeId(replaceBridgeId);
      if (_monkeyMuxService == null ||
          MonkeyMuxService.workspaceName(session) == null) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'In-place ACP bridge replacement requires an active MonkeyMux '
          'workspace.',
        );
      }
    }
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
      confirmInstall: confirmInstall,
    );
    // Custom agents carry an arbitrary label and argv, which Windows cannot
    // always pass exactly. Built-in labels and argv are fixed and safe.
    if (installation.isWindows &&
        isAcpCustomProviderId(providerId) &&
        acpWindowsCustomLaunchProblem(
              label: providerLabel,
              argv: launchArgv,
              providerId: providerId,
            ) !=
            null) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
        'These agent arguments cannot be passed exactly on Windows.',
      );
    }
    final nativeAcpDefaultStore = _usesDefaultStore(providerId, launchArgv);
    final providerCommand = buildMonkeyMuxAcpProviderCommand(
      launchArgv,
      isWindows: installation.isWindows,
      providerId: providerId,
    );
    final startedAt = DateTime.now();
    OrchestratorMcpHandshakeLease? orchestratorLease;
    Future<MonkeyMuxOrchestratorPolicy> acquirePolicy() async {
      try {
        orchestratorLease = await orchestratorMcpHandshake!();
      } on Object {
        orchestratorLease = OrchestratorMcpHandshakeLease.unverified();
      }
      final lease = orchestratorLease!;
      return (enabled: lease.enabled, unverified: lease.unverified);
    }

    try {
      final policy = orchestratorMcpHandshake != null && replaceBridgeId == null
          ? await acquirePolicy()
          : (enabled: orchestratorMcp, unverified: false);
      // Installing the helper or acquiring policy can outlive an attachment.
      // Never start a replacement on the workspace the terminal switched to.
      _checkLaunchWorkspace(session, workspace);
      final message = await _runStartHelper(
        session,
        installation,
        cancelled: cancelled,
        providerId: providerId,
        providerLabel: providerLabel,
        providerCommand: providerCommand,
        nativeAcpDefaultStore: nativeAcpDefaultStore,
        cwd: cwd,
        policy: policy,
        replacementPolicy:
            replaceBridgeId != null && orchestratorMcpHandshake != null
            ? acquirePolicy
            : null,
        replaceBridgeId: replaceBridgeId,
        resumeSessionId: resumeSession,
      );
      _requireType(message, 'started');
      final bridgeId = _readBridgeId(message['bridgeId']);
      // Only a start that named a session can be answered with a bridge it
      // did not start.
      final existing = resumeSession != null && message['existing'] == true;
      _diagnostics.info(
        'acp.bridge',
        'start_success',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash(providerId),
          'bridgeId': bridgeId,
          'existing': existing,
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      return MonkeyMuxAcpBridgeStartResult(
        bridgeId: bridgeId,
        windowId: _readOptionalWindowId(message['windowId']),
        existing: existing,
      );
    } on Object catch (error, stackTrace) {
      _diagnostics.error(
        'acp.bridge',
        'start_failed',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash(providerId),
          'errorType': error.runtimeType,
          if (error is MonkeyMuxAcpBridgeException)
            'bridgeErrorKind': error.kind.name,
          if (error is MonkeyMuxAcpBridgeException)
            'refusal': ?error.startRefusal?.name,
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      orchestratorLease?.complete();
    }
  }

  /// Promotes a live terminal MonkeyMux window [windowId] into a persistent
  /// native ACP bridge in place, reusing the verified CLI session identity.
  Future<MonkeyMuxWindowPromoteResult> promoteWindow({
    required SshSession session,
    required String windowId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    bool? orchestratorMcp,
    OrchestratorMcpHandshakeAcquirer? orchestratorMcpHandshake,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    _validateLaunch(providerId, providerLabel, cwd);
    final monkeyMux = _monkeyMuxService;
    final sessionName = MonkeyMuxService.workspaceName(session);
    if (monkeyMux == null || sessionName == null) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Open in Native Chat requires an active MonkeyMux workspace.',
      );
    }
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
      confirmInstall: confirmInstall,
    );
    if (installation.isWindows &&
        isAcpCustomProviderId(providerId) &&
        acpWindowsCustomLaunchProblem(
              label: providerLabel,
              argv: launchArgv,
              providerId: providerId,
            ) !=
            null) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
        'These agent arguments cannot be passed exactly on Windows.',
      );
    }
    final nativeAcpDefaultStore = _usesDefaultStore(providerId, launchArgv);
    final providerCommand = buildMonkeyMuxAcpProviderCommand(
      launchArgv,
      isWindows: installation.isWindows,
      providerId: providerId,
    );
    final startedAt = DateTime.now();
    OrchestratorMcpHandshakeLease? orchestratorLease;
    if (orchestratorMcpHandshake != null) {
      try {
        orchestratorLease = await orchestratorMcpHandshake();
      } on Object {
        orchestratorLease = OrchestratorMcpHandshakeLease.unverified();
      }
    }
    try {
      _checkLaunchWorkspace(session, sessionName);
      final result = await monkeyMux.promoteWindowToAcp(
        session,
        sessionName,
        windowId: windowId,
        providerId: providerId,
        provider: providerLabel,
        command: providerCommand,
        nativeAcpDefaultStore: nativeAcpDefaultStore,
        cwd: cwd,
        orchestratorMcp: orchestratorLease != null
            ? orchestratorLease.enabled
            : orchestratorMcp,
        unverified: orchestratorLease?.unverified ?? false,
      );
      _diagnostics.info(
        'terminal_chat_bridge',
        'promote_bridge_started',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash(providerId),
          'bridgeId': result.bridgeId,
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      return result;
    } on Object catch (error, stackTrace) {
      _diagnostics.error(
        'terminal_chat_bridge',
        'promote_bridge_failed',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash(providerId),
          'errorType': error.runtimeType,
          if (error is MonkeyMuxAcpBridgeException)
            'bridgeErrorKind': error.kind.name,
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      orchestratorLease?.complete();
    }
  }

  Future<Map<String, Object?>> _runStartHelper(
    SshSession session,
    MonkeyMuxInstallation installation, {
    required String providerId,
    required String providerLabel,
    required String providerCommand,
    required bool nativeAcpDefaultStore,
    required String cwd,
    required MonkeyMuxOrchestratorPolicy policy,
    Future<MonkeyMuxOrchestratorPolicy> Function()? replacementPolicy,
    String? replaceBridgeId,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    final arguments = [
      'acp',
      'start',
      '--provider-id',
      providerId,
      '--provider',
      providerLabel,
      '--command',
      providerCommand,
      '--cwd',
      cwd,
      if (resumeSessionId != null) ...['--resume-session', resumeSessionId],
    ];
    final sessionName = MonkeyMuxService.workspaceName(session);
    final monkeyMuxService = _monkeyMuxService;
    if (monkeyMuxService == null || sessionName == null) {
      if (replaceBridgeId != null) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'In-place ACP bridge replacement requires an active MonkeyMux '
          'workspace.',
        );
      }
      // A standalone start can wait for another device's session claim
      // before launching the provider. Match the workspace start deadline.
      return _runHelper(
        session,
        installation,
        arguments,
        cancelled: cancelled,
        responseTimeout: const Duration(seconds: 25),
      );
    }

    // Host the ACP bridge directly inside the running MonkeyMux server. The
    // provider inherits the exact server login/security environment (including
    // Cursor's Keychain context) without a fragile nested detached helper.
    try {
      final result = await monkeyMuxService.startAcpBridge(
        session,
        sessionName,
        cancelled: cancelled,
        providerId: providerId,
        provider: providerLabel,
        command: providerCommand,
        nativeAcpDefaultStore: nativeAcpDefaultStore,
        cwd: cwd,
        orchestratorMcp: policy.enabled,
        unverified: policy.unverified,
        replacementPolicy: replacementPolicy,
        replaceBridgeId: replaceBridgeId,
        resumeSessionId: resumeSessionId,
      );
      if ((result.exitCode ?? 0) != 0 || result.output.trim().isEmpty) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'The MonkeyMux server could not start the ACP bridge.',
        );
      }
      return _decodeSingleFrame(
        utf8.encode(result.output.trim()),
        maxBytes: _metadataMaxBytes,
      );
    } on MonkeyMuxInstallException catch (error) {
      if (error.message == monkeyMuxCursorKeychainLockedMessage) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.keychainLocked,
          'The agent needs the Mac login keychain unlocked.',
        );
      }
      rethrow;
    }
  }

  /// Lists running bridges using only the helper's safe metadata schema.
  ///
  /// Background refreshes pass [SshExecPriority.low] so they queue behind
  /// user-visible work on the connection.
  Future<List<MonkeyMuxAcpBridgeMetadata>> list(
    SshSession session, {
    MonkeyMuxInstallConfirmation? confirmInstall,
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    final installation = await _installer.ensureInstalled(
      session,
      priority: priority,
      confirmInstall: confirmInstall,
    );
    final message = await _runHelper(session, installation, const [
      'acp',
      'list',
    ], priority: priority);
    _requireType(message, 'list');
    // The helper leaves the field out when no bridge runs on the host.
    final rawBridges = message['bridges'] ?? const <Object?>[];
    if (rawBridges is! List || rawBridges.length > _maxBridgeListEntries) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
        'The helper returned invalid bridge metadata.',
      );
    }
    final bridges = rawBridges
        .map(_parseBridgeMetadata)
        .toList(growable: false);
    _diagnostics.debug(
      'acp.bridge',
      'list_success',
      fields: {'connectionId': session.connectionId, 'count': bridges.length},
    );
    return bridges;
  }

  /// Reads safe metadata for [bridgeId].
  Future<MonkeyMuxAcpBridgeMetadata> status(
    SshSession session,
    String bridgeId,
  ) async {
    _validateBridgeId(bridgeId);
    final installation = await _installer.ensureInstalled(session);
    final message = await _runHelper(session, installation, [
      'acp',
      'status',
      bridgeId,
    ]);
    _requireType(message, 'status');
    final bridge = _parseBridgeMetadata(message['bridge']);
    if (bridge.id != bridgeId) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
        'The helper returned metadata for a different bridge.',
      );
    }
    return bridge;
  }

  /// Explicitly stops the remote provider and bridge.
  ///
  /// When [waitForExit] is true, waits until the remote bridge and its
  /// provider process have exited and released their runtime lock before
  /// returning, throwing [MonkeyMuxAcpBridgeErrorKind.stopTimeout] if the old
  /// process does not exit in time. [cancelled] can veto dispatch, including
  /// a legacy fallback. Once sent, the stop still waits for confirmation.
  Future<void> stop(
    SshSession session,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    _validateBridgeId(bridgeId);
    if (cancelled?.call() == true) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'The stop was cancelled before dispatch.',
      );
    }
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
    );
    if (!waitForExit) {
      await _sendStopRequest(
        session,
        installation,
        bridgeId,
        cancelled: cancelled,
      );
      _diagnostics.info(
        'acp.bridge',
        'stop_success',
        fields: {'connectionId': session.connectionId, 'bridgeId': bridgeId},
      );
      return;
    }

    final result = await _runCommandResult(
      session,
      _buildHelperCommand(installation, ['acp', 'stop', '--wait', bridgeId]),
      cancelled: cancelled,
    );
    if (result.timedOut) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.stopTimeout,
        'The previous agent process did not finish stopping in time.',
      );
    }
    final succeeded =
        result.exitCode == 0 ||
        (result.exitCode == null && result.stdout.isNotEmpty);
    if (succeeded) {
      if (result.stdout.isEmpty) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'The helper closed without a response.',
        );
      }
      final message = _decodeSingleFrame(
        result.stdout,
        maxBytes: _metadataMaxBytes,
      );
      _requireType(message, 'stopped');
      if (_readBridgeId(message['bridgeId']) != bridgeId) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper stopped a different bridge.',
        );
      }
      _diagnostics.info(
        'acp.bridge',
        'stop_success',
        fields: {
          'connectionId': session.connectionId,
          'bridgeId': bridgeId,
          'waited': true,
        },
      );
      return;
    }
    if (_isLegacyStopWaitUsageError(
      result,
      isWindows: installation.isWindows,
    )) {
      await _stopAndWaitLegacy(
        session,
        installation,
        bridgeId,
        cancelled: cancelled,
      );
      return;
    }
    if (result.stderr.contains(_acpBridgeStopTimeoutMessage)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.stopTimeout,
        'The previous agent process did not finish stopping in time.',
      );
    }
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.helperProcess,
      'The helper command failed.',
    );
  }

  /// Stops [bridgeId] unless a client is attached to it, and returns whether
  /// it is stopping.
  ///
  /// This is for a bridge the caller started and then gave up. A start by
  /// another device may have been answered with that bridge meanwhile, and
  /// its agent is then that device's to keep.
  Future<bool> stopIfUnattached(SshSession session, String bridgeId) async {
    _validateBridgeId(bridgeId);
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
    );
    final message = await _runHelper(session, installation, [
      'acp',
      'stop',
      '--unattached',
      bridgeId,
    ]);
    final type = message['type'];
    if (type != 'in_use') _requireType(message, 'stopping');
    if (_readBridgeId(message['bridgeId']) != bridgeId) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidFrame,
        'The helper answered for a different bridge.',
      );
    }
    final stopping = type != 'in_use';
    _diagnostics.info(
      'acp.bridge',
      stopping ? 'stop_success' : 'stop_spared_in_use',
      fields: {'connectionId': session.connectionId, 'bridgeId': bridgeId},
    );
    return stopping;
  }

  Future<void> _sendStopRequest(
    SshSession session,
    MonkeyMuxInstallation installation,
    String bridgeId, {
    bool Function()? cancelled,
  }) async {
    final message = await _runHelper(session, installation, [
      'acp',
      'stop',
      bridgeId,
    ], cancelled: cancelled);
    _requireType(message, 'stopping');
    if (_readBridgeId(message['bridgeId']) != bridgeId) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidFrame,
        'The helper stopped a different bridge.',
      );
    }
  }

  Future<void> _stopAndWaitLegacy(
    SshSession session,
    MonkeyMuxInstallation installation,
    String bridgeId, {
    bool Function()? cancelled,
  }) async {
    await _sendStopRequest(
      session,
      installation,
      bridgeId,
      cancelled: cancelled,
    );
    final probeCommand = _buildLegacyBridgeFilesProbeCommand(
      bridgeId,
      isWindows: installation.isWindows,
    );
    final elapsed = Stopwatch()..start();
    while (true) {
      final result = await _runCommandResult(session, probeCommand);
      if (!result.timedOut &&
          (result.exitCode == 0 ||
              (result.exitCode == null && result.stdout.isNotEmpty))) {
        final status = const Utf8Decoder(allowMalformed: true)
            .convert(result.stdout)
            .trim();
        if (status == 'gone') {
          _diagnostics.info(
            'acp.bridge',
            'stop_success',
            fields: {
              'connectionId': session.connectionId,
              'bridgeId': bridgeId,
              'waited': true,
              'legacyWait': true,
            },
          );
          return;
        }
        if (status != 'present') {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
            'The remote runtime check returned an unexpected status.',
          );
        }
      } else if (!result.timedOut) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'Could not verify that the previous agent process exited.',
        );
      }
      final remaining = _legacyStopWaitTimeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        _diagnostics.warning(
          'acp.bridge',
          'legacy_stop_wait_timeout',
          fields: {'connectionId': session.connectionId, 'bridgeId': bridgeId},
        );
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          'The previous agent process did not finish stopping in time.',
        );
      }
      final pollDelay = _legacyStopWaitPollInterval > Duration.zero
          ? _legacyStopWaitPollInterval
          : const Duration(milliseconds: 1);
      await Future<void>.delayed(remaining < pollDelay ? remaining : pollDelay);
    }
  }

  /// Creates a reconnecting ACP byte transport for an existing bridge.
  ///
  /// With [takeOver], the first attach takes the input lease from whichever
  /// client holds it. Without it, a lease held by another live client leaves
  /// the transport [MonkeyMuxAcpTransportStatus.heldElsewhere].
  MonkeyMuxAcpTransport connect({
    required Future<SshSession> Function() sessionProvider,
    required String bridgeId,
    required String providerId,
    Future<bool?> Function()? orchestratorMcpProvider,
    OrchestratorMcpHandshakeAcquirer? orchestratorMcpHandshake,
    List<Duration> reconnectBackoff = const [
      Duration(milliseconds: 200),
      Duration(milliseconds: 500),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 4),
      Duration(seconds: 4),
    ],
    Duration handshakeTimeout = const Duration(seconds: 10),
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
    Duration heartbeatInterval = const Duration(seconds: 30),
    DateTime Function()? clock,
    int maxFrameBytes = monkeyMuxAcpBridgeMaxFrameBytes,
  }) {
    _validateBridgeId(bridgeId);
    if (lastAcknowledgedSequence < 0) {
      throw ArgumentError.value(
        lastAcknowledgedSequence,
        'lastAcknowledgedSequence',
        'must not be negative',
      );
    }
    return MonkeyMuxAcpTransport._(
      installer: _installer,
      monkeyMux: _monkeyMuxService,
      sessionProvider: sessionProvider,
      bridgeId: bridgeId,
      providerHash: _providerHash(providerId),
      orchestratorMcpProvider: orchestratorMcpProvider,
      orchestratorMcpHandshake: orchestratorMcpHandshake,
      diagnostics: _diagnostics,
      reconnectBackoff: reconnectBackoff,
      handshakeTimeout: handshakeTimeout,
      lastAcknowledgedSequence: lastAcknowledgedSequence,
      deviceLabel: _resolvedDeviceLabel,
      clientToken: _clientToken,
      takeOver: takeOver,
      heartbeatInterval: heartbeatInterval,
      clock: clock ?? DateTime.now,
      maxFrameBytes: maxFrameBytes,
    );
  }

  Future<Map<String, Object?>> _runHelper(
    SshSession session,
    MonkeyMuxInstallation installation,
    List<String> arguments, {
    SshExecPriority priority = SshExecPriority.normal,
    Duration responseTimeout = _helperTimeout,
    bool Function()? cancelled,
  }) async {
    final command = _buildHelperCommand(installation, arguments);
    final workspace = MonkeyMuxService.workspaceName(session);
    final mux = _monkeyMuxService;
    try {
      final List<int> bytes;
      if (workspace != null && mux != null) {
        final result = await mux.runClientCommand(
          session,
          workspace,
          command,
          priority: priority,
          cancelled: cancelled,
        );
        if (result.exitCode != 0) {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
            'The helper command failed.',
          );
        }
        bytes = utf8.encode(result.output);
      } else {
        bytes = await session.runQueuedExec(() {
          if (cancelled?.call() == true) {
            throw const MonkeyMuxInstallException('Agent launch cancelled.');
          }
          return _readHelperOutput(
            session,
            command,
            responseTimeout,
            cancelled,
          );
        }, priority: priority);
      }
      if (bytes.isEmpty) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'The helper closed without a response.',
        );
      }
      return _decodeSingleFrame(bytes, maxBytes: _metadataMaxBytes);
    } on MonkeyMuxAcpBridgeException {
      rethrow;
    } on Object catch (error) {
      throw MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'The helper command failed (${error.runtimeType}).',
      );
    }
  }

  Future<List<int>> _readHelperOutput(
    SshSession session,
    String command,
    Duration responseTimeout,
    bool Function()? cancelled,
  ) async {
    final channel = await openSshExec(
      session.executeWhileAuthorized(command, cancelled),
      _helperTimeout,
    );
    final stderr = channel.stderr.listen((_) {}, onError: _ignoreStreamError);
    try {
      final bytes = <int>[];
      await for (final chunk in channel.stdout.timeout(responseTimeout)) {
        bytes.addAll(chunk);
        if (bytes.length > _metadataMaxBytes) {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
            'The helper response exceeded the metadata limit.',
          );
        }
      }
      return bytes;
    } finally {
      await stderr.cancel();
      channel.close();
    }
  }

  Future<_HelperExecResult> _runCommandResult(
    SshSession session,
    String command, {
    SshExecPriority priority = SshExecPriority.normal,
    Duration timeout = _helperTimeout,
    bool Function()? cancelled,
  }) async {
    final workspace = MonkeyMuxService.workspaceName(session);
    final mux = _monkeyMuxService;
    try {
      if (workspace != null && mux != null) {
        final result = await mux.runClientCommand(
          session,
          workspace,
          command,
          priority: priority,
          cancelled: cancelled,
        );
        if (result.timedOut) {
          return (
            stdout: const <int>[],
            stderr: _boundUtf8Text(result.output, _helperErrorStderrMaxBytes),
            exitCode: null,
            timedOut: true,
          );
        }
        if (result.exitCode != null && result.exitCode != 0) {
          return (
            stdout: const <int>[],
            stderr: _boundUtf8Text(result.output, _helperErrorStderrMaxBytes),
            exitCode: result.exitCode,
            timedOut: false,
          );
        }
        final bytes = utf8.encode(result.output);
        if (bytes.length > _metadataMaxBytes) {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
            'The helper response exceeded the metadata limit.',
          );
        }
        return (
          stdout: bytes,
          stderr: '',
          exitCode: result.exitCode,
          timedOut: false,
        );
      }
      return await session.runQueuedExec(
        () => _readHelperExecResult(
          session,
          command,
          timeout: timeout,
          cancelled: cancelled,
        ),
        priority: priority,
      );
    } on MonkeyMuxAcpBridgeException {
      rethrow;
    } on Object catch (error) {
      throw MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'The helper command failed (${error.runtimeType}).',
      );
    }
  }

  Future<_HelperExecResult> _readHelperExecResult(
    SshSession session,
    String command, {
    Duration timeout = _helperTimeout,
    bool Function()? cancelled,
  }) async {
    final channel = await openSshExec(
      session.executeWhileAuthorized(command, cancelled),
      timeout,
    );
    final stdoutBytes = BytesBuilder(copy: false);
    final stderrBytes = BytesBuilder(copy: false);
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    final stdoutSub = channel.stdout.listen(
      (chunk) {
        if (stdoutBytes.length + chunk.length > _metadataMaxBytes) {
          if (!stdoutDone.isCompleted) {
            stdoutDone.completeError(
              const MonkeyMuxAcpBridgeException(
                MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
                'The helper response exceeded the metadata limit.',
              ),
            );
          }
          return;
        }
        stdoutBytes.add(chunk);
      },
      onDone: () {
        if (!stdoutDone.isCompleted) stdoutDone.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!stdoutDone.isCompleted) {
          stdoutDone.completeError(error, stackTrace);
        }
      },
      cancelOnError: true,
    );
    final stderrSub = channel.stderr.listen(
      (chunk) {
        final remaining = _helperErrorStderrMaxBytes - stderrBytes.length;
        if (remaining <= 0) return;
        if (chunk.length <= remaining) {
          stderrBytes.add(chunk);
        } else {
          stderrBytes.add(Uint8List.sublistView(chunk, 0, remaining));
        }
      },
      onDone: () {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
      onError: (Object _) {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
      cancelOnError: true,
    );
    var finished = false;
    try {
      await Future.wait<void>([
        stdoutDone.future,
        stderrDone.future,
        channel.done,
      ], eagerError: true).timeout(timeout);
      finished = true;
    } on TimeoutException {
      return (
        stdout: stdoutBytes.takeBytes(),
        stderr: const Utf8Decoder(allowMalformed: true)
            .convert(stderrBytes.takeBytes()),
        exitCode: null,
        timedOut: true,
      );
    } finally {
      await stdoutSub.cancel();
      await stderrSub.cancel();
      if (finished) {
        channel.close();
      } else {
        await closeAbandonedSshExec(channel, grace: Duration.zero);
      }
    }
    return (
      stdout: stdoutBytes.takeBytes(),
      stderr: const Utf8Decoder(allowMalformed: true)
          .convert(stderrBytes.takeBytes()),
      exitCode: channel.exitCode,
      timedOut: false,
    );
  }
}

typedef _HelperExecResult = ({
  List<int> stdout,
  String stderr,
  int? exitCode,
  bool timedOut,
});

bool _isLegacyStopWaitUsageError(
  _HelperExecResult result, {
  required bool isWindows,
}) =>
    result.stdout.isEmpty &&
    (result.exitCode == null ||
        result.exitCode == 2 ||
        (isWindows && result.exitCode == 1)) &&
    result.stderr.contains('usage: monkeymux acp') &&
    !result.stderr.contains('stop [--wait]');

String _boundUtf8Text(String text, int maxBytes) {
  final bytes = utf8.encode(text);
  if (bytes.length <= maxBytes) return text;
  return const Utf8Decoder(allowMalformed: true)
      .convert(Uint8List.sublistView(bytes, 0, maxBytes));
}

String _buildLegacyBridgeFilesProbeCommand(
  String bridgeId, {
  required bool isWindows,
}) {
  if (isWindows) {
    final socketName = 'monkeymux-acp-$bridgeId.sock';
    final lifetimeName = 'monkeymux-acp-$bridgeId.alive';
    final script = [
      r"$ErrorActionPreference='Stop';",
      r'$r=$env:XDG_RUNTIME_DIR;',
      r"if(-not [string]::IsNullOrWhiteSpace($r)){$d=Join-Path (Join-Path $r 'monkeyssh') 'monkeymux'}",
      r" elseif(-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)){$d=Join-Path (Join-Path $env:USERPROFILE '.monkeyssh') 'run'}",
      ' else{exit 2};',
      r'if(-not (Test-Path -LiteralPath $d -PathType Container)){exit 3};',
      '\$s=${powerShellSingleQuote(socketName)};',
      '\$l=${powerShellSingleQuote(lifetimeName)};',
      r'$names=@(Get-ChildItem -LiteralPath $d -Force -Name);',
      r"if(($names -contains $s) -or ($names -contains $l)){'present'}else{'gone'}",
    ].join();
    return buildWindowsPowerShellCommand(script);
  }
  const script =
      r'case "${XDG_RUNTIME_DIR:-}" in '
      r'*[![:space:]]*) d="$XDG_RUNTIME_DIR/monkeyssh/monkeymux" ;; '
      r'*) [ -n "${HOME:-}" ] || exit 2; d="$HOME/.monkeyssh/run" ;; '
      'esac; '
      r'[ -d "$d" ] && [ -x "$d" ] || exit 3; '
      r's="$d/monkeymux-acp-$1.sock"; '
      r'l="$d/monkeymux-acp-$1.alive"; '
      r'if [ -e "$s" ] || [ -L "$s" ] || [ -e "$l" ] || [ -L "$l" ]; then '
      r"printf 'present\n'; else printf 'gone\n'; fi";
  return buildMonkeyMuxLoginShellSafeCommand([
    '/bin/sh',
    '-c',
    script,
    'monkeyssh',
    bridgeId,
  ]);
}

/// The byte pipe a transport attachment uses to reach its bridge.
abstract interface class _AcpBridgeChannel {
  /// Short diagnostics label for how this channel reaches the bridge.
  String get via;

  Stream<Uint8List> get output;

  /// Reports that the next [bytes] of [output] were processed.
  void consumed(int bytes);

  void write(Uint8List bytes);

  /// Optional fast path for bridge channels that consume UTF-16 JSON text.
  void writeText(String text) => write(utf8.encode(text));

  void close();
}

/// A bridge attached through `monkeymux acp connect` on its own SSH channel,
/// for connections without a MonkeyMux workspace that can relay it.
final class _SshAcpBridgeChannel implements _AcpBridgeChannel {
  _SshAcpBridgeChannel(this._session)
    : _stderr = _session.stderr.listen((_) {}, onError: _ignoreStreamError);

  final SSHSession _session;
  final StreamSubscription<Uint8List> _stderr;

  @override
  String get via => 'ssh';

  @override
  Stream<Uint8List> get output => _session.stdout;

  // The SSH channel window opens as output is read; pausing it applies
  // backpressure instead.
  @override
  void consumed(int bytes) {}

  @override
  void write(Uint8List bytes) => _session.write(bytes);

  @override
  void writeText(String text) => _session.write(utf8.encode(text));

  @override
  void close() {
    unawaited(_stderr.cancel());
    unawaited(
      closeAbandonedSshExec(_session)
          .then<void>((_) {}, onError: (Object _) {}),
    );
  }
}

/// An exited bridge or a dropped control channel is the same retryable loss an
/// SSH attach reports.
MonkeyMuxAcpBridgeException _monkeyMuxStreamNotOpened(Object error) =>
    MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.sshChannel,
      'The MonkeyMux bridge stream did not open (${error.runtimeType}).',
    );

/// A bridge relayed by the MonkeyMux server over the workspace control
/// connection, which holds no SSH channel of its own.
final class _MonkeyMuxAcpBridgeChannel implements _AcpBridgeChannel {
  _MonkeyMuxAcpBridgeChannel(this._stream);

  final MonkeyMuxAcpStream _stream;

  @override
  String get via => 'monkeymux';

  // The only error a stream reports is that it did not open.
  @override
  Stream<Uint8List> get output => _stream.output.handleError(
    (Object error) => throw _monkeyMuxStreamNotOpened(error),
  );

  @override
  void consumed(int bytes) => _stream.consumed(bytes);

  @override
  void write(Uint8List bytes) => _stream.write(bytes);

  @override
  void writeText(String text) {
    final stream = _stream;
    if (stream is MonkeyMuxAcpTextInput) {
      (stream as MonkeyMuxAcpTextInput).writeText(text);
    } else {
      stream.write(utf8.encode(text));
    }
  }

  @override
  void close() => _stream.close();
}

/// Reconnecting MonkeyMux bridge transport with byte and decoded ACP input.
final class MonkeyMuxAcpTransport
    implements
        AcpDecodedTransport,
        AcpDecodedOutputTransport,
        AcpHistoryTransport,
        AcpResendingTransport,
        AcpAuthBrowserTransport {
  MonkeyMuxAcpTransport._({
    required MonkeyMuxInstallerService installer,
    required MonkeyMuxService? monkeyMux,
    required Future<SshSession> Function() sessionProvider,
    required String bridgeId,
    required String providerHash,
    required Future<bool?> Function()? orchestratorMcpProvider,
    required OrchestratorMcpHandshakeAcquirer? orchestratorMcpHandshake,
    required DiagnosticsLogger diagnostics,
    required List<Duration> reconnectBackoff,
    required Duration handshakeTimeout,
    required int lastAcknowledgedSequence,
    required String deviceLabel,
    required String clientToken,
    required bool takeOver,
    required Duration heartbeatInterval,
    required DateTime Function() clock,
    required int maxFrameBytes,
  }) : _installer = installer,
       _monkeyMux = monkeyMux,
       _sessionProvider = sessionProvider,
       _bridgeId = bridgeId,
       _providerHash = providerHash,
       _orchestratorMcpProvider = orchestratorMcpProvider,
       _orchestratorMcpHandshake = orchestratorMcpHandshake,
       _diagnostics = diagnostics,
       _reconnectBackoff = List.unmodifiable(reconnectBackoff),
       _handshakeTimeout = handshakeTimeout,
       _lastDeliveredSequence = lastAcknowledgedSequence,
       _freshBaselineEstablished = lastAcknowledgedSequence > 0,
       _deviceLabel = deviceLabel,
       _clientToken = clientToken,
       _takeOverRequested = takeOver,
       // Resuming an earlier position means this chat held the lease before.
       _heldWriterLease = lastAcknowledgedSequence > 0,
       _heartbeatInterval = heartbeatInterval,
       _clock = clock,
       _maxFrameBytes = maxFrameBytes {
    if (_monkeyMux != null) {
      _controlReadySub = MonkeyMuxService.controlChannelReady.listen(
        _onControlChannelReady,
      );
    }
    scheduleMicrotask(() {
      _emitState(MonkeyMuxAcpTransportStatus.connecting);
      unawaited(_openChannel());
    });
  }

  final MonkeyMuxInstallerService _installer;
  final MonkeyMuxService? _monkeyMux;
  final Future<SshSession> Function() _sessionProvider;
  final String _bridgeId;
  final String _providerHash;
  final Future<bool?> Function()? _orchestratorMcpProvider;
  final OrchestratorMcpHandshakeAcquirer? _orchestratorMcpHandshake;
  final DiagnosticsLogger _diagnostics;
  final List<Duration> _reconnectBackoff;
  final Duration _handshakeTimeout;
  final String _deviceLabel;
  final String _clientToken;
  final Duration _heartbeatInterval;
  final DateTime Function() _clock;
  final int _maxFrameBytes;
  // Only the first handshake written takes the lease over, whether or not
  // its reply arrives. A later reconnect must not silently take back a lease
  // another device deliberately took meanwhile.
  bool _takeOverRequested;
  // Whether the last hello asked to take over.
  var _helloTookOver = false;
  bool _heldWriterLease;
  EngagementTimer? _heartbeatTimer;
  // Both input views share one single-subscription buffer. Outputs received
  // before subscription must remain available to whichever view is chosen.
  final _incoming = StreamController<AcpDecodedFrame>(sync: true);
  final _states = StreamController<MonkeyMuxAcpTransportState>.broadcast(
    sync: true,
  );
  final _errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast(
    sync: true,
  );
  final _authBrowserUrls = StreamController<Uri>.broadcast(sync: true);
  final _wireFrame = BytesBuilder(copy: false);
  // `counted` bytes hold flow credit that is returned as they are scanned.
  final _wireInputChunks =
      Queue<({int generation, Uint8List bytes, bool counted})>();
  var _activeWireInputCounted = true;
  _HistoryLoad? _historyLoad;
  // The last history load a worker built, while the bridge may still resend
  // output from before its end: a channel that dropped with updates the
  // worker had applied and this transport had not committed.
  ({String sessionId, Map<String, String> childParents, int through})?
  _absorbedHistory;
  var _decodingLargeFrame = false;
  final _outgoingFrame = BytesBuilder(copy: false);
  static const _maxPendingInputFrames = 32;
  static const _maxPendingInputBytes = monkeyMuxAcpBridgeMaxFrameBytes;

  final _pendingInputFrames = Queue<MonkeyMuxAcpInputFrame>();
  var _pendingInputBytes = 0;
  // What was written and may be lost if the channel drops.
  final _inputLog = MonkeyMuxAcpInputLog();
  AcpOpenRequests? _openRequests;
  // Set after a reconnect until everything the chat missed is here. Only then
  // is it known which of the input still means what the user meant by it.
  var _holdsInput = false;
  // Changes to a queue of prompts that came in meanwhile. The bridge may send
  // a prompt from it at once, ahead of the input held back.
  final _heldQueueOps = <Map<String, Object?>>[];
  // For each status request on this channel, oldest first: the input frames
  // written before it, whether somebody waits for the status itself, and the
  // lost prompts of unknown fate that the bridge had said it has no turn for.
  final _statusRequests =
      Queue<({int inputs, bool awaited, Set<Object> withoutTurn})>();
  // Unanswered prompts written on this transport keyed by JSON-RPC request ID,
  // so a lost lease can tell which overlapping prompts the bridge accepted.
  final _sentPrompts = <Object, _SentPrompt>{};
  var _evictedSentPrompts = false;
  var _lastWriterGeneration = 0;
  // The bridge's id for the last writer connection whose hello arrived. The
  // next hello names it, so the count the bridge reports is that
  // connection's even if a reconnect in between never got its hello back.
  String? _lastWriterClientId;
  var _channelInputCount = 0;
  Map<String, AcpInputDelivery>? _promptDeliveries;
  Map<Object, AcpInputDelivery>? _promptDeliveriesByRequestId;
  final _pendingReplayFrames = Queue<AcpDecodedFrame>();

  _AcpBridgeChannel? _channel;
  OrchestratorMcpHandshakeLease? _pendingOrchestratorHandshake;
  StreamSubscription<Uint8List>? _stdoutSubscription;
  // Cancelled in _doReleaseResources().
  // ignore: cancel_subscriptions
  StreamSubscription<MonkeyMuxControlChannelReadyEvent>? _controlReadySub;
  int? _lastHostId;
  String? _lastWorkspace;
  Timer? _reconnectTimer;
  Timer? _handshakeTimer;
  Future<void>? _closeFuture;
  Future<void>? _releaseFuture;
  var _generation = 0;
  var _reconnectAttempt = 0;
  // Connections in a row that the bridge accepted and that broke off without
  // bringing the chat any further. They space out the next ones, but never
  // make the transport give up: the bridge is there.
  var _fruitlessConnections = 0;
  var _connectionFirstSequence = 0;
  final _connectedFor = clock.stopwatch();
  static const _stableConnection = Duration(seconds: 10);
  // The history this connection has brought, and the most that any did since
  // the chat last got further. A connection that starts the same history over
  // makes no progress until it gets past that.
  var _historyBytes = 0;
  var _mostHistoryBytes = 0;
  final _sinceHistoryGrew = clock.stopwatch();
  final _sinceBytes = clock.stopwatch();
  static const _historyStall = Duration(seconds: 30);
  var _retryImmediatelyOnFailure = false;
  late int _lastDeliveredSequence;
  late bool _freshBaselineEstablished;
  var _skippedHistoricalReplay = false;
  var _pendingOnlyHandshakeRequested = false;
  var _acceptsPendingFrames = false;
  var _directReplayInProgress = false;
  // A replacement transport may queue its setup request before its first
  // handshake. After any completed handshake, rejecting disconnected writes
  // prevents an already-sent request from being duplicated on reconnect.
  var _connected = false;
  var _closed = false;
  var _terminalFailure = false;
  Completer<MonkeyMuxAcpBridgeMetadata>? _statusWaiter;
  var _statusRequested = false;
  var _replayComplete = false;
  int? _handshakeHighWaterSequence;
  var _pendingHandshakeRequestCount = 0;
  int? _replayWindowRetainedFrom;
  int? _replayWindowHighWaterSequence;
  Uint8List? _activeWireInputChunk;
  var _activeWireInputOffset = 0;
  var _wireInputPumpActive = false;

  /// Whether output is taken in as background work: in short turns with a
  /// pause after each, so a history load for a window nobody is looking at
  /// leaves each frame room to draw. Flow control keeps the server from
  /// sending far ahead, so decryption and control-line parsing slow with it.
  bool backgroundIngest = false;
  var _wireInputPumpYieldCount = 0;
  var _wireInputPumpByteCount = 0;
  Stopwatch? _wireInputPumpStopwatch;
  // Bytes received but not yet scanned by the pump. Past the pause mark the
  // channel's subscription is paused: an SSH channel then stops reading and a
  // MonkeyMux stream withholds its acknowledgements, so the bridge waits.
  var _wireInputQueuedBytes = 0;
  // Identifies the subscription this pump paused, which a reconnect replaces.
  Object? _wireInputPausedSubscription;
  static const _wireInputPauseBytes = 1024 * 1024;
  static const _wireInputResumeBytes = 256 * 1024;

  /// Typed connection lifecycle updates.
  Stream<MonkeyMuxAcpTransportState> get states => _states.stream;

  /// Typed bridge errors kept separate from raw ACP bytes.
  Stream<MonkeyMuxAcpBridgeException> get errors => _errors.stream;

  /// Opaque remote bridge identifier.
  String get bridgeId => _bridgeId;

  /// Latest bridge event sequence delivered and acknowledged.
  int get lastDeliveredSequence => _lastDeliveredSequence;

  /// Whether the writer handshake completed.
  bool get isConnected => _connected;

  /// Whether the bridge still sends, or has yet to send, what the chat missed.
  ///
  /// A replay can end short of the sequence the handshake advertised, so an
  /// answered status request counts too; see [waitForReplay].
  bool get _awaitsHistory =>
      !_replayComplete &&
      (!_connected ||
          _acceptsPendingFrames ||
          _lastDeliveredSequence < (_handshakeHighWaterSequence ?? 0));

  @override
  Duration get historyAllowance {
    if (_closed || _terminalFailure || !_sinceHistoryGrew.isRunning) {
      return Duration.zero;
    }
    final left = _historyStall - _sinceHistoryGrew.elapsed;
    return left > Duration.zero ? left : Duration.zero;
  }

  void _noteHistory(int bytes) {
    _sinceBytes
      ..reset()
      ..start();
    if (!_awaitsHistory) return;
    _historyBytes += bytes;
    if (_historyBytes <= _mostHistoryBytes) return;
    _mostHistoryBytes = _historyBytes;
    _sinceHistoryGrew
      ..reset()
      ..start();
  }

  /// Judges the connection that is being given up.
  void _noteConnectionEnd() {
    if (!_connected) return;
    if (_lastDeliveredSequence > _connectionFirstSequence) {
      _mostHistoryBytes = 0;
      _fruitlessConnections = 0;
    } else if (!_awaitsHistory && _connectedFor.elapsed >= _stableConnection) {
      _fruitlessConnections = 0;
    } else {
      _fruitlessConnections += 1;
    }
  }

  /// Nudges a reconnecting transport to retry right away instead of waiting out
  /// its backoff timer.
  ///
  /// When [resetAttempts] is `true` (an explicit user retry), the backoff
  /// counter resets: a sleeping backoff timer wakes immediately, an already
  /// open channel stalled waiting on its hello reply is dropped and replaced,
  /// and an in-flight channel open is allowed to finish (skipping backoff on
  /// failure) rather than issuing duplicate concurrent open requests.
  bool reconnectNow({bool resetAttempts = false}) {
    if (_closed || _terminalFailure || _connected) return false;
    final hadTimer = _reconnectTimer != null;
    final hasOpenChannel = _channel != null;
    if (!hadTimer && !resetAttempts) return false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (resetAttempts) {
      _reconnectAttempt = 0;
      _fruitlessConnections = 0;
    }
    if (!hadTimer && !hasOpenChannel) {
      // An open attempt is already in flight before any channel exists. Keep
      // it so we neither orphan a shared control-channel request nor queue a
      // duplicate SSH open, and retry immediately if it fails.
      _retryImmediatelyOnFailure = true;
      _diagnostics.info(
        'acp.transport',
        'reconnect_nudged',
        fields: {
          'providerHash': _providerHash,
          'bridgeId': _bridgeId,
          'attempt': _reconnectAttempt,
          'resetAttempts': resetAttempts,
          'cancelledBackoff': false,
          'coalescedInFlightOpen': true,
        },
      );
      return true;
    }
    _retryImmediatelyOnFailure = false;
    if (hasOpenChannel) {
      _dropChannel();
    }
    _diagnostics.info(
      'acp.transport',
      'reconnect_nudged',
      fields: {
        'providerHash': _providerHash,
        'bridgeId': _bridgeId,
        'attempt': _reconnectAttempt,
        'resetAttempts': resetAttempts,
        'cancelledBackoff': hadTimer,
        'coalescedInFlightOpen': false,
      },
    );
    unawaited(_openChannel());
    return true;
  }

  void _onControlChannelReady(MonkeyMuxControlChannelReadyEvent event) {
    if (_closed || _terminalFailure || _connected) return;
    if (_lastHostId == null ||
        _lastWorkspace == null ||
        event.hostId != _lastHostId ||
        event.sessionName != _lastWorkspace) {
      return;
    }
    reconnectNow();
  }

  /// Whether the first handshake deliberately skipped superseded replay.
  bool didSkipHistoricalReplay() => _skippedHistoricalReplay;

  /// Whether the last fresh handshake replayed [sessionId]'s conversation from
  /// its first message, as the bridge itself said. Its history then needs no
  /// `session/load`.
  bool deliveredWholeConversation(String sessionId) =>
      _wholeSessions.contains(sessionId);
  var _wholeSessions = const <String>{};

  /// Whether the last fresh handshake replayed only the end of [sessionId]'s
  /// conversation, and the bridge has what came before. [requestHistory]
  /// brings it.
  bool leftEarlierMessages(String sessionId) =>
      _earlierSessions.contains(sessionId);
  var _earlierSessions = const <String>{};

  /// How much of [sessionId]'s conversation the last fresh handshake replayed,
  /// in bytes and with the work of its subagents.
  int replayedBytes(String sessionId) => _replayedBytes[sessionId] ?? 0;
  var _replayedBytes = const <String, int>{};

  /// Whether the agent had [sessionId] open at the last handshake, as the
  /// bridge itself said. An older bridge does not say.
  bool agentHasOpen(String sessionId) => _agentSessions.contains(sessionId);
  var _agentSessions = const <String>{};

  /// The bridge as its last hello described it, or `null` before the first.
  MonkeyMuxAcpBridgeMetadata? get handshakeMetadata => _handshakeMetadata;
  MonkeyMuxAcpBridgeMetadata? _handshakeMetadata;

  /// Whether the bridge's last hello advertised the agent handoff tools.
  bool get supportsAgentHandoff => _supportsAgentHandoff;
  var _supportsAgentHandoff = false;

  /// Whether the bridge's last hello advertised `shared_attach`, so other
  /// devices may be attached to it at the same time.
  bool get sharesAttach => _bridgeSharesAttach;
  var _bridgeSharesAttach = false;

  /// Says which sessions this client has open, in place of what it said
  /// before. A bridge that shares the chat gives the agent's request about
  /// one chat to a device that has that chat open. It cannot work that out
  /// from what a client sends the agent: a client joins a chat whose turn is
  /// running, and closes any chat, without sending the agent anything.
  void setOpenSessions(Iterable<String> sessions) {
    final next = SplayTreeSet<String>.of(
      sessions.where(
        (session) =>
            session.isNotEmpty &&
            !session.contains('\u0000') &&
            utf8.encode(session).length <= _maxOpenSessionIdBytes,
      ),
    ).take(_maxOpenSessions).toList(growable: false);
    if (listEquals(next, _openSessions)) return;
    _openSessions = next;
    _declareOpenSessions();
  }

  var _openSessions = const <String>[];
  // The sessions the hello on this channel named.
  var _helloSessions = const <String>[];
  // What the bridge was last told on this channel, or null when it was told
  // nothing: a hello that names no session leaves the bridge's record as an
  // earlier channel of this client left it.
  List<String>? _declaredSessions;
  // The bridge remembers this many sessions, of IDs up to this size.
  static const _maxOpenSessions = 64;
  static const _maxOpenSessionIdBytes = 4096;

  void _declareOpenSessions() {
    if (!_connected || !_bridgeSharesAttach || _closed || _terminalFailure) {
      return;
    }
    if (_declaredSessions case final declared?
        when listEquals(declared, _openSessions)) {
      return;
    }
    final sessions = _openSessions;
    try {
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'sessions',
        'sessions': sessions,
      });
      _declaredSessions = sessions;
    } on Object catch (error) {
      _handleChannelLoss(_generation, error);
    }
  }

  /// Whether the bridge's last hello advertised `shared_queue`, so a prompt
  /// that has to wait is queued in the bridge, which sends it.
  bool get sharesQueue => _bridgeSharesQueue;
  var _bridgeSharesQueue = false;

  /// Sends the bridge one change to a session's queue of prompts, and
  /// returns whether it was written. The bridge answers a change that
  /// carries a `ref`. One that was not written, or not answered before the
  /// channel dropped, is for the caller to send again once connected: the
  /// bridge takes each change twice without harm.
  bool sendQueueOp(Map<String, Object?> op) {
    if (!_connected || !_bridgeSharesQueue || _closed || _terminalFailure) {
      return false;
    }
    if (_holdsInput) {
      _heldQueueOps.add(op);
      return true;
    }
    try {
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'queue',
        'data': op,
      });
      return true;
    } on Object catch (error) {
      _handleChannelLoss(_generation, error);
      return false;
    }
  }

  /// Whether the bridge's last hello advertised `history_pages`, so that
  /// [requestHistory] brings any part of a conversation.
  bool get pagesHistory => _bridgePagesHistory;
  var _bridgePagesHistory = false;

  /// Whether the bridge's last hello advertised `history_rewinds`, so that
  /// [requestHistory] brings what a rewind left.
  bool get sendsRewoundHistory => _bridgeSendsRewoundHistory;
  var _bridgeSendsRewoundHistory = false;

  /// Whether the bridge's last hello advertised `late_pictures`, so that
  /// [requestHistory] brings the pictures it holds back.
  bool get sendsLatePictures => _bridgeSendsLatePictures && _connected;
  var _bridgeSendsLatePictures = false;

  final _historyRequests = <int, Completer<String>>{};
  var _lastHistoryRef = 0;

  /// Asks the bridge for the list of a conversation's prompts or for a page of
  /// it, and completes with the body of the answer: gzipped JSON in base64.
  ///
  /// Fails when the channel drops or the bridge falls silent. Asking again does
  /// no harm, but the bridge then sends the whole answer once more.
  Future<String> requestHistory(Map<String, Object?> request) {
    if (!_connected || !_bridgePagesHistory || _closed || _terminalFailure) {
      return Future.error(
        const AcpTransportClosedException('The ACP bridge is not connected.'),
      );
    }
    final ref = ++_lastHistoryRef;
    final answer = _historyRequests[ref] = Completer<String>();
    try {
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'history',
        'data': {...request, 'ref': ref},
      });
    } on Object catch (error) {
      _handleChannelLoss(_generation, error);
    }
    return _awaitHistory(
      answer,
      clock.stopwatch()..start(),
      _historySilence,
    ).whenComplete(() => _historyRequests.remove(ref));
  }

  Future<String> _awaitHistory(
    Completer<String> answer,
    Stopwatch asked,
    Duration wait,
  ) => answer.future.timeout(
    wait,
    onTimeout: () {
      // A page with a picture can take a slow link minutes, and may be behind
      // other output.
      final left = _historySilence - _sinceBytes.elapsed;
      if (left <= Duration.zero || asked.elapsed >= _historyLimit) {
        throw TimeoutException('The bridge sent no history', asked.elapsed);
      }
      return _awaitHistory(answer, asked, left);
    },
  );

  static const _historySilence = Duration(seconds: 30);

  /// Ends the wait for an answer that never comes while the agent goes on.
  static const _historyLimit = Duration(minutes: 10);

  void _handleHistory(Map<String, Object?> message) {
    final data = message['data'];
    if (data is! Map) return;
    final answer = _historyRequests.remove(data['ref']);
    if (answer == null) return;
    if (data['body'] case final String body) {
      answer.complete(body);
    } else {
      answer.completeError(
        const FormatException('The bridge sent an invalid history answer.'),
      );
    }
  }

  void _failHistoryRequests() {
    final waiting = _historyRequests.values.toList();
    _historyRequests.clear();
    for (final answer in waiting) {
      answer.completeError(
        const AcpTransportClosedException('The ACP bridge disconnected.'),
      );
    }
  }

  /// Whether the bridge's last hello advertised `open_url` (and therefore
  /// delivers sensitive auth-URL polling responses privately without replay).
  bool get supportsPrivateAuthUrlPolling => _supportsPrivateAuthUrlPolling;
  var _supportsPrivateAuthUrlPolling = false;

  @override
  Stream<Uri> get authBrowserUrls => _authBrowserUrls.stream;

  /// Waits until this attachment's buffered replay has arrived.
  ///
  /// A fresh handshake ends its replay with a marker of its own. Any other
  /// replay is over once the bridge answers a status request queued after it,
  /// which also works when overflow omitted the advertised final sequence.
  Future<void> waitForReplay({Duration timeout = const Duration(seconds: 60)}) {
    if (_replayComplete && !_closed && !_terminalFailure) return Future.value();
    return Future.any([
      (_replayEnd ??= Completer<void>()).future,
      readStatus(timeout: timeout).then<void>((_) {}),
    ]);
  }

  Completer<void>? _replayEnd;

  void _markReplayComplete() {
    _replayComplete = true;
    _replayEnd?.complete();
    _replayEnd = null;
  }

  /// Reads current turn state on this attachment's existing SSH channel.
  Future<MonkeyMuxAcpBridgeMetadata> readStatus({
    Duration timeout = const Duration(seconds: 60),
  }) {
    if (_closed || _terminalFailure) {
      return Future.error(
        const AcpTransportClosedException(
          'The ACP bridge transport is closed.',
        ),
      );
    }
    final waiter = _statusWaiter ??= Completer<MonkeyMuxAcpBridgeMetadata>();
    _requestStatus();
    return _awaitStatus(waiter, timeout, timeout);
  }

  Future<MonkeyMuxAcpBridgeMetadata> _awaitStatus(
    Completer<MonkeyMuxAcpBridgeMetadata> waiter,
    Duration timeout,
    Duration wait,
  ) => waiter.future.timeout(
    wait,
    onTimeout: () {
      // The status comes behind the chat's history.
      final allowance = historyAllowance;
      if (allowance > Duration.zero) {
        return _awaitStatus(waiter, timeout, allowance);
      }
      final error = TimeoutException(
        'Timed out reading ACP bridge status',
        timeout,
      );
      if (identical(_statusWaiter, waiter) && _statusRequested) {
        // Status frames carry no request id. Reconnect before retrying so
        // a late idle response cannot complete a newer turn's poll.
        _handleChannelLoss(_generation, error);
      }
      throw error;
    },
  );

  void _requestStatus({bool withHello = false}) {
    if (!_connected && !withHello) return;
    if (_statusWaiter == null || _statusRequested) return;
    _statusRequested = true;
    _sendStatusRequest(awaited: true);
  }

  /// The bridge reads in order and answers a status request itself, so the
  /// answer also tells that it has all input written before the request.
  void _sendStatusRequest({
    bool awaited = false,
    Set<Object> withoutTurn = const {},
  }) {
    _statusRequests.add((
      inputs: _channelInputCount,
      awaited: awaited,
      withoutTurn: withoutTurn,
    ));
    _inputLog.askedForConfirmation();
    try {
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'status',
      });
    } on Object catch (error) {
      _handleChannelLoss(_generation, error);
    }
  }

  void _failStatusWait(Object error) {
    final waiter = _statusWaiter;
    _statusWaiter = null;
    waiter?.completeError(error);
  }

  /// Byte view of [incomingFrames], encoded lazily per listener. Production
  /// consumes the decoded frames, so no frame is re-encoded unless asked.
  @override
  Stream<List<int>> get incoming => _incoming.stream.map(
    (frame) => utf8.encode('${jsonEncode(frame.message)}\n'),
  );

  @override
  Stream<AcpDecodedFrame> get incomingFrames => _incoming.stream;

  @override
  Object? prepareMessage(AcpJsonMap message, {required int maxPayloadBytes}) {
    if (_closed || _terminalFailure) {
      throw const AcpTransportClosedException(
        'The ACP bridge transport is closed.',
      );
    }
    return _prepareAcpInputMessage(
      message,
      maxPayloadBytes: maxPayloadBytes,
      maxBytes: _maxFrameBytes,
    );
  }

  @override
  Future<void> writePreparedMessage(Object prepared) async {
    if (_closed || _terminalFailure) {
      throw const AcpTransportClosedException(
        'The ACP bridge transport is closed.',
      );
    }
    _enqueuePendingInput(prepared as MonkeyMuxAcpInputFrame);
    _flushPendingInput();
  }

  /// Prepares and writes one decoded JSON-RPC message directly.
  ///
  /// Returns `false` if [message] exceeds [maxPayloadBytes].
  Future<bool> writeMessage(
    AcpJsonMap message, {
    required int maxPayloadBytes,
  }) async {
    final prepared = prepareMessage(message, maxPayloadBytes: maxPayloadBytes);
    if (prepared == null) return false;
    await writePreparedMessage(prepared);
    return true;
  }

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed || _terminalFailure) {
      throw const AcpTransportClosedException(
        'The ACP bridge transport is closed.',
      );
    }
    // While reconnecting, frames queue like pre-handshake input and flush
    // once the new channel completes its handshake. Rejecting them would make
    // the JSON-RPC connection tear down an attachment that is about to resume.
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var start = 0;
    while (start < data.length) {
      final newline = data.indexOf(0x0a, start);
      if (newline < 0) {
        final remaining = data.length - start;
        if (_outgoingFrame.length + remaining > _maxFrameBytes) {
          _outgoingFrame.clear();
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
            'The ACP input frame exceeded the bridge limit.',
          );
        }
        _outgoingFrame.add(
          start == 0 ? data : Uint8List.sublistView(data, start),
        );
        break;
      }
      final segmentLen = newline - start;
      if (_outgoingFrame.length + segmentLen > _maxFrameBytes) {
        _outgoingFrame.clear();
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
          'The ACP input frame exceeded the bridge limit.',
        );
      }
      Uint8List frame;
      if (_outgoingFrame.isEmpty) {
        var end = newline;
        if (end > start && data[end - 1] == 0x0d) end -= 1;
        frame = Uint8List.sublistView(data, start, end);
      } else {
        if (segmentLen > 0) {
          _outgoingFrame.add(Uint8List.sublistView(data, start, newline));
        }
        frame = _outgoingFrame.takeBytes();
        if (frame.isNotEmpty && frame.last == 0x0d) {
          frame = Uint8List.sublistView(frame, 0, frame.length - 1);
        }
      }
      start = newline + 1;
      if (frame.isEmpty) continue;
      _enqueuePendingInput(
        _prepareAcpInputFrame(frame, maxBytes: _maxFrameBytes),
      );
    }
    _flushPendingInput();
  }

  @override
  Future<void> close() => _closeFuture ??= _closeLocal();

  Future<OrchestratorMcpHandshakeLease?>
  _acquireOrchestratorMcpHandshake() async {
    final acquirer = _orchestratorMcpHandshake;
    if (acquirer != null) {
      try {
        return await acquirer();
      } on Object {
        // Fail closed when acquiring the per-host workspace orchestrator
        // policy fails so a reconnect never leaves orchestration enabled.
        return OrchestratorMcpHandshakeLease.unverified();
      }
    }
    final provider = _orchestratorMcpProvider;
    if (provider == null) return null;
    try {
      return OrchestratorMcpHandshakeLease(enabled: await provider());
    } on Object {
      // Fail closed when reading the per-host workspace orchestrator flag
      // fails so a reconnect never leaves orchestration enabled unexpectedly.
      return OrchestratorMcpHandshakeLease.unverified();
    }
  }

  void _completePendingOrchestratorHandshake() {
    final lease = _pendingOrchestratorHandshake;
    _pendingOrchestratorHandshake = null;
    lease?.complete();
  }

  Future<void> _openChannel() async {
    if (_closed || _terminalFailure) return;
    final generation = ++_generation;
    _channelInputCount = 0;
    SshSession? session;
    _AcpBridgeChannel? channel;
    try {
      session = await _sessionProvider();
      if (_closed || _terminalFailure || generation != _generation) return;
      _lastHostId = session.hostId;
      _lastWorkspace = MonkeyMuxService.acpStreamWorkspaceName(
        session,
        _bridgeId,
      );
      final installation = await _installer.ensureInstalled(
        session,
        priority: SshExecPriority.normal,
      );
      if (_closed || _terminalFailure || generation != _generation) return;
      channel = await _openMonkeyMuxChannel(
        session,
        generation,
        installedVersion: installation.version,
      );
      if (_closed || _terminalFailure || generation != _generation) {
        channel?.close();
        return;
      }
      if (channel == null) {
        final ssh = session;
        channel = _SshAcpBridgeChannel(
          await ssh.openNativeChatChannel(() {
            if (_closed || _terminalFailure || generation != _generation) {
              throw const AcpTransportClosedException(
                'The ACP attachment closed.',
              );
            }
            return openSshExec(
              ssh.execute(
                _buildHelperCommand(installation, [
                  'acp',
                  'connect',
                  _bridgeId,
                ]),
              ),
              _handshakeTimeout,
            );
          }),
        );
      }
      if (_closed || _terminalFailure || generation != _generation) {
        channel.close();
        return;
      }
      // Read and coordinate the per-host orchestrator flag only after channel
      // establishment so a slow open cannot send a stale cached grant after a
      // live revocation.
      final orchestratorLease = await _acquireOrchestratorMcpHandshake();
      if (_closed || _terminalFailure || generation != _generation) {
        orchestratorLease?.cancel();
        channel.close();
        return;
      }
      final orchestratorMcp = orchestratorLease?.enabled;
      _channel = channel;
      _pendingOrchestratorHandshake = orchestratorLease;
      _stdoutSubscription = channel.output.listen(
        (bytes) => _handleWireBytes(bytes, generation),
        onError: (Object error, StackTrace stackTrace) =>
            _handleChannelLoss(generation, error),
        onDone: () => _handleChannelLoss(generation, null),
        cancelOnError: false,
      );
      if (_historyLoad case final load? when !load.finishing) {
        _routeRawOutput(load);
      }
      _handshakeTimer?.cancel();
      _handshakeTimer = Timer(
        _handshakeTimeout,
        () => _handleChannelLoss(
          generation,
          TimeoutException('ACP bridge handshake timed out'),
        ),
      );
      _pendingOnlyHandshakeRequested =
          !_freshBaselineEstablished && _lastDeliveredSequence == 0;
      _acceptsPendingFrames = false;
      if (_pendingOnlyHandshakeRequested) {
        _wholeSessions = const {};
        _earlierSessions = const {};
      }
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'hello',
        'bridgeId': _bridgeId,
        'lastAck': _lastDeliveredSequence,
        if (_pendingOnlyHandshakeRequested) 'replayMode': 'adaptive',
        // Bridges without the writer lease ignore these fields.
        'capabilities': [
          monkeyMuxAcpWriterLeaseCapability,
          monkeyMuxAcpSharedAttachCapability,
          monkeyMuxAcpSharedQueueCapability,
          kAcpBackgroundWorkBridgeCapability,
          monkeyMuxAcpOpenUrlCapability,
          monkeyMuxAcpSessionSetupCapability,
          monkeyMuxAcpHistoryPagesCapability,
          monkeyMuxAcpLatePicturesCapability,
          if (_pendingOnlyHandshakeRequested) 'transcript_tail',
        ],
        'deviceLabel': _deviceLabel,
        'clientToken': _clientToken,
        // Bridges that do not share the chat ignore this field.
        if (_openSessions.isNotEmpty) 'sessions': _openSessions,
        if (_takeOverRequested) 'takeover': true,
        'previousClientId': ?_lastWriterClientId,
        'orchestratorMcp': ?orchestratorMcp,
        if (orchestratorLease?.unverified ?? false)
          'orchestratorMcpUnverified': true,
      });
      // Asked for along with the hello, the status that ends a resumed replay
      // costs no round trip of its own. A bridge that refuses the hello reads
      // no further.
      _requestStatus(withHello: true);
      // What this chat missed also decides over the input the last channel lost.
      if (_statusRequests.isEmpty && _mayHoldInput) _sendStatusRequest();
      _helloSessions = _openSessions;
      _declaredSessions = null;
      // The bridge may act on this hello even if its reply is lost, so a
      // reconnect asks again only through a deliberate take over.
      _helloTookOver = _takeOverRequested;
      _takeOverRequested = false;
      _diagnostics.debug(
        'acp.transport',
        'attach_opened',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash,
          'bridgeId': _bridgeId,
          'attempt': _reconnectAttempt,
          'sequence': _lastDeliveredSequence,
          'via': channel.via,
        },
      );
    } on Object catch (error) {
      if (channel != null && identical(_channel, channel)) {
        _handleChannelLoss(generation, error);
        return;
      }
      channel?.close();
      if (generation == _generation && !_closed && !_terminalFailure) {
        _scheduleReconnect(error);
      }
    }
  }

  /// Opens the bridge over the workspace control connection, or returns
  /// `null` when this connection needs an SSH channel of its own.
  Future<_AcpBridgeChannel?> _openMonkeyMuxChannel(
    SshSession session,
    int generation, {
    required String installedVersion,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return null;
    final MonkeyMuxAcpStream? stream;
    try {
      stream = await monkeyMux.openAcpStream(
        session,
        _bridgeId,
        installedVersion: installedVersion,
      );
    } on Object catch (error) {
      throw _monkeyMuxStreamNotOpened(error);
    }
    if (stream == null) return null;
    if (_closed || _terminalFailure || generation != _generation) {
      stream.close();
      return null;
    }
    return _MonkeyMuxAcpBridgeChannel(stream);
  }

  void _handleWireBytes(Uint8List bytes, int generation) {
    if (generation != _generation || _closed || _terminalFailure) return;
    _noteHistory(bytes.length);
    final load = _historyLoad;
    if (load != null) {
      // Decoded before the stream began handing its output over undecoded.
      final channel = _channel;
      load.give(
        bytes,
        credit: (
          bytes: bytes.length,
          give: () {
            if (identical(channel, _channel)) channel?.consumed(bytes.length);
          },
        ),
      );
      // A channel without flow credit is bounded by pausing it instead.
      final subscription = _stdoutSubscription;
      if (load.unreadBytes > _wireInputPauseBytes &&
          _wireInputPausedSubscription == null &&
          subscription != null) {
        subscription.pause();
        _wireInputPausedSubscription = subscription;
      }
      return;
    }
    _wireInputChunks.add((generation: generation, bytes: bytes, counted: true));
    _wireInputQueuedBytes += bytes.length;
    final subscription = _stdoutSubscription;
    if (_wireInputQueuedBytes > _wireInputPauseBytes &&
        _wireInputPausedSubscription == null &&
        subscription != null) {
      subscription.pause();
      _wireInputPausedSubscription = subscription;
    }
    _wireInputPumpStopwatch ??= Stopwatch()..start();
    _wireInputPumpByteCount += bytes.length;
    if (_wireInputPumpActive) return;
    _wireInputPumpActive = true;
    unawaited(_pumpWireInput());
  }

  Future<void> _pumpWireInput() async {
    final leavePace = backgroundIngest ? BackgroundIngestPace.enter() : null;
    try {
      while (!_closed && !_terminalFailure) {
        // Timed on the clock its pauses run on, so that a test in fake time
        // never pauses because the machine was slow.
        final turn = clock.stopwatch()..start();
        final timeBudget = backgroundIngest
            ? _backgroundWireInputTimeBudget
            : _wireInputTimeBudget;
        final byteBudget = backgroundIngest
            ? _backgroundWireInputByteBudget
            : _wireInputByteBudget;
        var processedBytes = 0;
        while (processedBytes < byteBudget) {
          var chunk = _activeWireInputChunk;
          if (chunk == null || _activeWireInputOffset >= chunk.length) {
            _activeWireInputChunk = null;
            _activeWireInputOffset = 0;
            if (_wireInputChunks.isEmpty) {
              _resumeWireInput();
              _flushPendingAck();
              _logWireInputBurst();
              return;
            }
            final pending = _wireInputChunks.removeFirst();
            if (pending.generation != _generation) {
              if (pending.counted) {
                _wireInputQueuedBytes -= pending.bytes.length;
              }
              continue;
            }
            chunk = pending.bytes;
            _activeWireInputChunk = chunk;
            _activeWireInputCounted = pending.counted;
          }

          // Retain typed slices rather than expanding every byte into a Dart
          // int list. Scan at most one turn's budget before yielding.
          final start = _activeWireInputOffset;
          final end = (start + byteBudget - processedBytes).clamp(
            start,
            chunk.length,
          );
          var cursor = start;
          while (cursor < end && chunk[cursor] != 0x0a) {
            cursor += 1;
          }
          _wireFrame.add(Uint8List.sublistView(chunk, start, cursor));
          processedBytes += cursor - start;
          _consumeWireInput(cursor - start);
          _activeWireInputOffset = cursor;
          if (_wireFrame.length > monkeyMuxAcpBridgeMaxFrameBytes) {
            _wireFrame.clear();
            _failTerminal(
              const MonkeyMuxAcpBridgeException(
                MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
                'A bridge frame exceeded the protocol limit.',
              ),
            );
            return;
          }
          if (cursor < end) {
            _activeWireInputOffset += 1;
            processedBytes += 1;
            _consumeWireInput(1);
            var frame = _wireFrame.takeBytes();
            if (frame.isNotEmpty && frame.last == 0x0d) {
              frame = Uint8List.sublistView(frame, 0, frame.length - 1);
            }
            if (frame.isNotEmpty) await _handleWireFrame(frame);
            if (_closed || _terminalFailure) return;
          }
          if (turn.elapsed >= timeBudget) break;
        }
        if (_wireInputQueuedBytes <= _wireInputResumeBytes) _resumeWireInput();
        _flushPendingAck();
        _wireInputPumpYieldCount += 1;
        await Future<void>.delayed(
          backgroundIngest
              ? BackgroundIngestPace.pause(_backgroundWireInputPause)
              : Duration.zero,
        );
      }
    } finally {
      leavePace?.call();
      _wireInputPumpActive = false;
      if (!_closed &&
          !_terminalFailure &&
          (_activeWireInputChunk != null || _wireInputChunks.isNotEmpty)) {
        _wireInputPumpActive = true;
        unawaited(_pumpWireInput());
      }
    }
  }

  void _logWireInputBurst() {
    final stopwatch = _wireInputPumpStopwatch;
    if (_wireInputPumpYieldCount > 0 && stopwatch != null) {
      _diagnostics.debug(
        'acp.transport',
        'input_burst_drained',
        fields: {
          'byteCount': _wireInputPumpByteCount,
          'yieldCount': _wireInputPumpYieldCount,
          'durationMs': stopwatch.elapsedMilliseconds,
        },
      );
    }
    _wireInputPumpStopwatch = null;
    _wireInputPumpYieldCount = 0;
    _wireInputPumpByteCount = 0;
    _pendingAckSequence = null;
  }

  /// Counts [bytes] of the active chunk as scanned and returns their flow
  /// credit to the channel they came from.
  void _consumeWireInput(int bytes) {
    if (bytes <= 0 || !_activeWireInputCounted) return;
    _wireInputQueuedBytes -= bytes;
    _channel?.consumed(bytes);
  }

  void _resumeWireInput() {
    final paused = _wireInputPausedSubscription;
    _wireInputPausedSubscription = null;
    // A replaced channel's subscription is already cancelled.
    final subscription = _stdoutSubscription;
    if (paused != null && identical(paused, subscription)) {
      subscription!.resume();
    }
  }

  void _discardWireInput() {
    _wireFrame.clear();
    _wireInputChunks.clear();
    _wireInputQueuedBytes = 0;
    _wireInputPausedSubscription = null;
    _pendingReplayFrames.clear();
    _activeWireInputChunk = null;
    _activeWireInputOffset = 0;
    _wireInputPumpStopwatch = null;
    _wireInputPumpYieldCount = 0;
    _wireInputPumpByteCount = 0;
    _pendingAckSequence = null;
    _historyLoad?.channelLost();
  }

  /// Hands this bridge's output to a worker isolate until the history load
  /// that [loadRequestId] began for [sessionId] is answered. The worker
  /// decodes the output and applies the session's transcript updates to a
  /// timeline of its own; this transport still commits and acknowledges
  /// every frame, and handles all other frames as usual. [onTimeline] gets
  /// the timeline when the worker ends, before any later output is handled.
  /// [onChildSession] is asked, in the order of the output, about each child
  /// session the history announces that is not in [childParents].
  ///
  /// Returns `null` when no worker can take over right now. The load then
  /// runs here as before.
  AcpHistoryLoad? beginHistoryLoad({
    required String sessionId,
    required Object loadRequestId,
    required int maxFrameBytes,
    required Map<String, String> childParents,
    required Map<String, AcpToolCallEntry> toolCallDefaults,
    required AcpHistoryTimelineHandler onTimeline,
    required AcpHistoryChildHandler onChildSession,
  }) {
    if (kIsWeb ||
        _historyLoad != null ||
        _closed ||
        _terminalFailure ||
        !_connected ||
        _decodingLargeFrame) {
      return null;
    }
    final load = _HistoryLoad(
      this,
      onTimeline,
      onChildSession,
      sessionId,
      Map.of(childParents),
    );
    load.worker = AcpHistoryLoadWorker.start(
      bridgeId: _bridgeId,
      sessionId: sessionId,
      loadRequestId: loadRequestId,
      childParents: childParents,
      toolCallDefaults: toolCallDefaults,
      maxFrameBytes: math.min(maxFrameBytes, monkeyMuxAcpBridgeMaxFrameBytes),
      connected: true,
      handshakeHighWater: _handshakeHighWaterSequence ?? 0,
      onBatch: (batch) => _handleHistoryBatch(load, batch),
      onLost: () => _finishHistoryLoad(load),
    );
    _historyLoad = load;
    // Output this transport already holds goes first, in order. It was
    // delivered, so its flow credit is returned now.
    final generation = _generation;
    final partial = _wireFrame.takeBytes();
    if (partial.isNotEmpty) load.give(partial);
    final active = _activeWireInputChunk;
    if (active != null && _activeWireInputOffset < active.length) {
      final rest = Uint8List.sublistView(active, _activeWireInputOffset);
      _consumeWireInput(rest.length);
      load.give(rest);
    }
    _activeWireInputChunk = null;
    _activeWireInputOffset = 0;
    for (final chunk in _wireInputChunks) {
      _activeWireInputCounted = chunk.counted;
      _consumeWireInput(chunk.bytes.length);
      if (chunk.generation == generation) load.give(chunk.bytes);
    }
    _wireInputChunks.clear();
    _resumeWireInput();
    _routeRawOutput(load);
    _diagnostics.debug(
      'acp.transport',
      'history_worker_started',
      fields: {'providerHash': _providerHash, 'bridgeId': _bridgeId},
    );
    return load;
  }

  /// Sends the current channel's output to [load] undecoded, or back through
  /// the channel's own decoding when [load] is `null`.
  void _routeRawOutput(_HistoryLoad? load) {
    final channel = _channel;
    if (channel is! _MonkeyMuxAcpBridgeChannel) return;
    final Object stream = channel._stream;
    if (stream is! MonkeyMuxAcpRawOutput) return;
    final generation = _generation;
    stream.outputSink = load == null
        ? null
        : (bytes, credit, {required raw}) {
            if (generation != _generation) return;
            // What the bridge sent, without the control frame around it.
            _noteHistory(credit);
            if (!identical(_historyLoad, load)) {
              // Unreachable while a load owns the sink; decode as usual.
              final wire = raw ? stream.decodeRawLine(bytes) : bytes;
              stream.sinkConsumed(credit);
              if (wire != null && wire.isNotEmpty) _requeueWire(wire);
              return;
            }
            load.give(
              bytes,
              raw: raw ? stream : null,
              credit: (bytes: credit, give: () => stream.sinkConsumed(credit)),
            );
          };
  }

  /// Takes wire bytes whose flow credit is accounted for elsewhere.
  void _requeueWire(Uint8List bytes) {
    _wireInputChunks.add((
      generation: _generation,
      bytes: bytes,
      counted: false,
    ));
    if (!_wireInputPumpActive) {
      _wireInputPumpActive = true;
      unawaited(_pumpWireInput());
    }
  }

  void _handleHistoryBatch(_HistoryLoad load, AcpHistoryLoadBatch batch) {
    if (!identical(_historyLoad, load)) return;
    if (batch.consumed) {
      final credit = load.sent.removeFirst().credit;
      if (credit != null) {
        load.unreadBytes -= credit.bytes;
        _returnHistoryCredit(load, credit);
      }
      if (load.unreadBytes <= _wireInputResumeBytes) _resumeWireInput();
    }
    if (batch.generation == load.channel) {
      for (final item in batch.items) {
        load.items.add((generation: batch.generation, item: item));
      }
    }
    if (batch.stopReason != null) _finishHistoryLoad(load);
    unawaited(_pumpHistoryItems(load));
  }

  /// Returns the flow credit of an input the worker read. The server sends
  /// more as credit comes back, and decrypting what it sends is the part of a
  /// load still done here: a background load returns a bounded amount per
  /// pause, so that work is spread out instead of arriving in bursts.
  void _returnHistoryCredit(_HistoryLoad load, _HistoryCredit credit) {
    if (!backgroundIngest && load.owedCredit.isEmpty) {
      credit.give();
      return;
    }
    load.owedCredit.add(credit);
    if (load.creditTimer != null) return;
    load.leavePace = BackgroundIngestPace.enter();
    var ticks = 0;
    load.creditTimer = Timer.periodic(_backgroundWireInputPause, (_) {
      if (backgroundIngest && ++ticks % BackgroundIngestPace.stretch != 0) {
        return;
      }
      if (!backgroundIngest) {
        load.returnOwedCredit();
        return;
      }
      var returned = 0;
      while (load.owedCredit.isNotEmpty &&
          returned < _backgroundHistoryCreditBytes) {
        final owed = load.owedCredit.removeFirst();
        returned += owed.bytes;
        owed.give();
      }
      if (load.owedCredit.isEmpty) load.stopPacingCredit();
    });
  }

  void _finishHistoryLoad(_HistoryLoad load) {
    if (load.finishing) return;
    load.finishing = true;
    unawaited(
      load.worker.finish().then((result) {
        load
          ..result = result
          ..hasResult = true;
        _completeHistoryLoadIfDrained(load);
      }),
    );
  }

  /// Handles what the worker passed back, in order: frames it left to this
  /// transport, and the sequences of the updates it applied itself.
  Future<void> _pumpHistoryItems(_HistoryLoad load) async {
    if (load.pumping) return;
    load.pumping = true;
    final leavePace = backgroundIngest ? BackgroundIngestPace.enter() : null;
    try {
      while (load.items.isNotEmpty && !_closed && !_terminalFailure) {
        final turn = clock.stopwatch()..start();
        final timeBudget = backgroundIngest
            ? _backgroundWireInputTimeBudget
            : _wireInputTimeBudget;
        while (load.items.isNotEmpty) {
          final entry = load.items.removeFirst();
          if (entry.generation != load.channel) continue;
          switch (entry.item) {
            case final Uint8List frame:
              await _handleWireFrame(frame);
            case (:final int first, :final int last):
              for (var sequence = first; sequence <= last; sequence++) {
                if (!_commitAbsorbedOutput(sequence)) break;
              }
            case final AcpChildSessionQuery query:
              // A worker told to finish returns the update that asked, and
              // the controller then sees it here.
              if (load.finishing) break;
              if (query.requireApproval) {
                _finishHistoryLoad(load);
                break;
              }
              final adopt = load.onChildSession(query.parent, query.child);
              if (adopt == null) {
                _finishHistoryLoad(load);
                break;
              }
              if (adopt) load.childParents[query.child] = query.parent;
              load.worker.answerChild(query.id, adopt: adopt);
          }
          if (_closed || _terminalFailure || turn.elapsed >= timeBudget) break;
        }
        _flushPendingAck();
        if (load.items.isNotEmpty) {
          await Future<void>.delayed(
            backgroundIngest
                ? BackgroundIngestPace.pause(_backgroundWireInputPause)
                : Duration.zero,
          );
        }
      }
    } finally {
      leavePace?.call();
      load.pumping = false;
      _completeHistoryLoadIfDrained(load);
    }
  }

  /// Commits an output frame whose update the worker applied, as
  /// [_handleOutput] does for one handled here.
  bool _commitAbsorbedOutput(int sequence) {
    if (!_connected) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'ACP output arrived before the bridge handshake.',
        ),
      );
      return false;
    }
    if (!_sequenceIsAcceptable(sequence)) return !_terminalFailure;
    _commitSequence(sequence);
    _pendingAckSequence = sequence;
    _finishDirectReplayIfComplete();
    return true;
  }

  void _completeHistoryLoadIfDrained(_HistoryLoad load) {
    final stopped = _closed || _terminalFailure;
    if (!identical(_historyLoad, load) ||
        !load.hasResult ||
        load.pumping ||
        (load.items.isNotEmpty && !stopped)) {
      return;
    }
    _historyLoad = null;
    _routeRawOutput(null);
    load.returnOwedCredit();
    _resumeWireInput();
    final result = load.result;
    _diagnostics.debug(
      'acp.transport',
      'history_worker_done',
      fields: {
        'providerHash': _providerHash,
        'bridgeId': _bridgeId,
        'absorbedCount': result?.absorbedCount ?? 0,
        'reason': result == null ? 'lost' : result.stopReason ?? 'finished',
        'durationMs': load.clock.elapsedMilliseconds,
      },
    );
    if (result == null) {
      // The worker died with output only it had read.
      load.onTimeline(null, 0);
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sshChannel,
          'The history load worker stopped.',
        ),
      );
      load.done.complete();
      return;
    }
    if (result.absorbedThrough > _lastDeliveredSequence) {
      _absorbedHistory = (
        sessionId: load.sessionId,
        childParents: load.childParents,
        through: result.absorbedThrough,
      );
    }
    load.onTimeline(result.timeline, result.absorbedCount);
    if (!stopped) {
      // Everything the worker did not read comes back to this transport, in
      // the order it arrived.
      final generation = _generation;
      if (result.carryGeneration == load.channel && result.carry.isNotEmpty) {
        _wireInputChunks.add((
          generation: generation,
          bytes: result.carry,
          counted: false,
        ));
      }
      // The worker reported every input it read, so what is left of `sent`
      // lines up with what it returns unread.
      final unread = <_HistoryLoadInput>[
        for (final (index, input) in result.unread.indexed)
          if (index < load.sent.length)
            (
              raw: load.sent.elementAt(index).raw,
              credit: load.sent.elementAt(index).credit,
              generation: input.generation,
              bytes: input.bytes,
            ),
        ...load.held,
      ];
      for (final input in unread) {
        if (input.generation != load.channel) continue;
        // Returned in arrival order, whichever form each came in.
        final raw = input.raw;
        final wire = raw == null ? input.bytes : raw.decodeRawLine(input.bytes);
        input.credit?.give();
        if (wire != null && wire.isNotEmpty) {
          _wireInputChunks.add((
            generation: generation,
            bytes: wire,
            counted: false,
          ));
        }
      }
      if (_wireInputChunks.isNotEmpty && !_wireInputPumpActive) {
        _wireInputPumpActive = true;
        unawaited(_pumpWireInput());
      }
    }
    load.done.complete();
  }

  Future<void> _handleWireFrame(Uint8List bytes) async {
    final generation = _generation;
    final channel = _channel;
    late final _PreparedWireFrame prepared;
    try {
      // Yielding while collecting bytes cannot interrupt jsonDecode itself.
      // Decode, freeze and encode large payloads on a worker instead.
      if (bytes.length >= _metadataMaxBytes) {
        final stdout = _stdoutSubscription;
        // Stop accepting later chunks while the worker owns this frame. Keep
        // the captured subscription so a stale worker cannot resume a new one.
        stdout?.pause();
        try {
          final stopwatch = Stopwatch()..start();
          _diagnostics.debug(
            'acp.transport',
            'large_frame_decode_started',
            fields: {'byteCount': bytes.length, 'offloaded': !kIsWeb},
          );
          _decodingLargeFrame = true;
          try {
            prepared = await compute(_prepareWireFrame, bytes);
          } finally {
            _decodingLargeFrame = false;
          }
          _diagnostics.debug(
            'acp.transport',
            'large_frame_decoded',
            fields: {
              'byteCount': bytes.length,
              'durationMs': stopwatch.elapsedMilliseconds,
              'offloaded': !kIsWeb,
            },
          );
        } finally {
          if (!_closed &&
              !_terminalFailure &&
              generation == _generation &&
              identical(stdout, _stdoutSubscription)) {
            stdout?.resume();
          }
        }
      } else {
        prepared = _prepareWireFrame(bytes);
      }
    } on MonkeyMuxAcpBridgeException catch (error) {
      if (generation == _generation && identical(channel, _channel)) {
        _failTerminal(error);
      }
      return;
    }
    // A channel may close or be replaced while its worker is running. Never
    // deliver or acknowledge that stale result on the replacement channel.
    if (_closed ||
        _terminalFailure ||
        generation != _generation ||
        !identical(channel, _channel)) {
      return;
    }
    final message = prepared.message;
    if (message['version'] != monkeyMuxAcpBridgeProtocolVersion) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
          'The helper uses an unsupported ACP bridge protocol version.',
        ),
      );
      return;
    }
    final type = message['type'];
    if (type is! String) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid bridge frame.',
        ),
      );
      return;
    }
    if ((type == 'hello' || type == 'status') &&
        bytes.length > _metadataMaxBytes) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
          'The bridge metadata exceeded its limit.',
        ),
      );
      return;
    }
    try {
      switch (type) {
        case 'hello':
          _handleHello(message);
        case 'output':
          _handleOutput(message, prepared.output);
        case 'pending':
          _handlePending(message, prepared.output);
        case 'replay_end':
          _handleReplayEnd(message);
        case 'state':
          _handleProviderState(message);
        case 'overflow':
          _handleOverflow(message);
        case 'status':
          final metadata = _parseBridgeMetadata(message['bridge']);
          _emitState(
            _connected
                ? MonkeyMuxAcpTransportStatus.connected
                : MonkeyMuxAcpTransportStatus.connecting,
            providerState: metadata.state,
          );
          final request = _statusRequests.isEmpty
              ? null
              : _statusRequests.removeFirst();
          if (request != null) _inputLog.confirmed(request.inputs);
          if (_statusRequested && (request?.awaited ?? true)) {
            _markReplayComplete();
            _statusRequested = false;
            _statusWaiter?.complete(metadata);
            _statusWaiter = null;
          }
          _releaseHeldInput(metadata);
          _endPromptsWithoutTurn(metadata, request?.withoutTurn ?? const {});
        case 'error':
          _handleBridgeError(message);
        case 'lease':
          _handleLease(message);
        case 'open_url':
          _handleOpenUrl(message);
        case 'history':
          _handleHistory(message);
        default:
          _failTerminal(
            const MonkeyMuxAcpBridgeException(
              MonkeyMuxAcpBridgeErrorKind.invalidFrame,
              'The helper returned an unknown bridge frame type.',
            ),
          );
      }
    } on MonkeyMuxAcpBridgeException catch (error) {
      _failTerminal(error);
    }
  }

  void _handleHello(Map<String, Object?> message) {
    _completePendingOrchestratorHandshake();
    final returnedBridgeId = _readBridgeId(message['bridgeId']);
    if (returnedBridgeId != _bridgeId) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
          'The helper attached to a different ACP bridge.',
        ),
      );
      return;
    }
    final metadata = _parseBridgeMetadata(message['bridge']);
    if (metadata.id != _bridgeId) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
          'The bridge handshake metadata did not match.',
        ),
      );
      return;
    }
    final leaseAware = _advertisesWriterLease(message['capabilities']);
    final capabilities = message['capabilities'];
    _supportsAgentHandoff =
        capabilities is List &&
        capabilities.contains(kAcpAgentHandoffCapability);
    _bridgeSharesAttach =
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpSharedAttachCapability);
    _bridgeSharesQueue =
        _bridgeSharesAttach &&
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpSharedQueueCapability);
    _supportsPrivateAuthUrlPolling =
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpOpenUrlCapability);
    _bridgePagesHistory =
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpHistoryPagesCapability);
    _bridgeSendsRewoundHistory =
        _bridgePagesHistory &&
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpHistoryRewindsCapability);
    _bridgeSendsLatePictures =
        _bridgePagesHistory &&
        capabilities is List &&
        capabilities.contains(monkeyMuxAcpLatePicturesCapability);
    _agentSessions = switch (message['openSessions']) {
      final List<Object?> sessions => sessions.whereType<String>().toSet(),
      _ => const {},
    };
    _settleDroppedChannel(
      _readNonNegativeInt(message['previousAcceptedInputs']),
    );
    if (message['canSend'] != true) {
      if (leaseAware) {
        _enterHeldElsewhere(message['writer'], leaseLost: _heldWriterLease);
        return;
      }
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.nonWriter,
          'Another client is already attached as the ACP writer.',
        ),
      );
      return;
    }
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _connected = true;
    _holdsInput = _mayHoldInput;
    _handshakeMetadata = metadata;
    _reconnectAttempt = 0;
    _connectionFirstSequence = _lastDeliveredSequence;
    _connectedFor
      ..reset()
      ..start();
    _retryImmediatelyOnFailure = false;
    _heldWriterLease = true;
    _lastWriterGeneration = _generation;
    final clientId = message['clientId'];
    _lastWriterClientId =
        clientId is String && isValidMonkeyMuxAcpBridgeId(clientId)
        ? clientId
        : null;
    if (leaseAware) _startHeartbeat();
    if (metadata.nextSequence < _lastDeliveredSequence) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sequenceGap,
          'The bridge handshake sequence regressed.',
        ),
      );
      return;
    }
    final replayMode = message['replayMode'];
    if (replayMode != null &&
        replayMode != 'pending' &&
        replayMode != 'direct') {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid replay mode.',
        ),
      );
      return;
    }
    final legacyEmptyPendingBaseline =
        _pendingOnlyHandshakeRequested &&
        replayMode == null &&
        metadata.pendingRequestCount == 0;
    if (legacyEmptyPendingBaseline) {
      final skippedSequenceCount =
          metadata.nextSequence - _lastDeliveredSequence;
      _lastDeliveredSequence = metadata.nextSequence;
      _skippedHistoricalReplay = true;
      _freshBaselineEstablished = true;
      _pendingOnlyHandshakeRequested = false;
      _acceptsPendingFrames = false;
      _diagnostics.info(
        'acp.transport',
        'fresh_replay_baseline',
        fields: {
          'skippedSequenceCount': skippedSequenceCount,
          'pendingRequestCount': 0,
          'legacyBridge': true,
        },
      );
      if (_lastDeliveredSequence > 0) {
        // An older, already-running bridge daemon cannot negotiate pending-only
        // mode. Its full replay is already queued, so close this channel before
        // draining it and reopen immediately from the safe no-pending
        // high-water mark without entering failure reconnect backoff.
        final reopenGeneration = _generation;
        _dropChannel();
        scheduleMicrotask(() {
          if (_closed || _terminalFailure || reopenGeneration != _generation) {
            return;
          }
          unawaited(_openChannel());
        });
        return;
      }
    }
    final pendingOnly =
        _pendingOnlyHandshakeRequested && replayMode == 'pending';
    final directReplay =
        _pendingOnlyHandshakeRequested && replayMode == 'direct';
    if (replayMode == 'direct' && !directReplay) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper started direct replay outside a fresh handshake.',
        ),
      );
      return;
    }
    _directReplayInProgress = directReplay;
    _acceptsPendingFrames = pendingOnly;
    _pendingHandshakeRequestCount = pendingOnly
        ? metadata.pendingRequestCount
        : 0;
    if (!pendingOnly) {
      _freshBaselineEstablished = true;
      _pendingOnlyHandshakeRequested = false;
    }
    _handshakeHighWaterSequence = metadata.nextSequence;
    _replayWindowRetainedFrom = null;
    _replayWindowHighWaterSequence = null;
    if (metadata.state == MonkeyMuxAcpProviderState.exited ||
        metadata.state == MonkeyMuxAcpProviderState.stopped) {
      // Never write queued prompts to a finished provider. A late attach
      // can still have a final reply followed by its sequenced exit, or a
      // pending-only snapshot that ends with replay_end instead.
      if (metadata.drainingExit &&
          (pendingOnly || metadata.nextSequence > _lastDeliveredSequence)) {
        _handshakeTimer = Timer(_handshakeTimeout, () {
          if (_connected && !_terminalFailure && !_closed) {
            _finishExitedHandshake(metadata.state);
          }
        });
        return;
      }
      _finishExitedHandshake(metadata.state);
      return;
    }
    _emitState(
      MonkeyMuxAcpTransportStatus.connected,
      providerState: metadata.state,
    );
    if (directReplay) _finishDirectReplayIfComplete();
    if (!pendingOnly && !directReplay) _flushPendingInput();
    _requestStatus();
    if (_holdsInput && _statusRequests.isEmpty) _sendStatusRequest();
    // The hello said so already unless it named no session, or the set has
    // changed since.
    if (_helloSessions.isNotEmpty) _declaredSessions = _helloSessions;
    _declareOpenSessions();
  }

  void _finishExitedHandshake(MonkeyMuxAcpProviderState state) {
    _emitState(
      MonkeyMuxAcpTransportStatus.providerExited,
      providerState: state,
    );
    _failTerminal(
      const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.providerExited,
        'The remote ACP provider exited.',
      ),
      emitFailedState: false,
    );
  }

  void _finishDirectReplayIfComplete() {
    if (!_directReplayInProgress) return;
    final highWater = _handshakeHighWaterSequence;
    if (highWater == null || _lastDeliveredSequence != highWater) return;
    _directReplayInProgress = false;
    _diagnostics.info(
      'acp.transport',
      'fresh_replay_direct',
      fields: {'replayedSequenceCount': highWater},
    );
    _flushPendingInput();
  }

  void _handleReplayEnd(Map<String, Object?> message) {
    if (!_matchesCurrentBridge(message)) return;
    if (!_connected ||
        !_acceptsPendingFrames ||
        message['replayMode'] != 'pending') {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper ended pending replay outside its negotiated handshake.',
        ),
      );
      return;
    }
    final highWater = _handshakeHighWaterSequence;
    if (highWater == null || highWater < _lastDeliveredSequence) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sequenceGap,
          'The pending replay baseline regressed.',
        ),
      );
      return;
    }
    final skippedSequenceCount = highWater - _lastDeliveredSequence;
    _lastDeliveredSequence = highWater;
    _skippedHistoricalReplay = true;
    _freshBaselineEstablished = true;
    _pendingOnlyHandshakeRequested = false;
    _acceptsPendingFrames = false;
    if (_lastDeliveredSequence > 0) _sendAck(_lastDeliveredSequence);
    _diagnostics.info(
      'acp.transport',
      'fresh_replay_baseline',
      fields: {
        'skippedSequenceCount': skippedSequenceCount,
        'pendingRequestCount': _pendingHandshakeRequestCount,
      },
    );
    _pendingHandshakeRequestCount = 0;
    _replayedBytes = _bytesBySession(_pendingReplayFrames);
    while (_pendingReplayFrames.isNotEmpty && !_closed && !_terminalFailure) {
      _deliverOutput(_pendingReplayFrames.removeFirst());
    }
    if (message['wholeSessions'] case final List<Object?> sessions) {
      _wholeSessions = sessions.whereType<String>().toSet();
    }
    if (message['earlierSessions'] case final List<Object?> sessions) {
      _earlierSessions = sessions.whereType<String>().toSet();
    }
    if (_handshakeMetadata?.drainingExit ?? false) {
      _finishExitedHandshake(MonkeyMuxAcpProviderState.exited);
      return;
    }
    _markReplayComplete();
    _flushPendingInput();
  }

  void _handleOutput(Map<String, Object?> message, AcpDecodedFrame? output) {
    if (!_matchesCurrentBridge(message)) return;
    if (!_connected) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'ACP output arrived before the bridge handshake.',
        ),
      );
      return;
    }
    final rawSequence = message['sequence'];
    final sequence = rawSequence == null ? 0 : _readNonNegativeInt(rawSequence);
    if (sequence == null) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid output sequence.',
        ),
      );
      return;
    }
    if (message['passive'] == true) {
      // An event for another device sharing this chat: a request it serves,
      // history it asked for, or the echo of what this one sent. Only its
      // place in the sequence is for this client.
      if (sequence == 0) return;
      if (!_sequenceIsAcceptable(sequence)) return;
      _commitSequence(sequence);
      _pendingAckSequence = sequence;
      _finishDirectReplayIfComplete();
      return;
    }
    final data = message['data'];
    if (data is! Map) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The bridge output did not contain an ACP JSON object.',
        ),
      );
      return;
    }
    if (sequence == 0) {
      // During pending-only attach, buffer bridge-primed session setup frames
      // behind queued transcript_tail frames so replay drains before the
      // authoritative setup snapshot is delivered on replay_end. What the
      // subagents do now waits likewise, so that the transcript shows each
      // where it started.
      if (_acceptsPendingFrames &&
          (data['method'] == monkeyMuxAcpSessionSetupMethod ||
              data['method'] == 'session/update')) {
        _pendingReplayFrames.addLast(output!);
        return;
      }
      // Direct, unsequenced bridge output (such as non-replayed MCP UI RPC
      // responses) is delivered immediately without touching replay cursors
      // or sending sequence acknowledgements.
      _deliverOutput(output!);
      return;
    }
    if (!_sequenceIsAcceptable(sequence)) return;
    _commitSequence(sequence);
    _noteForUnsentInput(data);
    _forgetAnsweredPrompt(data);
    if (_absorbedHistory case final absorbed?) {
      if (sequence > absorbed.through) {
        _absorbedHistory = null;
      } else if (AcpHistoryAbsorber.appliedUpdate(
            data,
            sessionId: absorbed.sessionId,
            childParents: absorbed.childParents,
          ) !=
          null) {
        // Resent after the worker ended: its timeline already has this.
        _pendingAckSequence = sequence;
        _finishDirectReplayIfComplete();
        return;
      }
    }
    final replayedNotice =
        sequence <= (_handshakeHighWaterSequence ?? 0) &&
        (switch (data) {
          {
            'method': 'session/update',
            'params': {'update': {'sessionUpdate': 'notice'}},
          } =>
            true,
          _ => false,
        });
    if (!replayedNotice) {
      final historicalChild = message['historicalChild'] == true;
      final replayed = sequence <= (_handshakeHighWaterSequence ?? 0);
      if (data
          case {
            'method': 'session/update',
            'params': final Map<String, Object?> params,
          }
          when (historicalChild || replayed) &&
              params['update'] is Map<String, Object?> &&
              (params['update']! as Map<String, Object?>)['sessionUpdate'] ==
                  'subagent_update') {
        final update = Map.of(params['update']! as Map<String, Object?>)
          ..remove('state');
        if (historicalChild) {
          update
            ..remove('cwd')
            ..remove('additionalDirectories');
        }
        final frame = output!;
        _deliverOutput(
          AcpDecodedFrame(
            message: Map.unmodifiable({
              ...frame.message,
              'params': Map.unmodifiable({
                ...params,
                'update': Map.unmodifiable(update),
              }),
            }),
            byteLength: frame.byteLength,
            isReplay: replayed,
          ),
        );
      } else if (replayed) {
        _deliverOutput(
          AcpDecodedFrame(
            message: output!.message,
            byteLength: output.byteLength,
            isReplay: true,
          ),
        );
      } else {
        _deliverOutput(output!);
      }
    }
    _pendingAckSequence = sequence;
    // Flush immediately on JSON-RPC responses (turn/load completions) so
    // request-response boundaries acknowledge promptly, while coalescing
    // bursts of streaming notifications to one ack per pump turn.
    if (data['id'] != null && !data.containsKey('method')) {
      _flushPendingAck();
    }
    _finishDirectReplayIfComplete();
  }

  /// Drops the record of a prompt once its response arrives. A session's
  /// next prompt then reads as not sent until it is written itself, so it
  /// cannot inherit the delivery of the turn before it.
  void _forgetAnsweredPrompt(Map<Object?, Object?> data) {
    final id = data['id'];
    final isAnswer = id != null && !data.containsKey('method');
    if (isAnswer) _sentPrompts.remove(id);
    // That turn may be why the bridge was busy when last asked.
    if (_hasPromptOfUnknownFate && (isAnswer || isAcpIdleUpdate(data))) {
      _sendStatusRequest();
    }
  }

  /// Tells the input that may have to be sent again what [data] changes.
  void _noteForUnsentInput(Map<Object?, Object?> data) {
    if (_inputLog.isEmpty && !_holdsInput) return;
    final sent = data.containsKey('method') ? null : _sentPrompts[data['id']];
    final sessionId = sent?.sessionId;
    final result = data['result'];
    // Without it the prompt was only taken, and its turn runs.
    final hasStopReason = result is Map && result.containsKey('stopReason');
    _inputLog.observe(
      data,
      waiting: _pendingInputFrames,
      endedSession: sessionId,
      endedTurn: sessionId == null
          // Another device's turn, or one from before this attachment.
          ? hasStopReason
          : (hasStopReason || data['error'] != null) &&
                _sentPrompts.values
                        .where((prompt) => prompt.sessionId == sessionId)
                        .length ==
                    1,
    );
  }

  void _handlePending(Map<String, Object?> message, AcpDecodedFrame? output) {
    if (!_matchesCurrentBridge(message)) return;
    if (!_connected || !_acceptsPendingFrames) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'Pending ACP output arrived outside a fresh bridge handshake.',
        ),
      );
      return;
    }
    final data = message['data'];
    if (data is! Map) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The pending bridge output did not contain an ACP JSON object.',
        ),
      );
      return;
    }
    // Do not expose a request until replay_end has committed the sequence
    // baseline. Otherwise an automatic response could release it remotely,
    // followed by a channel loss that leaves the client at ACK 0 with nothing
    // left for the helper to replay.
    _pendingReplayFrames.add(output!);
  }

  /// The size of each session's updates in [frames], with those of the
  /// subagents below it.
  static Map<String, int> _bytesBySession(Iterable<AcpDecodedFrame> frames) {
    final own = <String, int>{};
    final parents = <String, String>{};
    for (final frame in frames) {
      if (frame.message case {
        'method': 'session/update',
        'params': {
          'sessionId': final String session,
          'update': final Map<Object?, Object?> update,
        },
      }) {
        own[session] = (own[session] ?? 0) + frame.byteLength;
        if (update
            case {
              'sessionUpdate': 'subagent_update',
              'sessionId': final String child,
            }
            when child != session) {
          parents.putIfAbsent(child, () => session);
        }
      }
    }
    final bytes = Map.of(own);
    for (final MapEntry(key: session, value: size) in own.entries) {
      var parent = parents[session];
      for (var depth = 0; parent != null && depth < 32; depth++) {
        bytes[parent] = (bytes[parent] ?? 0) + size;
        parent = parents[parent];
      }
    }
    return bytes;
  }

  void _deliverOutput(AcpDecodedFrame output) => _incoming.add(output);

  void _handleProviderState(Map<String, Object?> message) {
    if (!_matchesCurrentBridge(message)) return;
    final sequence = _readNonNegativeInt(message['sequence']);
    if (sequence == null || sequence == 0) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid provider-state sequence.',
        ),
      );
      return;
    }
    final rawState = message['state'];
    if (rawState is! String || rawState.length > 32) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid provider state.',
        ),
      );
      return;
    }
    final state = _parseProviderState(rawState);
    final rawExitCode = message['exitCode'];
    final exitCode = rawExitCode is int ? rawExitCode : null;
    if (!_sequenceIsAcceptable(sequence)) return;
    _commitSequence(sequence);
    _sendAck(sequence);
    if (state == MonkeyMuxAcpProviderState.exited ||
        state == MonkeyMuxAcpProviderState.stopped) {
      _emitState(
        MonkeyMuxAcpTransportStatus.providerExited,
        providerState: state,
        exitCode: exitCode,
      );
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.providerExited,
          'The remote ACP provider exited.',
        ),
        emitFailedState: false,
        exitCode: exitCode,
      );
      return;
    }
    if (state == MonkeyMuxAcpProviderState.protocolError) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The provider emitted invalid ACP protocol data.',
        ),
      );
      return;
    }
    _emitState(
      _connected
          ? MonkeyMuxAcpTransportStatus.connected
          : MonkeyMuxAcpTransportStatus.connecting,
      providerState: state,
      exitCode: exitCode,
    );
    _finishDirectReplayIfComplete();
  }

  void _handleOverflow(Map<String, Object?> message) {
    if (!_matchesCurrentBridge(message)) return;
    if (_directReplayInProgress) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sequenceGap,
          'The helper marked an incomplete replay as direct.',
        ),
      );
      return;
    }
    final retainedFrom = _readNonNegativeInt(message['retainedFrom']);
    if (retainedFrom == null || retainedFrom == 0) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned invalid replay overflow metadata.',
        ),
      );
      return;
    }
    final highWater = _handshakeHighWaterSequence;
    if (highWater == null ||
        retainedFrom > highWater ||
        highWater < _lastDeliveredSequence ||
        _replayWindowHighWaterSequence != null) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sequenceGap,
          'The helper returned an invalid replay window.',
        ),
      );
      return;
    }
    if (highWater > _lastDeliveredSequence) {
      _replayWindowRetainedFrom = retainedFrom;
      _replayWindowHighWaterSequence = highWater;
      _inputLog.missedEvents(_pendingInputFrames);
    }
    const error = MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.replayOverflow,
      'Some detached ACP output is no longer retained.',
    );
    _errors.add(error);
    _emitState(
      _connected
          ? MonkeyMuxAcpTransportStatus.connected
          : MonkeyMuxAcpTransportStatus.connecting,
      retainedFrom: retainedFrom,
    );
  }

  void _handleLease(Map<String, Object?> message) {
    if (!_matchesCurrentBridge(message)) return;
    // A lease frame only ever reports a lost lease; a grant arrives as a hello.
    if (message['canSend'] == true) return;
    _enterHeldElsewhere(
      message['writer'],
      leaseLost: true,
      // Missing only from a bridge built before the count existed.
      acceptedInputs: _readNonNegativeInt(message['acceptedInputs']),
    );
  }

  /// Whether the unanswered prompt for [sessionId] (or specific JSON-RPC
  /// [requestId] when overlapping prompts are in flight) reached the agent,
  /// once this transport is [MonkeyMuxAcpTransportStatus.heldElsewhere]. For a
  /// [requestId] also whether it did so before the channel last dropped.
  ///
  /// A prompt the transport never received counts as not sent, including one
  /// sent after an earlier prompt of the session was answered.
  AcpInputDelivery promptDelivery(String sessionId, {Object? requestId}) {
    if (requestId != null) {
      final byRequest = _promptDeliveriesByRequestId;
      if (_sentPrompts[requestId] case final sent? when byRequest == null) {
        return sent.settled ?? AcpInputDelivery.unknown;
      }
      return byRequest?[requestId] ??
          (_evictedSentPrompts
              ? AcpInputDelivery.unknown
              : AcpInputDelivery.notSent);
    }
    final deliveries = _promptDeliveries;
    if (deliveries == null) return AcpInputDelivery.unknown;
    return deliveries[sessionId] ??
        (_evictedSentPrompts
            ? AcpInputDelivery.unknown
            : AcpInputDelivery.notSent);
  }

  /// Ends this transport without failure because another client holds the
  /// input lease. Queued input is dropped unsent, and nothing more is written.
  ///
  /// [acceptedInputs], from a lease frame, counts the input frames the bridge
  /// took on the current channel before the lease moved; later ones were
  /// dropped.
  void _enterHeldElsewhere(
    Object? writer, {
    required bool leaseLost,
    int? acceptedInputs,
  }) {
    if (_closed || _terminalFailure) return;
    _terminalFailure = true;
    _connected = false;
    if (_historyLoad case final load?) _finishHistoryLoad(load);
    _stopHeartbeat();
    _failStatusWait(
      const AcpTransportClosedException('The input lease was lost.'),
    );
    final settled = _settlePromptDeliveries(acceptedInputs);
    _promptDeliveries = settled.bySession;
    _promptDeliveriesByRequestId = settled.byRequestId;
    final remoteWriter = _parseRemoteWriter(writer, leaseLost: leaseLost);
    _emitState(MonkeyMuxAcpTransportStatus.heldElsewhere, writer: remoteWriter);
    _diagnostics.info(
      'acp.transport',
      'writer_held_elsewhere',
      fields: {
        'providerHash': _providerHash,
        'bridgeId': _bridgeId,
        'leaseLost': leaseLost,
        'writerLabeled': remoteWriter.label != null,
        'idleSeconds': _clock().difference(remoteWriter.lastActiveAt).inSeconds,
      },
    );
    scheduleMicrotask(() => unawaited(_releaseResources()));
  }

  MonkeyMuxAcpRemoteWriter _parseRemoteWriter(
    Object? value, {
    required bool leaseLost,
  }) {
    final map = value is Map ? value : const <Object?, Object?>{};
    final label = map['label'];
    final idle = _readNonNegativeInt(map['idleSeconds']) ?? 0;
    return MonkeyMuxAcpRemoteWriter(
      label: label is String ? _boundedDeviceLabel(label) : null,
      lastActiveAt: _clock().subtract(
        Duration(seconds: math.min(idle, _maxReportedIdleSeconds)),
      ),
      leaseLost: leaseLost,
    );
  }

  /// Settles prompts written on the last writer channel, which dropped, from
  /// [acceptedInputs]: the bridge's count of input frames it took from that
  /// connection, reported in the next hello.
  void _settleDroppedChannel(int? acceptedInputs) {
    _inputLog.channelSettled(acceptedInputs);
    for (final requestId in _sentPrompts.keys.toList(growable: false)) {
      final sent = _sentPrompts[requestId]!;
      if (sent.generation != _lastWriterGeneration || sent.settled != null) {
        continue;
      }
      _sentPrompts[requestId] = (
        generation: sent.generation,
        index: sent.index,
        sessionId: sent.sessionId,
        settled: acceptedInputs == null
            ? AcpInputDelivery.unknown
            : sent.index < acceptedInputs
            ? AcpInputDelivery.delivered
            : AcpInputDelivery.notSent,
      );
    }
  }

  @override
  set openRequests(AcpOpenRequests requests) => _openRequests = requests;

  /// Whether input has to wait after a reconnect until all the chat missed is
  /// here. Lost input goes first. A Stop, steer or rewind can belong to
  /// an earlier turn even when no input was lost.
  bool get _mayHoldInput =>
      !_inputLog.isEmpty ||
      _pendingInputFrames.any(
        (frame) => frame.dependsOnTurn && frame.prompt == null,
      ) ||
      _hasPromptOfUnknownFate;

  bool get _hasPromptOfUnknownFate => _sentPrompts.values.any(
    (sent) => sent.settled == AcpInputDelivery.unknown,
  );

  /// Sends what the last channel lost, then what came in since. [metadata] is
  /// from a status behind everything the chat missed.
  void _releaseHeldInput(MonkeyMuxAcpBridgeMetadata metadata) {
    if (!_holdsInput || (_handshakeMetadata?.drainingExit ?? false)) return;
    _holdsInput = false;
    final lostCount = _inputLog.untakenCount;
    var droppedCount = 0;
    final frames = _inputLog.release(
      _pendingInputFrames,
      isWaiting: (id) => _openRequests?.isWaiting(id) ?? true,
      maySendAgain: (id) => _openRequests?.maySendAgain(id) ?? true,
      hasOpenTurn: (sessionId) =>
          metadata.hasTurnInFlightFor(sessionId) ||
          _sentPrompts.values.any(
            (sent) =>
                sent.sessionId == sessionId &&
                sent.settled == AcpInputDelivery.delivered,
          ),
      onDropped: (id) {
        droppedCount += 1;
        _reportLost(id, maybeDelivered: false);
      },
    );
    // A queued prompt that goes next is named to the bridge after the prompts
    // before it, and before the turn it waits for is stopped.
    final stops = [...frames.reversed.takeWhile((frame) => frame.isCancel)];
    _pendingInputFrames
      ..clear()
      ..addAll(frames.take(frames.length - stops.length));
    _pendingInputBytes = frames.fold(0, (sum, frame) => sum + frame.byteLength);
    if (lostCount > 0) {
      _diagnostics.info(
        'acp.transport',
        'lost_input_sent_again',
        fields: {
          'providerHash': _providerHash,
          'bridgeId': _bridgeId,
          'lostCount': lostCount,
          'droppedRequestCount': droppedCount,
        },
      );
    }
    _flushPendingInput();
    final queueOps = [..._heldQueueOps];
    _heldQueueOps.clear();
    queueOps.forEach(sendQueueOp);
    _pendingInputFrames.addAll(stops.reversed);
    _flushPendingInput();
  }

  void _reportLost(Object requestId, {required bool maybeDelivered}) {
    _sentPrompts.remove(requestId);
    _openRequests?.lost(requestId, maybeDelivered: maybeDelivered);
  }

  /// Ends the prompts a dropped channel carried when the bridge could not say
  /// whether it took them, once it has no turn for them. Nothing else would:
  /// an answer that did not come with the replay does not come any more.
  ///
  /// [knownWithoutTurn] are those it had already said so of when [metadata] was
  /// asked for.
  void _endPromptsWithoutTurn(
    MonkeyMuxAcpBridgeMetadata metadata,
    Set<Object> knownWithoutTurn,
  ) {
    final idle = {
      for (final MapEntry(key: id, value: sent) in _sentPrompts.entries)
        if (sent.settled == AcpInputDelivery.unknown &&
            !metadata.hasTurnInFlightFor(sent.sessionId))
          id,
    };
    for (final id in idle.intersection(knownWithoutTurn)) {
      _reportLost(id, maybeDelivered: true);
    }
    // The turn may have ended this moment, with its answer right behind.
    if (idle.any((id) => !knownWithoutTurn.contains(id))) {
      _sendStatusRequest(withoutTurn: idle);
    }
  }

  ({
    Map<String, AcpInputDelivery> bySession,
    Map<Object, AcpInputDelivery> byRequestId,
  })
  _settlePromptDeliveries(int? acceptedInputs) {
    final bySession = <String, AcpInputDelivery>{};
    final byRequestId = <Object, AcpInputDelivery>{};
    for (final MapEntry(key: requestId, value: sent) in _sentPrompts.entries) {
      final delivery =
          sent.settled ??
          (sent.generation == _generation && acceptedInputs != null
              ? (sent.index < acceptedInputs
                    ? AcpInputDelivery.delivered
                    : AcpInputDelivery.notSent)
              // Written to a channel that dropped before its fate was known.
              : AcpInputDelivery.unknown);
      byRequestId[requestId] = delivery;
      bySession[sent.sessionId] = delivery;
    }
    for (final frame in _pendingInputFrames) {
      if (frame.prompt case (:final sessionId, :final requestId)?) {
        byRequestId[requestId] = AcpInputDelivery.notSent;
        bySession[sessionId] = AcpInputDelivery.notSent;
      }
    }
    return (bySession: bySession, byRequestId: byRequestId);
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    // The bridge counts a silent writer as gone and lets another device take
    // its lease, so a live writer keeps proving it is here.
    // Well inside the 90 seconds after which the bridge gives up on it.
    _heartbeatTimer = EngagementTimer(
      interval: _heartbeatInterval,
      untouched: _heartbeatInterval * 2,
      away: _heartbeatInterval * 2,
      onTick: () {
        if (_connected && _channel != null) _sendAck(_lastDeliveredSequence);
      },
    );
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _handleBridgeError(Map<String, Object?> message) {
    final errorText = message['error'];
    if (!_connected &&
        errorText is String &&
        errorText.startsWith(_acpBridgePolicyNotSavedMessage)) {
      // The bridges of a workspace share one policy file, and on Windows those
      // before 0.1.351 fail to save it when several do so at once, as on a
      // reconnect. The bridge refused before it moved the lease, so the next
      // hello asks for the same.
      _takeOverRequested = _helloTookOver;
      _diagnostics.warning(
        'acp.transport',
        'attach_refused',
        fields: {
          'providerHash': _providerHash,
          'bridgeId': _bridgeId,
          'reason': 'policyNotSaved',
        },
      );
      _handleChannelLoss(
        _generation,
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
          'The bridge could not save the workspace access setting.',
        ),
      );
      return;
    }
    if (errorText is! String || errorText.length > 256) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.invalidFrame,
          'The helper returned an invalid bridge error.',
        ),
      );
      return;
    }
    if (errorText == 'ACP bridge is attached by another writer') {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.nonWriter,
          'Another client is already attached as the ACP writer.',
        ),
      );
      return;
    }
    if (errorText == 'ACP provider is unavailable') {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.providerUnavailable,
          'The remote ACP provider is unavailable.',
        ),
      );
      return;
    }
    if (errorText == 'unsupported ACP bridge protocol') {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
          'The helper rejected the ACP bridge protocol version.',
        ),
      );
      return;
    }
    _failTerminal(
      const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidFrame,
        'The helper rejected a bridge protocol message.',
      ),
    );
  }

  bool _sequenceIsAcceptable(int sequence) {
    final replayHighWater = _replayWindowHighWaterSequence;
    if (replayHighWater != null) {
      final retainedFrom = _replayWindowRetainedFrom!;
      if (sequence == replayHighWater + 1) {
        // Overflow already disclosed that the replay is incomplete. The
        // snapshot high-water may itself be one of the omitted events, so the
        // first atomically queued live event commits that disclosed baseline.
        _lastDeliveredSequence = replayHighWater;
        _replayWindowRetainedFrom = null;
        _replayWindowHighWaterSequence = null;
        return true;
      }
      if (sequence <= _lastDeliveredSequence ||
          sequence < retainedFrom ||
          sequence > replayHighWater) {
        _failTerminal(
          const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.sequenceGap,
            'The bridge replay sequence was outside its announced window.',
          ),
        );
        return false;
      }
      return true;
    }
    if (sequence <= _lastDeliveredSequence) {
      _sendAck(_lastDeliveredSequence);
      return false;
    }
    if (sequence != _lastDeliveredSequence + 1) {
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sequenceGap,
          'The live bridge sequence contained an unexplained gap.',
        ),
      );
      return false;
    }
    return true;
  }

  void _commitSequence(int sequence) {
    _lastDeliveredSequence = sequence;
    if (sequence == _replayWindowHighWaterSequence) {
      _replayWindowRetainedFrom = null;
      _replayWindowHighWaterSequence = null;
    }
  }

  bool _matchesCurrentBridge(Map<String, Object?> message) {
    final bridgeId = message['bridgeId'];
    if (bridgeId is String && bridgeId == _bridgeId) return true;
    _failTerminal(
      const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
        'The helper returned a frame for a different ACP bridge.',
      ),
    );
    return false;
  }

  int? _pendingAckSequence;
  int _lastAckSequence = 0;
  DateTime? _lastAckAt;

  /// How often a streaming reply is acknowledged while nobody touches the app.
  static const _restingAckInterval = Duration(seconds: 10);

  /// Acknowledged at once however recent the last ack: the bridge keeps what
  /// it has not heard arrived.
  static const _restingAckEvents = 512;

  void _flushPendingAck() {
    final seq = _pendingAckSequence;
    if (seq == null || _closed || _terminalFailure || !_connected) {
      return;
    }
    // An ack only lets the bridge trim its replay, so it need not answer every
    // batch. The heartbeat acknowledges the last ones.
    if (UserEngagementMonitor.instance.level.value !=
            UserEngagement.interacting &&
        seq > _lastAckSequence &&
        seq - _lastAckSequence < _restingAckEvents &&
        _lastAckAt != null &&
        clock.now().difference(_lastAckAt!) < _restingAckInterval) {
      return;
    }
    _pendingAckSequence = null;
    _sendAck(seq);
  }

  void _sendAck(int sequence) {
    _lastAckSequence = sequence;
    _lastAckAt = clock.now();
    if (_pendingAckSequence case final pending? when pending <= sequence) {
      _pendingAckSequence = null;
    }
    try {
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'ack',
        'ack': sequence,
      });
    } on Object catch (error) {
      _handleChannelLoss(_generation, error);
    }
  }

  void _enqueuePendingInput(
    MonkeyMuxAcpInputFrame frame, {
    bool first = false,
  }) {
    if (_pendingInputFrames.length >= _maxPendingInputFrames ||
        _pendingInputBytes + frame.byteLength > _maxPendingInputBytes) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
        'Too much ACP input is waiting for the bridge.',
      );
    }
    if (first) {
      _pendingInputFrames.addFirst(frame);
    } else {
      _pendingInputFrames.addLast(frame);
    }
    _pendingInputBytes += frame.byteLength;
  }

  MonkeyMuxAcpInputFrame _removePendingInput() {
    final frame = _pendingInputFrames.removeFirst();
    _pendingInputBytes -= frame.byteLength;
    return frame;
  }

  void _flushPendingInput() {
    if ((_handshakeMetadata?.drainingExit ?? false) ||
        _directReplayInProgress ||
        _holdsInput ||
        !_connected ||
        _channel == null ||
        _closed ||
        _terminalFailure) {
      return;
    }
    while (_pendingInputFrames.isNotEmpty && _connected) {
      final frame = _removePendingInput();
      try {
        if (frame.text case final text?) {
          _channel!.writeText(text);
        } else {
          _channel!.write(frame.bytes!);
        }
      } on Object catch (error) {
        _enqueuePendingInput(frame, first: true);
        _handleChannelLoss(_generation, error);
        return;
      }
      if (frame.prompt case (:final sessionId, :final requestId)?) {
        _sentPrompts
          ..remove(requestId)
          ..[requestId] = (
            generation: _generation,
            index: _channelInputCount,
            sessionId: sessionId,
            settled: null,
          );
        if (_sentPrompts.length > _maxSentPromptSessions) {
          _sentPrompts.remove(_sentPrompts.keys.first);
          _evictedSentPrompts = true;
        }
      }
      _inputLog.wrote(frame, _channelInputCount);
      _channelInputCount += 1;
    }
    if (_connected && _inputLog.wantsConfirmation) _sendStatusRequest();
  }

  void _sendWire(Map<String, Object?> message) {
    final channel = _channel;
    if (channel == null) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.sshChannel,
        'The SSH bridge channel is detached.',
      );
    }
    channel.write(_encodeWire(message));
  }

  void _dropChannel() {
    _completePendingOrchestratorHandshake();
    _noteConnectionEnd();
    _connected = false;
    _historyBytes = 0;
    _failHistoryRequests();
    _replayComplete = false;
    _statusRequested = false;
    _statusRequests.clear();
    _holdsInput = false;
    _heldQueueOps.clear();
    _stopHeartbeat();
    _discardWireInput();
    _handshakeHighWaterSequence = null;
    _replayWindowRetainedFrom = null;
    _replayWindowHighWaterSequence = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    final channel = _channel;
    _channel = null;
    unawaited(_stdoutSubscription?.cancel());
    _stdoutSubscription = null;
    channel?.close();
  }

  void _handleChannelLoss(int generation, Object? error) {
    if (generation != _generation || _closed || _terminalFailure) return;
    _dropChannel();
    _scheduleReconnect(error);
  }

  void _scheduleReconnect(Object? error) {
    if (_closed || _terminalFailure || _reconnectTimer != null) return;
    final retryImmediately = _retryImmediatelyOnFailure;
    _retryImmediatelyOnFailure = false;
    if (_reconnectBackoff.isEmpty ||
        _reconnectAttempt >= _reconnectBackoff.length) {
      final kind =
          error is MonkeyMuxInstallException ||
              (error is MonkeyMuxAcpBridgeException &&
                  error.kind == MonkeyMuxAcpBridgeErrorKind.helperUnavailable)
          ? MonkeyMuxAcpBridgeErrorKind.helperUnavailable
          : MonkeyMuxAcpBridgeErrorKind.sshChannel;
      _failTerminal(
        MonkeyMuxAcpBridgeException(
          kind,
          kind == MonkeyMuxAcpBridgeErrorKind.helperUnavailable
              ? 'The MonkeyMux ACP helper is unavailable.'
              : 'The ACP bridge could not reconnect.',
        ),
      );
      return;
    }
    final delay = retryImmediately
        ? Duration.zero
        : _reconnectBackoff[math.min(
            math.max(_reconnectAttempt, _fruitlessConnections - 1),
            _reconnectBackoff.length - 1,
          )];
    _reconnectAttempt += 1;
    _emitState(
      MonkeyMuxAcpTransportStatus.reconnecting,
      attempt: _reconnectAttempt,
    );
    _diagnostics.warning(
      'acp.transport',
      'reconnect_scheduled',
      fields: {
        'providerHash': _providerHash,
        'bridgeId': _bridgeId,
        'sequence': _lastDeliveredSequence,
        'attempt': _reconnectAttempt,
        'delayMs': delay.inMilliseconds,
        'errorType': error?.runtimeType ?? 'channelClosed',
      },
    );
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (!_closed && !_terminalFailure) unawaited(_openChannel());
    });
  }

  void _failTerminal(
    MonkeyMuxAcpBridgeException error, {
    bool emitFailedState = true,
    int? exitCode,
  }) {
    if (_closed || _terminalFailure) return;
    _terminalFailure = true;
    _connected = false;
    _inputLog.abandon((id) => _reportLost(id, maybeDelivered: false));
    _completePendingOrchestratorHandshake();
    if (_historyLoad case final load?) _finishHistoryLoad(load);
    _failStatusWait(error);
    _errors.add(error);
    if (emitFailedState) {
      _emitState(MonkeyMuxAcpTransportStatus.failed);
    }
    _diagnostics.error(
      'acp.transport',
      'terminal_failure',
      fields: {
        'providerHash': _providerHash,
        'bridgeId': _bridgeId,
        'sequence': _lastDeliveredSequence,
        'errorType': error.kind,
        'exitCode': ?exitCode,
      },
    );
    scheduleMicrotask(() => unawaited(_releaseResources()));
  }

  Future<void> _closeLocal() async {
    if (_closed) return;
    _closed = true;
    _connected = false;
    _failStatusWait(
      const AcpTransportClosedException('The ACP bridge transport is closed.'),
    );
    _emitState(MonkeyMuxAcpTransportStatus.closed);
    await _releaseResources();
  }

  Future<void> _releaseResources() => _releaseFuture ??= _doReleaseResources();

  Future<void> _doReleaseResources() async {
    _generation += 1;
    _failHistoryRequests();
    _completePendingOrchestratorHandshake();
    if (_historyLoad case final load?) _finishHistoryLoad(load);
    _stopHeartbeat();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    final stdoutSubscription = _stdoutSubscription;
    _stdoutSubscription = null;
    await stdoutSubscription?.cancel();
    final controlReadySub = _controlReadySub;
    _controlReadySub = null;
    await controlReadySub?.cancel();
    final channel = _channel;
    _channel = null;
    channel?.close();
    _discardWireInput();
    _outgoingFrame.clear();
    _pendingInputFrames.clear();
    _pendingInputBytes = 0;
    _inputLog.abandon((_) {});
    if (!_incoming.isClosed) unawaited(_incoming.close());
    if (!_errors.isClosed) unawaited(_errors.close());
    if (!_states.isClosed) unawaited(_states.close());
    if (!_authBrowserUrls.isClosed) unawaited(_authBrowserUrls.close());
  }

  void _handleOpenUrl(Map<String, Object?> message) {
    final rawUrl = message['url'];
    if (rawUrl is! String) return;
    final uri = parseSafeAcpAuthUri(rawUrl);
    if (uri == null || _authBrowserUrls.isClosed) return;
    _authBrowserUrls.add(uri);
  }

  void _emitState(
    MonkeyMuxAcpTransportStatus status, {
    int attempt = 0,
    MonkeyMuxAcpProviderState? providerState,
    int? exitCode,
    int? retainedFrom,
    MonkeyMuxAcpRemoteWriter? writer,
  }) {
    if (_states.isClosed) return;
    _states.add(
      MonkeyMuxAcpTransportState(
        status: status,
        bridgeId: _bridgeId,
        lastDeliveredSequence: _lastDeliveredSequence,
        attempt: attempt,
        providerState: providerState,
        exitCode: exitCode,
        retainedFrom: retainedFrom,
        writer: writer,
      ),
    );
  }
}

String _buildHelperCommand(
  MonkeyMuxInstallation installation,
  List<String> arguments,
) {
  if (!installation.isWindows) {
    return buildMonkeyMuxLoginShellSafeCommand([
      installation.executablePath,
      ...arguments,
    ]);
  }
  const helperVariable = r'$__flAcpHelper';
  const argumentsVariable = r'$__flAcpArgs';
  const argumentsSplat = '@__flAcpArgs';
  final script = [
    r"$ErrorActionPreference='Stop';",
    '$helperVariable=${powerShellSingleQuote(installation.executablePath)};',
    '$argumentsVariable=@(',
    arguments.map(powerShellSingleQuote).join(','),
    ');',
    '& $helperVariable $argumentsSplat;',
    r'if($null -ne $LASTEXITCODE){exit $LASTEXITCODE}',
  ].join();
  return buildWindowsPowerShellCommand(script);
}

/// Flow credit for [bytes] of bridge output, returned by calling [give].
typedef _HistoryCredit = ({int bytes, void Function() give});

/// Output of the bridge held back for, or given to, a history load's worker.
typedef _HistoryLoadInput = ({
  MonkeyMuxAcpRawOutput? raw,
  _HistoryCredit? credit,
  int generation,
  Uint8List bytes,
});

/// One history load running on a worker isolate, and what this transport
/// still owes it. See [MonkeyMuxAcpTransport.beginHistoryLoad].
final class _HistoryLoad implements AcpHistoryLoad {
  _HistoryLoad(
    this._transport,
    this.onTimeline,
    this.onChildSession,
    this.sessionId,
    this.childParents,
  );

  final String sessionId;

  /// Child sessions of the load, each with the session that announced it:
  /// the controller's at the start and those it took since.
  final Map<String, String> childParents;
  final AcpHistoryChildHandler onChildSession;

  final MonkeyMuxAcpTransport _transport;
  final AcpHistoryTimelineHandler onTimeline;
  late final AcpHistoryLoadWorker worker;
  final clock = Stopwatch()..start();

  /// Inputs given to the worker that it has not reported reading, oldest
  /// first: the stream a raw line came from and the flow credit to return.
  final sent = Queue<({MonkeyMuxAcpRawOutput? raw, _HistoryCredit? credit})>();

  /// What the worker passed back and this transport has not handled yet.
  final items = Queue<({int generation, Object item})>();

  /// Counts the bridge channels this load has outlived. Everything given to
  /// the worker carries the count of its channel, and what comes back for an
  /// earlier one is dropped: the bridge sends that output again. The
  /// transport's own generation only moves when the next channel opens, too
  /// late to tell a lost channel's leftovers apart.
  int channel = 0;

  /// Bytes given to the worker that it has not reported reading.
  int unreadBytes = 0;

  /// Output that arrived after the worker was told to finish.
  final held = <_HistoryLoadInput>[];

  /// Flow credit of inputs the worker read, held back to pace a background
  /// load. See [MonkeyMuxAcpTransport._returnHistoryCredit].
  final owedCredit = Queue<_HistoryCredit>();
  Timer? creditTimer;
  void Function()? leavePace;

  void stopPacingCredit() {
    creditTimer?.cancel();
    creditTimer = null;
    leavePace?.call();
    leavePace = null;
  }

  /// Returns all held credit and stops pacing it.
  void returnOwedCredit() {
    stopPacingCredit();
    while (owedCredit.isNotEmpty) {
      owedCredit.removeFirst().give();
    }
  }

  bool finishing = false;
  bool pumping = false;
  bool hasResult = false;
  AcpHistoryLoadResult? result;
  final done = Completer<void>();

  /// Gives the worker [bytes]: one undecoded control line of [raw], or wire
  /// bytes. [credit] returns their flow credit once they are read.
  void give(
    Uint8List bytes, {
    MonkeyMuxAcpRawOutput? raw,
    _HistoryCredit? credit,
  }) {
    if (finishing) {
      unreadBytes += credit?.bytes ?? 0;
      held.add((
        raw: raw,
        credit: credit,
        generation: channel,
        // A raw line is a view of the receive buffer.
        bytes: raw == null ? bytes : Uint8List.fromList(bytes),
      ));
      return;
    }
    if (raw == null) {
      worker.addWireBytes(bytes, channel);
    } else {
      worker.addControlLine(bytes, channel);
    }
    sent.add((raw: raw, credit: credit));
    unreadBytes += credit?.bytes ?? 0;
  }

  /// Drops what the lost channel had not delivered. The bridge sends it
  /// again on the next one.
  void channelLost() {
    channel += 1;
    items.clear();
    if (!finishing) worker.reset();
  }

  @override
  Future<void> finish() {
    _transport._finishHistoryLoad(this);
    return done.future;
  }
}

/// An unanswered prompt for [sessionId] written as input frame [index] of
/// channel [generation], and its fate once a later hello settled it.
typedef _SentPrompt = ({
  int generation,
  int index,
  String sessionId,
  AcpInputDelivery? settled,
});

// One entry per session on this bridge attachment (the chat and its forks).
const _maxSentPromptSessions = 256;

typedef _PreparedWireFrame = ({
  Map<String, Object?> message,
  AcpDecodedFrame? output,
});

// Top-level callback deliberately captures no SSH or UI state. compute uses
// isolate exit to transfer the result without copying its large object graph.
_PreparedWireFrame _prepareWireFrame(Uint8List bytes) {
  final message = _decodeSingleFrame(
    bytes,
    maxBytes: monkeyMuxAcpBridgeMaxFrameBytes,
  );
  AcpDecodedFrame? output;
  final data = message['data'];
  if ((message['type'] == 'output' || message['type'] == 'pending') &&
      data is Map) {
    final immutable = AcpJson.immutableObject(AcpJson.object(data)!);
    // The wire frame bounds the ACP payload it wraps, so its length is a
    // safe upper bound without re-encoding the payload.
    output = AcpDecodedFrame(
      message: immutable,
      byteLength: bytes.length,
      isReplay:
          message['type'] == 'pending' &&
          immutable['method'] == 'session/update' &&
          !immutable.containsKey('id'),
    );
    // Do not retain both the mutable decode and its immutable copy.
    message['data'] = immutable;
  }
  return (message: message, output: output);
}

Map<String, Object?> _decodeSingleFrame(
  List<int> bytes, {
  required int maxBytes,
}) {
  if (bytes.length > maxBytes) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
      'The bridge frame exceeded its limit.',
    );
  }
  late final String text;
  try {
    text = utf8.decode(bytes, allowMalformed: false);
  } on FormatException {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'The helper returned invalid UTF-8.',
    );
  }
  final lines = const LineSplitter()
      .convert(text)
      .where((line) => line.trim().isNotEmpty)
      .toList(growable: false);
  if (lines.length != 1) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'The helper returned invalid NDJSON framing.',
    );
  }
  Object? decoded;
  try {
    decoded = jsonDecode(lines.single);
  } on FormatException {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'The helper returned invalid JSON.',
    );
  }
  if (decoded is! Map) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'The helper returned a non-object bridge frame.',
    );
  }
  final message = decoded.map((key, value) => MapEntry(key.toString(), value));
  if (message['version'] != monkeyMuxAcpBridgeProtocolVersion) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
      'The helper uses an unsupported ACP bridge protocol version.',
    );
  }
  return message;
}

MonkeyMuxAcpBridgeMetadata _parseBridgeMetadata(Object? value) {
  if (value is! Map) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
      'The helper returned invalid bridge metadata.',
    );
  }
  final map = value.map((key, item) => MapEntry(key.toString(), item));
  final id = _readBridgeId(map['id']);
  final provider = map['provider'];
  final providerId = _readOptionalMetadataString(map['providerId'], 128);
  final sessionId = _readOptionalMetadataString(map['sessionId'], 4096);
  final sessionTitle = _readOptionalSessionTitle(map['sessionTitle']);
  final cwd = _readOptionalMetadataString(map['cwd'], 4096);
  final commandHash = map['commandHash'];
  final stateValue = map['state'];
  final clientCount = _readNonNegativeInt(map['clientCount']);
  final pendingCount = _readNonNegativeInt(map['pendingRequestCount']);
  final inFlightCount = _readNonNegativeInt(map['inFlightTurnCount']);
  final lastActivity = _readNonNegativeInt(map['lastActivityUnix']);
  final startedAt = _readNonNegativeInt(map['startedAtUnix']);
  final nextSequence = _readNonNegativeInt(map['nextSequence']);
  final writer = map['writer'];
  if (provider is! String ||
      provider.length > 128 ||
      commandHash is! String ||
      !_commandHashPattern.hasMatch(commandHash) ||
      stateValue is! String ||
      stateValue.length > 32 ||
      clientCount == null ||
      pendingCount == null ||
      inFlightCount == null ||
      lastActivity == null ||
      startedAt == null ||
      nextSequence == null) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
      'The helper returned invalid bridge metadata.',
    );
  }
  // The helper omits per-kind counts when they are zero, and a bridge started
  // by an older helper never reports them, so they count only from a bridge
  // that shows it tracks kinds: it reports one pending, or it has asked for a
  // decision before without the combined count an earlier build reported.
  final pendingPermissions =
      _readNonNegativeInt(map['pendingPermissionCount']) ?? 0;
  final pendingInputs = _readNonNegativeInt(map['pendingInputCount']) ?? 0;
  final askedBefore =
      (_readNonNegativeInt(map['permissionRequestCount']) ?? 0) > 0 ||
      (_readNonNegativeInt(map['inputRequestCount']) ?? 0) > 0;
  final legacyPending = _readNonNegativeInt(map['pendingAttentionCount']) ?? 0;
  final reportsKinds =
      pendingPermissions > 0 ||
      pendingInputs > 0 ||
      (askedBefore && legacyPending == 0);
  return MonkeyMuxAcpBridgeMetadata(
    id: id,
    providerId: providerId,
    sessionId: sessionId,
    sessionTitle: sessionTitle,
    cwd: cwd,
    pendingPermissionCount: reportsKinds ? pendingPermissions : null,
    pendingInputCount: reportsKinds ? pendingInputs : null,
    permissionSessionRef: _readSessionRef(map['permissionSessionRef']),
    inputSessionRef: _readSessionRef(map['inputSessionRef']),
    provider: currentAgentLabel(provider, acpProviderId: providerId),
    commandHash: commandHash,
    state: _parseProviderState(stateValue),
    clientCount: clientCount,
    pendingRequestCount: pendingCount,
    inFlightTurnCount: inFlightCount,
    inFlightSessionRefs: _readSessionRefs(map['inFlightSessionRefs']),
    openSessionIds: _readOpenSessionIds(map['openSessionIds']),
    recoveryPending: map['recoveryPending'] == true,
    recoveryMode: switch (map['recoveryMode']) {
      'auto' => 'auto',
      'accept-edits' => 'accept-edits',
      'plan' => 'plan',
      'default' => 'default',
      _ => null,
    },
    drainingExit: map['drainingExit'] == true && stateValue == 'exited',
    activeSubagentCount: _readNonNegativeInt(map['activeSubagentCount']) ?? 0,
    lastActivity: DateTime.fromMillisecondsSinceEpoch(
      lastActivity * 1000,
      isUtc: true,
    ),
    startedAt: DateTime.fromMillisecondsSinceEpoch(
      startedAt * 1000,
      isUtc: true,
    ),
    nextSequence: nextSequence,
    writer: writer is Map ? _parseLeaseHolder(writer) : null,
    permissionPolicy: _parseBridgePermissionPolicy(map['permissionPolicy']),
  );
}

AcpPermissionPolicy? _parseBridgePermissionPolicy(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  for (final candidate in AcpPermissionPolicy.values) {
    if (candidate.name == raw) return candidate;
  }
  return null;
}

// Match the helper's bounds in acp_session_claim.go. Never truncate an id.
Set<String> _readOpenSessionIds(Object? value) {
  if (value is! List || value.length > 16) return const {};
  return Set.unmodifiable(
    value.whereType<String>().where(
      (id) =>
          id.isNotEmpty && id.length <= 256 && utf8.encode(id).length <= 256,
    ),
  );
}

final _sessionRefPattern = RegExp(r'^[a-f0-9]{64}$');

String? _readSessionRef(Object? value) =>
    value is String && _sessionRefPattern.hasMatch(value) ? value : null;

/// Reads the busy sessions a status lists, or `null` when it lists none it
/// can be trusted on.
Set<String>? _readSessionRefs(Object? value) {
  if (value is! List || value.length > 256) return null;
  final refs = <String>{};
  for (final ref in value) {
    if (ref is! String || !_sessionRefPattern.hasMatch(ref)) return null;
    refs.add(ref);
  }
  return refs;
}

MonkeyMuxAcpLeaseHolder _parseLeaseHolder(Map<Object?, Object?> writer) {
  final label = writer['label'];
  final idle = _readNonNegativeInt(writer['idleSeconds']) ?? 0;
  return MonkeyMuxAcpLeaseHolder(
    label: label is String ? _boundedDeviceLabel(label) : null,
    lastActiveAt: DateTime.now().subtract(
      Duration(seconds: math.min(idle, _maxReportedIdleSeconds)),
    ),
    stale: writer['stale'] == true,
    shared: writer['shared'] == true,
  );
}

MonkeyMuxAcpProviderState _parseProviderState(Object? state) => switch (state) {
  'starting' => MonkeyMuxAcpProviderState.starting,
  'running' => MonkeyMuxAcpProviderState.running,
  'exited' => MonkeyMuxAcpProviderState.exited,
  'stopped' => MonkeyMuxAcpProviderState.stopped,
  'protocol_error' => MonkeyMuxAcpProviderState.protocolError,
  _ => MonkeyMuxAcpProviderState.unknown,
};

void _checkLaunchWorkspace(SshSession session, String? workspace) {
  if (session.isClosing ||
      MonkeyMuxService.workspaceName(session) != workspace) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
      'The active MonkeyMux workspace changed during setup.',
    );
  }
}

void _validateLaunch(String providerId, String providerLabel, String cwd) {
  if (providerId.trim().isEmpty ||
      providerLabel.trim().isEmpty ||
      providerLabel.length > 128 ||
      cwd.trim().isEmpty ||
      cwd.length > 4096 ||
      providerLabel.contains('\u0000') ||
      cwd.contains('\u0000')) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
      'The ACP provider launch configuration is invalid.',
    );
  }
}

/// The session ID a start names to the helper, or null for one the helper
/// would not match against a running bridge. Such a start goes on unguarded.
String? _resumeSessionArgument(String? sessionId) {
  if (sessionId == null ||
      sessionId.isEmpty ||
      sessionId != sessionId.trim() ||
      sessionId.contains('\u0000') ||
      utf8.encode(sessionId).length > 4096) {
    return null;
  }
  return sessionId;
}

void _validateBridgeId(String bridgeId) {
  if (!isValidMonkeyMuxAcpBridgeId(bridgeId)) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
      'The ACP bridge identifier is invalid.',
    );
  }
}

String _readBridgeId(Object? value) {
  if (value is! String || !isValidMonkeyMuxAcpBridgeId(value)) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
      'The helper returned an invalid ACP bridge identifier.',
    );
  }
  return value;
}

String? _readOptionalWindowId(Object? value) {
  if (value == null || value == '') return null;
  if (value is! String || !RegExp(r'^@[1-9][0-9]*$').hasMatch(value)) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
      'The helper returned an invalid MonkeyMux window identifier.',
    );
  }
  return value;
}

String? _readOptionalSessionTitle(Object? value) {
  if (value is! String || value.contains('\u0000')) {
    return null;
  }
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  final runes = trimmed.runes;
  if (runes.length <= 256) {
    return trimmed;
  }
  return String.fromCharCodes(runes.take(256)).trimRight();
}

String? _readOptionalMetadataString(Object? value, int maxLength) {
  if (value == null || value == '') {
    return null;
  }
  if (value is! String ||
      value.length > maxLength ||
      value.contains('\u0000')) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
      'The helper returned invalid bridge metadata.',
    );
  }
  return value;
}

int? _readNonNegativeInt(Object? value) =>
    value is int && value >= 0 ? value : null;

void _requireType(Map<String, Object?> message, String expected) {
  if (message['type'] != expected) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'The helper returned an unexpected bridge response.',
    );
  }
}

const _acpInputEnvelopePrefix =
    '{"version":$monkeyMuxAcpBridgeProtocolVersion,"type":"input","data":';

int _utf8EncodedByteLength(String text) {
  var length = 0;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      length += 1;
    } else if (unit < 0x800) {
      length += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) >= 0xDC00 &&
        text.codeUnitAt(i + 1) <= 0xDFFF) {
      length += 4;
      i += 1;
    } else {
      length += 3;
    }
  }
  return length;
}

MonkeyMuxAcpInputFrame? _prepareAcpInputMessage(
  AcpJsonMap message, {
  required int maxPayloadBytes,
  int maxBytes = monkeyMuxAcpBridgeMaxFrameBytes,
}) {
  final payloadJson = jsonEncode(message);
  final payloadBytes = _utf8EncodedByteLength(payloadJson);
  if (payloadBytes > maxPayloadBytes) return null;
  final text = '$_acpInputEnvelopePrefix$payloadJson}\n';
  final totalBytes = _acpInputEnvelopePrefix.length + payloadBytes + 2;
  if (totalBytes > maxBytes) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
      'The bridge frame exceeded the protocol limit.',
    );
  }
  return MonkeyMuxAcpInputFrame(message, text: text, byteLength: totalBytes);
}

MonkeyMuxAcpInputFrame _prepareAcpInputFrame(
  List<int> frame, {
  int maxBytes = monkeyMuxAcpBridgeMaxFrameBytes,
}) {
  Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(frame, allowMalformed: false));
  } on FormatException {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'ACP input must be valid UTF-8 JSON.',
    );
  }
  if (decoded is! Map) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.invalidFrame,
      'ACP input must be a JSON object.',
    );
  }
  final encoded = _encodeWire({
    'version': monkeyMuxAcpBridgeProtocolVersion,
    'type': 'input',
    'data': decoded,
  }, maxBytes: maxBytes);
  return MonkeyMuxAcpInputFrame(
    decoded,
    bytes: encoded,
    byteLength: encoded.length,
  );
}

Uint8List _encodeWire(
  Map<String, Object?> message, {
  int maxBytes = monkeyMuxAcpBridgeMaxFrameBytes,
}) {
  final bytes = utf8.encode('${jsonEncode(message)}\n');
  if (bytes.length > maxBytes) {
    throw const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
      'The bridge frame exceeded the protocol limit.',
    );
  }
  return bytes;
}

const _maxDeviceLabelLength = 48;
// About a year; anything longer is not a meaningful "last active" time.
const _maxReportedIdleSeconds = 366 * 24 * 60 * 60;

bool _advertisesWriterLease(Object? capabilities) =>
    capabilities is List &&
    capabilities.contains(monkeyMuxAcpWriterLeaseCapability);

/// Keeps a short single-line label from the bridge and drops anything else.
String? _boundedDeviceLabel(String label) {
  final trimmed = label.trim();
  if (trimmed.isEmpty ||
      trimmed.runes.length > _maxDeviceLabelLength ||
      trimmed.runes.any((rune) => rune < 0x20 || rune == 0x7f)) {
    return null;
  }
  return trimmed;
}

String _newClientToken() {
  final random = math.Random.secure();
  return List<String>.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String _providerHash(String providerId) =>
    sha256.convert(utf8.encode(providerId)).toString().substring(0, 16);

void _ignoreStreamError(Object _, StackTrace _) {}
