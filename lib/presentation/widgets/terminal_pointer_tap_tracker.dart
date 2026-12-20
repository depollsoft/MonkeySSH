import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import 'monkey_terminal_view.dart';
import 'terminal_text_input_handler.dart';

/// Resolves an interactive link or path target at a terminal pointer-down cell.
typedef TerminalPointerTargetResolver = String? Function(
  PointerDownEvent event,
  CellOffset offset,
  Offset localPosition,
);

/// Tracks pointer-level link/path taps, touch double-tap suppression, and
/// primary mouse/prompt-cursor taps for a [MonkeyTerminalView].
class TerminalPointerTapTracker {
  /// Creates a pointer tap tracker bound to a terminal view and input handler.
  TerminalPointerTapTracker({
    required GlobalKey<MonkeyTerminalViewState> terminalViewKey,
    required TerminalTextInputHandlerController textInputController,
    required bool Function() hasActiveSelection,
    required TerminalPointerTargetResolver resolveTarget,
    required ValueChanged<String> onOpenTarget,
    VoidCallback? onMissingTerminalView,
  }) : _terminalViewKey = terminalViewKey,
       _textInputController = textInputController,
       _hasActiveSelection = hasActiveSelection,
       _resolveTarget = resolveTarget,
       _onOpenTarget = onOpenTarget,
       _onMissingTerminalView = onMissingTerminalView;

  final GlobalKey<MonkeyTerminalViewState> _terminalViewKey;
  final TerminalTextInputHandlerController _textInputController;
  final bool Function() _hasActiveSelection;
  final TerminalPointerTargetResolver _resolveTarget;
  final ValueChanged<String> _onOpenTarget;
  final VoidCallback? _onMissingTerminalView;

  String? _pendingTargetTap;
  int? _pendingTargetTapPointer;
  Offset? _pendingTargetTapDownPosition;
  Duration? _pendingTargetTapDownTimestamp;
  bool _targetTapOpenedByPointer = false;

  int? _pendingDoubleTapPointer;
  Offset? _pendingDoubleTapDownPosition;
  Duration? _pendingDoubleTapDownTimestamp;
  int? _doubleTapConsumedPointer;
  Offset? _lastTapPosition;
  Duration? _lastTapTimestamp;

  int? _pendingMouseTapPointer;
  Offset? _pendingMouseTapDownPosition;
  Duration? _pendingMouseTapDownTimestamp;
  // A selection the tap found, which the tap dismisses rather than moving the
  // shell's cursor in its prompt.
  bool _pendingMouseTapHadSelection = false;

  /// The target resolved on the most recent pointer down, if still pending.
  String? get pendingTarget => _pendingTargetTap;

  /// Opens a link for the terminal's own tap recognizer, unless the pointer
  /// listener already opened a target for the same touch. The two can resolve
  /// different targets (the listener also looks at neighbouring cells), so the
  /// check does not compare them.
  void handleGestureLinkTap(String target) {
    if (_targetTapOpenedByPointer) {
      _targetTapOpenedByPointer = false;
      return;
    }
    _clearPendingTargetTap();
    _onOpenTarget(target);
  }

  /// Processes a pointer-down event on the terminal listener.
  void handlePointerDown(PointerDownEvent event) {
    _handleTargetPointerDown(event);
    _handleDoubleTapPointerDown(
      event,
      allowDoubleTap: _pendingTargetTap == null,
    );
    _handleMouseTapPointerDown(
      event,
      allowTap:
          _pendingTargetTap == null &&
          _doubleTapConsumedPointer != event.pointer,
    );
  }

  /// Processes a pointer-move event on the terminal listener.
  void handlePointerMove(PointerMoveEvent event) {
    _handleTargetPointerMove(event);
    _handleDoubleTapPointerMove(event);
    _handleMouseTapPointerMove(event);
  }

  /// Processes a pointer-up event on the terminal listener.
  void handlePointerUp(PointerUpEvent event) {
    if (!_handleTargetPointerUp(event)) {
      _handleDoubleTapPointerUp(event);
      _handleMouseTapPointerUp(event);
    } else {
      _clearPendingMouseTap(event.pointer);
      _clearLastTap();
    }
  }

  /// Processes a pointer-cancel event on the terminal listener.
  void handlePointerCancel(PointerCancelEvent event) {
    if (_pendingTargetTapPointer == event.pointer) {
      _clearPendingTargetTap();
    }
    _handleDoubleTapPointerCancel(event);
    _clearPendingMouseTap(event.pointer);
  }

  void _handleTargetPointerDown(PointerDownEvent event) {
    _clearPendingTargetTap();
    _targetTapOpenedByPointer = false;
    final terminalViewState = _terminalViewKey.currentState;
    if (terminalViewState == null) {
      _onMissingTerminalView?.call();
      return;
    }
    final localPosition = terminalViewState.renderTerminal.globalToLocal(
      event.position,
    );
    final offset = terminalViewState.renderTerminal.getCellOffset(
      localPosition,
    );
    final target = _resolveTarget(event, offset, localPosition);
    if (target == null) {
      return;
    }
    _pendingTargetTap = target;
    _pendingTargetTapPointer = event.pointer;
    _pendingTargetTapDownPosition = event.position;
    _pendingTargetTapDownTimestamp = event.timeStamp;
  }

  void _handleTargetPointerMove(PointerMoveEvent event) {
    if (_pendingTargetTapPointer != event.pointer) {
      return;
    }
    final downPosition = _pendingTargetTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTargetTap();
    }
  }

  bool _handleTargetPointerUp(PointerUpEvent event) {
    if (event.kind != PointerDeviceKind.touch) {
      return false;
    }

    final pendingTarget = _pendingTargetTap;
    final downPosition = _pendingTargetTapDownPosition;
    final downTimestamp = _pendingTargetTapDownTimestamp;
    if (pendingTarget == null ||
        _pendingTargetTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingTargetTap();
      return pendingTarget != null;
    }

    _clearPendingTargetTap();
    // The recognizer's tap up, if it comes, arrives in this same pointer-up
    // dispatch; the next pointer down clears the flag in case no frame does.
    _targetTapOpenedByPointer = true;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _targetTapOpenedByPointer = false,
    );
    _onOpenTarget(pendingTarget);
    return true;
  }

  void _clearPendingTargetTap() {
    _pendingTargetTap = null;
    _pendingTargetTapPointer = null;
    _pendingTargetTapDownPosition = null;
    _pendingTargetTapDownTimestamp = null;
  }

  void _handleMouseTapPointerDown(
    PointerDownEvent event, {
    required bool allowTap,
  }) {
    _clearPendingMouseTap();
    final terminalViewState = _terminalViewKey.currentState;
    // A terminal that takes the tap itself (desktop) would see it twice.
    if (!allowTap ||
        event.buttons != kPrimaryButton ||
        terminalViewState == null ||
        !terminalViewState.leavesTapToParent(event.kind) ||
        !((event.kind == PointerDeviceKind.touch &&
                terminalViewState.shouldSendTerminalTapPointerInput) ||
            terminalViewState.canMoveTerminalPromptCursor)) {
      return;
    }

    _pendingMouseTapPointer = event.pointer;
    _pendingMouseTapDownPosition = event.position;
    _pendingMouseTapDownTimestamp = event.timeStamp;
    _pendingMouseTapHadSelection = _hasActiveSelection();
  }

  void _handleMouseTapPointerMove(PointerMoveEvent event) {
    if (_pendingMouseTapPointer != event.pointer) {
      return;
    }
    final downPosition = _pendingMouseTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingMouseTap(event.pointer);
    }
  }

  void _handleMouseTapPointerUp(PointerUpEvent event) {
    if (_doubleTapConsumedPointer == event.pointer) {
      _clearPendingMouseTap(event.pointer);
      return;
    }

    final downPosition = _pendingMouseTapDownPosition;
    final downTimestamp = _pendingMouseTapDownTimestamp;
    if (_pendingMouseTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingMouseTap(event.pointer);
      return;
    }

    final hadSelection = _pendingMouseTapHadSelection;
    _clearPendingMouseTap(event.pointer);
    final terminalViewState = _terminalViewKey.currentState;
    if (terminalViewState == null) {
      return;
    }
    // The system selection owns mouse clicks, so only a touch tap is a click
    // for mouse tracking.
    if (event.kind == PointerDeviceKind.touch &&
        terminalViewState.sendTerminalPrimaryTap(event.position)) {
      // A clicked TUI such as Claude Code moves its own cursor, so the IME's
      // copy of the text before the cursor no longer applies; later edits and
      // suggestions would otherwise replace the wrong characters.
      _textInputController.resetImeForExternalCursorMove();
    } else if (!hadSelection) {
      // Without mouse tracking, a tap on a shell prompt's input moves the
      // shell's cursor there when the prompt asked for it (OSC 133). The view
      // resets the IME for it, as for a click.
      terminalViewState.moveTerminalPromptCursor(event.position);
    }
  }

  void _clearPendingMouseTap([int? pointer]) {
    if (pointer != null && _pendingMouseTapPointer != pointer) {
      return;
    }
    _pendingMouseTapPointer = null;
    _pendingMouseTapDownPosition = null;
    _pendingMouseTapDownTimestamp = null;
    _pendingMouseTapHadSelection = false;
  }

  void _handleDoubleTapPointerDown(
    PointerDownEvent event, {
    required bool allowDoubleTap,
  }) {
    if (event.kind != PointerDeviceKind.touch || !allowDoubleTap) {
      _clearPendingDoubleTap();
      return;
    }

    final lastTapPosition = _lastTapPosition;
    final lastTapTimestamp = _lastTapTimestamp;
    final isDoubleTap =
        lastTapPosition != null &&
        lastTapTimestamp != null &&
        event.timeStamp - lastTapTimestamp <= kDoubleTapTimeout &&
        (event.position - lastTapPosition).distance <= kDoubleTapSlop;

    if (isDoubleTap) {
      // Let SelectionArea handle text selection without also forwarding the
      // second tap as terminal mouse input.
      _doubleTapConsumedPointer = event.pointer;
      _clearPendingDoubleTap();
      _clearLastTap();
      return;
    }

    _pendingDoubleTapPointer = event.pointer;
    _pendingDoubleTapDownPosition = event.position;
    _pendingDoubleTapDownTimestamp = event.timeStamp;
  }

  void _handleDoubleTapPointerMove(PointerMoveEvent event) {
    if (_pendingDoubleTapPointer != event.pointer) {
      return;
    }
    final downPosition = _pendingDoubleTapDownPosition;
    if (downPosition != null &&
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingDoubleTap();
      _clearLastTap();
    }
  }

  void _handleDoubleTapPointerUp(PointerUpEvent event) {
    if (event.kind != PointerDeviceKind.touch) {
      return;
    }
    if (_doubleTapConsumedPointer == event.pointer) {
      _doubleTapConsumedPointer = null;
      _clearPendingDoubleTap();
      return;
    }

    final downPosition = _pendingDoubleTapDownPosition;
    final downTimestamp = _pendingDoubleTapDownTimestamp;
    if (_pendingDoubleTapPointer != event.pointer ||
        downPosition == null ||
        downTimestamp == null ||
        event.timeStamp - downTimestamp > kLongPressTimeout ||
        (event.position - downPosition).distance > kTouchSlop) {
      _clearPendingDoubleTap();
      _clearLastTap();
      return;
    }

    _lastTapPosition = event.position;
    _lastTapTimestamp = event.timeStamp;
    _clearPendingDoubleTap();
  }

  void _handleDoubleTapPointerCancel(PointerCancelEvent event) {
    if (_pendingDoubleTapPointer == event.pointer) {
      _clearPendingDoubleTap();
    }
    if (_doubleTapConsumedPointer == event.pointer) {
      _doubleTapConsumedPointer = null;
    }
  }

  void _clearPendingDoubleTap() {
    _pendingDoubleTapPointer = null;
    _pendingDoubleTapDownPosition = null;
    _pendingDoubleTapDownTimestamp = null;
  }

  void _clearLastTap() {
    _lastTapPosition = null;
    _lastTapTimestamp = null;
  }
}
