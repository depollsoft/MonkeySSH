import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:collection/collection.dart';

import '../models/acp_provider.dart';
import '../models/command_names.dart';
import 'diagnostics_log_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_service.dart';
import 'remote_file_service.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'windows_remote_powershell.dart';

/// Deadline for checking remote ACP support.
const acpSupportCheckTimeout = Duration(seconds: 30);
final _acpSupportedExecutables = Expando<Set<String>>('acp-supported');

const _acpExecutableProbeCacheTtl = Duration(seconds: 30);
const _acpInstalledFilesTimeout = Duration(seconds: 5);
final _acpExecutableProbeCaches = Expando<_AcpExecutableProbeCache>(
  'acp-executable-probe',
);

class _AcpExecutableProbeCache {
  AcpExecutableProbeResult? value;
  bool completed = false;
  DateTime? loadedAt;
  Future<AcpExecutableProbeResult>? pending;

  /// What the last lookup that ran to completion found, however old it is.
  Map<String, String>? known;

  bool get isFresh =>
      value != null &&
      clock.now().difference(loadedAt!) < _acpExecutableProbeCacheTtl;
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

/// Finds installed ACP commands and whether any came from an explicit
/// environment override, sharing concurrent lookups for this connection.
Future<AcpExecutableProbeResult> loadAcpRemoteExecutableProbeResult(
  SshSession session, {
  MonkeyMuxService? monkeyMux,
}) async {
  final cache = _acpExecutableProbeCaches[session] ??=
      _AcpExecutableProbeCache();
  if (cache.value case final value? when cache.isFresh) {
    DiagnosticsLogService.instance.debug(
      'acp.launch',
      'executable_probe_cache_hit',
      fields: {
        'connectionId': session.connectionId,
        'ageMs': clock.now().difference(cache.loadedAt!).inMilliseconds,
      },
    );
    return value;
  }
  if (cache.pending case final pending?) return pending;
  final requested = _allBuiltinAcpExecutableNames();
  final overrideVariables = _builtinAcpExecutableOverrideVariables();
  final startedAt = DateTime.now();
  final command = session.remoteIsWindows
      ? buildCompactWindowsPowerShellCommand(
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
        return parseMonkeyMuxAcpExecutableProbeResult(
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
      ..loadedAt = clock.now();
    if (cache.completed) cache.known = value.paths;
    DiagnosticsLogService.instance.debug(
      'acp.launch',
      'executable_probe_complete',
      fields: {
        'connectionId': session.connectionId,
        'durationMs': DateTime.now().difference(startedAt).inMilliseconds,
        'matchCount': value.paths.length,
      },
    );
    return value;
  } finally {
    cache.pending = null;
  }
}

/// Finds installed ACP commands and shares concurrent lookups for this connection.
///
/// A lookup runs the user's login shell, which can take seconds. To start
/// [launching], the last complete lookup of this connection is enough once the
/// host confirms that the provider's programs are still in place. A new lookup
/// then runs in the background for the next launch, and it is the one that
/// counts if it ends first or a program is gone.
Future<Map<String, String>> loadAcpRemoteExecutables(
  SshSession session, {
  MonkeyMuxService? monkeyMux,
  AcpBuiltinProvider? launching,
}) {
  final cache = _acpExecutableProbeCaches[session];
  final known = cache?.known;
  final programs =
      launching == null || known == null || (cache!.isFresh && cache.completed)
      ? null
      : _acpProviderPrograms(launching, known);
  final lookup = loadAcpRemoteExecutableProbeResult(
    session,
    monkeyMux: monkeyMux,
  ).then((result) => result.paths);
  if (programs == null) return lookup;

  final found = Completer<Map<String, String>>();
  unawaited(
    lookup.then((paths) {
      if (cache!.completed && !found.isCompleted) found.complete(paths);
    }, onError: (Object _) {}),
  );
  unawaited(
    _areProgramsInstalled(session, programs).then((installed) {
      if (found.isCompleted) return;
      DiagnosticsLogService.instance.debug(
        'acp.launch',
        'executable_probe_known_paths',
        fields: {'connectionId': session.connectionId, 'installed': installed},
      );
      found.complete(installed ? known : lookup);
    }),
  );
  return found.future;
}

/// Every program [found] has for starting [provider], or `null` when it lacks
/// one that a launch needs.
Set<String>? _acpProviderPrograms(
  AcpBuiltinProvider provider,
  Map<String, String> found,
) {
  final probe = provider.executableProbe;
  final candidates = [
    for (final name in probe.candidateExecutableNames) ?found[name],
  ];
  if (candidates.isEmpty ||
      !probe.requiredExecutableNames.every(found.containsKey)) {
    return null;
  }
  return {
    ...candidates,
    for (final name in probe.requiredExecutableNames) found[name]!,
  };
}

/// Whether [paths] are all still programs on the host. Any doubt is a no.
Future<bool> _areProgramsInstalled(
  SshSession session,
  Set<String> paths,
) async {
  final windows = session.remoteIsWindows;
  try {
    return await () async {
      final sftp = await session.sftp();
      final files = await Future.wait([
        for (final path in paths)
          sftp.stat(windows ? normalizeSftpAbsolutePath(path)! : path),
      ]);
      return files.every((file) {
        final mode = file.mode;
        return file.isFile &&
            (windows ||
                (mode != null &&
                    // Whose permissions apply to this user is not known.
                    mode.userExecute &&
                    mode.groupExecute &&
                    mode.otherExecute));
      });
    }().timeout(_acpInstalledFilesTimeout);
  } on Object {
    return false;
  }
}

/// Forgets the cached lookup for [session], so the next one sees a command
/// installed since.
///
/// The whole entry is dropped, not emptied: a lookup still running started
/// before the install, and must neither be joined nor fill the new entry.
/// Cached ACP support verifications are cleared alongside the path map so an
/// upgraded binary is re-checked.
void invalidateAcpRemoteExecutables(SshSession session) {
  _acpExecutableProbeCaches[session] = null;
  _acpSupportedExecutables[session] = null;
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
  bool Function()? cancelled,
  SshExecPriority priority = SshExecPriority.normal,
  MonkeyMuxService? monkeyMux,
}) async {
  final workspace = MonkeyMuxService.workspaceName(session);
  if (monkeyMux != null && workspace != null) {
    final result = await monkeyMux
        .runClientCommand(
          session,
          workspace,
          command,
          priority: priority,
          cancelled: cancelled,
        )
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
    final shell = await openSshExec(
      session.executeWhileAuthorized(command, cancelled),
      timeout,
    );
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

String _acpSupportCacheKey(AcpBuiltinProvider provider, String executable) =>
    '${provider.id}\u0000$executable';

/// Records that [executable] passed [provider]'s ACP support check on
/// [session], so later launches skip rerunning it.
void markBuiltinAcpSupportVerified(
  SshSession session,
  AcpBuiltinProvider provider,
  String executable,
) {
  (_acpSupportedExecutables[session] ??= <String>{}).add(
    _acpSupportCacheKey(provider, executable),
  );
}

/// Whether this exact executable already passed the compatibility check on
/// [session]. The verification survives path discovery cache expiry, but is
/// cleared on install or explicit invalidation.
bool hasVerifiedBuiltinAcpSupport(
  SshSession session,
  AcpBuiltinProvider provider,
  String executable,
) =>
    _acpSupportedExecutables[session]?.contains(
      _acpSupportCacheKey(provider, executable),
    ) ??
    false;

/// Runs [provider]'s declared [AcpBuiltinProvider.supportCheck] against
/// [executable].
///
/// A passing check is remembered for [session]. Any check that fails to run or
/// times out reports [AcpSupportStatus.unknown]; callers decide whether to
/// fail closed based on [AcpSupportCheck.failClosed].
Future<AcpSupportStatus> checkBuiltinAcpSupport(
  SshSession session,
  AcpBuiltinProvider provider,
  String executable, {
  MonkeyMuxService? monkeyMux,
}) async {
  final check = provider.supportCheck;
  if (check == null) return AcpSupportStatus.supported;
  if (hasVerifiedBuiltinAcpSupport(session, provider, executable)) {
    return AcpSupportStatus.supported;
  }
  final supported = _acpSupportedExecutables[session] ??= <String>{};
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
    final status = parseAcpSupportCheckResult(
      check,
      stdout: result.stdout,
      output: result.output,
      exitCode: result.exitCode,
    );
    if (status == AcpSupportStatus.supported) {
      supported.add(_acpSupportCacheKey(provider, executable));
    }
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

/// The host has no verified executable supporting [provider]'s ACP server.
final class AcpProviderSupportUnavailable implements Exception {
  /// Creates an unavailability error for [provider].
  const AcpProviderSupportUnavailable({
    required this.provider,
    required this.probeFailed,
  });

  /// Provider whose support check failed or found no supporting binary.
  final AcpBuiltinProvider provider;

  /// Whether a capability check failed to complete.
  final bool probeFailed;

  /// Recovery instructions for the native chat window.
  String get message {
    final check = provider.supportCheck;
    if (check is AcpHelpOutputSupportCheck) {
      return probeFailed ? check.probeFailedMessage : check.missingMessage;
    }
    if (probeFailed) {
      return 'Could not check this host for ${provider.label}. Try again to '
          'start native chat.';
    }
    return check?.missingMessage ??
        'Install or update ${provider.label} on this host to use its ACP '
            'server.';
  }
}

/// Finds the first installed executable for starting [provider] that satisfies
/// its fail-closed [AcpBuiltinProvider.supportCheck] (if any).
Future<String> resolveBuiltinAcpExecutable(
  SshSession session,
  AcpBuiltinProvider provider, {
  MonkeyMuxService? monkeyMux,
  Map<String, String>? preloadedExecutables,
}) async {
  final Map<String, String> found;
  if (preloadedExecutables != null) {
    found = preloadedExecutables;
  } else {
    try {
      found = await loadAcpRemoteExecutables(
        session,
        monkeyMux: monkeyMux,
        launching: provider,
      );
    } on Object {
      throw AcpProviderSupportUnavailable(
        provider: provider,
        probeFailed: true,
      );
    }
  }
  final check = provider.supportCheck;
  var probeFailed = false;
  var installed = false;
  for (final name in provider.executableProbe.candidateExecutableNames) {
    final executable = found[name];
    if (executable == null) continue;
    installed = true;
    if (check == null || !check.failClosed) {
      return executable;
    }
    final support = await checkBuiltinAcpSupport(
      session,
      provider,
      executable,
      monkeyMux: monkeyMux,
    );
    if (support == AcpSupportStatus.supported) {
      return executable;
    }
    if (support == AcpSupportStatus.unknown) probeFailed = true;
  }
  // Finding no CLI means nothing when the lookup itself did not finish.
  throw AcpProviderSupportUnavailable(
    provider: provider,
    probeFailed:
        probeFailed ||
        (!installed && !acpRemoteExecutableProbeCompleted(session)),
  );
}

const _acpLaunchArgsEquality = ListEquality<String>();

/// Re-resolves the executable in [launchArgv] for a built-in ACP [provider]
/// after clearing cached lookups, while preserving approved profile, YOLO, and
/// base arguments.
///
/// Non-approved or custom commands are returned unchanged. Fail-closed
/// providers propagate [AcpProviderSupportUnavailable] when no verified binary
/// can be resolved; other built-ins fall back to [launchArgv] when a refresh
/// probe fails or finds no candidate.
Future<List<String>> resolveBuiltinAcpRestartLaunchArgv(
  SshSession? session,
  AcpBuiltinProvider provider,
  List<String> launchArgv, {
  MonkeyMuxService? monkeyMux,
  bool invalidateCache = true,
  Future<Map<String, String>> Function()? loadExecutables,
  Future<String> Function(Map<String, String> found)? resolveExecutable,
}) async {
  if (launchArgv.isEmpty) return launchArgv;
  final current = AcpLaunchCommand(
    executable: launchArgv.first,
    arguments: launchArgv.sublist(1),
  );
  final fallback = provider.adapterFallbackCommand;
  final isFallbackMatch =
      fallback != null &&
      (current == fallback ||
          (isApprovedAcpBuiltinLaunchOverride(provider, current) &&
              _acpLaunchArgsEquality.equals(
                current.arguments,
                fallback.arguments,
              ) &&
              normalizeCommandBasename(
                    current.executable.replaceAll(r'\', '/').split('/').last,
                  )?.toLowerCase() ==
                  fallback.executable.toLowerCase()));
  final isCandidateMatch =
      !isFallbackMatch &&
      (isApprovedAcpBuiltinLaunchOverride(provider, current) ||
          (current.executable == provider.launchCommand.executable &&
              isApprovedAcpBuiltinLaunchOverride(
                provider,
                AcpLaunchCommand(
                  executable: '/${current.executable}',
                  arguments: current.arguments,
                ),
              )));
  if (!isFallbackMatch && !isCandidateMatch) {
    return launchArgv;
  }

  if (invalidateCache && session != null) {
    invalidateAcpRemoteExecutables(session);
  }

  final failClosed = provider.supportCheck?.failClosed ?? false;
  Map<String, String> found;
  try {
    found = loadExecutables != null
        ? await loadExecutables()
        : await loadAcpRemoteExecutables(session!, monkeyMux: monkeyMux);
  } on Object {
    if (failClosed) {
      throw AcpProviderSupportUnavailable(
        provider: provider,
        probeFailed: true,
      );
    }
    return launchArgv;
  }

  Future<String> resolveFromFound() => resolveExecutable != null
      ? resolveExecutable(found)
      : resolveBuiltinAcpExecutable(
          session!,
          provider,
          monkeyMux: monkeyMux,
          preloadedExecutables: found,
        );

  if (isFallbackMatch) {
    try {
      final resolved = await resolveFromFound();
      final candidate = AcpLaunchCommand(
        executable: resolved,
        arguments: provider.launchCommand.arguments,
      );
      if (isApprovedAcpBuiltinLaunchOverride(provider, candidate)) {
        return candidate.argv;
      }
    } on AcpProviderSupportUnavailable {
      // No directly installed candidate is available; keep using the adapter
      // fallback and refresh its executable path if present.
    }
    final refreshedFallback = found[fallback.executable];
    if (refreshedFallback != null && refreshedFallback.isNotEmpty) {
      final candidate = AcpLaunchCommand(
        executable: refreshedFallback,
        arguments: fallback.arguments,
      );
      if (isApprovedAcpBuiltinLaunchOverride(provider, candidate)) {
        return candidate.argv;
      }
    }
    return launchArgv;
  }

  try {
    final resolved = await resolveFromFound();
    final withCurrentArgs = AcpLaunchCommand(
      executable: resolved,
      arguments: current.arguments,
    );
    if (isApprovedAcpBuiltinLaunchOverride(provider, withCurrentArgs)) {
      return withCurrentArgs.argv;
    }
    final withBaseArgs = AcpLaunchCommand(
      executable: resolved,
      arguments: provider.launchCommand.arguments,
    );
    if (isApprovedAcpBuiltinLaunchOverride(provider, withBaseArgs)) {
      return withBaseArgs.argv;
    }
    return launchArgv;
  } on AcpProviderSupportUnavailable {
    if (failClosed) rethrow;
    return launchArgv;
  }
}
