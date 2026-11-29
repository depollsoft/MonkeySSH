import 'dart:convert';

import '../models/acp_provider.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_service.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

/// Deadline for checking remote ACP support.
const acpSupportCheckTimeout = Duration(seconds: 30);
final _agySupportedExecutables = Expando<Set<String>>('agy-acp-supported');

const _acpExecutableProbeCacheTtl = Duration(seconds: 30);
final _acpExecutableProbeCaches = Expando<_AcpExecutableProbeCache>(
  'acp-executable-probe',
);

class _AcpExecutableProbeCache {
  Map<String, String>? value;
  bool completed = false;
  DateTime? loadedAt;
  Future<Map<String, String>>? pending;
}

Set<String> _allBuiltinAcpExecutableNames() => <String>{
  for (final provider in acpBuiltinProviders) ...[
    ...provider.executableProbe.candidateExecutableNames,
    ...provider.executableProbe.requiredExecutableNames,
    if (provider.adapterFallbackCommand case final fallback?)
      fallback.executable,
  ],
  // What installing a missing adapter runs.
  'npm',
};

Map<String, String> _builtinAcpExecutableOverrideVariables() => {
  for (final provider in acpBuiltinProviders)
    ...provider.executableProbe.executableOverrideEnvironmentVariables,
};

/// Finds installed ACP commands and shares concurrent lookups for this connection.
Future<Map<String, String>> loadAcpRemoteExecutables(
  SshSession session, {
  MonkeyMuxService? monkeyMux,
}) async {
  final cache = _acpExecutableProbeCaches[session] ??=
      _AcpExecutableProbeCache();
  final now = DateTime.now();
  if (cache.value case final value?
      when cache.loadedAt != null &&
          now.difference(cache.loadedAt!) < _acpExecutableProbeCacheTtl) {
    DiagnosticsLogService.instance.debug(
      'acp.launch',
      'executable_probe_cache_hit',
      fields: {
        'connectionId': session.connectionId,
        'ageMs': now.difference(cache.loadedAt!).inMilliseconds,
      },
    );
    return value;
  }
  if (cache.pending case final pending?) return pending;
  final requested = _allBuiltinAcpExecutableNames();
  final overrideVariables = _builtinAcpExecutableOverrideVariables();
  final startedAt = DateTime.now();
  final command = session.remoteIsWindows
      ? buildWindowsPowerShellCommand(
          buildMonkeyMuxAcpWindowsExecutableProbeScript(
            requested,
            overrideVariables: overrideVariables,
          ),
        )
      : buildMonkeyMuxAcpExecutableProbeCommand(
          requested,
          overrideVariables: overrideVariables,
        );
  final future =
      runAcpSupportCommand(
        session,
        command,
        acpSupportCheckTimeout,
        priority: SshExecPriority.low,
        monkeyMux: monkeyMux,
      ).then((result) {
        cache.completed = acpExecutableProbeCompleted(result.stdout);
        return parseMonkeyMuxAcpExecutableProbeOutput(
          result.stdout,
          requested,
          dependencyNames: {
            for (final provider in acpBuiltinProviders)
              ...provider.executableProbe.requiredExecutableNames,
          },
        );
      });
  cache.pending = future;
  try {
    final value = await future;
    cache
      ..value = value
      ..loadedAt = DateTime.now();
    DiagnosticsLogService.instance.debug(
      'acp.launch',
      'executable_probe_complete',
      fields: {
        'connectionId': session.connectionId,
        'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        'matchCount': value.length,
      },
    );
    return value;
  } finally {
    cache.pending = null;
  }
}

/// Forgets the cached lookup for [session], so the next one sees a command
/// installed since.
///
/// The whole entry is dropped, not emptied: a lookup still running started
/// before the install, and must neither be joined nor fill the new entry.
void invalidateAcpRemoteExecutables(SshSession session) {
  _acpExecutableProbeCaches[session] = null;
}

/// Whether the last lookup for [session] ran to completion. When it did not,
/// a command it lacks may still be installed.
bool acpRemoteExecutableProbeCompleted(SshSession session) =>
    _acpExecutableProbeCaches[session]?.completed ?? false;

/// Runs short probes on the workspace control channel, which combines stdout
/// and stderr. Standalone connections and long-running installs use SSH.
Future<({String stdout, String output, int? exitCode})> runAcpSupportCommand(
  SshSession session,
  String command,
  Duration timeout, {
  SshExecPriority priority = SshExecPriority.normal,
  MonkeyMuxService? monkeyMux,
}) async {
  final workspace = MonkeyMuxService.workspaceName(session);
  if (monkeyMux != null && workspace != null) {
    final result = await monkeyMux
        .runClientCommand(session, workspace, command, priority: priority)
        .timeout(timeout);
    return (
      stdout: result.output,
      output: result.output,
      exitCode: result.exitCode,
    );
  }
  return session.runQueuedExec(() async {
    // Opening is bounded too: a stalled connection must not hold the launch,
    // and a channel that opens after the deadline is destroyed.
    final deadline = DateTime.now().add(timeout);
    final shell = await openSshExec(session.execute(command), timeout);
    var finished = false;
    try {
      final stdout = StringBuffer();
      final output = StringBuffer();
      // Time out inside the queued exec so a hung command frees its channel
      // before the queue slot is released.
      await Future.wait<void>([
        shell.stdout.cast<List<int>>().transform(utf8.decoder).forEach((chunk) {
          stdout.write(chunk);
          output.write(chunk);
        }),
        shell.stderr
            .cast<List<int>>()
            .transform(utf8.decoder)
            .forEach(output.write),
        shell.done,
      ]).timeout(deadline.difference(DateTime.now()));
      finished = true;
      return (
        stdout: stdout.toString(),
        output: output.toString(),
        exitCode: shell.exitCode,
      );
    } finally {
      if (finished) {
        shell.close();
      } else {
        // close() only sends EOF, which a hung command can ignore.
        await closeAbandonedSshExec(shell);
      }
    }
  }, priority: priority);
}

// Older agy versions can interpret an unknown subcommand as a prompt. Read
// the top-level help to check for ACP without starting an interactive turn.
Future<AcpSupportStatus> _agyAcpSupport(
  SshSession session,
  String executable,
  MonkeyMuxService? monkeyMux,
) async {
  final supported = _agySupportedExecutables[session] ??= <String>{};
  if (supported.contains(executable)) return AcpSupportStatus.supported;
  try {
    final result = await runAcpSupportCommand(
      session,
      buildMonkeyMuxAcpProviderCommand([
        executable,
        '--help',
      ], isWindows: session.remoteIsWindows),
      acpSupportCheckTimeout,
      monkeyMux: monkeyMux,
    );
    if (result.exitCode != 0) return AcpSupportStatus.unknown;
    if (!RegExp(r'^\s*acp[ \t]+', multiLine: true).hasMatch(result.output)) {
      return AcpSupportStatus.missing;
    }
    supported.add(executable);
    return AcpSupportStatus.supported;
  } on Object catch (error) {
    DiagnosticsLogService.instance.warning(
      'acp.launch',
      'support_check_failed',
      fields: {
        'connectionId': session.connectionId,
        'provider': acpAntigravityProvider.telemetryCategory,
        'errorType': error.runtimeType,
      },
    );
    return AcpSupportStatus.unknown;
  }
}

/// The host has no verified Antigravity CLI with built-in ACP support.
final class AntigravityAcpUnavailable implements Exception {
  /// Records whether a failed SSH probe can be retried.
  const AntigravityAcpUnavailable({required this.probeFailed});

  /// Whether a capability check failed to complete.
  final bool probeFailed;

  /// Recovery instructions for the native chat window.
  String get message => probeFailed
      ? 'Could not check Antigravity CLI on this host. Try again to start native chat.'
      : 'Install or update Antigravity CLI on this host to use its built-in ACP server.';
}

/// Finds the first installed Antigravity CLI that advertises the ACP subcommand.
Future<String> resolveAntigravityAcpExecutable(
  SshSession session, {
  MonkeyMuxService? monkeyMux,
}) async {
  final Map<String, String> found;
  try {
    found = await loadAcpRemoteExecutables(session, monkeyMux: monkeyMux);
  } on Object {
    throw const AntigravityAcpUnavailable(probeFailed: true);
  }
  var probeFailed = false;
  var installed = false;
  for (final name
      in acpAntigravityProvider.executableProbe.candidateExecutableNames) {
    final executable = found[name];
    if (executable == null) continue;
    installed = true;
    final support = await _agyAcpSupport(session, executable, monkeyMux);
    if (support == AcpSupportStatus.supported) {
      return executable;
    }
    if (support == AcpSupportStatus.unknown) probeFailed = true;
  }
  // Finding no CLI means nothing when the lookup itself did not finish.
  throw AntigravityAcpUnavailable(
    probeFailed:
        probeFailed ||
        (!installed && !acpRemoteExecutableProbeCompleted(session)),
  );
}
