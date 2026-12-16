import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/tmux_state.dart';

/// Capability advertised by MonkeyMux servers supporting `pin_window`,
/// `move_window`, and structural `orderRevision` tracking.
const monkeyMuxWindowLayoutCapability = 'window-layout-v1';

/// Desired-state layout intent applied optimistically before server ACK.
@immutable
sealed class MonkeyMuxLayoutIntent {
  /// Creates a layout intent keyed by [requestId] and target [windowId].
  const MonkeyMuxLayoutIntent({
    required this.requestId,
    required this.windowId,
  });

  /// Exact control request ID sent to MonkeyMux and echoed on broadcasts.
  final String requestId;

  /// Stable MonkeyMux window ID (for example `@3`).
  final String windowId;
}

/// Desired-state intent to set a window's pinned status.
@immutable
class MonkeyMuxPinWindowIntent extends MonkeyMuxLayoutIntent {
  /// Creates a pin or unpin intent for [windowId].
  const MonkeyMuxPinWindowIntent({
    required super.requestId,
    required super.windowId,
    required this.pinned,
  });

  /// Desired pinned state.
  final bool pinned;
}

/// Desired-state intent to move a window inside its current partition.
@immutable
class MonkeyMuxMoveWindowIntent extends MonkeyMuxLayoutIntent {
  /// Creates an intra-partition move intent for [windowId].
  const MonkeyMuxMoveWindowIntent({
    required super.requestId,
    required super.windowId,
    required this.expectedPinned,
    required this.beforeWindowId,
  });

  /// Partition the window must belong to when the move commits.
  final bool expectedPinned;

  /// Live window ID in the same partition to insert immediately before, or
  /// null to place [windowId] at the end of that partition.
  final String? beforeWindowId;
}

/// Splits [windows] into pinned and unpinned partitions, preserving order.
({List<TmuxWindow> pinned, List<TmuxWindow> unpinned}) partitionMuxWindows(
  Iterable<TmuxWindow> windows,
) {
  final pinned = <TmuxWindow>[];
  final unpinned = <TmuxWindow>[];
  for (final window in windows) {
    if (window.isPinned) {
      pinned.add(window);
    } else {
      unpinned.add(window);
    }
  }
  return (pinned: pinned, unpinned: unpinned);
}

/// Translates a Flutter `SliverReorderableList.onReorderItem`
/// `(oldIndex, newIndex)` drop within a single partition into the server's
/// `beforeWindowId` anchor after removal.
///
/// [newIndex] must already be adjusted for the removal of [oldIndex], as
/// delivered by `onReorderItem`.
({bool isNoOp, String? beforeWindowId}) resolvePartitionMoveAnchor(
  List<TmuxWindow> partitionWindows,
  int oldIndex,
  int newIndex,
) {
  if (oldIndex < 0 ||
      oldIndex >= partitionWindows.length ||
      newIndex < 0 ||
      newIndex >= partitionWindows.length ||
      newIndex == oldIndex) {
    return (isNoOp: true, beforeWindowId: null);
  }
  final remaining = <TmuxWindow>[
    for (var i = 0; i < partitionWindows.length; i += 1)
      if (i != oldIndex) partitionWindows[i],
  ];
  if (newIndex >= remaining.length) {
    return (isNoOp: false, beforeWindowId: null);
  }
  final anchorId = remaining[newIndex].id?.trim();
  if (anchorId == null || anchorId.isEmpty) {
    return (isNoOp: true, beforeWindowId: null);
  }
  return (isNoOp: false, beforeWindowId: anchorId);
}

/// Resolves an adjacent move (`delta == -1` earlier, `delta == 1` later) for
/// [windowId] within its partition, or returns null when at the boundary.
({bool expectedPinned, String? beforeWindowId})? resolveAdjacentMoveTarget(
  List<TmuxWindow> windows,
  String windowId, {
  required int delta,
}) {
  if (delta == 0) return null;
  final partitions = partitionMuxWindows(windows);
  for (final isPinned in [true, false]) {
    final group = isPinned ? partitions.pinned : partitions.unpinned;
    final pos = group.indexWhere((window) => window.id == windowId);
    if (pos < 0) continue;
    if (delta < 0) {
      if (pos <= 0) return null;
      final anchorId = group[pos - 1].id?.trim();
      if (anchorId == null || anchorId.isEmpty) return null;
      return (expectedPinned: isPinned, beforeWindowId: anchorId);
    }
    if (pos >= group.length - 1) return null;
    if (pos + 2 >= group.length) {
      return (expectedPinned: isPinned, beforeWindowId: null);
    }
    final anchorId = group[pos + 2].id?.trim();
    if (anchorId == null || anchorId.isEmpty) return null;
    return (expectedPinned: isPinned, beforeWindowId: anchorId);
  }
  return null;
}

/// Projects [intents] in order onto [confirmed] using exact MonkeyMux daemon
/// semantics (`[pinned..., unpinned...]` with contiguous `0..N-1` indices).
List<TmuxWindow> projectMonkeyMuxWindowLayout(
  List<TmuxWindow> confirmed,
  Iterable<MonkeyMuxLayoutIntent> intents,
) {
  final intentList = intents is List<MonkeyMuxLayoutIntent>
      ? intents
      : intents.toList(growable: false);
  if (intentList.isEmpty || confirmed.isEmpty) {
    return confirmed;
  }

  var current = List<TmuxWindow>.of(confirmed);
  for (final intent in intentList) {
    switch (intent) {
      case MonkeyMuxPinWindowIntent(:final windowId, :final pinned):
        final targetIndex = current.indexWhere((w) => w.id == windowId);
        if (targetIndex < 0) continue;
        final target = current[targetIndex];
        if (target.isPinned == pinned) continue;
        final updated = target.copyWith(isPinned: pinned);
        final pinnedGroup = <TmuxWindow>[];
        final unpinnedGroup = <TmuxWindow>[];
        for (var i = 0; i < current.length; i += 1) {
          if (i == targetIndex) continue;
          final window = current[i];
          if (window.isPinned) {
            pinnedGroup.add(window);
          } else {
            unpinnedGroup.add(window);
          }
        }
        // Pinning appends to pinned; unpinning prepends to unpinned.
        current = <TmuxWindow>[...pinnedGroup, updated, ...unpinnedGroup];
      case MonkeyMuxMoveWindowIntent(
        :final windowId,
        :final expectedPinned,
        :final beforeWindowId,
      ):
        final sourceIndex = current.indexWhere((w) => w.id == windowId);
        if (sourceIndex < 0) continue;
        final source = current[sourceIndex];
        if (source.isPinned != expectedPinned) continue;
        if (beforeWindowId != null) {
          if (beforeWindowId == source.id) continue;
          final anchorValid = current.any(
            (w) => w.id == beforeWindowId && w.isPinned == expectedPinned,
          );
          if (!anchorValid) continue;
        }
        final pinnedGroup = <TmuxWindow>[];
        final unpinnedGroup = <TmuxWindow>[];
        for (var i = 0; i < current.length; i += 1) {
          if (i == sourceIndex) continue;
          final window = current[i];
          if (window.isPinned) {
            pinnedGroup.add(window);
          } else {
            unpinnedGroup.add(window);
          }
        }
        final targetGroup = expectedPinned ? pinnedGroup : unpinnedGroup;
        if (beforeWindowId == null) {
          targetGroup.add(source);
        } else {
          final anchorPos = targetGroup.indexWhere(
            (w) => w.id == beforeWindowId,
          );
          if (anchorPos < 0) {
            targetGroup.add(source);
          } else {
            targetGroup.insert(anchorPos, source);
          }
        }
        current = <TmuxWindow>[...pinnedGroup, ...unpinnedGroup];
    }
  }

  final reindexed = <TmuxWindow>[
    for (var i = 0; i < current.length; i += 1)
      if (current[i].index == i) current[i] else current[i].copyWith(index: i),
  ];
  return listEquals(confirmed, reindexed)
      ? confirmed
      : List<TmuxWindow>.unmodifiable(reindexed);
}

/// Converts a server or transport error from a layout RPC into concise
/// user-facing feedback.
String formatMonkeyMuxLayoutError(Object error, {required bool isServerError}) {
  if (!isServerError) {
    return 'Could not confirm window order. Refreshing…';
  }
  final text = error.toString().toLowerCase();
  if (text.contains('destination window') && text.contains('not found')) {
    return 'Destination window closed.';
  }
  if (text.contains('pin state changed')) {
    return 'Window order changed on another device.';
  }
  if (text.contains('not found')) {
    return 'Window was closed.';
  }
  return 'Could not update window order.';
}

class _PendingLayoutOperation {
  _PendingLayoutOperation(this.intent);

  final MonkeyMuxLayoutIntent intent;
  bool broadcastIncorporated = false;
}

/// Owns confirmed server layout state plus ordered optimistic intents for one
/// MonkeyMux `(connection, session)` incarnation.
class MonkeyMuxWindowLayoutController {
  static const _maxRetiredRequestIds = 64;
  static const _maxRetiredServerIds = 32;

  List<TmuxWindow>? _confirmedWindows;
  String? _activeServerId;
  int _activeServerEpoch = 0;
  int? _confirmedOrderRevision;
  int? _confirmedStateRevision;
  final List<_PendingLayoutOperation> _pendingOps = <_PendingLayoutOperation>[];
  final Queue<String> _retiredRequestIds = Queue<String>();
  final Set<String> _retiredRequestIdSet = <String>{};
  final Queue<String> _retiredServerIds = Queue<String>();
  final Set<String> _retiredServerIdSet = <String>{};
  List<TmuxWindow>? _displayedWindows;

  /// Latest server-confirmed window list.
  List<TmuxWindow>? get confirmedWindows => _confirmedWindows;

  /// Latest displayed window list (confirmed + active pending intents).
  List<TmuxWindow>? get displayedWindows => _displayedWindows;

  /// Active daemon incarnation identifier, when reported by the server.
  String? get activeServerId => _activeServerId;

  /// Highest accepted structural order revision for the current daemon.
  int? get confirmedOrderRevision => _confirmedOrderRevision;

  /// Highest accepted state revision (structural + active/metadata) for the
  /// current daemon.
  int? get confirmedStateRevision => _confirmedStateRevision;

  /// Whether any optimistic layout intent is awaiting server settlement.
  bool get hasPendingIntents => _pendingOps.isNotEmpty;

  /// Whether revision-based stale-frame filtering is active.
  bool get hasRevisionTracking =>
      _confirmedOrderRevision != null || _confirmedStateRevision != null;

  /// Accepts or rejects a frame from [serverId] opened at [connectionEpoch].
  ///
  /// Transitions cleanly to a newer daemon incarnation while rejecting late
  /// frames from superseded or older-epoch daemons, including unversioned
  /// helpers that do not report a `serverId`.
  bool acceptServerIncarnation({String? serverId, int? connectionEpoch}) {
    final trimmed = serverId?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      if (connectionEpoch != null &&
          _activeServerEpoch > 0 &&
          connectionEpoch < _activeServerEpoch) {
        return false;
      }
      if (connectionEpoch != null && connectionEpoch > _activeServerEpoch) {
        if (_activeServerId != null) {
          _recordRetiredServerId(_activeServerId!);
          _activeServerId = null;
        }
        _activeServerEpoch = connectionEpoch;
        _confirmedOrderRevision = null;
        _confirmedStateRevision = null;
        _retiredRequestIds.clear();
        _retiredRequestIdSet.clear();
      }
      return true;
    }
    if (_retiredServerIdSet.contains(trimmed)) {
      return false;
    }
    final active = _activeServerId;
    if (active == null) {
      if (connectionEpoch != null &&
          _activeServerEpoch > 0 &&
          connectionEpoch < _activeServerEpoch) {
        return false;
      }
      _activeServerId = trimmed;
      _activeServerEpoch = connectionEpoch ?? _activeServerEpoch;
      return true;
    }
    if (active == trimmed) {
      if (connectionEpoch != null && connectionEpoch > _activeServerEpoch) {
        _activeServerEpoch = connectionEpoch;
      }
      return true;
    }
    if (connectionEpoch != null &&
        _activeServerEpoch > 0 &&
        connectionEpoch < _activeServerEpoch) {
      return false;
    }
    _recordRetiredServerId(active);
    _activeServerId = trimmed;
    _activeServerEpoch = connectionEpoch ?? _activeServerEpoch;
    _confirmedOrderRevision = null;
    _confirmedStateRevision = null;
    _retiredRequestIds.clear();
    _retiredRequestIdSet.clear();
    return true;
  }

  /// Resets revision state for a freshly connected or restarted daemon that
  /// does not report a `serverId`.
  void resetForNewIncarnation({
    int? connectionEpoch,
    bool clearPending = false,
  }) {
    if (connectionEpoch != null && connectionEpoch > _activeServerEpoch) {
      _activeServerEpoch = connectionEpoch;
    }
    _confirmedOrderRevision = null;
    _confirmedStateRevision = null;
    _retiredRequestIds.clear();
    _retiredRequestIdSet.clear();
    if (clearPending) {
      _pendingOps.clear();
      _recomputeDisplayed();
    }
  }

  /// Clears all cached layout state when a session or server runtime resets.
  void resetAll() {
    _confirmedWindows = null;
    _activeServerId = null;
    _activeServerEpoch = 0;
    _confirmedOrderRevision = null;
    _confirmedStateRevision = null;
    _pendingOps.clear();
    _retiredRequestIds.clear();
    _retiredRequestIdSet.clear();
    _retiredServerIds.clear();
    _retiredServerIdSet.clear();
    _displayedWindows = null;
  }

  /// Replaces cached windows directly for demo or unversioned flows.
  void replaceUnversioned(List<TmuxWindow> windows) {
    _confirmedWindows = List<TmuxWindow>.unmodifiable(windows);
    _recomputeDisplayed();
  }

  /// Applies an authoritative window list (`window_list`,
  /// `active_window_changed`, or `list_windows` response).
  /// An accepted companion broadcast can be ignored. Only incorporated
  /// frames confirm the status of their windows, even if unchanged.
  ({
    bool accepted,
    bool incorporated,
    bool changed,
    List<TmuxWindow>? displayed,
  })
  applyConfirmedWindowList(
    List<TmuxWindow> incoming, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    String? appliedRequestId,
  }) {
    if (!acceptServerIncarnation(
      serverId: serverId,
      connectionEpoch: connectionEpoch,
    )) {
      return (
        accepted: false,
        incorporated: false,
        changed: false,
        displayed: _displayedWindows,
      );
    }
    if (orderRevision != null &&
        _confirmedOrderRevision != null &&
        orderRevision < _confirmedOrderRevision!) {
      return (
        accepted: false,
        incorporated: false,
        changed: false,
        displayed: _displayedWindows,
      );
    }
    if ((orderRevision == null ||
            _confirmedOrderRevision == null ||
            orderRevision == _confirmedOrderRevision) &&
        stateRevision != null &&
        _confirmedStateRevision != null &&
        stateRevision < _confirmedStateRevision!) {
      return (
        accepted: false,
        incorporated: false,
        changed: false,
        displayed: _displayedWindows,
      );
    }

    final trimmedRequestId = appliedRequestId?.trim();
    if (trimmedRequestId != null && trimmedRequestId.isNotEmpty) {
      for (final op in _pendingOps) {
        if (op.intent.requestId == trimmedRequestId) {
          op.broadcastIncorporated = true;
        }
      }
      // If an ACK already installed this exact revision, ignore the delayed
      // companion broadcast so it cannot revert fresher same-revision metadata
      // (such as a newer title or active window switch).
      if (_retiredRequestIdSet.contains(trimmedRequestId) &&
          orderRevision != null &&
          orderRevision == _confirmedOrderRevision) {
        return (
          accepted: true,
          incorporated: false,
          changed: false,
          displayed: _displayedWindows,
        );
      }
    }

    final previousDisplayed = _displayedWindows;
    final orderAdvanced =
        orderRevision != null &&
        (_confirmedOrderRevision == null ||
            orderRevision > _confirmedOrderRevision!);
    _confirmedWindows = incoming.isEmpty
        ? const <TmuxWindow>[]
        : applyTmuxWindowChangeEvent(
            _confirmedWindows ?? const <TmuxWindow>[],
            TmuxWindowListEvent(incoming),
          );
    if (orderRevision != null) {
      _confirmedOrderRevision = orderRevision;
    }
    if (stateRevision != null) {
      if (orderAdvanced ||
          _confirmedStateRevision == null ||
          stateRevision > _confirmedStateRevision!) {
        _confirmedStateRevision = stateRevision;
      }
    } else if (orderAdvanced) {
      _confirmedStateRevision = null;
    }
    _recomputeDisplayed();
    return (
      accepted: true,
      incorporated: true,
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  /// Applies a single-window snapshot (`window_updated` or `window_added`).
  ///
  /// In revision-aware mode (or while layout intents are pending), a
  /// single-window frame never resurrects, repins, or repositions a row.
  ({
    bool accepted,
    bool changed,
    bool needsReload,
    bool useListEvent,
    List<TmuxWindow>? displayed,
  })
  applyWindowSnapshot(
    TmuxWindow incoming, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
    bool isAdd = false,
  }) {
    if (!acceptServerIncarnation(
      serverId: serverId,
      connectionEpoch: connectionEpoch,
    )) {
      return (
        accepted: false,
        changed: false,
        needsReload: false,
        useListEvent: true,
        displayed: _displayedWindows,
      );
    }
    final revisionAware =
        _confirmedOrderRevision != null ||
        _confirmedStateRevision != null ||
        orderRevision != null ||
        stateRevision != null ||
        _pendingOps.isNotEmpty;
    if (!revisionAware) {
      final previousDisplayed = _displayedWindows;
      _confirmedWindows = applyTmuxWindowChangeEvent(
        _confirmedWindows ?? const <TmuxWindow>[],
        TmuxWindowSnapshotEvent(incoming),
      );
      _recomputeDisplayed();
      return (
        accepted: true,
        changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
        needsReload: false,
        useListEvent: false,
        displayed: _displayedWindows,
      );
    }

    if (orderRevision != null &&
        _confirmedOrderRevision != null &&
        orderRevision < _confirmedOrderRevision!) {
      return (
        accepted: false,
        changed: false,
        needsReload: false,
        useListEvent: true,
        displayed: _displayedWindows,
      );
    }

    final hasNewerRevision =
        orderRevision != null &&
        _confirmedOrderRevision != null &&
        orderRevision > _confirmedOrderRevision!;
    if (!hasNewerRevision &&
        stateRevision != null &&
        _confirmedStateRevision != null &&
        stateRevision < _confirmedStateRevision!) {
      return (
        accepted: false,
        changed: false,
        needsReload: false,
        useListEvent: true,
        displayed: _displayedWindows,
      );
    }
    final confirmed = _confirmedWindows;
    if (confirmed == null) {
      return (
        accepted: false,
        changed: false,
        needsReload: !isAdd,
        useListEvent: true,
        displayed: _displayedWindows,
      );
    }

    final incomingId = incoming.id?.trim();
    final existingIndex = incomingId == null || incomingId.isEmpty
        ? -1
        : confirmed.indexWhere((window) => window.id == incomingId);
    if (existingIndex < 0) {
      // Never resurrect a closed row or fabricate an index from a single-row
      // snapshot; `window_added` is immediately followed by `window_list`.
      return (
        accepted: false,
        changed: false,
        needsReload: !isAdd,
        useListEvent: true,
        displayed: _displayedWindows,
      );
    }

    final existing = confirmed[existingIndex];
    // Preserve structural fields (`index`, `isPinned`) from confirmed state;
    // take only metadata and active-window updates from the single-row frame.
    final structuralSafe = incoming.copyWith(
      index: existing.index,
      isPinned: existing.isPinned,
    );
    final updatedConfirmed = applyTmuxWindowChangeEvent(
      confirmed,
      TmuxWindowSnapshotEvent(structuralSafe),
    );
    final previousDisplayed = _displayedWindows;
    _confirmedWindows = updatedConfirmed;
    if (!hasNewerRevision &&
        stateRevision != null &&
        (_confirmedStateRevision == null ||
            stateRevision > _confirmedStateRevision!)) {
      _confirmedStateRevision = stateRevision;
    }
    _recomputeDisplayed();
    return (
      accepted: true,
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      needsReload: hasNewerRevision && !isAdd,
      useListEvent: true,
      displayed: _displayedWindows,
    );
  }

  /// Records a new local optimistic intent and immediately projects it.
  ({bool changed, List<TmuxWindow>? displayed}) enqueueIntent(
    MonkeyMuxLayoutIntent intent,
  ) {
    final previousDisplayed = _displayedWindows;
    _pendingOps.add(_PendingLayoutOperation(intent));
    _recomputeDisplayed();
    return (
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  /// Retires [requestId] after a successful server ACK.
  ///
  /// Installs [ackWindows] only when it advances [_confirmedOrderRevision] (or
  /// seeds an empty cache), so an equal-revision or superseded ACK never
  /// overwrites fresher titles, active state, or remote structural moves.
  ({bool changed, List<TmuxWindow>? displayed}) settleIntentSuccess(
    String requestId,
    List<TmuxWindow> ackWindows, {
    String? serverId,
    int? connectionEpoch,
    int? orderRevision,
    int? stateRevision,
  }) {
    final previousDisplayed = _displayedWindows;
    _pendingOps.removeWhere((op) => op.intent.requestId == requestId);
    _recordRetiredRequestId(requestId);

    if (!acceptServerIncarnation(
      serverId: serverId,
      connectionEpoch: connectionEpoch,
    )) {
      _recomputeDisplayed();
      return (
        changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
        displayed: _displayedWindows,
      );
    }

    final shouldInstallAck =
        _confirmedWindows == null ||
        (orderRevision != null &&
            (_confirmedOrderRevision == null ||
                orderRevision > _confirmedOrderRevision!)) ||
        (orderRevision == null && _confirmedOrderRevision == null);
    if (shouldInstallAck && ackWindows.isNotEmpty) {
      _confirmedWindows = applyTmuxWindowChangeEvent(
        _confirmedWindows ?? const <TmuxWindow>[],
        TmuxWindowListEvent(ackWindows),
      );
      if (orderRevision != null) {
        _confirmedOrderRevision = orderRevision;
      }
      if (stateRevision != null) {
        _confirmedStateRevision = stateRevision;
      } else if (orderRevision != null) {
        _confirmedStateRevision = null;
      }
    }
    _recomputeDisplayed();
    return (
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  /// Rolls back only the definitively rejected [requestId], rebasing later
  /// queued intents onto [_confirmedWindows].
  ({bool changed, List<TmuxWindow>? displayed}) settleIntentDefinitiveError(
    String requestId,
  ) {
    final previousDisplayed = _displayedWindows;
    _pendingOps.removeWhere((op) => op.intent.requestId == requestId);
    _recomputeDisplayed();
    return (
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  /// Drops all unconfirmed intents after a timeout or disconnect whose server
  /// outcome is unknown; callers should trigger a full window reload.
  ({bool changed, List<TmuxWindow>? displayed}) settleUnknownTransportError() {
    final previousDisplayed = _displayedWindows;
    _pendingOps.clear();
    _recomputeDisplayed();
    return (
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  /// Applies background agent-session metadata enrichment to confirmed windows
  /// without disturbing pending optimistic layout intents.
  ({bool changed, List<TmuxWindow>? displayed}) applyMetadataEnrichment(
    List<TmuxWindow> Function(List<TmuxWindow> confirmed) enrich,
  ) {
    final confirmed = _confirmedWindows;
    if (confirmed == null) {
      return (changed: false, displayed: _displayedWindows);
    }
    final previousDisplayed = _displayedWindows;
    _confirmedWindows = List<TmuxWindow>.unmodifiable(enrich(confirmed));
    _recomputeDisplayed();
    return (
      changed: !_sameWindowLists(previousDisplayed, _displayedWindows),
      displayed: _displayedWindows,
    );
  }

  void _recordRetiredRequestId(String requestId) {
    if (_retiredRequestIdSet.add(requestId)) {
      _retiredRequestIds.addLast(requestId);
      while (_retiredRequestIds.length > _maxRetiredRequestIds) {
        _retiredRequestIdSet.remove(_retiredRequestIds.removeFirst());
      }
    }
  }

  void _recordRetiredServerId(String serverId) {
    if (_retiredServerIdSet.add(serverId)) {
      _retiredServerIds.addLast(serverId);
      while (_retiredServerIds.length > _maxRetiredServerIds) {
        _retiredServerIdSet.remove(_retiredServerIds.removeFirst());
      }
    }
  }

  void _recomputeDisplayed() {
    final confirmed = _confirmedWindows;
    if (confirmed == null) {
      _displayedWindows = null;
      return;
    }
    final activeIntents = <MonkeyMuxLayoutIntent>[
      for (final op in _pendingOps)
        if (!op.broadcastIncorporated) op.intent,
    ];
    _displayedWindows = projectMonkeyMuxWindowLayout(confirmed, activeIntents);
  }

  static bool _sameWindowLists(List<TmuxWindow>? a, List<TmuxWindow>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return listEquals(a, b);
  }
}
