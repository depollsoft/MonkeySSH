// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../domain/models/agent_catalog.dart';
import '../../domain/models/agent_runtime_info.dart';
import '../../domain/models/agent_usage.dart';
import '../../domain/models/terminal_transcript.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/user_engagement.dart';

class _SessionRuntimeSyncState {
  int revision = 0;
  int unverifiedPending = 0;
  List<AgentRuntimeInfo>? latestRuntimes;

  void record(List<AgentRuntimeInfo> runtimes) {
    latestRuntimes = List.of(runtimes);
    revision++;
  }
}

final Expando<_SessionRuntimeSyncState> _sessionRuntimeSyncStates =
    Expando<_SessionRuntimeSyncState>('agentManagementSessionSyncState');

_SessionRuntimeSyncState _sessionSyncState(SshSession session) =>
    _sessionRuntimeSyncStates[session] ??= _SessionRuntimeSyncState();

class AgentManagementViewModel extends ChangeNotifier {
  AgentManagementViewModel({
    required this.session,
    required this.service,
    required this.canManageAgents,
    required this.onRuntimesRefreshed,
    required this.onProvidersRefreshed,
    required this.showActionResult,
    required this.showBulkFailures,
    this.hiddenTools = _noneHidden,
  });

  final SshSession Function() session;
  final AgentManagementService Function() service;
  final Future<bool> Function() canManageAgents;
  final Set<AgentLaunchTool>? Function() hiddenTools;
  static Set<AgentLaunchTool> _noneHidden() => const {};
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
  bool backgroundRefreshing = false;
  bool checkingUsage = false;
  final Set<String> checkingUsageIds = <String>{};
  bool _hasTrackedUsageIds = false;
  int usageGeneration = 0;
  int _refreshGeneration = 0;
  int? _activeRefreshSessionRevision;
  Map<String, AgentUsage> usage = {};
  EngagementTimer? _usageClock;
  StreamSubscription<List<AgentRuntimeInfo>>? _discoveryProgressSubscription;
  bool updatingAll = false;
  String? refreshError;
  final Set<String> queuedActions = <String>{};
  final Set<String> recheckingActions = <String>{};
  int completedUpdates = 0;
  int totalUpdates = 0;

  String? resettingUsageKey;
  bool get busy =>
      updatingAll || runningActions.isNotEmpty || resettingUsageKey != null;

  Future<AgentResetOutcome> redeemReset(String usageId, String key) async {
    final target = session();
    final allowed = await canManageAgents();
    final snapshot = usage['cli:$usageId'];
    if (!allowed ||
        !mounted ||
        busy ||
        refreshing ||
        !identical(target, session()) ||
        snapshot == null ||
        !agentUsageResets(
          usageId,
          snapshot,
          DateTime.now(),
        ).any((reset) => reset.key == key)) {
      return AgentResetOutcome.changed;
    }
    _change(() => resettingUsageKey = key);
    try {
      return await service().consumeUsageReset(target, usageId, key);
    } finally {
      if (mounted) {
        _change(() => resettingUsageKey = null);
        unawaited(_refreshUsage());
      }
    }
  }

  /// Whether either a foreground or background version refresh is in flight.
  bool get isRefreshing => refreshing || backgroundRefreshing;

  bool isCheckingUsage(String id) =>
      checkingUsage && (!_hasTrackedUsageIds || checkingUsageIds.contains(id));

  void initialize() {
    // Open on the last probe of this connection (or persisted host snapshot)
    // when there is one, so the refresh below updates rows in place without
    // locking actions or rebuilding from placeholders.
    final cached = service().cachedState(session());
    if (cached != null && _hasUsableRuntimes(cached.runtimes)) {
      runtimes = List.of(cached.runtimes);
      usage = Map.of(cached.usage);
      final syncState = _sessionSyncState(session());
      if (syncState.unverifiedPending == 0) {
        _reconcileSnapshotIntoSessionRuntimes(session(), cached.runtimes);
      }
    } else {
      runtimes = [
        for (final definition in agentRuntimeDefinitions)
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.checking,
          ),
      ];
      unawaited(_hydrateDiskCacheIfNeeded());
    }
    _subscribeDiscoveryProgress();
    _usageClock = EngagementTimer(
      interval: const Duration(minutes: 1),
      onTick: () {
        if (mounted && usage.isNotEmpty) notifyListeners();
      },
    );
    unawaited(refresh(automatic: true));
  }

  bool _hasUsableRuntimes(List<AgentRuntimeInfo> list) =>
      list.isNotEmpty &&
      !list.every(
        (runtime) =>
            runtime.status == AgentRuntimeStatus.failed ||
            runtime.status == AgentRuntimeStatus.checking,
      );

  bool _hasCheckingRuntimes(List<AgentRuntimeInfo> list) =>
      list.any((runtime) => runtime.status == AgentRuntimeStatus.checking);

  void _resumePendingDiscoveryIfNeeded() {
    if (!mounted || busy || isRefreshing || !_hasCheckingRuntimes(runtimes)) {
      return;
    }
    unawaited(refresh(automatic: true));
  }

  Future<void> _hydrateDiskCacheIfNeeded() async {
    try {
      await service().ensureDiskCacheLoaded();
    } on Object {
      return;
    }
    if (!mounted || busy) return;
    final initialRefreshStillPending =
        _refreshGeneration == 0 || (_refreshGeneration == 1 && isRefreshing);
    if (!initialRefreshStillPending) return;
    final hasUnresolvedSlots = runtimes.any(
      (runtime) => runtime.status == AgentRuntimeStatus.checking,
    );
    if (!hasUnresolvedSlots) return;
    final cached = service().cachedState(session());
    if (cached == null || !_hasUsableRuntimes(cached.runtimes)) return;
    final hasDiscoveredRows = runtimes.any(
      (runtime) => runtime.status != AgentRuntimeStatus.checking,
    );
    final List<AgentRuntimeInfo> merged;
    if (!hasDiscoveredRows) {
      merged = List.of(cached.runtimes);
    } else {
      final cachedById = {
        for (final runtime in cached.runtimes) runtime.definition.id: runtime,
      };
      merged = [
        for (final current in runtimes)
          if (current.status == AgentRuntimeStatus.checking)
            cachedById[current.definition.id] ?? current
          else
            current,
      ];
    }
    _change(() {
      runtimes = merged;
      if (usage.isEmpty && cached.usage.isNotEmpty) {
        usage = Map.of(cached.usage);
      }
      if (refreshing && !busy && _hasUsableRuntimes(merged)) {
        refreshing = false;
        backgroundRefreshing = true;
      }
    });
    if (_hasUsableRuntimes(merged)) {
      final actionSession = session();
      final syncState = _sessionSyncState(actionSession);
      if (syncState.unverifiedPending == 0 &&
          (_activeRefreshSessionRevision == null ||
              syncState.revision == _activeRefreshSessionRevision)) {
        _reconcileSnapshotIntoSessionRuntimes(actionSession, merged);
      }
    }
  }

  void _subscribeDiscoveryProgress() {
    _discoveryProgressSubscription?.cancel();
    Stream<List<AgentRuntimeInfo>>? stream;
    try {
      stream = service().watchDiscoveryProgress(session());
    } on Object {
      stream = null;
    }
    if (stream == null) return;
    _discoveryProgressSubscription = stream.listen((partial) {
      if (!mounted || !isRefreshing || busy) return;
      final actionSession = session();
      final syncState = _sessionSyncState(actionSession);
      if (_activeRefreshSessionRevision != null &&
          syncState.revision != _activeRefreshSessionRevision) {
        return;
      }
      final merged = _mergeProgressiveDiscovery(partial);
      _reconcileSnapshotIntoSessionRuntimes(actionSession, merged);
      _change(() => runtimes = merged);
    });
  }

  List<AgentRuntimeInfo> _mergeProgressiveDiscovery(
    List<AgentRuntimeInfo> partial,
  ) {
    final known = {
      for (final runtime in runtimes) runtime.definition.id: runtime,
    };
    return [
      for (final fresh in partial)
        if (fresh.status == AgentRuntimeStatus.checking)
          known[fresh.definition.id] ?? fresh
        else
          switch (known[fresh.definition.id]) {
            final previous?
                when fresh.status == AgentRuntimeStatus.installed &&
                    (previous.status == AgentRuntimeStatus.installed ||
                        previous.status ==
                            AgentRuntimeStatus.updateAvailable) &&
                    previous.executablePath == fresh.executablePath &&
                    (fresh.installedVersion == null ||
                        fresh.installedVersion == previous.installedVersion) =>
              previous,
            _ => fresh,
          },
    ];
  }

  String _installedCliUsageSignature(List<AgentRuntimeInfo> list) {
    final entries = <String>[
      for (final runtime in list)
        if (runtime.definition.kind == AgentRuntimeKind.cli &&
            (runtime.status == AgentRuntimeStatus.installed ||
                runtime.status == AgentRuntimeStatus.updateAvailable) &&
            runtime.definition.usageId != null &&
            runtime.executablePath != null)
          jsonEncode([
            runtime.definition.id,
            runtime.executablePath,
            if (runtime.installedVersion case final version?
                when version.isNotEmpty)
              version
            else
              null,
          ]),
    ]..sort();
    return entries.join('\n');
  }

  bool _hasUncheckedCachedCliUsage(List<AgentRuntimeInfo> list) => list.any(
    (runtime) =>
        runtime.definition.kind == AgentRuntimeKind.cli &&
        (runtime.status == AgentRuntimeStatus.installed ||
            runtime.status == AgentRuntimeStatus.updateAvailable) &&
        runtime.definition.usageId != null &&
        runtime.executablePath != null &&
        !usage.containsKey(runtime.definition.id),
  );

  @override
  void dispose() {
    _disposed = true;
    _usageClock?.cancel();
    unawaited(_discoveryProgressSubscription?.cancel());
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
    final isBackground = automatic && _hasUsableRuntimes(runtimes);
    final actionService = service();
    final actionSession = session();
    final syncState = _sessionSyncState(actionSession);
    if (forceUsage) {
      actionService.invalidateResolvedPath(actionSession);
    }
    final generation = ++_refreshGeneration;
    final probeSessionRevision = syncState.revision;
    _activeRefreshSessionRevision = probeSessionRevision;
    _change(() {
      refreshing = !isBackground;
      backgroundRefreshing = isBackground;
      refreshError = null;
    });
    String? lastUsageSignature;
    if (isBackground && _hasUncheckedCachedCliUsage(runtimes)) {
      final prestarted = _installedCliUsageSignature(runtimes);
      if (prestarted.isNotEmpty) {
        lastUsageSignature = prestarted;
        unawaited(_refreshUsage());
      }
    }
    try {
      final runtimes = await actionService.refreshAll(
        actionSession,
        onDiscovered: (discovered) {
          if (!mounted ||
              generation != _refreshGeneration ||
              syncState.revision != probeSessionRevision) {
            return;
          }
          final merged = _keepKnownVersions(discovered);
          _reconcileSnapshotIntoSessionRuntimes(actionSession, merged);
          _change(() => this.runtimes = merged);
          final signature = _installedCliUsageSignature(merged);
          if (lastUsageSignature == null || signature != lastUsageSignature) {
            lastUsageSignature = signature;
            unawaited(_refreshUsage(force: forceUsage));
          }
        },
      );
      if (generation != _refreshGeneration) return;
      if (syncState.revision != probeSessionRevision) {
        if (mounted) {
          final latest = syncState.latestRuntimes;
          if (latest != null && _hasUsableRuntimes(latest)) {
            _change(() => this.runtimes = List.of(latest));
          }
        }
        return;
      }
      final allFailed =
          runtimes.isNotEmpty &&
          runtimes.every(
            (runtime) => runtime.status == AgentRuntimeStatus.failed,
          );
      if (!mounted) {
        if (afterAction && runtimes.isNotEmpty && !allFailed) {
          syncState.record(runtimes);
          this.runtimes = runtimes;
          onRuntimesRefreshed(runtimes);
          onProvidersRefreshed();
        }
        return;
      }
      // A check that failed outright says nothing about the agents. Keep the
      // rows already on screen and report the failure above them.
      final failure =
          allFailed &&
          this.runtimes.any(
            (runtime) =>
                runtime.status != AgentRuntimeStatus.failed &&
                runtime.status != AgentRuntimeStatus.checking,
          );
      if (failure) {
        final failedById = {
          for (final runtime in runtimes) runtime.definition.id: runtime,
        };
        final message = runtimes.first.message ?? 'Could not check this host.';
        _change(() {
          refreshError = message;
          if (_hasCheckingRuntimes(this.runtimes)) {
            this.runtimes = [
              for (final entry in this.runtimes)
                if (entry.status == AgentRuntimeStatus.checking)
                  failedById[entry.definition.id] ??
                      AgentRuntimeInfo(
                        definition: entry.definition,
                        status: AgentRuntimeStatus.failed,
                        message: message,
                      )
                else
                  entry,
            ];
          }
        });
        return;
      }
      if (runtimes.isNotEmpty && !allFailed) {
        syncState.record(runtimes);
      }
      _change(() => this.runtimes = runtimes);
      onRuntimesRefreshed(runtimes);
      onProvidersRefreshed();
      final signature = _installedCliUsageSignature(runtimes);
      if (lastUsageSignature == null || signature != lastUsageSignature) {
        lastUsageSignature = signature;
        unawaited(_refreshUsage(force: forceUsage));
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'agents',
        'refresh_failed',
        fields: {'errorType': error.runtimeType.toString()},
      );
      if (!mounted || generation != _refreshGeneration) return;
      const message =
          'Could not check installed agents. Check the connection and try again.';
      _change(() {
        refreshError = message;
        if (_hasCheckingRuntimes(runtimes)) {
          runtimes = [
            for (final entry in runtimes)
              if (entry.status == AgentRuntimeStatus.checking)
                AgentRuntimeInfo(
                  definition: entry.definition,
                  status: AgentRuntimeStatus.failed,
                  message: message,
                )
              else
                entry,
          ];
        }
      });
    } finally {
      if (mounted && generation == _refreshGeneration) {
        _change(() {
          refreshing = false;
          backgroundRefreshing = false;
        });
      }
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
    final updates = visibleAgentUpdates(runtimes, hiddenTools())
        .where((runtime) => runtime.managedByPackageManager)
        .toList(growable: false);
    if (updates.isEmpty || busy || refreshing) return;

    // Capture dependencies while the screen is alive. A started batch belongs
    // to this SSH session and must not stop or read a disposed widget's ref
    // when the user dismisses Agent Management. Access is still checked
    // before each command.
    final actionService = service();
    final actionSession = session();
    _refreshGeneration++;
    _change(() {
      backgroundRefreshing = false;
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
    var anyUpdatedInPlace = false;
    var anyUnverifiedSuccess = false;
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
        final updatedInPlace =
            verified != null && verified.status != AgentRuntimeStatus.failed;
        if (updatedInPlace) {
          anyUpdatedInPlace = true;
        } else {
          allVerified = false;
          if (result.succeeded) anyUnverifiedSuccess = true;
        }
        if (mounted) _change(() => completedUpdates++);
      }
    } finally {
      if (mounted) {
        var refreshedAfterAction = false;
        try {
          if (allVerified) {
            final latest =
                _sessionSyncState(actionSession).latestRuntimes ?? runtimes;
            onRuntimesRefreshed(List.of(latest));
            onProvidersRefreshed();
            unawaited(_refreshUsage());
          } else {
            refreshedAfterAction = true;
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
        if (!refreshedAfterAction) {
          _resumePendingDiscoveryIfNeeded();
        }
      } else if (anyUpdatedInPlace || anyUnverifiedSuccess) {
        final latest =
            _sessionSyncState(actionSession).latestRuntimes ?? runtimes;
        await _publishDismissedActionState(
          actionService: actionService,
          actionSession: actionSession,
          anyUpdatedInPlace: anyUpdatedInPlace,
          needsProbe: anyUnverifiedSuccess || _hasCheckingRuntimes(latest),
        );
      }
    }
    if (!mounted || failures.isEmpty) return;
    await showBulkFailures(failures);
  }

  void _reconcileSnapshotIntoSessionRuntimes(
    SshSession actionSession,
    List<AgentRuntimeInfo> snapshot,
  ) {
    final syncState = _sessionSyncState(actionSession);
    final base = syncState.latestRuntimes;
    if (base == null || base.isEmpty) {
      if (_hasUsableRuntimes(snapshot)) {
        syncState.latestRuntimes = List.of(snapshot);
      }
      return;
    }
    final snapshotById = {
      for (final runtime in snapshot) runtime.definition.id: runtime,
    };
    final merged = [
      for (final entry in base)
        switch (snapshotById[entry.definition.id]) {
          final fresh? when fresh.status != AgentRuntimeStatus.checking =>
            fresh,
          _ => entry,
        },
    ];
    final baseIds = {for (final entry in base) entry.definition.id};
    for (final runtime in snapshot) {
      if (!baseIds.contains(runtime.definition.id)) {
        merged.add(runtime);
      }
    }
    syncState.latestRuntimes = merged;
  }

  List<AgentRuntimeInfo> _mergeVerifiedIntoSessionRuntimes(
    SshSession actionSession,
    Map<String, AgentRuntimeInfo> verifiedById,
  ) {
    final syncState = _sessionSyncState(actionSession);
    final base =
        syncState.latestRuntimes != null && syncState.latestRuntimes!.isNotEmpty
        ? syncState.latestRuntimes!
        : runtimes;
    final merged = [
      for (final entry in base) verifiedById[entry.definition.id] ?? entry,
    ];
    syncState.record(merged);
    return merged;
  }

  Future<void> _publishDismissedActionState({
    required AgentManagementService actionService,
    required SshSession actionSession,
    required bool anyUpdatedInPlace,
    required bool needsProbe,
  }) async {
    final syncState = _sessionSyncState(actionSession);
    final probeRevision = syncState.revision;
    if (needsProbe && await canManageAgents()) {
      syncState.unverifiedPending++;
      try {
        final refreshed = await actionService.checkForUpdates(
          actionSession,
          forceRefresh: true,
        );
        if (syncState.revision != probeRevision) {
          onProvidersRefreshed();
          return;
        }
        if (refreshed.isNotEmpty &&
            !refreshed.every(
              (runtime) => runtime.status == AgentRuntimeStatus.failed,
            )) {
          syncState.record(refreshed);
          runtimes = refreshed;
          onRuntimesRefreshed(runtimes);
          onProvidersRefreshed();
          return;
        }
      } on Object {
        // Fall back to any verified rows updated in place below.
      } finally {
        syncState.unverifiedPending--;
      }
    }
    if (syncState.revision != probeRevision) {
      onProvidersRefreshed();
      return;
    }
    final latest = syncState.latestRuntimes ?? runtimes;
    if (anyUpdatedInPlace && !_hasCheckingRuntimes(latest)) {
      runtimes = List.of(latest);
      onRuntimesRefreshed(runtimes);
      onProvidersRefreshed();
    } else if (needsProbe) {
      onProvidersRefreshed();
    }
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
    _refreshGeneration++;
    _change(() {
      backgroundRefreshing = false;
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
      DiagnosticsLogService.instance.warning(
        'agents',
        'action_failed',
        fields: {'errorType': error.runtimeType.toString()},
      );
      result = const AgentRuntimeActionResult(
        succeeded: false,
        output: 'The remote command could not be completed. Check the connection and try again.',
      );
    } finally {
      final verified = result.verifiedRuntime;
      final updatedInPlace =
          verified != null && verified.status != AgentRuntimeStatus.failed;
      List<AgentRuntimeInfo>? mergedRuntimes;
      if (updatedInPlace) {
        mergedRuntimes = _mergeVerifiedIntoSessionRuntimes(actionSession, {
          id: verified,
        });
        if (mounted) {
          _change(() => runtimes = List.of(mergedRuntimes!));
        } else {
          runtimes = List.of(mergedRuntimes);
        }
      } else if (result.succeeded) {
        _sessionSyncState(actionSession).revision++;
      }
      if (mounted) {
        var refreshedAfterAction = false;
        if (refreshAfterAction) {
          if (updatedInPlace) {
            onRuntimesRefreshed(mergedRuntimes!);
            onProvidersRefreshed();
            unawaited(_refreshUsage());
          } else {
            refreshedAfterAction = true;
            await refresh(afterAction: true);
          }
        }
        if (mounted) {
          _change(() {
            runningActions.remove(id);
            actionOutput.remove(id);
          });
          if (refreshAfterAction && !refreshedAfterAction) {
            _resumePendingDiscoveryIfNeeded();
          }
        }
      } else if (refreshAfterAction && (updatedInPlace || result.succeeded)) {
        final latest =
            mergedRuntimes ??
            _sessionSyncState(actionSession).latestRuntimes ??
            runtimes;
        await _publishDismissedActionState(
          actionService: actionService,
          actionSession: actionSession,
          anyUpdatedInPlace: updatedInPlace,
          needsProbe: !updatedInPlace || _hasCheckingRuntimes(latest),
        );
      }
    }
    return result;
  }

  Future<void> recheck(AgentRuntimeInfo runtime) async {
    if (!await canManageAgents() || !mounted || busy || refreshing) return;
    final id = runtime.definition.id;
    final actionService = service();
    final actionSession = session();
    final syncState = _sessionSyncState(actionSession);
    final inspectSessionRevision = syncState.revision;
    // An explicit re-check shows the installation as it is now, even while
    // an update may still be finishing in the background.
    actionService
      ..releaseBackgroundUpdate(actionSession, runtime.definition)
      ..invalidateResolvedPath(actionSession);
    _refreshGeneration++;
    _change(() {
      backgroundRefreshing = false;
      runningActions.add(id);
      recheckingActions.add(id);
      actionOutput.remove(id);
    });
    try {
      final updated = await actionService.inspect(
        actionSession,
        runtime.definition,
      );
      if (syncState.revision != inspectSessionRevision) {
        if (mounted) {
          final latest = syncState.latestRuntimes;
          if (latest != null && _hasUsableRuntimes(latest)) {
            _change(() => runtimes = List.of(latest));
          }
        }
        return;
      }
      if (updated.status == AgentRuntimeStatus.failed) {
        if (!mounted) return;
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
      final merged = _mergeVerifiedIntoSessionRuntimes(actionSession, {
        id: updated,
      });
      if (mounted) {
        _change(() => runtimes = List.of(merged));
        onRuntimesRefreshed(merged);
        onProvidersRefreshed();
        unawaited(_refreshUsage());
      } else {
        runtimes = List.of(merged);
        await _publishDismissedActionState(
          actionService: actionService,
          actionSession: actionSession,
          anyUpdatedInPlace: true,
          needsProbe: _hasCheckingRuntimes(merged),
        );
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'agents',
        'recheck_failed',
        fields: {'errorType': error.runtimeType.toString()},
      );
      if (!mounted) return;
      await showActionResult(
        runtime,
        const AgentRuntimeActionResult(
          succeeded: false,
          output:
              'Could not check this agent. Check the connection and try again.',
        ),
      );
    } finally {
      if (mounted) {
        _change(() {
          runningActions.remove(id);
          recheckingActions.remove(id);
        });
        _resumePendingDiscoveryIfNeeded();
      }
    }
  }
}
