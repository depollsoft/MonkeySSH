import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_handoff.dart';
import '../models/acp_provider.dart';
import '../models/agent_catalog.dart';
import '../models/host_agent_features.dart';
import 'acp_executable_probe.dart';
import 'acp_handoff_service.dart';
import 'acp_session_manager.dart';
import 'hidden_agent_tools.dart';
import 'host_agent_features_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_service.dart';
import 'ssh_service.dart';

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
    MonkeyMuxService? monkeyMux,
  }) : _sessionFor = sessionFor,
       _monkeyMux = monkeyMux;

  final SshSession? Function(int hostId) _sessionFor;
  final MonkeyMuxService? _monkeyMux;

  /// The short id agents name [provider] by.
  static String agentId(AcpBuiltinProvider provider) =>
      agentDescriptorFor(provider.tool).identity.handoffId;

  @override
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  }) async {
    final session = _sessionFor(hostId);
    if (session == null) {
      throw StateError('No active SSH session for host $hostId.');
    }
    final found = await loadAcpRemoteExecutables(
      session,
      monkeyMux: _monkeyMux,
    );
    if (!acpRemoteExecutableProbeCompleted(session)) {
      invalidateAcpRemoteExecutables(session);
      throw StateError('Remote agent executable probe did not complete.');
    }
    return Future.wait([
      for (final provider in acpBuiltinProviders)
        if (!provider.isDeprecated &&
            provider.executableProbe.requiredExecutableNames.every(
              found.containsKey,
            ) &&
            provider.executableProbe.candidateExecutableNames.any(
              found.containsKey,
            ))
          _resolve(session, provider, found, startInYoloMode: startInYoloMode),
    ]);
  }

  Future<AcpHandoffAgent> _resolve(
    SshSession session,
    AcpBuiltinProvider provider,
    Map<String, String> found, {
    required bool startInYoloMode,
  }) async {
    final id = agentId(provider);
    final identity = agentDescriptorFor(provider.tool).identity;
    final aliases = [identity.commandName, identity.label];
    AcpHandoffAgent unavailable(
      String problem, {
      bool transientFailure = false,
    }) => AcpHandoffAgent.unavailable(
      id: id,
      providerId: provider.id,
      label: provider.label,
      aliases: aliases,
      problem: problem,
      transientFailure: transientFailure,
    );
    try {
      final Iterable<String> candidates;
      if (provider.supportCheck?.failClosed ?? false) {
        try {
          candidates = [
            await resolveBuiltinAcpExecutable(
              session,
              provider,
              monkeyMux: _monkeyMux,
              preloadedExecutables: found,
            ),
          ];
        } on AcpProviderSupportUnavailable catch (error) {
          return unavailable(
            error.message,
            transientFailure: error.probeFailed,
          );
        }
      } else {
        candidates = provider.executableProbe.candidateExecutableNames
            .map((name) => found[name])
            .nonNulls;
      }
      for (final executable in candidates) {
        final status = await checkBuiltinAcpSupport(
          session,
          provider,
          executable,
          monkeyMux: _monkeyMux,
        );
        if (status == AcpSupportStatus.missing) continue;
        final baseCommand = AcpLaunchCommand(
          executable: executable,
          arguments: provider.launchCommand.arguments,
        );
        final launch = applyAcpAgentLaunchSettings(
          provider: provider,
          command: baseCommand,
          startInYoloMode: startInYoloMode,
        );
        final command = buildMonkeyMuxAcpProviderCommand(
          [launch.executable, ...launch.arguments],
          isWindows: session.remoteIsWindows,
          providerId: provider.id,
          environment: startInYoloMode
              ? provider.tool.yoloEnvironment
              : const <String, String>{},
        );
        String? safeCommand;
        if (startInYoloMode) {
          final safeLaunch = applyAcpAgentLaunchSettings(
            provider: provider,
            command: baseCommand,
            startInYoloMode: false,
          );
          final builtSafe = buildMonkeyMuxAcpProviderCommand(
            [safeLaunch.executable, ...safeLaunch.arguments],
            isWindows: session.remoteIsWindows,
            providerId: provider.id,
          );
          if (builtSafe != command) {
            safeCommand = builtSafe;
          }
        }
        return AcpHandoffAgent(
          id: id,
          providerId: provider.id,
          label: provider.label,
          aliases: aliases,
          command: command,
          safeCommand: safeCommand,
          launchCommand: launch,
          commandIsSafe: !startInYoloMode || safeCommand == null,
        );
      }
    } on Object {
      return unavailable(
        'MonkeySSH could not check ${provider.label} on this machine.',
        transientFailure: true,
      );
    }
    return unavailable(
      '${provider.label} is not set up for native chat on this machine. The '
      'user needs to start a ${provider.label} chat from MonkeySSH once, '
      'which offers to install what is missing.',
    );
  }
}

/// The app's agent handoff service, registered with the session manager.
///
/// Read it once before native chats start so their agents get the handoff
/// tools; the terminal screen does.
final acpHandoffServiceProvider = Provider<AcpHandoffService>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final monkeyMux = ref.watch(monkeyMuxServiceProvider);
  final readHostFeatures = ref.watch(hostAgentFeaturesReaderProvider);
  var latestByHost = ref.read(allHostAgentFeaturesProvider).asData?.value;
  final observedHosts = <int>{};
  late final AcpHandoffService service;
  service = AcpHandoffService(
    manager: ref.watch(acpSessionManagerProvider),
    agents: RemoteAcpHandoffAgents(
      sessionFor: (hostId) => sshService.getSessionsForHost(hostId).firstOrNull,
      monkeyMux: monkeyMux,
    ),
    hiddenToolsForHost: (hostId) {
      final visibility = hiddenAgentToolsProvider(hostId);
      // The bridge keeps its own copy even when no chat screen is mounted.
      if (observedHosts.add(hostId)) {
        ref.listen(visibility, (previous, next) {
          if (previous?.hasValue == true && next.asData != null) {
            service.settingChanged(hostId: hostId);
          }
        });
      }
      return ref.read(visibility.future);
    },
    isEnabledForHost: (hostId) {
      final cached = latestByHost;
      if (cached != null) {
        return cached[hostId]?.agentHandoff ?? false;
      }
      return readHostFeatures(hostId).then((features) => features.agentHandoff);
    },
  );
  // Chats learn at once when a host's agent handoff setting changes (through
  // Host Edit or backup import), and drop cached grants if the stream fails.
  ref
    ..listen<AsyncValue<Map<int, HostAgentFeatures>>>(
      allHostAgentFeaturesProvider,
      (previous, next) {
        if (next.hasError) {
          final prevMap = latestByHost ?? previous?.asData?.value;
          latestByHost = null;
          if (prevMap == null) {
            service.settingChanged();
            return;
          }
          for (final entry in prevMap.entries) {
            if (entry.value.agentHandoff) {
              service.settingChanged(hostId: entry.key);
            }
          }
          return;
        }
        final nextMap = next.asData?.value;
        if (nextMap == null) return;
        final prevMap = latestByHost ?? previous?.asData?.value;
        latestByHost = nextMap;
        if (prevMap == null) {
          service.settingChanged();
          return;
        }
        final hostIds = {...prevMap.keys, ...nextMap.keys};
        for (final hostId in hostIds) {
          final wasHandoff = prevMap[hostId]?.agentHandoff ?? false;
          final isHandoff = nextMap[hostId]?.agentHandoff ?? false;
          if (wasHandoff != isHandoff) {
            service.settingChanged(hostId: hostId);
          }
        }
      },
    )
    ..onDispose(service.dispose);
  return service;
});
