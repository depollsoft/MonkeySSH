import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart'
    show contrastRatio, legibleColor;

/// The user's messages in a chat as a strip of dots, one per message, over a
/// short line for the newest end of the chat.
///
/// Dragging along the strip names the message under the finger beside it and
/// ticks from one to the next; letting go jumps there. The drag may run on
/// past the strip's ends. A strip with more messages than it has room for
/// shows a window of them, with smaller dots where it goes on. A tap on the
/// line jumps to the latest.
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
    required this.prominent,
    this.overContent = false,
    this.dotInset,
    this.labelOnRight = false,
    super.key,
  }) : assert(count > 0, 'A strip needs at least one stop.'),
       assert(current >= 0 && current <= count, 'current must be a stop.');

  /// How many messages the strip stands for.
  final int count;

  /// The message being read, or [count] at the newest end of the chat.
  final int current;

  /// The text that names a message.
  final String Function(int index) labelAt;

  /// Called with the message to jump to, or [count] for the latest.
  final ValueChanged<int> onSelected;

  /// Called with whether the strip is in use, so its owner keeps it shown.
  final ValueChanged<bool> onActiveChanged;

  /// Whether the strip shows in full, as while the chat scrolls. At rest it is
  /// faded but still in reach, or gone if it stands [overContent].
  final bool prominent;

  /// Whether the strip reaches over the page's content instead of standing in
  /// room of its own. A finger then moves it only by dragging, leaving taps on
  /// the dots to what is below them. The line still takes a tap, and a mouse
  /// still clicks.
  final bool overContent;

  /// The dots' distance from the right edge. They are centred without it.
  final double? dotInset;

  /// Whether the message's name shows to the right of the strip.
  final bool labelOnRight;

  /// The most the strip grows to, however many messages there are.
  static const double maxHeight = 184;

  /// The least room the strip is worth showing in: three dots and the line.
  static const double minHeight = _topPadding + 3 * _pitch + _endExtent;

  static const double _pitch = 8;
  static const double _topPadding = 10;

  /// The room below the dots that takes a tap for the latest. The line stands
  /// at its top, close to the dots.
  static const double _endExtent = 36;
  static const double _lineInset = 8;

  /// How many dots a strip [height] tall shows.
  static int _capacityFor(double height) =>
      math.max(1, ((height - _topPadding - _endExtent) / _pitch).floor());

  /// The height of a strip of [count] dots given [available] room.
  static double heightFor(int count, double available) =>
      math.min(count, _capacityFor(math.min(available, maxHeight))) * _pitch +
      _topPadding +
      _endExtent;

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

  // Where the mouse is over the strip. What it points at follows from this, so
  // a click picks the message shown even if the dots moved under the mouse.
  double? _hoverY;
  bool _focused = false;
  bool _active = false;

  // The first message in the strip's window.
  int _windowStart = 0;

  void _update(VoidCallback change) {
    setState(change);
    final active = _scrub != null || _hoverY != null || _focused;
    if (active == _active) return;
    _active = active;
    widget.onActiveChanged(active);
  }

  /// Moves the window as little as needed to show [index] short of its small
  /// end dots.
  void _showInWindow(int index, int capacity) {
    final shown = math.min(index, widget.count - 1);
    final margin = math.min(2, (capacity - 1) ~/ 2);
    final last = math.max(0, widget.count - capacity);
    _windowStart = _windowStart
        .clamp(shown - (capacity - 1 - margin), shown - margin)
        .clamp(0, last);
  }

  int _indexAt(double y, double height) {
    final visible = math.min(widget.count, AcpPromptRail._capacityFor(height));
    final slot = ((y - AcpPromptRail._topPadding) / AcpPromptRail._pitch)
        .floor();
    if (slot >= visible) return widget.count;
    return _windowStart + math.max(0, slot);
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
          widget.count - origin,
        ),
        index: origin,
      ),
    );
  }

  void _moveScrub(DragUpdateDetails details) {
    final scrub = _scrub;
    if (scrub == null) return;
    // A pressed mouse sends no hovers.
    if (_hoverY != null) _hoverY = details.localPosition.dy;
    final travel = details.globalPosition.dy - scrub.originY;
    final stops = travel / (travel < 0 ? scrub.stepUp : scrub.stepDown);
    final index = (scrub.origin + stops.round()).clamp(0, widget.count);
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
    final scrub = _scrub;
    if (scrub == null) return;
    _update(() => _scrub = null);
    if (jump) widget.onSelected(math.min(scrub.index, widget.count));
  }

  void _step(int by) {
    final index = widget.current + by;
    if (index >= 0 && index <= widget.count) widget.onSelected(index);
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

  static const String _latest = 'Latest';

  String _semanticValue(int index) => index == widget.count
      ? _latest
      : 'Message ${_position(index)}: ${widget.labelAt(index)}';

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final current = widget.current;
    final hasNext = current < widget.count;
    final hasPrevious = current > 0;
    final prominent = widget.prominent || _active;
    final hidden = widget.overContent && !prominent;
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
            opacity: hidden ? 0 : 1,
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            child: IgnorePointer(
              ignoring: hidden,
              child: LayoutBuilder(
                builder: (context, constraints) => _buildStrip(
                  context,
                  constraints.biggest,
                  prominent: prominent,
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
    required bool prominent,
    required bool reduceMotion,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final background = theme.scaffoldBackgroundColor;
    Color legible(Color color) => legibleColor(
      color,
      background: background,
      minimumContrast: _minimumContrast,
    );
    final color = legible(scheme.onSurfaceVariant);
    final pointedColor = legible(scheme.primary);
    final restingColor = _faded(color, background);
    final restingPointedColor = _faded(pointedColor, background);
    final capacity = AcpPromptRail._capacityFor(size.height);
    final visible = math.min(widget.count, capacity);
    // Pointing with a mouse leaves the window where it is.
    _showInWindow(_scrub?.index ?? widget.current, visible);
    final hoverY = _hoverY;
    final pointed = math.min(
      _scrub?.index ??
          (hoverY == null ? widget.current : _indexAt(hoverY, size.height)),
      widget.count,
    );
    final showsLabel = _scrub != null || hoverY != null || _focused;
    final toLatest = pointed == widget.count;
    final pointedY =
        AcpPromptRail._topPadding +
        (toLatest
            ? visible * AcpPromptRail._pitch + AcpPromptRail._lineInset
            : (pointed - _windowStart + 0.5) * AcpPromptRail._pitch);

    Widget strip = TweenAnimationBuilder<_RailFrame>(
      tween: _RailFrameTween(
        end: (
          start: _windowStart.toDouble(),
          pointed: pointed.toDouble(),
          // A strip on its way out of sight keeps its colors.
          strength: prominent || widget.overContent ? 1 : 0,
        ),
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
          color: Color.lerp(restingColor, color, frame.strength)!,
          pointedColor: Color.lerp(
            restingPointedColor,
            pointedColor,
            frame.strength,
          )!,
        ),
      ),
    );
    if (widget.overContent) {
      strip = Stack(
        children: [
          strip,
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: AcpPromptRail._endExtent,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: () => widget.onSelected(widget.count),
            ),
          ),
        ],
      );
    }
    final behavior = widget.overContent
        ? HitTestBehavior.translucent
        : HitTestBehavior.opaque;
    strip = Listener(
      behavior: behavior,
      // The system taking the touch away is not letting go of a message. This
      // runs before the drag hears of it and ends.
      onPointerCancel: (_) => _endScrub(jump: false),
      child: GestureDetector(
        behavior: behavior,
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
    if (widget.overContent) {
      strip = GestureDetector(
        behavior: behavior,
        supportedDevices: const {PointerDeviceKind.mouse},
        excludeFromSemantics: true,
        onTapUp: (details) =>
            widget.onSelected(_indexAt(details.localPosition.dy, size.height)),
        child: strip,
      );
    }
    strip = MouseRegion(
      cursor: SystemMouseCursors.click,
      opaque: !widget.overContent,
      hitTestBehavior: behavior,
      onHover: (event) {
        final y = event.localPosition.dy;
        final last = _hoverY;
        if (last != null &&
            _indexAt(y, size.height) == _indexAt(last, size.height)) {
          _hoverY = y;
        } else {
          _update(() => _hoverY = y);
        }
      },
      onExit: (_) => _update(() => _hoverY = null),
      child: strip,
    );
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
                  position: toLatest ? null : _position(pointed),
                  text: toLatest ? _latest : widget.labelAt(pointed),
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

  final String? position;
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
              if (position case final position?) ...[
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
            ],
          ),
        ),
      ),
    );
  }
}

/// The least contrast a control keeps, at rest too, since it still works.
const double _minimumContrast = 3;

/// [color] faded halfway into [background], or as far as it stays legible.
Color _faded(Color color, Color background) {
  for (var share = 10; share < 20; share += 1) {
    final faded = Color.lerp(background, color, share / 20)!;
    if (contrastRatio(faded, background) >= _minimumContrast) return faded;
  }
  return color;
}

/// The first message in the window and the one pointed at, which fall between
/// two while the strip animates, and how far the strip is from rest.
typedef _RailFrame = ({double start, double pointed, double strength});

class _RailFrameTween extends Tween<_RailFrame> {
  _RailFrameTween({super.end});

  @override
  _RailFrame lerp(double t) {
    final begin = this.begin!;
    final end = this.end!;
    return (
      start: begin.start + (end.start - begin.start) * t,
      pointed: begin.pointed + (end.pointed - begin.pointed) * t,
      strength: begin.strength + (end.strength - begin.strength) * t,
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
  static const double _lineWidth = 14;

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
    const top = AcpPromptRail._topPadding;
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
    final emphasis = math.max<double>(0, 1 - (count - frame.pointed).abs());
    final thickness = 2.5 + 1.5 * emphasis;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(
            centerX,
            top + visible * AcpPromptRail._pitch + AcpPromptRail._lineInset,
          ),
          // Short of the edge in the transcript's margin.
          width: math.min(_lineWidth, 2 * (size.width - centerX) - 2),
          height: thickness,
        ),
        Radius.circular(thickness / 2),
      ),
      paint..color = Color.lerp(color, pointedColor, emphasis)!,
    );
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
