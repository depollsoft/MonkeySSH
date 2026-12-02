import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_authentication.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_provider.dart';
import '../models/acp_writer_lease.dart';
import '../models/command_names.dart';
import '../models/monkeymux_acp_bridge.dart';
import 'acp_device_label.dart';
import 'acp_transport.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_installer_service.dart';
import 'monkeymux_service.dart';
import 'shell_quoting.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

export '../models/monkeymux_acp_bridge.dart' show isValidMonkeyMuxAcpBridgeId;

const _metadataMaxBytes = 64 * 1024;
const _maxBridgeListEntries = 1024;
const _helperTimeout = Duration(seconds: 15);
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
final _commandHashPattern = RegExp(r'^[a-f0-9]{64}$');
final _environmentNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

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
  final builtinProvider = acpBuiltinProviders.firstWhereOrNull(
    (provider) => provider.id == providerId,
  );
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
            '${hasCwd ? 'cd -- ${shellEscapePosix(cwd)} 2>/dev/null; ' : ''}'
            '$_terminalProgramPreamble'
            '${environment.entries.map((entry) => 'export ${entry.key}=${shellEscapePosix(entry.value)}; ').join()}'
            // A value the user set, even an empty one, is kept. A profile
            // can set it without `export`, so export it either way.
            '${defaultEnvironment.entries.map((entry) => '[ -n "\${${entry.key}+x}" ] || ${entry.key}=${shellEscapePosix(entry.value)}; export ${entry.key}; ').join()}'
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
String buildAcpTerminalAuthCommand(
  AcpTerminalAuthLaunch launch, {
  required bool isWindows,
}) {
  final providerCommand = buildMonkeyMuxAcpProviderCommand(
    launch.argv,
    isWindows: isWindows,
    providerId: launch.providerId,
    environment: launch.environment,
    workingDirectory: launch.workingDirectory,
  );
  if (isWindows) return providerCommand;
  return buildMonkeyMuxAcpPosixShellCommand(
    providerCommand,
    scriptName: 'monkeyssh-sign-in',
  );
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

/// Printed last by the executable probe. Output without it came from a probe
/// that did not finish, so a name missing from it is not known to be absent.
const acpExecutableProbeCompleteMarker = '__monkeyssh_acp_probe_complete__';

/// Whether executable-probe [output] ends a probe that ran to completion.
bool acpExecutableProbeCompleted(String output) => output
    .split(RegExp(r'[\r\n]+'))
    .any((line) => line.trim() == acpExecutableProbeCompleteMarker);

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
        'p=; if [ -f "\$$variable" ] && [ -x "\$$variable" ]; then '
        'p=\$$variable; fi; fi; ';
  }).join();
  final inner =
      'for c in ${names.join(' ')}; do '
      r'p=$(command -v "$c" 2>/dev/null || true); '
      '$overrideChecks'
      r'case "$p" in /*) printf "%s'
      '$_acpExecutableProbeSeparator'
      r'%s\n" "$c" "$p";; esac; '
      'done; echo $acpExecutableProbeCompleteMarker';
  final quotedInner = shellEscapePosixArg(inner);
  return '$remoteProfileSourcingPrefix'
      r'SH="${SHELL:-/bin/sh}"; "$SH" -ic '
      '$quotedInner 2>/dev/null || true';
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
  final lookup = [
    r'$__flCmd=Get-Command -Name $__flName -CommandType Application,ExternalScript -ErrorAction SilentlyContinue|Select-Object -First 1;',
    r'if($__flCmd -eq $null){continue};',
    r'$__flPath=$__flCmd.Path;',
    r'if([string]::IsNullOrWhiteSpace($__flPath)){$__flPath=$__flCmd.Source};',
  ].join();
  final overrideClauses = overrides.entries.map((entry) {
    final variable = entry.value;
    return [
      'if(\$__flName -eq ${powerShellSingleQuote(entry.key)} -and ',
      '![string]::IsNullOrEmpty(\$env:$variable)){',
      'if(!(Test-Path -LiteralPath \$env:$variable -PathType Leaf)){continue};',
      '\$__flPath=\$env:$variable;',
      '}',
    ].join();
  }).toList();
  final body = [
    powerShellProfilePathPreamble,
    '\$__flNames=@($quotedNames);',
    r'foreach($__flName in $__flNames){',
    if (overrideClauses.isEmpty)
      lookup
    else
      '${overrideClauses.join('else')}else{$lookup}',
    r'if([string]::IsNullOrWhiteSpace($__flPath)){continue};',
    r"$__flPath=$__flPath -replace '\\','/';",
    '[void]\$__flOut.Append(\$__flName).Append($separator).Append(\$__flPath).Append("`n");',
    '};',
    "[void]\$__flOut.Append('$acpExecutableProbeCompleteMarker').Append(\"`n\");",
  ].join();
  return powerShellUtf8OutputScript(body);
}

/// Parses executable-probe output into allowlisted absolute paths.
///
/// [dependencyNames] are presence checks, never adapter launch overrides. Their
/// executable basenames may differ when the provider supports an explicit path.
Map<String, String> parseMonkeyMuxAcpExecutableProbeOutput(
  String output,
  Iterable<String> requested, {
  Set<String> dependencyNames = const {},
}) {
  final allowed = _validatedExecutableProbeNames(requested).toSet();
  final resolved = <String, String>{};
  for (final line in output.split(RegExp(r'[\r\n]+'))) {
    final fields = line.trim().split(_acpExecutableProbeSeparator);
    if (fields.length != 2 || !allowed.contains(fields.first)) continue;
    final path = fields.last.replaceAll(r'\', '/');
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
    resolved[fields.first] = fields.last;
  }
  return Map.unmodifiable(resolved);
}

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
/// [executable] with the same profile and `PATH` as a provider launch, and
/// prints whether the installation can serve ACP.
String buildAcpSupportCheckCommand(
  AcpSupportCheck check,
  String executable, {
  required bool isWindows,
}) {
  _validateAcpSupportExecutable(executable);
  if (isWindows) {
    return buildWindowsPowerShellCommand(
      powerShellUtf8OutputScript(
        [
          powerShellProfilePathPreamble,
          '& ${_powerShellExecutable(executable)} ${check.arguments.map(powerShellSingleQuote).join(' ')} *> \$null;',
          '[void]\$__flOut.Append(${powerShellSingleQuote(_acpSupportMarker)});',
          r"if($LASTEXITCODE -eq 1){[void]$__flOut.Append('missing')}else{[void]$__flOut.Append('ready')};",
        ].join(),
      ),
    );
  }
  return '$remoteProfileSourcingPrefix'
      // A startup file can turn on errexit, which would end the shell at
      // exit status 1 before the verdict is printed.
      'set +e; '
      '${shellEscapePosix(executable)} '
      '${check.arguments.map(shellEscapePosix).join(' ')} '
      '</dev/null >/dev/null 2>&1; '
      r'if [ $? -eq 1 ]; then v=missing; else v=ready; fi; '
      'printf "%s%s\\n" ${shellEscapePosix(_acpSupportMarker)} "\$v"';
}

/// Parses [buildAcpSupportCheckCommand] output.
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
  }) : _installer = installer,
       _monkeyMuxService = monkeyMuxService,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance,
       _deviceLabel = deviceLabel,
       _clientToken = clientToken ?? _newClientToken();

  final MonkeyMuxInstallerService _installer;
  final MonkeyMuxService? _monkeyMuxService;
  final DiagnosticsLogger _diagnostics;
  String? _deviceLabel;
  final String _clientToken;

  String get _resolvedDeviceLabel => _deviceLabel ??= currentAcpDeviceLabel();

  /// Starts a persistent bridge using the exact approved [launchArgv].
  ///
  /// With [background] the bridge's MonkeyMux window is created without
  /// becoming the active window.
  Future<MonkeyMuxAcpBridgeStartResult> start({
    required SshSession session,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    bool background = false,
  }) async {
    _validateLaunch(providerId, providerLabel, cwd);
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
      confirmInstall: confirmInstall,
    );
    // Custom agents carry an arbitrary label and argv, which Windows cannot
    // always pass exactly. Built-in labels and argv are fixed and safe.
    if (installation.isWindows &&
        !providerId.startsWith(acpBuiltinProviderIdPrefix) &&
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
    final providerCommand = buildMonkeyMuxAcpProviderCommand(
      launchArgv,
      isWindows: installation.isWindows,
      providerId: providerId,
    );
    final startedAt = DateTime.now();
    try {
      final message = await _runStartHelper(
        session,
        installation,
        providerId: providerId,
        providerLabel: providerLabel,
        providerCommand: providerCommand,
        cwd: cwd,
        background: background,
      );
      _requireType(message, 'started');
      final bridgeId = _readBridgeId(message['bridgeId']);
      _diagnostics.info(
        'acp.bridge',
        'start_success',
        fields: {
          'connectionId': session.connectionId,
          'providerHash': _providerHash(providerId),
          'bridgeId': bridgeId,
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      return MonkeyMuxAcpBridgeStartResult(
        bridgeId: bridgeId,
        windowId: _readOptionalWindowId(message['windowId']),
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
          'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        },
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<Map<String, Object?>> _runStartHelper(
    SshSession session,
    MonkeyMuxInstallation installation, {
    required String providerId,
    required String providerLabel,
    required String providerCommand,
    required String cwd,
    required bool background,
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
    ];
    final sessionName = MonkeyMuxService.workspaceName(session);
    final monkeyMuxService = _monkeyMuxService;
    if (monkeyMuxService == null || sessionName == null) {
      return _runHelper(session, installation, arguments);
    }

    // Host the ACP bridge directly inside the running MonkeyMux server. The
    // provider inherits the exact server login/security environment (including
    // Cursor's Keychain context) without a fragile nested detached helper.
    try {
      final result = await monkeyMuxService.startAcpBridge(
        session,
        sessionName,
        providerId: providerId,
        provider: providerLabel,
        command: providerCommand,
        cwd: cwd,
        background: background,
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
          'Cursor Agent needs the Mac login keychain unlocked.',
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
    final rawBridges = message['bridges'];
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
  Future<void> stop(SshSession session, String bridgeId) async {
    _validateBridgeId(bridgeId);
    final installation = await _installer.ensureInstalled(
      session,
      priority: SshExecPriority.normal,
    );
    final message = await _runHelper(session, installation, [
      'acp',
      'stop',
      bridgeId,
    ]);
    _requireType(message, 'stopping');
    if (_readBridgeId(message['bridgeId']) != bridgeId) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.invalidFrame,
        'The helper stopped a different bridge.',
      );
    }
    _diagnostics.info(
      'acp.bridge',
      'stop_success',
      fields: {'connectionId': session.connectionId, 'bridgeId': bridgeId},
    );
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
    List<Duration> reconnectBackoff = const [
      Duration(milliseconds: 200),
      Duration(milliseconds: 500),
      Duration(seconds: 1),
      Duration(seconds: 2),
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
        );
        if (result.exitCode != 0) {
          throw const MonkeyMuxAcpBridgeException(
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
            'The helper command failed.',
          );
        }
        bytes = utf8.encode(result.output);
      } else {
        bytes = await session.runQueuedExec(
          () => _readHelperOutput(session, command),
          priority: priority,
        );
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
  ) async {
    final channel = await openSshExec(session.execute(command), _helperTimeout);
    final stderr = channel.stderr.listen((_) {}, onError: _ignoreStreamError);
    try {
      final bytes = <int>[];
      await for (final chunk in channel.stdout.timeout(_helperTimeout)) {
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
}

/// The byte pipe a transport attachment uses to reach its bridge.
abstract interface class _AcpBridgeChannel {
  /// Short diagnostics label for how this channel reaches the bridge.
  String get via;

  Stream<Uint8List> get output;

  /// Reports that the next [bytes] of [output] were processed.
  void consumed(int bytes);

  void write(Uint8List bytes);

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
  void close() {
    unawaited(_stderr.cancel());
    _session.close();
  }
}

/// A bridge relayed by the MonkeyMux server over the workspace control
/// connection, which holds no SSH channel of its own.
final class _MonkeyMuxAcpBridgeChannel implements _AcpBridgeChannel {
  _MonkeyMuxAcpBridgeChannel(this._stream);

  final MonkeyMuxAcpStream _stream;

  @override
  String get via => 'monkeymux';

  @override
  Stream<Uint8List> get output => _stream.output;

  @override
  void consumed(int bytes) => _stream.consumed(bytes);

  @override
  void write(Uint8List bytes) => _stream.write(bytes);

  @override
  void close() => _stream.close();
}

/// Reconnecting MonkeyMux bridge transport with byte and decoded ACP input.
final class MonkeyMuxAcpTransport implements AcpDecodedTransport {
  MonkeyMuxAcpTransport._({
    required MonkeyMuxInstallerService installer,
    required MonkeyMuxService? monkeyMux,
    required Future<SshSession> Function() sessionProvider,
    required String bridgeId,
    required String providerHash,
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
  bool _heldWriterLease;
  Timer? _heartbeatTimer;
  // Both input views share one single-subscription buffer. Outputs received
  // before subscription must remain available to whichever view is chosen.
  final _incoming = StreamController<AcpDecodedFrame>(sync: true);
  final _states = StreamController<MonkeyMuxAcpTransportState>.broadcast(
    sync: true,
  );
  final _errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast(
    sync: true,
  );
  final _wireFrame = BytesBuilder(copy: false);
  final _wireInputChunks = Queue<({int generation, Uint8List bytes})>();
  final _outgoingFrame = <int>[];
  static const _maxPendingInputFrames = 32;
  static const _maxPendingInputBytes = monkeyMuxAcpBridgeMaxFrameBytes;

  final _pendingInputFrames = Queue<_InputFrame>();
  var _pendingInputBytes = 0;
  // The newest prompt written per session, so a lost lease can tell whether
  // the bridge accepted it. Each session has at most one prompt in flight.
  final _sentPrompts = <String, _SentPrompt>{};
  var _evictedSentPrompts = false;
  var _lastWriterGeneration = 0;
  // The bridge's id for the last writer connection whose hello arrived. The
  // next hello names it, so the count the bridge reports is that
  // connection's even if a reconnect in between never got its hello back.
  String? _lastWriterClientId;
  var _channelInputCount = 0;
  Map<String, AcpInputDelivery>? _promptDeliveries;
  final _pendingReplayFrames = Queue<AcpDecodedFrame>();

  _AcpBridgeChannel? _channel;
  StreamSubscription<Uint8List>? _stdoutSubscription;
  Timer? _reconnectTimer;
  Timer? _handshakeTimer;
  Future<void>? _closeFuture;
  Future<void>? _releaseFuture;
  var _generation = 0;
  var _reconnectAttempt = 0;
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
  @visibleForTesting
  bool get isConnected => _connected;

  /// Whether the first handshake deliberately skipped superseded replay.
  bool didSkipHistoricalReplay() => _skippedHistoricalReplay;

  /// Whether the bridge's last hello advertised the agent handoff tools.
  bool get supportsAgentHandoff => _supportsAgentHandoff;
  var _supportsAgentHandoff = false;

  /// Waits for a status response queued after the attachment's buffered replay.
  /// This also works when overflow omitted the advertised final sequence.
  Future<void> waitForReplay({Duration timeout = const Duration(seconds: 60)}) {
    if (_replayComplete && !_closed && !_terminalFailure) return Future.value();
    return readStatus(timeout: timeout).then<void>((_) {});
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
    return waiter.future.timeout(
      timeout,
      onTimeout: () {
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
  }

  void _requestStatus() {
    if (!_connected || _statusWaiter == null || _statusRequested) return;
    _statusRequested = true;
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
  Future<void> write(List<int> bytes) async {
    if (_closed || _terminalFailure) {
      throw const AcpTransportClosedException(
        'The ACP bridge transport is closed.',
      );
    }
    // While reconnecting, frames queue like pre-handshake input and flush
    // once the new channel completes its handshake. Rejecting them would make
    // the JSON-RPC connection tear down an attachment that is about to resume.
    for (final byte in bytes) {
      if (byte == 0x0a) {
        final frame = List<int>.of(_outgoingFrame);
        _outgoingFrame.clear();
        if (frame.isNotEmpty && frame.last == 0x0d) frame.removeLast();
        if (frame.isEmpty) continue;
        _enqueuePendingInput(
          _prepareAcpInputFrame(frame, maxBytes: _maxFrameBytes),
        );
        continue;
      }
      _outgoingFrame.add(byte);
      if (_outgoingFrame.length > _maxFrameBytes) {
        _outgoingFrame.clear();
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
          'The ACP input frame exceeded the bridge limit.',
        );
      }
    }
    _flushPendingInput();
  }

  @override
  Future<void> close() => _closeFuture ??= _closeLocal();

  Future<void> _openChannel() async {
    if (_closed || _terminalFailure) return;
    final generation = ++_generation;
    _channelInputCount = 0;
    SshSession? session;
    _AcpBridgeChannel? channel;
    try {
      session = await _sessionProvider();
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
          await openNativeChatSshChannel(ssh.connectionId, () {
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
      _channel = channel;
      _stdoutSubscription = channel.output.listen(
        (bytes) => _handleWireBytes(bytes, generation),
        onError: (Object error, StackTrace stackTrace) =>
            _handleChannelLoss(generation, error),
        onDone: () => _handleChannelLoss(generation, null),
        cancelOnError: false,
      );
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
      _sendWire({
        'version': monkeyMuxAcpBridgeProtocolVersion,
        'type': 'hello',
        'bridgeId': _bridgeId,
        'lastAck': _lastDeliveredSequence,
        if (_pendingOnlyHandshakeRequested) 'replayMode': 'adaptive',
        // Bridges without the writer lease ignore these fields.
        'capabilities': [
          monkeyMuxAcpWriterLeaseCapability,
          if (_pendingOnlyHandshakeRequested) 'transcript_tail',
        ],
        'deviceLabel': _deviceLabel,
        'clientToken': _clientToken,
        if (_takeOverRequested) 'takeover': true,
        'previousClientId': ?_lastWriterClientId,
      });
      // The bridge may act on this hello even if its reply is lost, so a
      // reconnect asks again only through a deliberate take over.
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
      // An exited bridge or a dropped control channel is the same retryable
      // loss an SSH attach reports.
      throw MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.sshChannel,
        'The MonkeyMux bridge stream did not open (${error.runtimeType}).',
      );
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
    _wireInputChunks.add((generation: generation, bytes: bytes));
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
    try {
      while (!_closed && !_terminalFailure) {
        final turn = Stopwatch()..start();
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
              _wireInputQueuedBytes -= pending.bytes.length;
              continue;
            }
            chunk = pending.bytes;
            _activeWireInputChunk = chunk;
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
          backgroundIngest ? _backgroundWireInputPause : Duration.zero,
        );
      }
    } finally {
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
    if (bytes <= 0) return;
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
          prepared = await compute(_prepareWireFrame, bytes);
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
          if (_statusRequested) {
            _replayComplete = true;
            _statusRequested = false;
            _statusWaiter?.complete(metadata);
            _statusWaiter = null;
          }
        case 'error':
          _handleBridgeError(message);
        case 'lease':
          _handleLease(message);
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
    _reconnectAttempt = 0;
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
        // draining it and reconnect from the safe no-pending high-water mark.
        _handleChannelLoss(_generation, null);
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
      _emitState(
        MonkeyMuxAcpTransportStatus.providerExited,
        providerState: metadata.state,
      );
      _failTerminal(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.providerExited,
          'The remote ACP provider exited.',
        ),
        emitFailedState: false,
      );
      return;
    }
    _emitState(
      MonkeyMuxAcpTransportStatus.connected,
      providerState: metadata.state,
    );
    if (directReplay) _finishDirectReplayIfComplete();
    if (!pendingOnly && !directReplay) _flushPendingInput();
    _requestStatus();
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
    while (_pendingReplayFrames.isNotEmpty && !_closed && !_terminalFailure) {
      _deliverOutput(_pendingReplayFrames.removeFirst());
    }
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
      // Direct, unsequenced bridge output (such as non-replayed MCP UI RPC
      // responses) is delivered immediately without touching replay cursors
      // or sending sequence acknowledgements.
      _deliverOutput(output!);
      return;
    }
    if (!_sequenceIsAcceptable(sequence)) return;
    _commitSequence(sequence);
    _forgetAnsweredPrompt(data);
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
    if (id == null || data.containsKey('method')) return;
    _sentPrompts.removeWhere((_, sent) => sent.requestId == id);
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

  /// Whether the unanswered prompt for [sessionId] reached the agent, once
  /// this transport is [MonkeyMuxAcpTransportStatus.heldElsewhere].
  ///
  /// A prompt the transport never received counts as not sent, including one
  /// sent after an earlier prompt of the session was answered.
  AcpInputDelivery promptDelivery(String sessionId) {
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
    _stopHeartbeat();
    _failStatusWait(
      const AcpTransportClosedException('The input lease was lost.'),
    );
    _promptDeliveries = _settlePromptDeliveries(acceptedInputs);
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
    if (acceptedInputs == null) return;
    for (final sessionId in _sentPrompts.keys.toList(growable: false)) {
      final sent = _sentPrompts[sessionId]!;
      if (sent.generation != _lastWriterGeneration || sent.settled != null) {
        continue;
      }
      _sentPrompts[sessionId] = (
        generation: sent.generation,
        index: sent.index,
        requestId: sent.requestId,
        settled: sent.index < acceptedInputs
            ? AcpInputDelivery.delivered
            : AcpInputDelivery.notSent,
      );
    }
  }

  Map<String, AcpInputDelivery> _settlePromptDeliveries(int? acceptedInputs) {
    final deliveries = <String, AcpInputDelivery>{};
    for (final MapEntry(key: sessionId, value: sent) in _sentPrompts.entries) {
      deliveries[sessionId] =
          sent.settled ??
          (sent.generation == _generation && acceptedInputs != null
              ? (sent.index < acceptedInputs
                    ? AcpInputDelivery.delivered
                    : AcpInputDelivery.notSent)
              // Written to a channel that dropped before its fate was known.
              : AcpInputDelivery.unknown);
    }
    for (final frame in _pendingInputFrames) {
      if (frame.prompt case (:final sessionId, requestId: _)?) {
        deliveries[sessionId] = AcpInputDelivery.notSent;
      }
    }
    return deliveries;
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    // The bridge counts a silent writer as gone and lets another device take
    // its lease, so a live writer keeps proving it is here.
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      if (_connected && _channel != null) _sendAck(_lastDeliveredSequence);
    });
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _handleBridgeError(Map<String, Object?> message) {
    final errorText = message['error'];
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

  void _flushPendingAck() {
    final seq = _pendingAckSequence;
    if (seq == null || _closed || _terminalFailure || !_connected) {
      return;
    }
    _pendingAckSequence = null;
    _sendAck(seq);
  }

  void _sendAck(int sequence) {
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

  void _enqueuePendingInput(_InputFrame frame, {bool first = false}) {
    if (_pendingInputFrames.length >= _maxPendingInputFrames ||
        _pendingInputBytes + frame.bytes.length > _maxPendingInputBytes) {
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
    _pendingInputBytes += frame.bytes.length;
  }

  _InputFrame _removePendingInput() {
    final frame = _pendingInputFrames.removeFirst();
    _pendingInputBytes -= frame.bytes.length;
    return frame;
  }

  void _flushPendingInput() {
    if (_directReplayInProgress ||
        !_connected ||
        _channel == null ||
        _closed ||
        _terminalFailure) {
      return;
    }
    while (_pendingInputFrames.isNotEmpty && _connected) {
      final frame = _removePendingInput();
      try {
        _channel!.write(frame.bytes);
      } on Object catch (error) {
        _enqueuePendingInput(frame, first: true);
        _handleChannelLoss(_generation, error);
        return;
      }
      if (frame.prompt case (:final sessionId, :final requestId)?) {
        _sentPrompts
          ..remove(sessionId)
          ..[sessionId] = (
            generation: _generation,
            index: _channelInputCount,
            requestId: requestId,
            settled: null,
          );
        if (_sentPrompts.length > _maxSentPromptSessions) {
          _sentPrompts.remove(_sentPrompts.keys.first);
          _evictedSentPrompts = true;
        }
      }
      _channelInputCount += 1;
    }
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

  void _handleChannelLoss(int generation, Object? error) {
    if (generation != _generation || _closed || _terminalFailure) return;
    _connected = false;
    _replayComplete = false;
    _statusRequested = false;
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
    _scheduleReconnect(error);
  }

  void _scheduleReconnect(Object? error) {
    if (_closed || _terminalFailure || _reconnectTimer != null) return;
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
    final delay = _reconnectBackoff[_reconnectAttempt];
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
    _stopHeartbeat();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    final stdoutSubscription = _stdoutSubscription;
    _stdoutSubscription = null;
    await stdoutSubscription?.cancel();
    final channel = _channel;
    _channel = null;
    channel?.close();
    _discardWireInput();
    _outgoingFrame.clear();
    _pendingInputFrames.clear();
    _pendingInputBytes = 0;
    if (!_incoming.isClosed) unawaited(_incoming.close());
    if (!_errors.isClosed) unawaited(_errors.close());
    if (!_states.isClosed) unawaited(_states.close());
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

/// One input frame for the bridge, with the session and JSON-RPC request id
/// of the prompt it carries, if any.
typedef _InputFrame = ({
  Uint8List bytes,
  ({String sessionId, Object requestId})? prompt,
});

/// The newest unanswered prompt of a session, request [requestId] written as
/// input frame [index] of channel [generation], and its fate once a later
/// hello settled it.
typedef _SentPrompt = ({
  int generation,
  int index,
  Object requestId,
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
    cwd: cwd,
    pendingPermissionCount: reportsKinds ? pendingPermissions : null,
    pendingInputCount: reportsKinds ? pendingInputs : null,
    provider: provider,
    commandHash: commandHash,
    state: _parseProviderState(stateValue),
    clientCount: clientCount,
    pendingRequestCount: pendingCount,
    inFlightTurnCount: inFlightCount,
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
  );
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

_InputFrame _prepareAcpInputFrame(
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
  final params = decoded['params'];
  final sessionId = params is Map ? params['sessionId'] : null;
  final requestId = decoded['id'];
  return (
    bytes: _encodeWire({
      'version': monkeyMuxAcpBridgeProtocolVersion,
      'type': 'input',
      'data': decoded,
    }, maxBytes: maxBytes),
    prompt:
        decoded['method'] == 'session/prompt' &&
            requestId != null &&
            sessionId is String
        ? (sessionId: sessionId, requestId: requestId)
        : null,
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
