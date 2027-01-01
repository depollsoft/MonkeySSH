import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// How many times a [RetainedTextPaint] recorded a text. Counts in debug mode.
@visibleForTesting
int debugRetainedTextRecordings = 0;

/// Makes the text field below it record its text once, not on every scroll
/// step.
///
/// A text field scrolls inside itself, and each step paints all of its text
/// again, the lines out of view included. For a file of 100 KB that takes most
/// of a frame. Here the field itself stays as it is. Only the drawing of its
/// text is replaced: the first time, the text is drawn into a [ui.Picture], and
/// from then on that picture is drawn where the field wants its text. The
/// engine skips the lines out of view.
class RetainedTextPaint extends StatelessWidget {
  /// Creates a [RetainedTextPaint] around a text field.
  const RetainedTextPaint({required this.child, super.key});

  /// The text field.
  final Widget child;

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
    behavior: const _RetainedTextScrollBehavior(),
    child: child,
  );
}

/// Puts a [_RetainedText] around what a scroll view shows.
///
/// A text field has its own [RepaintBoundary], and what is above that cannot
/// change how the text below it is painted. This is the one place in between
/// where a widget can be added.
class _RetainedTextScrollBehavior extends MaterialScrollBehavior {
  const _RetainedTextScrollBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => super.buildScrollbar(context, _RetainedText(child: child), details);
}

class _RetainedText extends SingleChildRenderObjectWidget {
  const _RetainedText({super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderRetainedText();
}

class _RenderRetainedText extends RenderProxyBox {
  final _recording = _TextRecording();

  @override
  bool get alwaysNeedsCompositing => child != null;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    // The child paints into a layer of its own, through a context whose canvas
    // draws the text from the recording.
    final container = (layer ??= ContainerLayer())..removeAllChildren();
    context.addLayer(container);
    _RetainedTextContext(
      container,
      offset & size,
      _recording,
    ).run(super.paint, offset);
  }

  @override
  void dispose() {
    _recording.dispose();
    super.dispose();
  }
}

/// The last text that was drawn, as a picture.
class _TextRecording {
  ui.Paragraph? _paragraph;
  double? _width;
  ui.Picture? _picture;

  ui.Picture of(ui.Paragraph paragraph) {
    // Other text, styles or fonts come as another paragraph. For another width,
    // the same one can be laid out again.
    if (!identical(paragraph, _paragraph) || paragraph.width != _width) {
      assert(() {
        debugRetainedTextRecordings++;
        return true;
      }());
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawParagraph(paragraph, Offset.zero);
      _picture?.dispose();
      _picture = recorder.endRecording();
      _paragraph = paragraph;
      _width = paragraph.width;
    }
    return _picture!;
  }

  void dispose() {
    _picture?.dispose();
    _picture = null;
    _paragraph = null;
  }
}

class _RetainedTextContext extends PaintingContext {
  _RetainedTextContext(
    super.containerLayer,
    super.estimatedBounds,
    this._recording,
  );

  final _TextRecording _recording;
  _RetainedTextCanvas? _wrapper;

  void run(PaintingContextCallback painter, Offset offset) {
    painter(this, offset);
    stopRecordingIfNeeded();
  }

  @override
  ui.Canvas get canvas {
    final canvas = super.canvas;
    final wrapper = _wrapper;
    if (wrapper != null && identical(wrapper._canvas, canvas)) return wrapper;
    return _wrapper = _RetainedTextCanvas(canvas, _recording, estimatedBounds);
  }

  @override
  PaintingContext createChildContext(ContainerLayer childLayer, Rect bounds) =>
      _RetainedTextContext(childLayer, bounds, _recording);
}

/// Passes everything on to another canvas, but draws text from its recording.
class _RetainedTextCanvas implements ui.Canvas {
  _RetainedTextCanvas(this._canvas, this._recording, this._fieldBounds);

  final ui.Canvas _canvas;
  final _TextRecording _recording;
  final Rect _fieldBounds;

  @override
  void drawParagraph(ui.Paragraph paragraph, Offset offset) => _canvas
    ..save()
    // This only tells the engine which lines it can skip. The field hides what
    // is outside of it by itself, so leave room for letters that reach past
    // their line.
    ..clipRect(_fieldBounds.inflate(100), doAntiAlias: false)
    ..translate(offset.dx, offset.dy)
    ..drawPicture(_recording.of(paragraph))
    ..restore();

  @override
  void save() => _canvas.save();

  @override
  void saveLayer(Rect? bounds, ui.Paint paint) =>
      _canvas.saveLayer(bounds, paint);

  @override
  void restore() => _canvas.restore();

  @override
  void restoreToCount(int count) => _canvas.restoreToCount(count);

  @override
  int getSaveCount() => _canvas.getSaveCount();

  @override
  void translate(double dx, double dy) => _canvas.translate(dx, dy);

  @override
  void scale(double sx, [double? sy]) => _canvas.scale(sx, sy);

  @override
  void rotate(double radians) => _canvas.rotate(radians);

  @override
  void skew(double sx, double sy) => _canvas.skew(sx, sy);

  @override
  void transform(Float64List matrix4) => _canvas.transform(matrix4);

  @override
  Float64List getTransform() => _canvas.getTransform();

  @override
  void clipRect(
    Rect rect, {
    ui.ClipOp clipOp = ui.ClipOp.intersect,
    bool doAntiAlias = true,
  }) => _canvas.clipRect(rect, clipOp: clipOp, doAntiAlias: doAntiAlias);

  @override
  void clipRRect(RRect rrect, {bool doAntiAlias = true}) =>
      _canvas.clipRRect(rrect, doAntiAlias: doAntiAlias);

  @override
  void clipRSuperellipse(
    ui.RSuperellipse rsuperellipse, {
    bool doAntiAlias = true,
  }) => _canvas.clipRSuperellipse(rsuperellipse, doAntiAlias: doAntiAlias);

  @override
  void clipPath(ui.Path path, {bool doAntiAlias = true}) =>
      _canvas.clipPath(path, doAntiAlias: doAntiAlias);

  @override
  Rect getLocalClipBounds() => _canvas.getLocalClipBounds();

  @override
  Rect getDestinationClipBounds() => _canvas.getDestinationClipBounds();

  @override
  void drawColor(Color color, ui.BlendMode blendMode) =>
      _canvas.drawColor(color, blendMode);

  @override
  void drawLine(Offset p1, Offset p2, ui.Paint paint) =>
      _canvas.drawLine(p1, p2, paint);

  @override
  void drawPaint(ui.Paint paint) => _canvas.drawPaint(paint);

  @override
  void drawRect(Rect rect, ui.Paint paint) => _canvas.drawRect(rect, paint);

  @override
  void drawRRect(RRect rrect, ui.Paint paint) =>
      _canvas.drawRRect(rrect, paint);

  @override
  void drawDRRect(RRect outer, RRect inner, ui.Paint paint) =>
      _canvas.drawDRRect(outer, inner, paint);

  @override
  void drawRSuperellipse(ui.RSuperellipse rsuperellipse, ui.Paint paint) =>
      _canvas.drawRSuperellipse(rsuperellipse, paint);

  @override
  void drawOval(Rect rect, ui.Paint paint) => _canvas.drawOval(rect, paint);

  @override
  void drawCircle(Offset c, double radius, ui.Paint paint) =>
      _canvas.drawCircle(c, radius, paint);

  @override
  void drawArc(
    Rect rect,
    double startAngle,
    double sweepAngle,
    bool useCenter,
    ui.Paint paint,
  ) => _canvas.drawArc(rect, startAngle, sweepAngle, useCenter, paint);

  @override
  void drawPath(ui.Path path, ui.Paint paint) => _canvas.drawPath(path, paint);

  @override
  void drawImage(ui.Image image, Offset offset, ui.Paint paint) =>
      _canvas.drawImage(image, offset, paint);

  @override
  void drawImageRect(ui.Image image, Rect src, Rect dst, ui.Paint paint) =>
      _canvas.drawImageRect(image, src, dst, paint);

  @override
  void drawImageNine(ui.Image image, Rect center, Rect dst, ui.Paint paint) =>
      _canvas.drawImageNine(image, center, dst, paint);

  @override
  void drawPicture(ui.Picture picture) => _canvas.drawPicture(picture);

  @override
  void drawPoints(
    ui.PointMode pointMode,
    List<Offset> points,
    ui.Paint paint,
  ) => _canvas.drawPoints(pointMode, points, paint);

  @override
  void drawRawPoints(
    ui.PointMode pointMode,
    Float32List points,
    ui.Paint paint,
  ) => _canvas.drawRawPoints(pointMode, points, paint);

  @override
  void drawVertices(
    ui.Vertices vertices,
    ui.BlendMode blendMode,
    ui.Paint paint,
  ) => _canvas.drawVertices(vertices, blendMode, paint);

  @override
  void drawAtlas(
    ui.Image atlas,
    List<ui.RSTransform> transforms,
    List<Rect> rects,
    List<Color>? colors,
    ui.BlendMode? blendMode,
    Rect? cullRect,
    ui.Paint paint,
  ) => _canvas.drawAtlas(
    atlas,
    transforms,
    rects,
    colors,
    blendMode,
    cullRect,
    paint,
  );

  @override
  void drawRawAtlas(
    ui.Image atlas,
    Float32List rstTransforms,
    Float32List rects,
    Int32List? colors,
    ui.BlendMode? blendMode,
    Rect? cullRect,
    ui.Paint paint,
  ) => _canvas.drawRawAtlas(
    atlas,
    rstTransforms,
    rects,
    colors,
    blendMode,
    cullRect,
    paint,
  );

  @override
  void drawShadow(
    ui.Path path,
    Color color,
    double elevation,
    bool transparentOccluder,
  ) => _canvas.drawShadow(path, color, elevation, transparentOccluder);
}
