import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:material_ui/material_ui.dart';

/// Callbacks for a control whose menu opens on press-and-hold or an upward
/// swipe and selects where the pointer lifts.
class DragMenuGesture {
  /// Creates callbacks for a press-and-hold or swipe-up menu gesture.
  const DragMenuGesture({
    required this.onOpen,
    required this.onMove,
    required this.onRelease,
    required this.onCancel,
  });

  /// Opens the menu with the pointer at a global position.
  final ValueChanged<Offset> onOpen;

  /// Tracks the pointer while the menu is open.
  final ValueChanged<Offset> onMove;

  /// Chooses from the menu where the pointer lifted.
  final ValueChanged<Offset> onRelease;

  /// Closes the menu without choosing.
  final VoidCallback onCancel;
}

/// Opens a control's menu on press-and-hold, or as soon as the pointer swipes
/// up past the touch slop, then tracks the pointer until it lifts.
///
/// Both recognizers share the control's gesture arena with its tap: moving
/// upward hands the pointer to the vertical drag, holding still hands it to
/// the long press, and a quick lift is still a tap.
class DragMenuGestureDetector extends StatefulWidget {
  /// Creates a detector that drives [gesture] around [child].
  ///
  /// Passing a `null` [gesture] keeps the widget tree shape intact while
  /// leaving all long-press and vertical-drag recognizers unregistered.
  const DragMenuGestureDetector({
    required this.gesture,
    required this.child,
    this.onOpened,
    this.excludeFromSemantics = false,
    super.key,
  });

  /// Menu lifecycle callbacks, or `null` when the menu is disabled.
  final DragMenuGesture? gesture;

  /// The control that triggers the menu.
  final Widget child;

  /// Lets the control reset its own tap state once the gesture became a menu.
  final VoidCallback? onOpened;

  /// Whether to exclude the underlying [GestureDetector] from semantics.
  ///
  /// Set this when the owning control provides its own [Semantics] long-press
  /// or custom actions.
  final bool excludeFromSemantics;

  @override
  State<DragMenuGestureDetector> createState() =>
      _DragMenuGestureDetectorState();
}

enum _DragMenuOpenedBy { longPress, swipe }

class _DragMenuGestureDetectorState extends State<DragMenuGestureDetector> {
  _DragMenuOpenedBy? _openedBy;
  int? _activePointer;
  Offset? _swipeOrigin;
  Offset? _swipePosition;

  @override
  void didUpdateWidget(covariant DragMenuGestureDetector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.gesture == null && oldWidget.gesture != null) {
      _openedBy = null;
      _activePointer = null;
      _swipeOrigin = null;
      _swipePosition = null;
    }
  }

  void _open(_DragMenuOpenedBy source, Offset globalPosition) {
    final gesture = widget.gesture;
    if (gesture == null) {
      return;
    }
    _openedBy = source;
    widget.onOpened?.call();
    gesture.onOpen(globalPosition);
  }

  void _release(_DragMenuOpenedBy source, Offset globalPosition) {
    if (_openedBy != source) {
      return;
    }
    _openedBy = null;
    _activePointer = null;
    widget.gesture?.onRelease(globalPosition);
  }

  /// Each recognizer also reports a cancel when it loses the arena to the
  /// other, so only the one that opened the menu may close it.
  void _cancel(_DragMenuOpenedBy source) {
    if (_openedBy != source) {
      return;
    }
    _openedBy = null;
    _activePointer = null;
    widget.gesture?.onCancel();
  }

  void _startSwipe(DragStartDetails details) {
    final origin = _swipeOrigin ?? details.globalPosition;
    final delta = details.globalPosition - origin;
    // Only a mostly upward swipe opens the menu.
    if (delta.dy >= 0 || -delta.dy < delta.dx.abs()) {
      return;
    }
    _swipePosition = details.globalPosition;
    _open(_DragMenuOpenedBy.swipe, details.globalPosition);
  }

  void _updateSwipe(DragUpdateDetails details) {
    if (_openedBy != _DragMenuOpenedBy.swipe) {
      return;
    }
    _swipePosition = details.globalPosition;
    widget.gesture?.onMove(details.globalPosition);
  }

  bool _isPrimaryPointer(PointerDownEvent event) =>
      event.kind == PointerDeviceKind.touch ||
      event.kind == PointerDeviceKind.stylus ||
      (event.buttons & kPrimaryButton) != 0;

  @override
  Widget build(BuildContext context) {
    final active = widget.gesture != null;
    return Listener(
      onPointerDown: active
          ? (event) {
              if (_activePointer == null &&
                  _openedBy == null &&
                  _isPrimaryPointer(event)) {
                _activePointer = event.pointer;
              }
            }
          : null,
      // The listener sees raw pointer events before the recognizers do. An
      // accepted drag reports a pointer cancel as a drag end, which would
      // choose the row under the finger, and a drag end reports the last move
      // position rather than where the finger lifted, so the lift point comes
      // from here.
      onPointerUp: active
          ? (event) {
              if (_activePointer != null && event.pointer != _activePointer) {
                return;
              }
              if (_openedBy == _DragMenuOpenedBy.swipe) {
                _swipePosition = event.position;
              }
              if (_openedBy == null) {
                _activePointer = null;
              }
            }
          : null,
      onPointerCancel: active
          ? (event) {
              if (_activePointer != null && event.pointer != _activePointer) {
                return;
              }
              if (_openedBy case final source?) {
                _cancel(source);
              } else {
                _activePointer = null;
              }
            }
          : null,
      child: GestureDetector(
        excludeFromSemantics: widget.excludeFromSemantics,
        onLongPressStart: active
            ? (details) =>
                  _open(_DragMenuOpenedBy.longPress, details.globalPosition)
            : null,
        onLongPressMoveUpdate: active
            ? (details) {
                if (_openedBy == _DragMenuOpenedBy.longPress) {
                  widget.gesture?.onMove(details.globalPosition);
                }
              }
            : null,
        onLongPressEnd: active
            ? (details) =>
                  _release(_DragMenuOpenedBy.longPress, details.globalPosition)
            : null,
        onLongPressCancel: active
            ? () => _cancel(_DragMenuOpenedBy.longPress)
            : null,
        onVerticalDragDown: active
            ? (details) {
                _swipeOrigin = details.globalPosition;
                _swipePosition = null;
              }
            : null,
        onVerticalDragStart: active ? _startSwipe : null,
        onVerticalDragUpdate: active ? _updateSwipe : null,
        onVerticalDragEnd: active
            ? (_) {
                if (_swipePosition case final position?) {
                  _release(_DragMenuOpenedBy.swipe, position);
                }
              }
            : null,
        onVerticalDragCancel: active
            ? () => _cancel(_DragMenuOpenedBy.swipe)
            : null,
        child: widget.child,
      ),
    );
  }
}
