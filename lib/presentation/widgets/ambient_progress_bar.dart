import 'package:material_ui/material_ui.dart';

import 'ambient_clock.dart';
import 'ambient_step_builder.dart';

/// An indeterminate progress bar for work that lasts, such as an agent's turn.
///
/// A block steps along the track on the [AmbientClock]'s beat, like a terminal
/// cursor. Use a `LinearProgressIndicator` for waits of a few seconds, where
/// its smooth motion is worth drawing every frame.
class AmbientProgressBar extends StatelessWidget {
  /// Creates an [AmbientProgressBar].
  const AmbientProgressBar({
    required this.color,
    required this.backgroundColor,
    this.minHeight = 3,
    super.key,
  });

  /// The moving block's color.
  final Color color;

  /// The track's color.
  final Color backgroundColor;

  /// The bar's height.
  final double minHeight;

  static const _steps = 8;

  @override
  Widget build(BuildContext context) => AmbientStepBuilder(
    steps: _steps,
    builder: (context, step, _) => CustomPaint(
      size: Size(double.infinity, minHeight),
      painter: _AmbientProgressPainter(
        index: Directionality.of(context) == TextDirection.rtl
            ? _steps - 1 - step
            : step,
        steps: _steps,
        color: color,
        backgroundColor: backgroundColor,
      ),
    ),
  );
}

class _AmbientProgressPainter extends CustomPainter {
  const _AmbientProgressPainter({
    required this.index,
    required this.steps,
    required this.color,
    required this.backgroundColor,
  });

  final int index;
  final int steps;
  final Color color;
  final Color backgroundColor;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = backgroundColor);
    final width = size.width / steps;
    canvas.drawRect(
      Rect.fromLTWH(index * width, 0, width, size.height),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_AmbientProgressPainter oldDelegate) =>
      oldDelegate.index != index ||
      oldDelegate.color != color ||
      oldDelegate.backgroundColor != backgroundColor;
}
