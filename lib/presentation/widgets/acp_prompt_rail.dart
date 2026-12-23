import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;

/// The user's messages in a chat as a strip of dots, one per message, that
/// scrubs through them.
///
/// Dragging along the strip names the message under the finger beside it and
/// ticks from one to the next; letting go jumps there. The drag may run on
/// past the strip's ends. A strip with more messages than it has room for
/// shows a window of them, with smaller dots where it goes on.
///
/// VoiceOver and the arrow keys step from message to message.
class AcpPromptRail extends StatefulWidget {
  /// Creates a strip of [count] dots.
  const AcpPromptRail({
    required this.count,
    required this.current,
    required this.labelAt,
    required this.onSelected,
    required this.onActiveChanged,
    required this.visible,
    this.capsule = false,
    this.dragOnly = false,
    this.dotInset,
    this.labelOnRight = false,
    super.key,
  }) : assert(count > 0, 'A strip needs at least one stop.'),
       assert(current >= 0 && current < count, 'current must be a stop.');

  /// How many messages the strip stands for.
  final int count;

  /// The message being read.
  final int current;

  /// The text that names a message.
  final String Function(int index) labelAt;

  /// Called with the message to jump to.
  final ValueChanged<int> onSelected;

  /// Called with whether the strip is in use, so its owner keeps it shown.
  final ValueChanged<bool> onActiveChanged;

  /// Whether the strip shows. It fades between the two.
  final bool visible;

  /// Whether the dots sit in a capsule like the vertical bar's keys, or
  /// directly on the page.
  final bool capsule;

  /// Whether only a drag moves the strip, leaving taps to what is below it.
  /// For a strip that reaches over the page's content.
  final bool dragOnly;

  /// The dots' distance from the right edge. They are centred without it.
  final double? dotInset;

  /// Whether the message's name shows to the right of the strip.
  final bool labelOnRight;

  /// The most the strip grows to, however many messages there are.
  static const double maxHeight = 160;

  /// The least height the strip keeps, which is a touch target's.
  static const double minHeight = 44;

  static const double _pitch = 8;
  static const double _endPadding = 10;

  /// How many dots a strip [height] tall shows.
  static int _capacityFor(double height) =>
      math.max(1, ((height - 2 * _endPadding) / _pitch).floor());

  /// The height of a strip of [count] dots given [available] room.
  static double heightFor(int count, double available) => math.max(
    minHeight,
    math.min(count, _capacityFor(math.min(available, maxHeight))) * _pitch +
        2 * _endPadding,
  );

  @override
  State<AcpPromptRail> createState() => _AcpPromptRailState();
}

/// Where a drag began, and how far the finger travels per message each way.
typedef _Scrub = ({
  int origin,
  double originY,
  double stepUp,
  double stepDown,
  int index,
});

class _AcpPromptRailState extends State<AcpPromptRail> {
  _Scrub? _scrub;
  int? _hovered;
  bool _focused = false;
  bool _active = false;

  // The first message in the strip's window.
  int _windowStart = 0;

  /// The message the strip points at: the one under the finger or the mouse,
  /// or else the one being read.
  int get _pointed =>
      (_scrub?.index ?? _hovered ?? widget.current).clamp(0, widget.count - 1);

  void _update(VoidCallback change) {
    setState(change);
    final active = _scrub != null || _hovered != null || _focused;
    if (active == _active) return;
    _active = active;
    widget.onActiveChanged(active);
  }

  /// Moves the window as little as needed to show [index] short of its small
  /// end dots.
  void _showInWindow(int index, int capacity) {
    final margin = math.min(2, (capacity - 1) ~/ 2);
    final last = math.max(0, widget.count - capacity);
    _windowStart = _windowStart
        .clamp(index - (capacity - 1 - margin), index - margin)
        .clamp(0, last);
  }

  int _indexAt(double y, double height) {
    final visible = math.min(widget.count, AcpPromptRail._capacityFor(height));
    final top = (height - visible * AcpPromptRail._pitch) / 2;
    final slot = ((y - top) / AcpPromptRail._pitch).floor();
    return _windowStart + slot.clamp(0, visible - 1);
  }

  void _startScrub(DragStartDetails details) {
    final size = context.size;
    if (size == null) return;
    // Every message stays within reach of one drag: with more of them than
    // the finger has room for, each takes less travel.
    const screenMargin = 48.0;
    final origin = _indexAt(details.localPosition.dy, size.height);
    final y = details.globalPosition.dy;
    double step(double room, int stops) => stops == 0
        ? AcpPromptRail._pitch
        : math.min(AcpPromptRail._pitch, math.max(1, room) / stops);
    HapticFeedback.selectionClick();
    _update(
      () => _scrub = (
        origin: origin,
        originY: y,
        stepUp: step(y - screenMargin, origin),
        stepDown: step(
          MediaQuery.sizeOf(context).height - screenMargin - y,
          widget.count - 1 - origin,
        ),
        index: origin,
      ),
    );
  }

  void _moveScrub(DragUpdateDetails details) {
    final scrub = _scrub;
    if (scrub == null) return;
    final travel = details.globalPosition.dy - scrub.originY;
    final stops = travel / (travel < 0 ? scrub.stepUp : scrub.stepDown);
    final index = (scrub.origin + stops.round()).clamp(0, widget.count - 1);
    if (index == scrub.index) return;
    HapticFeedback.selectionClick();
    _update(
      () => _scrub = (
        origin: scrub.origin,
        originY: scrub.originY,
        stepUp: scrub.stepUp,
        stepDown: scrub.stepDown,
        index: index,
      ),
    );
  }

  @override
  void dispose() {
    if (_active) {
      final onActiveChanged = widget.onActiveChanged;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => onActiveChanged(false),
      );
    }
    super.dispose();
  }

  void _endScrub({required bool jump}) {
    if (_scrub == null) return;
    final index = _pointed;
    _update(() => _scrub = null);
    if (jump) widget.onSelected(index);
  }

  void _step(int by) {
    final index = widget.current + by;
    if (index >= 0 && index < widget.count) widget.onSelected(index);
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final by = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -1,
      LogicalKeyboardKey.arrowDown => 1,
      _ => 0,
    };
    if (by == 0) return KeyEventResult.ignored;
    _step(by);
    return KeyEventResult.handled;
  }

  String _position(int index) => '${index + 1} of ${widget.count}';

  String _semanticValue(int index) =>
      'Message ${_position(index)}: ${widget.labelAt(index)}';

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final current = widget.current;
    final hasNext = current < widget.count - 1;
    final hasPrevious = current > 0;
    final shown = widget.visible || _active;
    return Semantics(
      container: true,
      label: 'Your messages',
      value: _semanticValue(current),
      increasedValue: hasNext ? _semanticValue(current + 1) : null,
      decreasedValue: hasPrevious ? _semanticValue(current - 1) : null,
      onIncrease: hasNext ? () => _step(1) : null,
      onDecrease: hasPrevious ? () => _step(-1) : null,
      child: ExcludeSemantics(
        child: Focus(
          onKeyEvent: _handleKey,
          onFocusChange: (focused) => _update(() => _focused = focused),
          child: AnimatedOpacity(
            key: const ValueKey('acp-user-prompt-navigation'),
            opacity: shown ? 1 : 0,
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            child: IgnorePointer(
              ignoring: !shown,
              child: LayoutBuilder(
                builder: (context, constraints) => _buildStrip(
                  context,
                  constraints.biggest,
                  reduceMotion: reduceMotion,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStrip(
    BuildContext context,
    Size size, {
    required bool reduceMotion,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final capacity = AcpPromptRail._capacityFor(size.height);
    final visible = math.min(widget.count, capacity);
    final pointed = _pointed;
    _showInWindow(pointed, visible);
    final background = widget.capsule
        ? scheme.surfaceContainerHighest
        : scheme.surface;
    final showsLabel = _scrub != null || _hovered != null || _focused;
    final top = (size.height - visible * AcpPromptRail._pitch) / 2;
    final pointedY =
        top + (pointed - _windowStart + 0.5) * AcpPromptRail._pitch;

    Widget strip = TweenAnimationBuilder<_RailFrame>(
      tween: _RailFrameTween(
        end: (start: _windowStart.toDouble(), pointed: pointed.toDouble()),
      ),
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
      builder: (context, frame, _) => CustomPaint(
        size: size,
        painter: _RailPainter(
          frame: frame,
          count: widget.count,
          visible: visible,
          centerX: size.width - (widget.dotInset ?? size.width / 2),
          color: legibleColor(
            scheme.onSurfaceVariant,
            background: background,
            minimumContrast: 3,
          ),
          pointedColor: legibleColor(
            scheme.primary,
            background: background,
            minimumContrast: 3,
          ),
        ),
      ),
    );
    if (widget.capsule) {
      strip = DecoratedBox(
        decoration: ShapeDecoration(
          color: background,
          shape: StadiumBorder(
            side: BorderSide(color: _focused ? scheme.primary : scheme.outline),
          ),
        ),
        child: strip,
      );
    }
    strip = Listener(
      // The system taking the touch away is not letting go of a message. This
      // runs before the drag hears of it and ends.
      onPointerCancel: (_) => _endScrub(jump: false),
      child: GestureDetector(
        behavior: widget.dragOnly
            ? HitTestBehavior.translucent
            : HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        excludeFromSemantics: true,
        // With nothing else under it to claim the touch, the drag starts as
        // the finger lands, so a tap picks a message too.
        onVerticalDragStart: _startScrub,
        onVerticalDragUpdate: _moveScrub,
        onVerticalDragEnd: (_) => _endScrub(jump: true),
        child: strip,
      ),
    );
    if (!widget.dragOnly) {
      strip = MouseRegion(
        cursor: SystemMouseCursors.click,
        onHover: (event) {
          final index = _indexAt(event.localPosition.dy, size.height);
          if (index != _hovered) _update(() => _hovered = index);
        },
        onExit: (_) => _update(() => _hovered = null),
        child: strip,
      );
    }
    const labelGap = 8.0;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        strip,
        if (showsLabel)
          Positioned(
            top: pointedY,
            left: widget.labelOnRight ? size.width + labelGap : null,
            right: widget.labelOnRight ? null : size.width + labelGap,
            child: FractionalTranslation(
              translation: const Offset(0, -0.5),
              child: IgnorePointer(
                child: _RailLabel(
                  position: _position(pointed),
                  text: widget.labelAt(pointed),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// The message the strip points at, beside it.
class _RailLabel extends StatelessWidget {
  const _RailLabel({required this.position, required this.text});

  final String position;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fill = scheme.surfaceContainerHighest;
    return ConstrainedBox(
      key: const ValueKey('acp-prompt-rail-label'),
      constraints: BoxConstraints(
        maxWidth: math.min(280, MediaQuery.sizeOf(context).width - 120),
      ),
      child: Material(
        color: fill,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusLg),
          side: BorderSide(color: scheme.outline),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurface,
                  height: 1.3,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                position,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: legibleColor(
                    scheme.onSurfaceVariant,
                    background: fill,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The first message in the window and the one pointed at, which fall between
/// two while the strip animates.
typedef _RailFrame = ({double start, double pointed});

class _RailFrameTween extends Tween<_RailFrame> {
  _RailFrameTween({super.end});

  @override
  _RailFrame lerp(double t) {
    final begin = this.begin!;
    final end = this.end!;
    return (
      start: begin.start + (end.start - begin.start) * t,
      pointed: begin.pointed + (end.pointed - begin.pointed) * t,
    );
  }
}

class _RailPainter extends CustomPainter {
  const _RailPainter({
    required this.frame,
    required this.count,
    required this.visible,
    required this.centerX,
    required this.color,
    required this.pointedColor,
  });

  final _RailFrame frame;
  final int count;
  final int visible;
  final double centerX;
  final Color color;
  final Color pointedColor;

  static const double _dot = 4.5;
  static const double _pointedDot = 8;

  /// How large the dot [slot] places in from an end of the window is, when
  /// [beyond] messages lie past that end.
  static double _endScale(double slot, double beyond) {
    final small = slot < 0
        ? 0.5 * math.max(0, 1 + slot)
        : math.min(1, 0.5 + 0.25 * slot);
    return 1 + (small - 1) * beyond.clamp(0, 1);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final top = (size.height - visible * AcpPromptRail._pitch) / 2;
    final paint = Paint()..isAntiAlias = true;
    final end = frame.start + visible - 1;
    for (
      var index = math.max(0, frame.start.floor() - 1);
      index <= math.min(count - 1, end.ceil() + 1);
      index += 1
    ) {
      final slot = index - frame.start;
      final emphasis = math.max<double>(0, 1 - (index - frame.pointed).abs());
      final scale =
          _endScale(slot, frame.start) *
          _endScale(end - index, count - 1 - end);
      if (scale <= 0) continue;
      final diameter = (_dot + (_pointedDot - _dot) * emphasis) * scale;
      canvas.drawCircle(
        Offset(centerX, top + (slot + 0.5) * AcpPromptRail._pitch),
        diameter / 2,
        paint..color = Color.lerp(color, pointedColor, emphasis)!,
      );
    }
  }

  // The gesture detector around the dots takes the touches. A painter that
  // took them too would keep a tap from the page under a drag-only strip.
  @override
  bool hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_RailPainter oldDelegate) =>
      oldDelegate.frame != frame ||
      oldDelegate.count != count ||
      oldDelegate.visible != visible ||
      oldDelegate.centerX != centerX ||
      oldDelegate.color != color ||
      oldDelegate.pointedColor != pointedColor;
}
