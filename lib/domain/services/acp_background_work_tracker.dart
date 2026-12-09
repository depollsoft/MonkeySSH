import 'dart:async';

import '../models/acp_background_work.dart';
import '../models/acp_json.dart';
import '../models/acp_timeline.dart' show acpScopedToolId;
import '../models/acp_tool_meta.dart';
import '../models/acp_updates.dart';

/// Schedules [callback] after [delay]; replaceable in tests.
typedef AcpBackgroundTimerFactory = Timer Function(
  Duration delay,
  void Function() callback,
);

/// Most tool calls followed at once; the oldest are forgotten first.
const _maxTrackedCalls = 256;

/// Most background commands or watches shown at once.
const _maxLiveItems = 64;

/// Follows the work an agent does outside its prompt turns, from live
/// notifications and live-bridge attach snapshots: background commands,
/// watches/monitors, workflows, scheduled wakeups/crons, and output the agent
/// sends with no prompt open.
///
/// Replayed or reloaded history never confirms that work is still running,
/// so callers pass only notifications received live or snapshots primed by a
/// live MonkeyMux bridge.
class AcpBackgroundWorkTracker {
  /// Creates a tracker. [onExpired] runs when time alone changed [state].
  AcpBackgroundWorkTracker({
    required DateTime Function() clock,
    required void Function() onExpired,
    AcpBackgroundTimerFactory? timer,
    this.agentTurnIdleTimeout = const Duration(seconds: 8),
    this.defaultWatchTimeout = const Duration(minutes: 10),
  }) : _clock = clock,
       _onExpired = onExpired,
       _timerFactory = timer ?? Timer.new;

  /// How long the agent may go quiet before an unprompted turn counts as
  /// over, unless the agent marked its end first.
  final Duration agentTurnIdleTimeout;

  /// Assumed run time of a watch that reports no timeout.
  final Duration defaultWatchTimeout;

  final DateTime Function() _clock;
  final void Function() _onExpired;
  final AcpBackgroundTimerFactory _timerFactory;
  final _calls = <String, AcpBackgroundToolView>{};
  final _wireToolIds = <String, String>{};
  final _snapshotWatchIds = <String>{};
  final _excludedCommandIds = <String>{};
  final _excludedWatchIds = <String>{};
  final _stoppedSpawnCallIds = <String>{};
  final _appliedStopCallIds = <String>{};
  final _rootCalls = <String>{};

  /// Scoped display terminals that reported an exit, kept so a call that names
  /// its terminal only after the exit still counts as exited.
  final _exitedTerminals = <String>{};
  AcpBackgroundWork _state = AcpBackgroundWork.none;
  DateTime? _lastAgentOutputAt;
  var _holdingCapabilityRequest = false;
  Timer? _timer;
  var _disposed = false;

  /// Current snapshot.
  AcpBackgroundWork get state => _state;

  /// Applies one live [update] from [sessionId], whose child scope is [scope]
  /// (`null` for the root session). [promptOpen] says whether a prompt turn
  /// is in flight. [sameScope], when provided, constrains task-stop removals
  /// to items whose session belongs to the same session tree. Returns whether
  /// [state] changed.
  bool observe({
    required String? scope,
    required String sessionId,
    required AcpSessionUpdate update,
    required bool promptOpen,
    bool Function(String sessionId)? sameScope,
  }) {
    if (_disposed) return false;
    final before = _state;
    _pruneWatches(_clock());
    final root = scope == null && !_isNested(update.meta);
    switch (update) {
      case AcpToolCallUpdate():
        _observeTool(scope, sessionId, update, sameScope: sameScope);
        if (root && (update.isInitial || _state.agentTurn)) {
          _agentOutput(promptOpen: promptOpen);
        }
      case AcpToolCallContentChunkUpdate(:final toolCallId, :final content):
        if (content case AcpToolTerminal(:final terminalId)) {
          _observeTerminalReference(scope, toolCallId, terminalId);
        }
        if (root) _agentOutput(promptOpen: promptOpen);
      // An ACP v2 display terminal reports its end with an `exitStatus`; a
      // `null` one clears it. Claude Agent ACP reports a background command's
      // end only this way.
      case AcpTerminalUpdate(:final terminalId, exitStatus: _?):
        _observeTerminalExit(scope, terminalId);
      case AcpTerminalUpdate(:final terminalId, hasExitStatus: true):
        _exitedTerminals.remove(acpScopedToolId(scope, terminalId));
      case AcpContentChunkUpdate(:final kind)
          when root &&
              (kind == 'agent_message_chunk' || kind == 'agent_thought_chunk'):
        _agentOutput(promptOpen: promptOpen);
      case AcpMessageUpdate(:final kind)
          when root && (kind == 'agent_message' || kind == 'agent_thought'):
        _agentOutput(promptOpen: promptOpen);
      case AcpPlanUpdate() when root:
        _agentOutput(promptOpen: promptOpen);
      case AcpActivityUpdate(kind: 'plan_update' || 'plan_removed') when root:
        _agentOutput(promptOpen: promptOpen);
      case AcpStateUpdate(:final state) when root:
        if (state == AcpSessionExecutionState.running ||
            state == AcpSessionExecutionState.requiresAction) {
          _agentOutput(promptOpen: promptOpen);
        } else if (state == AcpSessionExecutionState.idle) {
          _setAgentTurn(false);
        }
      case AcpUsageUpdate(:final meta, :final extensions)
          when root && _state.agentTurn && _endsAgentCycle(meta, extensions):
        _setAgentTurn(false);
      default:
        break;
    }
    _schedule();
    return !identical(before, _state);
  }

  /// Hydrates live background commands and watches from a snapshot primed by a
  /// running MonkeyMux bridge when this client attached. Existing newer items
  /// already observed live on this connection are preserved. Returns whether
  /// [state] changed.
  bool adoptSnapshot(
    AcpBackgroundWorkSnapshot snapshot, {
    required bool Function(String sessionId) ownsSession,
    required String? Function(String sessionId) scopeFor,
  }) {
    if (_disposed || snapshot.isEmpty) return false;
    final before = _state;
    final now = _clock();
    _pruneWatches(now);
    final commands = Map.of(_state.commands);
    final watches = Map.of(_state.watches);
    for (final entry in snapshot.commands) {
      if (!ownsSession(entry.command.sessionId)) continue;
      final id = acpScopedToolId(
        scopeFor(entry.command.sessionId),
        entry.toolCallId,
      );
      if (_excludedCommandIds.contains(id)) {
        _recordExcluded(_excludedCommandIds, id);
        continue;
      }
      if (!commands.containsKey(id)) {
        commands[id] = entry.command;
        _wireToolIds[id] = entry.toolCallId;
      }
    }
    for (final entry in snapshot.watches) {
      if (!ownsSession(entry.watch.sessionId) || _expired(entry.watch, now)) {
        continue;
      }
      final scopedBase = acpScopedToolId(
        scopeFor(entry.watch.sessionId),
        entry.toolCallId,
      );
      final id = acpBackgroundWatchKey(
        scopedBase,
        memberIndex: entry.watch.memberIndex,
      );
      if (_excludedWatchIds.contains(id)) {
        _recordExcluded(_excludedWatchIds, id);
        continue;
      }
      if (!watches.containsKey(id)) {
        watches[id] = entry.watch;
        _wireToolIds[id] = entry.toolCallId;
        _snapshotWatchIds.add(id);
      }
    }
    _trim(commands);
    _trim(watches);
    _pruneWireToolIds(commands, watches);
    _replace(commands: commands, watches: watches);
    _schedule();
    return !identical(before, _state);
  }

  /// Replaces tracked background commands and watches with an authoritative
  /// bridge-primed snapshot in wire order, scoping each item by its owning
  /// session id so multi-session bridges never collide. Returns whether
  /// [state] changed.
  bool replaceSnapshot(AcpBackgroundWorkSnapshot snapshot) {
    if (_disposed) return false;
    final before = _state;
    final now = _clock();
    _wireToolIds.clear();
    _snapshotWatchIds.clear();
    final commands = <String, AcpLiveBackgroundCommand>{};
    final watches = <String, AcpLiveBackgroundWatch>{};
    for (final entry in snapshot.commands) {
      final id = acpScopedToolId(entry.command.sessionId, entry.toolCallId);
      if (_excludedCommandIds.contains(id)) {
        _recordExcluded(_excludedCommandIds, id);
        continue;
      }
      final existing = _state.commands[id];
      final cmd = entry.command;
      commands[id] = cmd.taskId == null && existing?.taskId != null
          ? AcpLiveBackgroundCommand(
              sessionId: cmd.sessionId,
              title: cmd.title,
              description: cmd.description ?? existing!.description,
              command: cmd.command ?? existing!.command,
              taskId: existing!.taskId,
              outputPath: cmd.outputPath ?? existing.outputPath,
            )
          : cmd;
      _wireToolIds[id] = entry.toolCallId;
    }
    for (final entry in snapshot.watches) {
      if (_expired(entry.watch, now)) continue;
      final scopedBase = acpScopedToolId(
        entry.watch.sessionId,
        entry.toolCallId,
      );
      final id = acpBackgroundWatchKey(
        scopedBase,
        memberIndex: entry.watch.memberIndex,
      );
      if (_excludedWatchIds.contains(id)) {
        _recordExcluded(_excludedWatchIds, id);
        continue;
      }
      watches[id] = entry.watch;
      _wireToolIds[id] = entry.toolCallId;
      _snapshotWatchIds.add(id);
    }
    // Drop cached call views for items that left the authoritative snapshot,
    // while keeping unrelated in-flight launching calls intact.
    for (final oldId in _state.commands.keys) {
      if (!commands.containsKey(oldId) && !_hasWatchForCall(watches, oldId)) {
        _calls.remove(oldId);
      }
    }
    for (final MapEntry(key: oldId, value: oldWatch)
        in _state.watches.entries) {
      if (!watches.containsKey(oldId)) {
        final baseId = oldWatch.memberIndex == null
            ? oldId
            : acpBackgroundWatchToolCallId(oldId);
        if (!commands.containsKey(baseId) &&
            !_hasWatchForCall(watches, baseId)) {
          _calls.remove(baseId);
        }
      }
    }
    _trim(commands);
    _trim(watches);
    _pruneWireToolIds(commands, watches);
    _replace(commands: commands, watches: watches);
    _schedule();
    return !identical(before, _state);
  }

  /// Projects tracked commands and watches for one session tree, re-scoping
  /// keys with [scopeFor] (so root tool calls use bare wire IDs and child
  /// tool calls use child-scoped IDs).
  AcpBackgroundWork project({
    required bool Function(String sessionId) ownsSession,
    required String? Function(String sessionId) scopeFor,
    bool agentTurn = false,
  }) {
    final now = _clock();
    final commands = <String, AcpLiveBackgroundCommand>{};
    for (final MapEntry(:key, :value) in _state.commands.entries) {
      if (!ownsSession(value.sessionId)) continue;
      final wireId = _wireToolIds[key] ?? key;
      commands[acpScopedToolId(scopeFor(value.sessionId), wireId)] = value;
    }
    final watches = <String, AcpLiveBackgroundWatch>{};
    for (final MapEntry(:key, :value) in _state.watches.entries) {
      if (!ownsSession(value.sessionId) || _expired(value, now)) continue;
      final wireId = _wireToolIds[key] ?? acpBackgroundWatchToolCallId(key);
      final scopedBase = acpScopedToolId(scopeFor(value.sessionId), wireId);
      watches[acpBackgroundWatchKey(
            scopedBase,
            memberIndex: value.memberIndex,
          )] =
          value;
    }
    if (commands.isEmpty && watches.isEmpty && !agentTurn) {
      return AcpBackgroundWork.none;
    }
    return AcpBackgroundWork(
      commands: commands,
      watches: watches,
      agentTurn: agentTurn,
    );
  }

  /// Applies an explicit root-session foreground work signal (for example
  /// Copilot CLI `assistant.turn_start` / `assistant.idle`).
  ///
  /// Returns whether [state] changed.
  bool observeForegroundSignal({
    required bool running,
    required bool promptOpen,
  }) {
    if (_disposed) return false;
    final before = _state;
    _pruneWatches(_clock());
    if (running) {
      _agentOutput(promptOpen: promptOpen);
    } else {
      _setAgentTurn(false);
    }
    _schedule();
    return !identical(before, _state);
  }

  /// Tracks whether the root session has a pending permission, file-write, or
  /// elicitation request awaiting user input.
  ///
  /// While [hasPending] is true, an unprompted turn stays open instead of
  /// timing out after [agentTurnIdleTimeout]. When [hasPending] clears after
  /// the user answers, the idle timeout restarts from now so the agent's
  /// follow-up reply is captured smoothly. Returns whether [state] changed.
  bool setPendingCapabilityRequests({
    required bool hasPending,
    required bool promptOpen,
  }) {
    if (_disposed) return false;
    final before = _state;
    _pruneWatches(_clock());
    final wasHolding = _holdingCapabilityRequest;
    _holdingCapabilityRequest = hasPending;
    if (hasPending) {
      if (!promptOpen) {
        _lastAgentOutputAt = _clock();
        _setAgentTurn(true);
      }
    } else if (wasHolding && _state.agentTurn) {
      _lastAgentOutputAt = _clock();
    }
    _schedule();
    return !identical(before, _state);
  }

  /// Ends an unprompted turn: a prompt started or answered. Returns whether
  /// [state] changed.
  bool endAgentTurn() {
    if (_disposed) return false;
    _rootCalls.clear();
    final changed = _setAgentTurn(false);
    _schedule();
    return changed;
  }

  /// Forgets everything, as when the connection stops confirming liveness.
  /// Returns whether [state] was not empty.
  bool reset() {
    _timer?.cancel();
    _timer = null;
    _calls.clear();
    _wireToolIds.clear();
    _snapshotWatchIds.clear();
    _excludedCommandIds.clear();
    _excludedWatchIds.clear();
    _stoppedSpawnCallIds.clear();
    _appliedStopCallIds.clear();
    _rootCalls.clear();
    _exitedTerminals.clear();
    _lastAgentOutputAt = null;
    _holdingCapabilityRequest = false;
    final changed = !_state.isEmpty;
    _state = AcpBackgroundWork.none;
    return changed;
  }

  /// Stops the timer for good.
  void dispose() {
    _disposed = true;
    reset();
  }

  static bool _isNested(AcpJsonMap meta) => acpMetaIsSubagentTurn(meta);

  /// The end of a model cycle: a usage report with the session's cost or a
  /// provider origin marker (for example `_claude/origin`).
  static bool _endsAgentCycle(AcpJsonMap meta, AcpJsonMap extensions) =>
      extensions['cost'] is Map || acpMetaHasOrigin(meta);

  void _agentOutput({required bool promptOpen}) {
    if (promptOpen) {
      _setAgentTurn(false);
      return;
    }
    _lastAgentOutputAt = _clock();
    _setAgentTurn(true);
  }

  bool _setAgentTurn(bool value) {
    if (!value) _lastAgentOutputAt = null;
    if (_state.agentTurn == value) return false;
    _state = AcpBackgroundWork(
      commands: _state.commands,
      watches: _state.watches,
      agentTurn: value,
    );
    return true;
  }

  /// Records that the tracked call [toolCallId] in [scope] shows the display
  /// terminal [terminalId], attached by an ACP v2 `tool_call_content_chunk`,
  /// and ends its command when that terminal already exited.
  void _observeTerminalReference(
    String? scope,
    String toolCallId,
    String terminalId,
  ) {
    if (toolCallId.isEmpty || terminalId.isEmpty) return;
    final id = acpScopedToolId(scope, toolCallId);
    final view = _calls[id];
    if (view == null) return;
    _calls[id] = view.withTerminal(terminalId);
    if (_exitedTerminals.contains(acpScopedToolId(scope, terminalId))) {
      _observeTerminalExit(scope, terminalId);
    }
  }

  /// Whether [view] in [scope] shows a display terminal that already exited.
  bool _showsExitedTerminal(String? scope, AcpBackgroundToolView view) {
    final ids = view.terminalIds.isEmpty
        ? [?view.toolCallId]
        : view.terminalIds;
    return ids.any(
      (id) => _exitedTerminals.contains(acpScopedToolId(scope, id)),
    );
  }

  /// Ends the background commands in [scope] whose call shows the display
  /// terminal [terminalId], which exited. The call keeps the exit while it is
  /// still running, so the update that completes it later does not start the
  /// command again. The exit is also remembered for a call that names the
  /// terminal later.
  void _observeTerminalExit(String? scope, String terminalId) {
    if (terminalId.isEmpty) return;
    _recordExcluded(_exitedTerminals, acpScopedToolId(scope, terminalId));
    final ids = [
      for (final MapEntry(key: id, value: view) in _calls.entries)
        if (view.toolCallId case final callId?
            when id == acpScopedToolId(scope, callId) &&
                view.showsTerminal(terminalId))
          id,
    ];
    // A command whose call aged out of the tracked calls: its terminal
    // carries the call's id. A call still tracked showed another terminal,
    // so this exit is not its own.
    final fallback = acpScopedToolId(scope, terminalId);
    if (ids.isEmpty && !_calls.containsKey(fallback)) ids.add(fallback);
    final commands = Map.of(_state.commands);
    for (final id in ids) {
      if (commands.remove(id) != null) {
        _recordExcluded(_excludedCommandIds, id);
      }
      final view = _calls[id]?.withTerminalExit();
      if (view == null) continue;
      final finished =
          view.status == AcpToolStatus.completed ||
          view.status == AcpToolStatus.failed ||
          view.status == AcpToolStatus.cancelled;
      if (finished && !_hasWatchForCall(_state.watches, id)) {
        _calls.remove(id);
        _rootCalls.remove(id);
      } else {
        _calls[id] = view;
      }
    }
    _pruneWireToolIds(commands, _state.watches);
    _replace(commands: commands, watches: _state.watches);
  }

  void _observeTool(
    String? scope,
    String sessionId,
    AcpToolCallUpdate update, {
    bool Function(String sessionId)? sameScope,
  }) {
    if (update.toolCallId.isEmpty) return;
    final id = acpScopedToolId(scope, update.toolCallId);
    final previousView = _calls.remove(id);
    final previousStatus = previousView?.status;
    var view = (previousView ?? const AcpBackgroundToolView()).merge(update);
    // The terminal this call names may have exited before the call named it.
    if (!view.exited && _showsExitedTerminal(scope, view)) {
      view = view.withTerminalExit();
    }
    final commands = Map.of(_state.commands);
    final watches = Map.of(_state.watches);
    final status = view.status;
    final finished =
        status == AcpToolStatus.completed ||
        status == AcpToolStatus.failed ||
        status == AcpToolStatus.cancelled;

    final command = view.backgroundCommand;
    if (view.exited ||
        view.isDisqualifiedCommand ||
        (finished && status != AcpToolStatus.completed)) {
      final removed = commands.remove(id) != null;
      if (view.isDisqualifiedCommand || command != null || removed) {
        _recordExcluded(_excludedCommandIds, id);
      }
    } else if (command != null && status == AcpToolStatus.completed) {
      _excludedCommandIds.remove(id);
      commands.remove(id);
      commands[id] = AcpLiveBackgroundCommand(
        sessionId: sessionId,
        title: _bounded(view.title) ?? 'Background command',
        description: _bounded(command.description),
        command: _bounded(command.command),
        taskId: command.taskId,
        outputPath: command.outputPath,
      );
      _wireToolIds[id] = update.toolCallId;
    }

    final detectedWatches = view.watches;
    final previousCompletedAfterCompletionKeys =
        previousStatus == AcpToolStatus.completed && previousView != null
        ? {
            for (final w in previousView.watches)
              if (w.lifecycle == AcpWatchLifecycle.afterCompletion)
                acpBackgroundWatchKey(id, memberIndex: w.memberIndex),
          }
        : const <String>{};
    AcpWatchLifecycle effectiveLifecycle(
      AcpBackgroundWatchFacts watch,
      String watchId,
    ) {
      final existingWatch = watches[watchId];
      final snapshotBacked =
          existingWatch != null && _snapshotWatchIds.contains(watchId);
      if (snapshotBacked &&
          existingWatch.lifecycle == AcpWatchLifecycle.detached &&
          watch.lifecycle == AcpWatchLifecycle.whileRunning &&
          (watch.kind == AcpBackgroundWatchKind.schedule ||
              watch.kind == AcpBackgroundWatchKind.cron)) {
        return AcpWatchLifecycle.detached;
      }
      return watch.lifecycle;
    }

    final completedRunningOnlyWatch =
        detectedWatches.isNotEmpty &&
        detectedWatches.every((w) {
          final watchId = acpBackgroundWatchKey(id, memberIndex: w.memberIndex);
          return effectiveLifecycle(w, watchId) ==
              AcpWatchLifecycle.whileRunning;
        }) &&
        status == AcpToolStatus.completed;
    bool belongsToCall(String watchId, AcpLiveBackgroundWatch watch) =>
        _watchBelongsToCall(watchId, watch, id);

    if (status == AcpToolStatus.failed ||
        status == AcpToolStatus.cancelled ||
        view.isDisqualifiedWatch ||
        completedRunningOnlyWatch) {
      final removedIds = [
        for (final MapEntry(:key, :value) in watches.entries)
          if (belongsToCall(key, value)) key,
      ];
      for (final key in removedIds) {
        watches.remove(key);
        _snapshotWatchIds.remove(key);
        _recordExcluded(_excludedWatchIds, key);
      }
      if (removedIds.isEmpty &&
          (view.isDisqualifiedWatch ||
              completedRunningOnlyWatch ||
              detectedWatches.isNotEmpty)) {
        _recordExcluded(_excludedWatchIds, id);
      }
    } else if (detectedWatches.isNotEmpty) {
      final now = _clock();
      final activeWatchIds = <String>{};
      for (final watch in detectedWatches) {
        final watchId = acpBackgroundWatchKey(
          id,
          memberIndex: watch.memberIndex,
        );
        final wireToolId = update.toolCallId;
        activeWatchIds.add(watchId);
        final existingWatch = watches[watchId];
        final snapshotBackedWatch =
            existingWatch != null && _snapshotWatchIds.contains(watchId);
        final lifecycle = effectiveLifecycle(watch, watchId);
        if (lifecycle == AcpWatchLifecycle.afterCompletion &&
            status == AcpToolStatus.completed &&
            ((previousCompletedAfterCompletionKeys.contains(watchId) &&
                    existingWatch == null) ||
                _excludedWatchIds.contains(watchId) ||
                _stoppedSpawnCallIds.contains(id))) {
          // A spawn call that already created this member or was explicitly
          // stopped does not resurrect stopped workers on duplicate updates.
          continue;
        }
        final watchActive = switch (lifecycle) {
          AcpWatchLifecycle.whileRunning =>
            status == AcpToolStatus.inProgress ||
                status == AcpToolStatus.paused ||
                (snapshotBackedWatch && status == null),
          AcpWatchLifecycle.afterCompletion =>
            status == AcpToolStatus.completed ||
                (snapshotBackedWatch && status == null),
          AcpWatchLifecycle.detached =>
            status == AcpToolStatus.completed ||
                status == AcpToolStatus.inProgress ||
                status == AcpToolStatus.paused ||
                (snapshotBackedWatch && status == null),
        };
        if (!watchActive) {
          if (!snapshotBackedWatch ||
              lifecycle == AcpWatchLifecycle.whileRunning) {
            watches.remove(watchId);
          }
          continue;
        }
        final startedAt = existingWatch?.startedAt ?? now;
        final DateTime? expiresAt;
        if (watch.persistent &&
            (watch.hasExplicitPersistence || !snapshotBackedWatch)) {
          expiresAt = null;
        } else if (snapshotBackedWatch &&
            existingWatch.expiresAt == null &&
            !watch.hasExplicitPersistence) {
          expiresAt = null;
        } else if (watch.scheduledFor != null) {
          expiresAt = watch.scheduledFor;
        } else if (watch.timeout != null) {
          expiresAt = startedAt.add(watch.timeout!);
        } else if (snapshotBackedWatch && !watch.hasExplicitPersistence) {
          expiresAt = existingWatch.expiresAt;
        } else {
          expiresAt =
              existingWatch?.expiresAt ?? startedAt.add(defaultWatchTimeout);
        }
        if (expiresAt == null || now.isBefore(expiresAt)) {
          _excludedWatchIds.remove(watchId);
          final taskId =
              !watch.hasExplicitTaskId &&
                  existingWatch != null &&
                  (snapshotBackedWatch || existingWatch.taskId != wireToolId)
              ? existingWatch.taskId
              : watch.taskId;
          final recurring = snapshotBackedWatch && !watch.hasExplicitRecurring
              ? existingWatch.recurring
              : watch.recurring;
          watches[watchId] = AcpLiveBackgroundWatch(
            sessionId: sessionId,
            taskId: taskId,
            kind: watch.kind,
            lifecycle: lifecycle,
            memberIndex: watch.memberIndex,
            description:
                _bounded(watch.description) ?? existingWatch?.description,
            scheduleExpression:
                _bounded(watch.scheduleExpression) ??
                existingWatch?.scheduleExpression,
            startedAt: startedAt,
            expiresAt: expiresAt,
            recurring: recurring,
          );
          _wireToolIds[watchId] = wireToolId;
        } else {
          watches.remove(watchId);
          _snapshotWatchIds.remove(watchId);
        }
      }
      // Retract stale keys for this call that are no longer emitted and not
      // snapshot-backed.
      watches.removeWhere(
        (key, value) =>
            belongsToCall(key, value) &&
            !activeWatchIds.contains(key) &&
            !_snapshotWatchIds.contains(key),
      );
    } else {
      // Retract provisional watches if merged metadata no longer describes a
      // live watch. Snapshot-backed detached/afterCompletion watches survive
      // sparse status-only updates, whereas snapshot-backed whileRunning
      // watches end as soon as their call completes.
      watches.removeWhere(
        (key, value) =>
            belongsToCall(key, value) &&
            (!_snapshotWatchIds.contains(key) ||
                (status == AcpToolStatus.completed &&
                    value.lifecycle == AcpWatchLifecycle.whileRunning)),
      );
    }

    if (view.stoppedTaskId case final stopped?) {
      final stopKey = '$id\u0000$stopped';
      if (!_appliedStopCallIds.contains(stopKey)) {
        _recordExcluded(_appliedStopCallIds, stopKey);
        commands.removeWhere(
          (_, item) =>
              item.taskId == stopped &&
              (sameScope == null || sameScope(item.sessionId)),
        );
        final stoppedWatchBaseIds = <String>{};
        watches.removeWhere((key, item) {
          final matches =
              _matchesStoppedTaskId(item.taskId, stopped) &&
              (sameScope == null || sameScope(item.sessionId));
          if (matches) {
            stoppedWatchBaseIds.add(
              item.memberIndex == null
                  ? key
                  : acpBackgroundWatchToolCallId(key),
            );
          }
          return matches;
        });
        for (final baseId in stoppedWatchBaseIds) {
          if (!_hasWatchForCall(watches, baseId)) {
            _recordExcluded(_stoppedSpawnCallIds, baseId);
          }
        }
      }
    }

    final exitedCommandIds = view.exitedCommandTaskIds;
    if (exitedCommandIds.isNotEmpty) {
      commands.removeWhere(
        (_, item) =>
            item.taskId != null &&
            exitedCommandIds.contains(item.taskId) &&
            (sameScope == null || sameScope(item.sessionId)),
      );
    }

    for (final oldId in _state.commands.keys) {
      if (!commands.containsKey(oldId)) {
        _recordExcluded(_excludedCommandIds, oldId);
        if (!_hasWatchForCall(watches, oldId)) {
          _calls.remove(oldId);
        }
      }
    }
    for (final MapEntry(key: oldId, value: oldWatch)
        in _state.watches.entries) {
      if (!watches.containsKey(oldId)) {
        _recordExcluded(_excludedWatchIds, oldId);
        final baseId = oldWatch.memberIndex == null
            ? oldId
            : acpBackgroundWatchToolCallId(oldId);
        if (!commands.containsKey(baseId) &&
            !_hasWatchForCall(watches, baseId)) {
          _calls.remove(baseId);
        }
      }
    }

    if (!finished ||
        commands.containsKey(id) ||
        _hasWatchForCall(watches, id)) {
      _calls[id] = view;
      while (_calls.length > _maxTrackedCalls) {
        _calls.remove(_calls.keys.first);
      }
    }
    if (scope == null && !finished && !_isNested(update.meta)) {
      _rootCalls.add(id);
    } else {
      _rootCalls.remove(id);
    }
    _rootCalls.retainAll(_calls.keys);
    _trim(commands);
    _trim(watches);
    _pruneWireToolIds(commands, watches);
    _replace(commands: commands, watches: watches);
  }

  void _pruneWireToolIds(
    Map<String, AcpLiveBackgroundCommand> commands,
    Map<String, AcpLiveBackgroundWatch> watches,
  ) {
    _wireToolIds.removeWhere(
      (id, _) => !commands.containsKey(id) && !watches.containsKey(id),
    );
    _snapshotWatchIds.retainAll(watches.keys);
  }

  static bool _watchBelongsToCall(
    String watchKey,
    AcpLiveBackgroundWatch watch,
    String baseCallId,
  ) =>
      watchKey == baseCallId ||
      (watch.memberIndex != null &&
          acpBackgroundWatchToolCallId(watchKey) == baseCallId);

  static bool _hasWatchForCall(
    Map<String, AcpLiveBackgroundWatch> watches,
    String baseCallId,
  ) {
    if (watches.containsKey(baseCallId)) return true;
    for (final MapEntry(:key, :value) in watches.entries) {
      if (value.memberIndex != null &&
          acpBackgroundWatchToolCallId(key) == baseCallId) {
        return true;
      }
    }
    return false;
  }

  static void _recordExcluded(Set<String> excluded, String id) {
    excluded
      ..remove(id)
      ..add(id);
    while (excluded.length > _maxTrackedCalls) {
      excluded.remove(excluded.first);
    }
  }

  static bool _matchesStoppedTaskId(String itemTaskId, String stoppedTaskId) {
    if (itemTaskId == stoppedTaskId) return true;
    if (!stoppedTaskId.startsWith('swarm:')) return false;
    final prefix = '$stoppedTaskId-';
    if (!itemTaskId.startsWith(prefix)) return false;
    final suffix = itemTaskId.substring(prefix.length);
    if (suffix.isEmpty) return false;
    for (var i = 0; i < suffix.length; i++) {
      final code = suffix.codeUnitAt(i);
      if (code < 0x30 || code > 0x39) return false;
    }
    return true;
  }

  static void _trim(Map<String, Object> items) {
    while (items.length > _maxLiveItems) {
      items.remove(items.keys.first);
    }
  }

  static String? _bounded(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    return value.length > 512 ? '${value.substring(0, 511)}…' : value;
  }

  void _replace({
    required Map<String, AcpLiveBackgroundCommand> commands,
    required Map<String, AcpLiveBackgroundWatch> watches,
  }) {
    final next = AcpBackgroundWork(
      commands: commands,
      watches: watches,
      agentTurn: _state.agentTurn,
    );
    if (next != _state) _state = next;
  }

  void _pruneWatches(DateTime now) {
    if (!_state.watches.values.any((watch) => _expired(watch, now))) return;
    final watches = {
      for (final MapEntry(:key, :value) in _state.watches.entries)
        if (!_expired(value, now)) key: value,
    };
    _pruneWireToolIds(_state.commands, watches);
    _replace(commands: _state.commands, watches: watches);
  }

  static bool _expired(AcpLiveBackgroundWatch watch, DateTime now) =>
      watch.expiresAt != null && !now.isBefore(watch.expiresAt!);

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (_disposed) return;
    DateTime? next;
    void consider(DateTime? at) {
      if (at != null && (next == null || at.isBefore(next!))) next = at;
    }

    for (final watch in _state.watches.values) {
      consider(watch.expiresAt);
    }
    if (_state.agentTurn && !_holdingCapabilityRequest) {
      consider(_lastAgentOutputAt?.add(agentTurnIdleTimeout));
    }
    final deadline = next;
    if (deadline == null) return;
    final delay = deadline.difference(_clock());
    _timer = _timerFactory(delay.isNegative ? Duration.zero : delay, _expire);
  }

  void _expire() {
    _timer = null;
    if (_disposed) return;
    final before = _state;
    final now = _clock();
    _pruneWatches(now);
    final quietSince = _lastAgentOutputAt;
    if (_state.agentTurn &&
        quietSince != null &&
        !now.isBefore(quietSince.add(agentTurnIdleTimeout))) {
      // A root tool call still running or a pending user request keeps the
      // turn open: the agent is waiting on it rather than done.
      if (_rootCalls.isNotEmpty || _holdingCapabilityRequest) {
        _lastAgentOutputAt = now;
      } else {
        _setAgentTurn(false);
      }
    }
    _schedule();
    if (!identical(before, _state)) _onExpired();
  }
}
