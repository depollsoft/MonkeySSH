import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/tmux_state.dart';
import '../../domain/services/monkeymux_window_layout.dart';
import '../../domain/services/remote_multiplexer_service.dart';
import '../../domain/services/ssh_service.dart';
import 'keyboard_list_navigation.dart';
import 'mux_window_layout_controls.dart';

/// Manages MonkeyMux window layout state (support listenable, Arrange mode,
/// inline layout errors, pin/move/reorder commands, and post-layout row focus)
/// shared by the expandable bar and the navigator sheet.
class MuxWindowLayoutController {
  /// Creates a layout controller bound to its host widget's state callbacks.
  MuxWindowLayoutController({
    required SshSession Function() session,
    required String Function() tmuxSessionName,
    required RemoteMultiplexerWindowLayoutService? Function() layoutService,
    required List<TmuxWindow>? Function() currentWindows,
    required GlobalKey<KeyboardListNavigationState> keyboardListKey,
    required bool Function(FocusNode node, String stableKey)
    matchesRowFocusNode,
    required bool Function() isMounted,
    required void Function(VoidCallback fn) setState,
    VoidCallback? onBeforeEnterArrange,
    ValueChanged<bool>? onArrangingChanged,
  }) : _session = session,
       _tmuxSessionName = tmuxSessionName,
       _layoutService = layoutService,
       _currentWindows = currentWindows,
       _keyboardListKey = keyboardListKey,
       _matchesRowFocusNode = matchesRowFocusNode,
       _isMounted = isMounted,
       _setState = setState,
       _onBeforeEnterArrange = onBeforeEnterArrange,
       _onArrangingChanged = onArrangingChanged;

  final SshSession Function() _session;
  final String Function() _tmuxSessionName;
  final RemoteMultiplexerWindowLayoutService? Function() _layoutService;
  final List<TmuxWindow>? Function() _currentWindows;
  final GlobalKey<KeyboardListNavigationState> _keyboardListKey;
  final bool Function(FocusNode node, String stableKey) _matchesRowFocusNode;
  final bool Function() _isMounted;
  final void Function(VoidCallback fn) _setState;
  final VoidCallback? _onBeforeEnterArrange;
  final ValueChanged<bool>? _onArrangingChanged;

  /// Coordinates drag snapshots and drops within pinned/unpinned partitions.
  final MuxPartitionReorderCoordinator reorderCoordinator =
      MuxPartitionReorderCoordinator();

  ValueListenable<bool>? _layoutSupportListenable;
  bool _supportsWindowLayout = false;
  bool _arranging = false;
  String? _layoutError;
  Timer? _layoutErrorTimer;

  /// Whether the active multiplexer reports support for window layout edits.
  bool get supportsWindowLayout => _supportsWindowLayout;

  /// Whether layout mutations are currently supported and available.
  bool get canEditLayout => _supportsWindowLayout && _layoutService() != null;

  /// Whether inline Arrange mode can be entered for the current window list.
  bool get canArrangeWindows =>
      canEditLayout && (_currentWindows()?.length ?? 0) >= 2;

  /// Whether Arrange mode is currently active.
  bool get arranging => _arranging;

  /// Transient layout error banner text, or `null` when none is active.
  String? get layoutError => _layoutError;

  /// Binds (or rebinds) the layout-support listenable for the current session.
  ///
  /// When [initialArranging] is `true` (used from `initState`), enters Arrange
  /// mode immediately if layout editing is supported and the window list is not
  /// yet known to have fewer than two windows.
  ///
  /// When called during `didUpdateWidget` and layout support disappears while
  /// Arrange mode is active, Arrange mode is cleared immediately and
  /// `onArrangingChanged(false)` is dispatched in a post-frame callback.
  void bindSupportListenable({bool initialArranging = false}) {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    final next = _layoutService()?.windowLayoutSupportListenable(
      _session(),
      _tmuxSessionName(),
    );
    _layoutSupportListenable = next;
    _supportsWindowLayout = next?.value ?? false;
    next?.addListener(_handleLayoutSupportChanged);
    if (initialArranging) {
      final windows = _currentWindows();
      _arranging = canEditLayout && (windows == null || windows.length >= 2);
      return;
    }
    if (!_supportsWindowLayout && _arranging) {
      _arranging = false;
      reorderCoordinator.reset();
      final onArrangingChanged = _onArrangingChanged;
      if (onArrangingChanged != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_isMounted()) {
            onArrangingChanged(false);
          }
        });
      }
    }
  }

  void _handleLayoutSupportChanged() {
    if (!_isMounted()) return;
    final nextSupported = _layoutSupportListenable?.value ?? false;
    if (nextSupported == _supportsWindowLayout) return;
    final exitingArrange = !nextSupported && _arranging;
    _setState(() {
      _supportsWindowLayout = nextSupported;
      if (!nextSupported) {
        _arranging = false;
        reorderCoordinator.reset();
      }
    });
    if (exitingArrange) {
      _onArrangingChanged?.call(false);
    }
  }

  /// Exits Arrange mode, returning whether Arrange mode had been active.
  bool exitArrangeMode() {
    if (!_arranging) return false;
    _setState(() {
      _arranging = false;
      reorderCoordinator.reset();
    });
    _onArrangingChanged?.call(false);
    return true;
  }

  /// Clears Arrange mode and drag state without calling `setState` or
  /// `onArrangingChanged`, returning whether Arrange mode had been active.
  ///
  /// Use this when folding Arrange reset into a broader `setState` or
  /// `didUpdateWidget` transition.
  bool clearArrangeState() {
    final wasArranging = _arranging;
    _arranging = false;
    reorderCoordinator.reset();
    return wasArranging;
  }

  /// Clears Arrange mode without calling `setState` or `onArrangingChanged`
  /// when fewer than two windows remain, returning whether Arrange mode exited.
  bool clearArrangeIfTooFewWindows(int windowCount) {
    if (!_arranging || windowCount >= 2) return false;
    _arranging = false;
    reorderCoordinator.reset();
    return true;
  }

  /// Toggles Arrange mode, running `onBeforeEnterArrange` when entering.
  void toggleArrangeMode() {
    final entering = !_arranging;
    if (entering && !canArrangeWindows) return;
    if (entering) {
      _onBeforeEnterArrange?.call();
    }
    _setState(() {
      _arranging = entering;
      if (!entering) {
        reorderCoordinator.reset();
      }
    });
    _onArrangingChanged?.call(entering);
  }

  /// Displays a transient layout error message for three seconds.
  void showLayoutError(String message) {
    _layoutErrorTimer?.cancel();
    if (!_isMounted()) return;
    _setState(() => _layoutError = message);
    _layoutErrorTimer = Timer(const Duration(seconds: 3), () {
      if (!_isMounted()) return;
      _setState(() => _layoutError = null);
    });
  }

  void _restoreRowFocusAfterLayout(String stableKey) {
    if (!(_keyboardListKey.currentState?.hasFocusedRow ?? false)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_isMounted()) return;
      _keyboardListKey.currentState?.focusRowWhere(
        (node) => _matchesRowFocusNode(node, stableKey),
      );
    });
  }

  /// Pins or unpins [window] via the active layout service.
  Future<void> togglePinWindow(TmuxWindow window) async {
    final layoutService = _layoutService();
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.pinWindow(
        _session(),
        _tmuxSessionName(),
        windowId: windowId,
        pinned: !window.isPinned,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      showLayoutError(error.message);
    } on Object {
      showLayoutError('Could not update window order.');
    }
  }

  /// Moves [window] by [delta] (-1 earlier, +1 later) within its partition.
  Future<void> moveWindowAdjacent(
    TmuxWindow window, {
    required int delta,
  }) async {
    final layoutService = _layoutService();
    final windows = _currentWindows();
    final windowId = window.id?.trim();
    if (layoutService == null ||
        !_supportsWindowLayout ||
        windows == null ||
        windowId == null ||
        windowId.isEmpty) {
      return;
    }
    final target = resolveAdjacentMoveTarget(windows, windowId, delta: delta);
    if (target == null) return;
    unawaited(HapticFeedback.selectionClick());
    _restoreRowFocusAfterLayout(window.stableKey);
    try {
      await layoutService.moveWindow(
        _session(),
        _tmuxSessionName(),
        windowId: windowId,
        expectedPinned: target.expectedPinned,
        beforeWindowId: target.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      showLayoutError(error.message);
    } on Object {
      showLayoutError('Could not update window order.');
    }
  }

  /// Commits a drag-reorder drop inside a pinned or unpinned [partition].
  Future<void> handlePartitionReorder(
    List<TmuxWindow> partition, {
    required bool isPinned,
    required int oldIndex,
    required int newIndex,
  }) async {
    final layoutService = _layoutService();
    if (layoutService == null || !_supportsWindowLayout) {
      reorderCoordinator.reset();
      return;
    }
    final drop = reorderCoordinator.resolveDrop(
      partition,
      isPinned: isPinned,
      oldIndex: oldIndex,
      newIndex: newIndex,
    );
    if (drop.anchorVanished) {
      showLayoutError('Destination window closed.');
      return;
    }
    if (drop.partitionChanged) {
      showLayoutError('Window order changed on another device.');
      return;
    }
    if (!drop.shouldApply || drop.windowId == null) return;
    try {
      await layoutService.moveWindow(
        _session(),
        _tmuxSessionName(),
        windowId: drop.windowId!,
        expectedPinned: isPinned,
        beforeWindowId: drop.beforeWindowId,
      );
    } on MonkeyMuxWindowLayoutException catch (error) {
      showLayoutError(error.message);
    } on Object {
      showLayoutError('Could not update window order.');
    }
  }

  /// Releases listeners and cancels any pending error clear timer.
  void dispose() {
    _layoutSupportListenable?.removeListener(_handleLayoutSupportChanged);
    _layoutSupportListenable = null;
    _layoutErrorTimer?.cancel();
    _layoutErrorTimer = null;
  }
}
