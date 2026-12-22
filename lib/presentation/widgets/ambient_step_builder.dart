import 'package:material_ui/material_ui.dart';

import 'ambient_clock.dart';

/// Builds motion that lasts as long as some work does, one step for each beat
/// of the [AmbientClock], so that it costs two frames a second however long
/// the work takes. It rests off stage, and with reduced motion on the middle
/// step.
class AmbientStepBuilder extends StatefulWidget {
  /// Creates an [AmbientStepBuilder].
  const AmbientStepBuilder({
    required this.steps,
    required this.builder,
    this.child,
    super.key,
  });

  /// The number of steps before the motion repeats.
  final int steps;

  /// Builds step 0 to [steps] - 1.
  final ValueWidgetBuilder<int> builder;

  /// The part that does not depend on the step.
  final Widget? child;

  @override
  State<AmbientStepBuilder> createState() => _AmbientStepBuilderState();
}

class _AmbientStepBuilderState extends State<AmbientStepBuilder> {
  int _step = 0;
  bool _moving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduceMotion) _step = widget.steps ~/ 2;
    final moving = !reduceMotion && TickerMode.valuesOf(context).enabled;
    if (moving == _moving) return;
    _moving = moving;
    if (moving) {
      AmbientClock.instance.addListener(_advance);
    } else {
      AmbientClock.instance.removeListener(_advance);
    }
  }

  @override
  void dispose() {
    if (_moving) AmbientClock.instance.removeListener(_advance);
    super.dispose();
  }

  void _advance() => setState(() => _step = (_step + 1) % widget.steps);

  // The boundary keeps each step from repainting what surrounds it.
  @override
  Widget build(BuildContext context) =>
      RepaintBoundary(child: widget.builder(context, _step, widget.child));
}
