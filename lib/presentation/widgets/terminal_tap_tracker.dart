import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import 'monkey_terminal_view.dart';
import 'terminal_text_input_handler.dart';

/// Follows the taps that a terminal view leaves to its parent: one on a program
/// with mouse tracking is a click, and one on a shell prompt moves its cursor.
///
/// The second touch of a double tap is neither, so SelectionArea can select a
/// word with it.
class TerminalTapTracker {
  /// Creates a tracker for the terminal under [viewKey].
  TerminalTapTracker({
    required this.viewKey,
    required this.textInputController,
    required this.hasSelection,
  });

  /// The terminal that receives the taps.
  final GlobalKey<MonkeyTerminalViewState> viewKey;

  /// The terminal's text input, whose IME state a click makes stale.
  final TerminalTextInputHandlerController textInputController;

  /// Whether text is selected, so that a tap dismisses the selection rather
  /// than moving the shell's cursor in its prompt.
  final bool Function() hasSelection;

  PointerDownEvent? _tapDown;
  bool _tapHadSelection = false;
  PointerDownEvent? _doubleTapDown;
  PointerUpEvent? _lastTap;
  int? _doubleTapPointer;

  /// Follows a new pointer, unless it went down [onLink].
  void pointerDown(PointerDownEvent event, {required bool onLink}) {
    _doubleTapDown = null;
    if (event.kind == PointerDeviceKind.touch && !onLink) {
      final lastTap = _lastTap;
      if (lastTap != null &&
          event.timeStamp - lastTap.timeStamp <= kDoubleTapTimeout &&
          (event.position - lastTap.position).distance <= kDoubleTapSlop) {
        // Let SelectionArea handle text selection without also forwarding the
        // second tap as terminal mouse input.
        _doubleTapPointer = event.pointer;
        _lastTap = null;
      } else {
        _doubleTapDown = event;
      }
    }

    _tapDown = null;
    final view = viewKey.currentState;
    // A terminal that takes the tap itself (desktop) would see it twice.
    if (onLink ||
        _doubleTapPointer == event.pointer ||
        event.buttons != kPrimaryButton ||
        view == null ||
        !view.leavesTapToParent(event.kind) ||
        !((event.kind == PointerDeviceKind.touch &&
                view.shouldSendTerminalTapPointerInput) ||
            view.canMoveTerminalPromptCursor)) {
      return;
    }
    _tapDown = event;
    _tapHadSelection = hasSelection();
  }

  /// Drops a tap that turned into a drag.
  void pointerMove(PointerMoveEvent event) {
    if (_isDrag(_doubleTapDown, event)) {
      _doubleTapDown = null;
      _lastTap = null;
    }
    if (_isDrag(_tapDown, event)) _tapDown = null;
  }

  /// Completes a tap.
  void pointerUp(PointerUpEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      if (_doubleTapPointer == event.pointer) {
        _doubleTapPointer = null;
      } else {
        _lastTap = _isTap(_doubleTapDown, event) ? event : null;
      }
      _doubleTapDown = null;
    }

    final down = _tapDown;
    if (down?.pointer != event.pointer) return;
    _tapDown = null;
    final view = viewKey.currentState;
    if (!_isTap(down, event) || view == null) return;
    // The system selection owns mouse clicks, so only a touch tap is a click
    // for mouse tracking.
    if (event.kind == PointerDeviceKind.touch &&
        view.sendTerminalPrimaryTap(event.position)) {
      // A clicked TUI such as Claude Code moves its own cursor, so the IME's
      // copy of the text before the cursor no longer applies; later edits and
      // suggestions would otherwise replace the wrong characters.
      textInputController.resetImeForExternalCursorMove();
    } else if (!_tapHadSelection) {
      // Without mouse tracking, a tap on a shell prompt's input moves the
      // shell's cursor there when the prompt asked for it (OSC 133). The view
      // resets the IME for it, as for a click.
      view.moveTerminalPromptCursor(event.position);
    }
  }

  /// Forgets a pointer that opened a link when it went up.
  void linkOpened(PointerUpEvent event) {
    if (_tapDown?.pointer == event.pointer) _tapDown = null;
    _lastTap = null;
  }

  /// Forgets a canceled pointer.
  void pointerCancel(PointerCancelEvent event) {
    if (_doubleTapDown?.pointer == event.pointer) _doubleTapDown = null;
    if (_doubleTapPointer == event.pointer) _doubleTapPointer = null;
    if (_tapDown?.pointer == event.pointer) _tapDown = null;
  }

  static bool _isDrag(PointerDownEvent? down, PointerMoveEvent event) =>
      down != null &&
      down.pointer == event.pointer &&
      (event.position - down.position).distance > kTouchSlop;

  static bool _isTap(PointerDownEvent? down, PointerUpEvent event) =>
      down != null &&
      down.pointer == event.pointer &&
      event.timeStamp - down.timeStamp <= kLongPressTimeout &&
      (event.position - down.position).distance <= kTouchSlop;
}
