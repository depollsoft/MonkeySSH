// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../domain/models/agent_runtime_info.dart';
import '../../domain/models/agent_usage.dart';
import '../../domain/models/terminal_transcript.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/ssh_service.dart';

class AgentManagementViewModel extends ChangeNotifier {
  AgentManagementViewModel({
    required this.session,
    required this.service,
    required this.canManageAgents,
    required this.onRuntimesRefreshed,
    required this.onProvidersRefreshed,
    required this.showActionResult,
    required this.showBulkFailures,
  });

  final SshSession Function() session;
  final AgentManagementService Function() service;
  final Future<bool> Function() canManageAgents;
  final void Function(List<AgentRuntimeInfo>) onRuntimesRefreshed;
  final VoidCallback onProvidersRefreshed;
  final Future<void> Function(AgentRuntimeInfo, AgentRuntimeActionResult)
  showActionResult;
  final Future<void> Function(List<String>) showBulkFailures;
  bool _disposed = false;
  bool get mounted => !_disposed;
  void _change(VoidCallback change) {
    if (!mounted) return;
    change();
    notifyListeners();
  }

  List<AgentRuntimeInfo> runtimes = const [];
  final Set<String> runningActions = <String>{};

  /// Live output of each running action, played through a terminal the row
  /// shows, so spinners and progress bars redraw in place.
  final Map<String, TerminalTranscript> actionOutput =
      <String, TerminalTranscript>{};
  bool refreshing = false;
  bool checkingUsage = false;
  final Set<String> checkingUsageIds = <String>{};
  bool _hasTrackedUsageIds = false;
  int usageGeneration = 0;
  Map<String, AgentUsage> usage = {};
  Timer? _usageClock;
  bool updatingAll = false;
  String? refreshError;
  final Set<String> queuedActions = <String>{};
  final Set<String> recheckingActions = <String>{};
  int completedUpdates = 0;
  int totalUpdates = 0;

  bool get busy => updatingAll || runningActions.isNotEmpty;

  bool isCheckingUsage(String id) =>
      checkingUsage && (!_hasTrackedUsageIds || checkingUsageIds.contains(id));

  void initialize() {
    // Open on the last probe of this connection when there is one, so the
    // refresh below updates rows in place instead of replacing placeholders.
    final cached = service().cachedState(session());
    if (cached != null &&
        !cached.runtimes.every(
          (runtime) => runtime.status == AgentRuntimeStatus.failed,
        )) {
      runtimes = List.of(cached.runtimes);
      usage = Map.of(cached.usage);
    } else {
      runtimes = [
        for (final definition in agentRuntimeDefinitions)
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.checking,
          ),
      ];
    }
    _usageClock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && usage.isNotEmpty) notifyListeners();
    });
    service().invalidateResolvedPath(session());
    unawaited(refresh(automatic: true));
  }

  @override
  void dispose() {
    _disposed = true;
    _usageClock?.cancel();
    super.dispose();
  }

  Future<void> _refreshUsage({bool force = false}) async {
    final generation = ++usageGeneration;
    final cliRuntimes = runtimes
        .where((runtime) => runtime.definition.kind == AgentRuntimeKind.cli)
        .toList();
    _change(() {
      checkingUsage = true;
      _hasTrackedUsageIds = true;
      checkingUsageIds
        ..clear()
        ..addAll([
          for (final runtime in cliRuntimes)
            if (runtime.status == AgentRuntimeStatus.installed ||
                runtime.status == AgentRuntimeStatus.updateAvailable)
              runtime.definition.id,
        ]);
    });
    try {
      final usage = await service().readUsage(
        session(),
        cliRuntimes,
        forceRefresh: force,
        shouldContinue: () => mounted && generation == usageGeneration,
        onUpdate: (partial) {
          if (!mounted || generation != usageGeneration || partial.isEmpty) {
            return;
          }
          _change(() {
            this.usage = {...this.usage, ...partial};
            checkingUsageIds.removeAll(partial.keys);
          });
        },
      );
      if (!mounted || generation != usageGeneration) return;
      _change(() {
        this.usage = usage;
        checkingUsageIds.clear();
      });
    } on Object {
      if (!mounted || generation != usageGeneration) return;
      _change(() {
        usage = {
          for (final runtime in runtimes)
            if (runtime.definition.kind == AgentRuntimeKind.cli)
              runtime.definition.id: const AgentUsage(
                status: AgentUsageStatus.unavailable,
              ),
        };
        checkingUsageIds.clear();
      });
    } finally {
      if (mounted && generation == usageGeneration) {
        _change(() {
          checkingUsage = false;
          _hasTrackedUsageIds = false;
          checkingUsageIds.clear();
        });
      }
    }
  }

  /// Re-checks every agent. Account usage is read again only when the user
  /// asked for the refresh: opening the screen ([automatic]) and the check
  /// after an install or update ([afterAction]) reuse a recent read.
  Future<void> refresh({
    bool afterAction = false,
    bool automatic = false,
  }) async {
    if (!await canManageAgents() || !mounted) return;
    if (refreshing || (busy && !afterAction)) return;
    final forceUsage = !afterAction && !automatic;
    if (forceUsage) {
      service().invalidateResolvedPath(session());
    }
    _change(() {
      refreshing = true;
      refreshError = null;
    });
    try {
      var usageStarted = false;
      final runtimes = await service().refreshAll(
        session(),
        onDiscovered: (discovered) {
          if (!mounted) return;
          _change(() => this.runtimes = _keepKnownVersions(discovered));
          usageStarted = true;
          unawaited(_refreshUsage(force: forceUsage));
        },
      );
      if (!mounted) return;
      // A check that failed outright says nothing about the agents. Keep the
      // rows already on screen and report the failure above them.
      final failure =
          runtimes.isNotEmpty &&
          runtimes.every(
            (runtime) => runtime.status == AgentRuntimeStatus.failed,
          ) &&
          this.runtimes.any(
            (runtime) =>
                runtime.status != AgentRuntimeStatus.failed &&
                runtime.status != AgentRuntimeStatus.checking,
          );
      if (failure) {
        _change(
          () => refreshError =
              runtimes.first.message ?? 'Could not check this host.',
        );
        return;
      }
      _change(() => this.runtimes = runtimes);
      onRuntimesRefreshed(runtimes);
      onProvidersRefreshed();
      if (!usageStarted) unawaited(_refreshUsage(force: forceUsage));
    } on Object catch (error) {
      if (!mounted) return;
      _change(() => refreshError = error.toString());
    } finally {
      if (mounted) _change(() => refreshing = false);
    }
  }

  // Discovery lands before registry metadata, so on its own it would turn
  // every known update back into a plain install until the full result
  // arrives. Keep what is known about an installation that has not changed.
  List<AgentRuntimeInfo> _keepKnownVersions(List<AgentRuntimeInfo> discovered) {
    final known = {
      for (final runtime in runtimes) runtime.definition.id: runtime,
    };
    return [
      for (final fresh in discovered)
        switch (known[fresh.definition.id]) {
          final previous?
              when fresh.status == AgentRuntimeStatus.installed &&
                  (previous.status == AgentRuntimeStatus.installed ||
                      previous.status == AgentRuntimeStatus.updateAvailable) &&
                  previous.executablePath == fresh.executablePath &&
                  (fresh.installedVersion == null ||
                      fresh.installedVersion == previous.installedVersion) =>
            previous,
          _ => fresh,
        },
    ];
  }

  Future<void> updateAll() async {
    if (!await canManageAgents() || !mounted) return;
    final updates = runtimes
        .where(
          (runtime) => runtime.hasUpdate && runtime.managedByPackageManager,
        )
        .toList(growable: false);
    if (updates.isEmpty || busy || refreshing) return;

    // Capture dependencies while the screen is alive. A started batch belongs
    // to this SSH session and must not stop or read a disposed widget's ref
    // when the user dismisses Agent Management. Access is still checked
    // before each command.
    final actionService = service();
    final actionSession = session();
    _change(() {
      updatingAll = true;
      completedUpdates = 0;
      totalUpdates = updates.length;
      for (final runtime in updates) {
        queuedActions.add(runtime.definition.id);
        actionOutput.remove(runtime.definition.id);
      }
    });
    final failures = <String>[];
    var allVerified = true;
    try {
      for (final runtime in updates) {
        if (!await canManageAgents()) {
          allVerified = false;
          break;
        }
        final result = await _executeAction(
          runtime,
          actionService: actionService,
          actionSession: actionSession,
          refreshAfterAction: false,
        );
        if (!result.succeeded) failures.add(runtime.definition.label);
        final verified = result.verifiedRuntime;
        if (verified == null || verified.status == AgentRuntimeStatus.failed) {
          allVerified = false;
        }
        if (mounted) _change(() => completedUpdates++);
      }
    } finally {
      if (mounted) {
        try {
          if (allVerified) {
            onRuntimesRefreshed(runtimes);
            onProvidersRefreshed();
            unawaited(_refreshUsage());
          } else {
            await refresh(afterAction: true);
          }
        } finally {
          if (mounted) {
            _change(() {
              updatingAll = false;
              queuedActions.clear();
            });
          }
        }
      }
    }
    if (!mounted || failures.isEmpty) return;
    await showBulkFailures(failures);
  }

  Future<void> runAction(AgentRuntimeInfo runtime) async {
    if (!await canManageAgents() || !mounted) return;
    if (busy || refreshing) return;
    final result = await _executeAction(
      runtime,
      actionService: service(),
      actionSession: session(),
    );
    if (!mounted) return;
    if (!result.succeeded) await showActionResult(runtime, result);
  }

  Future<AgentRuntimeActionResult> _executeAction(
    AgentRuntimeInfo runtime, {
    required AgentManagementService actionService,
    required SshSession actionSession,
    bool refreshAfterAction = true,
  }) async {
    final id = runtime.definition.id;
    final update = runtime.status == AgentRuntimeStatus.updateAvailable;
    // The six rows the agent's row shows.
    final output = TerminalTranscript(rows: 6);
    _change(() {
      queuedActions.remove(id);
      runningActions.add(id);
      actionOutput[id] = output;
    });

    late final AgentRuntimeActionResult result;
    try {
      result = await actionService.installOrUpdate(
        actionSession,
        runtime.definition,
        update: update,
        current: runtime,
        onOutput: (chunk) {
          if (!mounted) return;
          final hadText = output.hasText;
          output.write(chunk);
          // The row's terminal view repaints itself. The row only changes
          // when the output first shows text.
          if (!hadText && output.hasText) notifyListeners();
        },
      );
    } on Object catch (error) {
      result = AgentRuntimeActionResult(
        succeeded: false,
        output: 'The remote command could not be completed. $error',
      );
    } finally {
      if (mounted) {
        final verified = result.verifiedRuntime;
        final updatedInPlace =
            verified != null && verified.status != AgentRuntimeStatus.failed;
        if (updatedInPlace) {
          _change(() {
            runtimes = [
              for (final entry in runtimes)
                if (entry.definition.id == id) verified else entry,
            ];
          });
        }
        if (refreshAfterAction) {
          if (updatedInPlace) {
            onRuntimesRefreshed(runtimes);
            onProvidersRefreshed();
            unawaited(_refreshUsage());
          } else {
            await refresh(afterAction: true);
          }
        }
        if (mounted) {
          _change(() {
            runningActions.remove(id);
            actionOutput.remove(id);
          });
        }
      }
    }
    return result;
  }

  Future<void> recheck(AgentRuntimeInfo runtime) async {
    if (!await canManageAgents() || !mounted || busy || refreshing) return;
    final id = runtime.definition.id;
    // An explicit re-check shows the installation as it is now, even while
    // an update may still be finishing in the background.
    service().releaseBackgroundUpdate(session(), runtime.definition);
    service().invalidateResolvedPath(session());
    _change(() {
      runningActions.add(id);
      recheckingActions.add(id);
      actionOutput.remove(id);
    });
    try {
      final updated = await service().inspect(session(), runtime.definition);
      if (!mounted) return;
      if (updated.status == AgentRuntimeStatus.failed) {
        await showActionResult(
          runtime,
          AgentRuntimeActionResult(
            succeeded: false,
            output:
                'Could not check this agent. ${updated.message ?? 'The probe failed.'}',
          ),
        );
        return;
      }
      // The list may alias the service's cache; never write into it in place.
      _change(() {
        runtimes = [
          for (final entry in runtimes)
            if (entry.definition.id == id) updated else entry,
        ];
      });
      onRuntimesRefreshed(runtimes);
      onProvidersRefreshed();
      unawaited(_refreshUsage());
    } on Object catch (error) {
      if (!mounted) return;
      await showActionResult(
        runtime,
        AgentRuntimeActionResult(
          succeeded: false,
          output: 'Could not check this agent. $error',
        ),
      );
    } finally {
      if (mounted) {
        _change(() {
          runningActions.remove(id);
          recheckingActions.remove(id);
        });
      }
    }
  }
}
