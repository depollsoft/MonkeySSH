import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// A full-screen image viewer that behaves like a platform photo viewer.
///
/// - Pinch zooms around the fingers, from fit-to-screen up to [maxScale].
/// - Double-tap zooms in on the tapped point, and double-tap again returns
///   to fit.
/// - Dragging past an edge, or pinching past the scale limits, resists like a
///   rubber band and springs back on release. At fit scale the image never
///   leaves the center.
/// - A fling while zoomed keeps moving at the finger's speed and decelerates
///   at iOS's scroll rate; each axis stops where it reaches its edge.
/// - A mouse wheel zooms around the pointer. On a trackpad, two-finger
///   scrolling pans and pinching zooms, as in Preview and Photos on macOS.
///
/// The [child] is laid out centered in the viewport with loose constraints,
/// so an image larger than the screen fits it and a smaller one keeps its own
/// size. The viewer measures the child to know where its edges are.
class ZoomableImageViewer extends StatefulWidget {
  /// Creates a [ZoomableImageViewer].
  const ZoomableImageViewer({
    required this.child,
    super.key,
    this.maxScale = 8,
    this.doubleTapScale = 2.5,
    this.semanticLabel,
  }) : assert(maxScale >= 1, 'maxScale must be at least 1'),
       assert(doubleTapScale > 1, 'doubleTapScale must be above 1');

  /// The content to show, usually an image.
  final Widget child;

  /// The largest zoom, relative to the fitted size.
  final double maxScale;

  /// The zoom a double-tap goes to from the fitted size.
  final double doubleTapScale;

  /// Describes the image to screen readers, which can toggle the zoom with
  /// their activate gesture.
  final String? semanticLabel;

  @override
  State<ZoomableImageViewer> createState() => ZoomableImageViewerState();
}

/// State of a [ZoomableImageViewer]; public so tests can read the transform.
class ZoomableImageViewerState extends State<ZoomableImageViewer>
    with TickerProviderStateMixin {
  /// iOS's rubber-band constant: how strongly overscroll resists.
  static const double _rubberBandCoefficient = 0.55;

  /// iOS's normal scroll deceleration (0.998 per millisecond), per second.
  static const double _flingDrag = 0.135;
  static const Duration _settleDuration = Duration(milliseconds: 300);
  static const Duration _doubleTapDuration = Duration(milliseconds: 280);
  static const double _maxFlingVelocity = 5000;

  late final AnimationController _animation = AnimationController(vsync: this)
    ..addListener(_onAnimationTick);

  /// Runs a unit-velocity friction simulation: its value is how far a
  /// fling has travelled per 1 px/s of release velocity.
  late final AnimationController _fling = AnimationController.unbounded(
    vsync: this,
  )..addListener(_onFlingTick);
  Offset _flingStart = Offset.zero;
  Offset _flingVelocity = Offset.zero;
  Curve _animationCurve = Curves.linear;
  double _fromScale = 1;
  double _toScale = 1;
  Offset _fromOffset = Offset.zero;
  Offset _toOffset = Offset.zero;

  double _scale = 1;
  Offset _offset = Offset.zero;
  Size _viewport = Size.zero;
  Size _contentSize = Size.zero;

  // Gesture state, captured at the start of each scale gesture.
  Offset _gestureContentPoint = Offset.zero;
  double _gestureRawScale = 1;
  Offset _gestureOffsetCorrection = Offset.zero;
  Offset _lastFocalPoint = Offset.zero;
  int _gesturePointerCount = 0;
  Offset? _doubleTapPosition;

  /// The current zoom relative to the fitted size.
  @visibleForTesting
  double get scale => _scale;

  /// The current translation of the content, in viewport pixels.
  @visibleForTesting
  Offset get offset => _offset;

  /// Whether a settle, fling or zoom animation is running.
  @visibleForTesting
  bool get isAnimating => _animation.isAnimating || _fling.isAnimating;

  @override
  void dispose() {
    _animation.dispose();
    _fling.dispose();
    super.dispose();
  }

  void _stopAnimations() {
    _animation.stop();
    _fling.stop();
  }

  bool get _reduceMotion =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  Rect get _contentRect => Rect.fromCenter(
    center: _viewport.center(Offset.zero),
    width: _contentSize.width,
    height: _contentSize.height,
  );

  /// The range of translations that keeps content at [scale] on screen.
  ///
  /// On an axis where the scaled content is smaller than the viewport, the
  /// range is the single offset that centers it.
  Rect _offsetBounds(double scale) {
    final content = _contentRect;
    (double, double) axis(double extent, double start, double size) {
      final scaled = size * scale;
      if (scaled <= extent) {
        final centered = (extent - scaled) / 2 - start * scale;
        return (centered, centered);
      }
      return (extent - (start + size) * scale, -start * scale);
    }

    final (left, right) = axis(_viewport.width, content.left, content.width);
    final (top, bottom) = axis(_viewport.height, content.top, content.height);
    return Rect.fromLTRB(left, top, right, bottom);
  }

  Offset _clampOffset(Offset offset, double scale) {
    final bounds = _offsetBounds(scale);
    return Offset(
      offset.dx.clamp(bounds.left, bounds.right),
      offset.dy.clamp(bounds.top, bounds.bottom),
    );
  }

  double _rubberBand(double overscroll, double dimension) {
    if (dimension <= 0) {
      return 0;
    }
    return (1 - 1 / (overscroll * _rubberBandCoefficient / dimension + 1)) *
        dimension;
  }

  double _inverseRubberBand(double resisted, double dimension) {
    if (dimension <= 0) {
      return 0;
    }
    final ratio = (resisted / dimension).clamp(0.0, 0.99);
    return dimension / _rubberBandCoefficient * (1 / (1 - ratio) - 1);
  }

  double _resistAxis(double raw, double low, double high, double dimension) {
    if (raw < low) {
      return low - _rubberBand(low - raw, dimension);
    }
    if (raw > high) {
      return high + _rubberBand(raw - high, dimension);
    }
    return raw;
  }

  double _unresistAxis(double value, double low, double high, double dim) {
    if (value < low) {
      return low - _inverseRubberBand(low - value, dim);
    }
    if (value > high) {
      return high + _inverseRubberBand(value - high, dim);
    }
    return value;
  }

  double _resistScale(double raw) {
    if (raw < 1) {
      return 1 - (1 - raw) * 0.5;
    }
    final max = widget.maxScale;
    if (raw > max) {
      return max * math.pow(raw / max, 0.25);
    }
    return raw;
  }

  double _unresistScale(double scale) {
    if (scale < 1) {
      return math.max(0.01, 1 - (1 - scale) / 0.5);
    }
    final max = widget.maxScale;
    if (scale > max) {
      return max * math.pow(scale / max, 4);
    }
    return scale;
  }

  void _onAnimationTick() {
    final t = _animationCurve.transform(_animation.value);
    setState(() {
      _scale = lerpDouble(_fromScale, _toScale, t)!;
      _offset = Offset.lerp(_fromOffset, _toOffset, t)!;
    });
  }

  /// Coasts from the release [velocity] with friction. Both axes share one
  /// trajectory, so the motion keeps its direction; an axis that reaches its
  /// edge stops there while the other keeps going.
  void _startFling(Offset velocity) {
    _stopAnimations();
    if (_reduceMotion) {
      return;
    }
    _flingStart = _offset;
    _flingVelocity = velocity;
    unawaited(
      _fling.animateWith(
        FrictionSimulation(
          _flingDrag,
          0,
          1,
          // Done once the real speed drops below 10 px/s.
          tolerance: Tolerance(velocity: 10 / velocity.distance),
        ),
      ),
    );
  }

  void _onFlingTick() {
    final bounds = _offsetBounds(_scale);
    final unclamped = _flingStart + _flingVelocity * _fling.value;
    final clamped = Offset(
      unclamped.dx.clamp(bounds.left, bounds.right),
      unclamped.dy.clamp(bounds.top, bounds.bottom),
    );
    setState(() => _offset = clamped);
    final xStopped = _flingVelocity.dx == 0 || unclamped.dx != clamped.dx;
    final yStopped = _flingVelocity.dy == 0 || unclamped.dy != clamped.dy;
    if (xStopped && yStopped) {
      _fling.stop();
    }
  }

  void _animateTo(
    double scale,
    Offset offset, {
    required Duration duration,
    required Curve curve,
  }) {
    _stopAnimations();
    if (_reduceMotion || duration == Duration.zero) {
      setState(() {
        _scale = scale;
        _offset = offset;
      });
      return;
    }
    if (scale == _scale && offset == _offset) {
      return;
    }
    _fromScale = _scale;
    _fromOffset = _offset;
    _toScale = scale;
    _toOffset = offset;
    _animationCurve = curve;
    _animation
      ..duration = duration
      ..forward(from: 0);
  }

  /// The offset that keeps the content under [focalPoint] fixed while the
  /// scale changes to [newScale].
  Offset _offsetZoomingAround(Offset focalPoint, double newScale) {
    final contentPoint = (focalPoint - _offset) / _scale;
    return focalPoint - contentPoint * newScale;
  }

  void _onScaleStart(ScaleStartDetails details) {
    _stopAnimations();
    _gesturePointerCount = details.pointerCount;
    _lastFocalPoint = details.localFocalPoint;
    _gestureContentPoint = (details.localFocalPoint - _offset) / _scale;
    _gestureRawScale = _unresistScale(_scale);
    // If the content is already past an edge (grabbed mid-bounce), recover
    // the unresisted offset so the first update does not jump.
    final bounds = _offsetBounds(_scale);
    final rawOffset = Offset(
      _unresistAxis(_offset.dx, bounds.left, bounds.right, _viewport.width),
      _unresistAxis(_offset.dy, bounds.top, bounds.bottom, _viewport.height),
    );
    _gestureOffsetCorrection = rawOffset - _offset;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    _lastFocalPoint = details.localFocalPoint;
    final scale = _resistScale(_gestureRawScale * details.scale);
    final rawOffset =
        details.localFocalPoint -
        _gestureContentPoint * scale +
        _gestureOffsetCorrection;
    final bounds = _offsetBounds(scale);
    setState(() {
      _scale = scale;
      _offset = Offset(
        _resistAxis(rawOffset.dx, bounds.left, bounds.right, _viewport.width),
        _resistAxis(rawOffset.dy, bounds.top, bounds.bottom, _viewport.height),
      );
    });
  }

  void _onScaleEnd(ScaleEndDetails details) {
    final targetScale = _scale.clamp(1.0, widget.maxScale);
    if (targetScale != _scale) {
      // Pinched past a limit: spring back around the fingers' last position.
      _animateTo(
        targetScale,
        _clampOffset(
          _offsetZoomingAround(_lastFocalPoint, targetScale),
          targetScale,
        ),
        duration: _settleDuration,
        curve: Curves.easeOutCubic,
      );
      return;
    }

    final bounds = _offsetBounds(_scale);
    final inBounds = (_offset - _clampOffset(_offset, _scale)).distance < 0.5;
    var velocity = details.velocity.pixelsPerSecond;
    if (velocity.distance > _maxFlingVelocity) {
      velocity = velocity / velocity.distance * _maxFlingVelocity;
    }
    final canFling =
        inBounds &&
        _gesturePointerCount == 1 &&
        velocity.distance > kMinFlingVelocity &&
        (bounds.width > 0 || bounds.height > 0);
    if (canFling) {
      _startFling(velocity);
      return;
    }
    _animateTo(
      _scale,
      _clampOffset(_offset, _scale),
      duration: _settleDuration,
      curve: Curves.easeOutCubic,
    );
  }

  double get _doubleTapTargetScale {
    // Zoom far enough to fill the screen when the image is letterboxed, the
    // way Photos does, but never past the limits.
    final content = _contentSize;
    var fill = 1.0;
    if (content.width > 0 && content.height > 0) {
      fill = math.max(
        _viewport.width / content.width,
        _viewport.height / content.height,
      );
    }
    return math
        .max(widget.doubleTapScale, math.min<double>(fill, 4))
        .clamp(1.0, widget.maxScale);
  }

  bool get _isZoomed => _scale > 1.01;

  void _onDoubleTap() {
    final position = _doubleTapPosition ?? _viewport.center(Offset.zero);
    _doubleTapPosition = null;
    _toggleZoom(position);
  }

  /// Screen readers take double-tap as "activate", so the same zoom toggle
  /// is offered as the semantic tap action, centered on the viewport.
  void _onSemanticTap() => _toggleZoom(_viewport.center(Offset.zero));

  void _toggleZoom(Offset position) {
    if (_isZoomed) {
      _animateTo(
        1,
        _clampOffset(Offset.zero, 1),
        duration: _doubleTapDuration,
        curve: Curves.easeInOutCubic,
      );
      return;
    }
    final target = _doubleTapTargetScale;
    _animateTo(
      target,
      _clampOffset(_offsetZoomingAround(position, target), target),
      duration: _doubleTapDuration,
      curve: Curves.easeInOutCubic,
    );
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
      final scroll = resolved as PointerScrollEvent;
      final delta = scroll.scrollDelta.dy;
      if (delta == 0) {
        return;
      }
      _stopAnimations();
      final scale = (_scale * math.exp(-delta / 200)).clamp(
        1.0,
        widget.maxScale,
      );
      setState(() {
        _offset = _clampOffset(
          _offsetZoomingAround(scroll.localPosition, scale),
          scale,
        );
        _scale = scale;
      });
    });
  }

  void _onContentSize(Size size) {
    if (!mounted || size == _contentSize) {
      return;
    }
    _stopAnimations();
    setState(() {
      _contentSize = size;
      _scale = 1;
      _offset = _clampOffset(Offset.zero, 1);
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final viewport = constraints.biggest;
      if (viewport != _viewport) {
        final firstLayout = _viewport == Size.zero;
        _viewport = viewport;
        if (!firstLayout) {
          // Rotation or a window resize: keep the content on screen.
          _stopAnimations();
          _scale = _scale.clamp(1.0, widget.maxScale);
          _offset = _clampOffset(_offset, _scale);
        }
      }
      final transform = Matrix4.diagonal3Values(_scale, _scale, 1)
        ..setTranslationRaw(_offset.dx, _offset.dy, 0);
      return Semantics(
        container: true,
        image: true,
        label: widget.semanticLabel,
        onTap: _onSemanticTap,
        onTapHint: _isZoomed ? 'zoom out' : 'zoom in',
        child: Listener(
          onPointerSignal: _onPointerSignal,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            // The Semantics above owns the tap action.
            excludeFromSemantics: true,
            onScaleStart: _onScaleStart,
            onScaleUpdate: _onScaleUpdate,
            onScaleEnd: _onScaleEnd,
            onDoubleTapDown: (details) =>
                _doubleTapPosition = details.localPosition,
            onDoubleTap: _onDoubleTap,
            child: ClipRect(
              child: SizedBox.fromSize(
                size: viewport,
                child: Transform(
                  transform: transform,
                  child: Center(
                    child: _ContentSizeReporter(
                      onSize: _onContentSize,
                      child: widget.child,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Reports its child's laid-out size after the frame it changes in.
class _ContentSizeReporter extends SingleChildRenderObjectWidget {
  const _ContentSizeReporter({required this.onSize, super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderContentSizeReporter(onSize);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderContentSizeReporter renderObject,
  ) {
    renderObject.onSize = onSize;
  }
}

class _RenderContentSizeReporter extends RenderProxyBox {
  _RenderContentSizeReporter(this.onSize);

  ValueChanged<Size> onSize;
  Size? _reportedSize;

  @override
  void performLayout() {
    super.performLayout();
    if (size == _reportedSize) {
      return;
    }
    _reportedSize = size;
    final reported = size;
    SchedulerBinding.instance.addPostFrameCallback((_) => onSize(reported));
  }
}
