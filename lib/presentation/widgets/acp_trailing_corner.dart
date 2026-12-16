import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Lays out [child] with [corner] in its bottom-trailing corner.
///
/// The corner shares the last line of text when that line ends early enough
/// to leave room, like a timestamp in a chat bubble. Otherwise, when the
/// child ends in a code block, a table, an image, a decorated box or a full
/// line, the corner takes a line of its own below the child, so it never
/// covers content. Without a corner it lays out [child] alone; keeping the
/// widget in place either way means a corner appearing never remounts the
/// child.
///
/// Only what the corner draws, its text or icon, has to fit on the shared
/// line. The rest of its box is tap area, which may reach over the line
/// above and past the child's bottom without adding height; a tap there
/// that lands on text or other content goes to that content.
///
/// [actions], shown beside the corner while it is open, never move the
/// text or change the height: they sit just before the corner on its line,
/// and where that would cover text they get a small opaque surface, like a
/// popover.
class AcpTrailingCorner extends MultiChildRenderObjectWidget {
  /// Creates the layout. [actions] needs a [corner].
  AcpTrailingCorner({
    required Widget child,
    Widget? corner,
    Widget? actions,
    this.reserveTapArea = false,
    this.shrinkWrap = false,
    super.key,
  }) : assert(actions == null || corner != null),
       super(children: [child, ?corner, if (corner != null) ?actions]);

  /// Whether a corner on a shared line still counts its whole tap area
  /// towards the height, so nothing hangs below this box. For a parent
  /// that draws a border around it, such as a bubble.
  final bool reserveTapArea;

  /// Fits a standalone message and its timestamp inside the available width.
  /// Segments of a longer message need the same width as one another.
  final bool shrinkWrap;

  @override
  RenderAcpTrailingCorner createRenderObject(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return RenderAcpTrailingCorner(
      textDirection: Directionality.of(context),
      reserveTapArea: reserveTapArea,
      shrinkWrap: shrinkWrap,
      popoverColor: scheme.surfaceContainerHigh,
      popoverBorderColor: scheme.outlineVariant,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderAcpTrailingCorner renderObject,
  ) {
    final scheme = Theme.of(context).colorScheme;
    renderObject
      ..textDirection = Directionality.of(context)
      ..reserveTapArea = reserveTapArea
      ..shrinkWrap = shrinkWrap
      ..popoverColor = scheme.surfaceContainerHigh
      ..popoverBorderColor = scheme.outlineVariant;
  }
}

/// Parent data for [RenderAcpTrailingCorner] children.
class AcpTrailingCornerParentData extends ContainerBoxParentData<RenderBox> {}

/// Render object for [AcpTrailingCorner].
class RenderAcpTrailingCorner extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, AcpTrailingCornerParentData>,
        RenderBoxContainerDefaultsMixin<
          RenderBox,
          AcpTrailingCornerParentData
        > {
  /// Creates the render object.
  RenderAcpTrailingCorner({
    required TextDirection textDirection,
    bool reserveTapArea = false,
    bool shrinkWrap = false,
    Color popoverColor = const Color(0xFFFFFFFF),
    Color popoverBorderColor = const Color(0x1F000000),
  }) : _textDirection = textDirection,
       _reserveTapArea = reserveTapArea,
       _shrinkWrap = shrinkWrap,
       _popoverColor = popoverColor,
       _popoverBorderColor = popoverBorderColor;

  Color _popoverColor;

  /// Fill behind actions that would otherwise cover text.
  Color get popoverColor => _popoverColor;
  set popoverColor(Color value) {
    if (value == _popoverColor) return;
    _popoverColor = value;
    markNeedsPaint();
  }

  Color _popoverBorderColor;

  /// Outline of that fill.
  Color get popoverBorderColor => _popoverBorderColor;
  set popoverBorderColor(Color value) {
    if (value == _popoverBorderColor) return;
    _popoverBorderColor = value;
    markNeedsPaint();
  }

  /// Whether the open actions cover text and sit on their own surface.
  bool get debugActionsCoverText => _actionsCoverText;
  bool _actionsCoverText = false;

  /// Space kept between the end of the last line and the corner.
  static const gap = 8.0;

  /// How far above the child's bottom its last line may end and still count
  /// as the last thing in it.
  static const bottomSlack = 4.0;

  TextDirection _textDirection;

  /// Reading direction; the corner sits at its trailing edge.
  TextDirection get textDirection => _textDirection;
  set textDirection(TextDirection value) {
    if (value == _textDirection) return;
    _textDirection = value;
    markNeedsLayout();
  }

  bool _reserveTapArea;

  /// Whether a corner on a shared line counts its whole tap area towards
  /// the height.
  bool get reserveTapArea => _reserveTapArea;
  set reserveTapArea(bool value) {
    if (value == _reserveTapArea) return;
    _reserveTapArea = value;
    markNeedsLayout();
  }

  bool _shrinkWrap;

  /// Whether to fit the content and corner instead of filling the row.
  bool get shrinkWrap => _shrinkWrap;
  set shrinkWrap(bool value) {
    if (value == _shrinkWrap) return;
    _shrinkWrap = value;
    markNeedsLayout();
  }

  RenderAcpTrailingCornerOverflow? _overflow;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    for (var node = parent; node != null; node = node.parent) {
      if (node is RenderAcpTrailingCornerOverflow) {
        _overflow = node.._corners.add(this);
        break;
      }
    }
  }

  @override
  void detach() {
    _overflow?._corners.remove(this);
    _overflow = null;
    super.detach();
  }

  /// Whether the last layout put the corner on the child's last line.
  bool get debugSharesLastLine => _sharesLastLine;
  bool _sharesLastLine = false;

  /// What the corner draws, within the corner's box.
  Rect _cornerVisible = Rect.zero;

  /// Content near the child's bottom that takes taps ahead of the corner's
  /// padding.
  List<Rect> _contentBoxes = const [];

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! AcpTrailingCornerParentData) {
      child.parentData = AcpTrailingCornerParentData();
    }
  }

  RenderBox? get _content => firstChild;
  RenderBox? get _corner => _content == null ? null : childAfter(_content!);
  RenderBox? get _actions => _corner == null ? null : childAfter(_corner!);

  @override
  double computeMinIntrinsicWidth(double height) => math.max(
    _content?.getMinIntrinsicWidth(height) ?? 0,
    _corner?.getMinIntrinsicWidth(height) ?? 0,
  );

  @override
  double computeMaxIntrinsicWidth(double height) => math.max(
    _content?.getMaxIntrinsicWidth(height) ?? 0,
    _corner?.getMaxIntrinsicWidth(height) ?? 0,
  );

  // Without laying out, assume the corner needs a line of its own.
  @override
  double computeMinIntrinsicHeight(double width) =>
      (_content?.getMinIntrinsicHeight(width) ?? 0) +
      (_corner?.getMinIntrinsicHeight(width) ?? 0);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      (_content?.getMaxIntrinsicHeight(width) ?? 0) +
      (_corner?.getMaxIntrinsicHeight(width) ?? 0);

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) {
    final content = _content;
    if (content == null) return constraints.smallest;
    final size = content.getDryLayout(constraints);
    final corner = _corner?.getDryLayout(
      BoxConstraints(maxWidth: constraints.maxWidth),
    );
    if (corner == null) return constraints.constrain(size);
    return constraints.constrain(
      Size(math.max(size.width, corner.width), size.height + corner.height),
    );
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      _content?.getDistanceToActualBaseline(baseline);

  @override
  void performLayout() {
    final content = _content;
    _actionsCoverText = false;
    _cornerVisible = Rect.zero;
    _contentBoxes = const [];
    if (content == null) {
      _sharesLastLine = false;
      size = constraints.smallest;
      return;
    }
    content.layout(constraints, parentUsesSize: true);
    (content.parentData! as AcpTrailingCornerParentData).offset = Offset.zero;
    final corner = _corner;
    if (corner == null) {
      _sharesLastLine = false;
      size = constraints.constrain(content.size);
      return;
    }
    corner.layout(
      BoxConstraints(maxWidth: constraints.maxWidth),
      parentUsesSize: true,
    );
    final rtl = _textDirection == TextDirection.rtl;
    // Reading the geometry of the child's descendants is outside the usual
    // parent-reads-child rule, which a layout callback permits. Any
    // descendant that changes size relays this out, since every box between
    // here and the text was laid out with parentUsesSize.
    _Geometry? geometry;
    var visible = Offset.zero & corner.size;
    if (!rtl) {
      invokeLayoutCallback<BoxConstraints>((_) {
        geometry = _geometry(content);
        visible = _visibleRect(corner);
      });
    }
    var width = constraints.hasBoundedWidth
        ? constraints.maxWidth
        : math.max(content.size.width, corner.size.width);
    if (_shrinkWrap) {
      // Leave room beside the timestamp for Copy and Fork even while closed.
      // An attachment below the last line already gives the time its own row.
      const actionsWidth = 2 * 32.0;
      final line = geometry?.line;
      final beforeCorner =
          line != null && line.bottom >= content.size.height - bottomSlack
          ? math.max(actionsWidth, line.end.ceilToDouble() + gap)
          : actionsWidth;
      width = constraints.constrainWidth(
        math.max(content.size.width, beforeCorner + corner.size.width),
      );
    }
    final x = rtl ? 0.0 : width - corner.size.width;
    final shared = _sharedLineTop(geometry, content.size, x, visible);
    final y = shared ?? content.size.height;
    _sharesLastLine = shared != null;
    _cornerVisible = visible;
    _contentBoxes = shared == null
        ? const []
        : [...geometry!.textBoxes, ...geometry!.visuals];
    (corner.parentData! as AcpTrailingCornerParentData).offset = Offset(x, y);
    // On a shared line only what the corner draws counts towards the
    // height; its tap area may hang below, unless it is reserved.
    var height = shared == null || _reserveTapArea
        ? math.max(content.size.height, y + corner.size.height)
        : math.max(content.size.height, y + visible.bottom);
    // The open actions follow the corner's placement and never change it,
    // so opening them moves nothing. Only when they cannot fit beside it at
    // all do they wrap below it.
    final actions = _actions;
    if (actions != null) {
      actions.layout(BoxConstraints(maxWidth: width), parentUsesSize: true);
      final beside = rtl
          ? corner.size.width + actions.size.width <= width
          : x - actions.size.width >= 0;
      final Offset at;
      if (beside) {
        at = Offset(
          rtl ? corner.size.width : x - actions.size.width,
          y + (corner.size.height - actions.size.height) / 2,
        );
      } else {
        at = Offset(
          rtl ? 0 : math.max(0, width - actions.size.width),
          y + corner.size.height,
        );
        height = math.max(height, at.dy + actions.size.height);
      }
      (actions.parentData! as AcpTrailingCornerParentData).offset = at;
      final rect = at & actions.size;
      final under = geometry;
      _actionsCoverText =
          under != null &&
          (under.textBoxes.any((box) => box.overlaps(rect)) ||
              under.visuals.any((box) => box.overlaps(rect)));
    }
    size = constraints.constrain(Size(width, height));
  }

  /// Where the corner's top goes to share the last line, or null when it
  /// needs a line of its own: when the line ends too late, or when what it
  /// draws ([visible], within the corner's box at [x]) would overlap any
  /// glyph or other visible content.
  static double? _sharedLineTop(
    _Geometry? geometry,
    Size content,
    double x,
    Rect visible,
  ) {
    if (geometry == null) return null;
    final line = geometry.line;
    if (line.end + gap > x || line.bottom < content.height - bottomSlack) {
      return null;
    }
    // Centred on the last line, so the time reads as part of it, but below
    // any glyph of the lines above that it would reach.
    final centred = (line.top + line.bottom) / 2 - visible.center.dy;
    var top = centred;
    for (final box in geometry.textBoxes) {
      if (box.bottom <= line.top + 0.5 &&
          box.right > x + visible.left &&
          box.left < x + visible.right) {
        top = math.max(top, box.bottom - visible.top);
      }
    }
    // Pushed down more than half a line, it reads as a line of its own.
    if (top - centred > (line.bottom - line.top) / 2) return null;
    final shown = visible.shift(Offset(x, top));
    // The gap is kept clear of every text beside it, not only of the one
    // that ends lowest.
    final clear = Rect.fromLTRB(x - gap, shown.top, shown.right, shown.bottom);
    if (geometry.textBoxes.any((box) => box.overlaps(clear)) ||
        geometry.visuals.any((rect) => rect.overlaps(shown))) {
      return null;
    }
    return top;
  }

  /// The bounds of what [corner] draws, its text and icons, within its box;
  /// the whole box when it holds neither.
  static Rect _visibleRect(RenderBox corner) {
    Rect? bounds;
    void visit(RenderObject node) {
      if (node is RenderBox && !node.hasSize) return;
      if (node is RenderOffstage && node.offstage) return;
      if (node is RenderParagraph || node is RenderImage) {
        final box = node as RenderBox;
        final rect = MatrixUtils.transformRect(
          box.getTransformTo(corner),
          Offset.zero & box.size,
        );
        bounds = bounds?.expandToInclude(rect) ?? rect;
        return;
      }
      node.visitChildren(visit);
    }

    visit(corner);
    final box = Offset.zero & corner.size;
    return bounds?.intersect(box) ?? box;
  }

  /// The child's last line of text, the glyph boxes of the text near its
  /// bottom and its other visible boxes; null when the child does not end in
  /// plain text.
  _Geometry? _geometry(RenderBox root) {
    final visuals = <(RenderBox, Rect, bool)>[];
    void visit(RenderObject node, bool insideDecoration) {
      var decorated = insideDecoration;
      // Parts of the tree that are not laid out, or not shown, are not
      // content beside the last line.
      if (node is RenderBox && !node.hasSize) return;
      if (node is RenderOffstage && node.offstage) return;
      if (node is RenderBox) {
        final isText = node is RenderParagraph || node is RenderEditable;
        final isVisual =
            isText ||
            node is RenderImage ||
            node is RenderTable ||
            node is RenderCustomPaint && node.painter != null ||
            node is RenderDecoratedBox && _paints(node.decoration);
        if (isVisual) {
          final rect = MatrixUtils.transformRect(
            node.getTransformTo(root),
            Offset.zero & node.size,
          );
          visuals.add((node, rect, decorated && isText));
          if (isText) return;
        }
        decorated =
            decorated ||
            node is RenderTable ||
            node is RenderDecoratedBox && _paints(node.decoration);
      }
      node.visitChildren((child) => visit(child, decorated));
    }

    visit(root, false);
    (RenderBox, Rect, bool)? last;
    for (final visual in visuals) {
      final (box, rect, _) = visual;
      if (box is! RenderParagraph && box is! RenderEditable) continue;
      if (last == null || rect.bottom > last.$2.bottom) last = visual;
    }
    if (last == null || last.$3) return null;
    final (text, textRect, _) = last;
    final caret = switch (text) {
      RenderParagraph() => _paragraphEnd(text),
      RenderEditable() => _editableEnd(text),
      _ => null,
    };
    if (caret == null) return null;
    final origin = textRect.topLeft;
    final line = _LastLine(
      end: origin.dx + caret.right,
      top: origin.dy + caret.top,
      bottom: origin.dy + caret.bottom,
    );
    // Glyph boxes of every text near the bottom, the last one included: a
    // tap meant for text, or a link in it, must reach the text.
    final near = line.top - 64;
    final textBoxes = <Rect>[
      for (final (box, rect, _) in visuals)
        if (rect.bottom >= near)
          ...switch (box) {
            RenderParagraph() => _lineBoxes(box, rect.topLeft, near),
            RenderEditable() => _lineBoxes(box, rect.topLeft, near),
            _ => const <Rect>[],
          },
    ];
    return _Geometry(
      line: line,
      textBoxes: textBoxes,
      visuals: [
        for (final (box, rect, _) in visuals)
          if (box is! RenderParagraph &&
              box is! RenderEditable &&
              rect.bottom >= near)
            rect,
      ],
    );
  }

  /// The glyph boxes of [text] that end at or below [near].
  static List<Rect> _lineBoxes(RenderBox text, Offset origin, double near) {
    final boxes = switch (text) {
      RenderParagraph() => text.getBoxesForSelection(
        TextSelection(
          baseOffset: 0,
          extentOffset: text.text
              .toPlainText(includeSemanticsLabels: false)
              .length,
        ),
      ),
      RenderEditable() => text.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.plainText.length),
      ),
      _ => const <TextBox>[],
    };
    return [
      for (final box in boxes)
        if (box.bottom + origin.dy >= near) box.toRect().shift(origin),
    ];
  }

  static bool _paints(Decoration decoration) => switch (decoration) {
    BoxDecoration(:final color, :final border, :final gradient, :final image) =>
      (color != null && color.a > 0) ||
          border != null ||
          gradient != null ||
          image != null,
    _ => true,
  };

  static Rect? _paragraphEnd(RenderParagraph paragraph) {
    if (paragraph.textDirection == TextDirection.rtl) return null;
    final length = paragraph.text
        .toPlainText(includeSemanticsLabels: false)
        .length;
    return _lastLineOf(
      paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: length),
      ),
    );
  }

  // Not getLocalRectForCaret: it snaps to device pixels through the global
  // transform, which ancestors still being laid out cannot give yet.
  static Rect? _editableEnd(RenderEditable editable) {
    if (editable.textDirection == TextDirection.rtl) return null;
    return _lastLineOf(
      editable.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: editable.plainText.length),
      ),
    );
  }

  /// The extent of the last line among a text's selection [boxes].
  static Rect? _lastLineOf(List<TextBox> boxes) {
    if (boxes.isEmpty) return null;
    final bottom = boxes.map((box) => box.bottom).reduce(math.max);
    final line = [
      for (final box in boxes)
        if (box.bottom >= bottom - 1) box,
    ];
    return Rect.fromLTRB(
      line.map((box) => box.left).reduce(math.min),
      line.map((box) => box.top).reduce(math.min),
      line.map((box) => box.right).reduce(math.max),
      bottom,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final content = _content;
    if (content != null) {
      context.paintChild(
        content,
        offset + (content.parentData! as AcpTrailingCornerParentData).offset,
      );
    }
    final actions = _actions;
    if (actions != null) {
      final at = (actions.parentData! as AcpTrailingCornerParentData).offset;
      if (_actionsCoverText) {
        // A small surface over the text, so the icons read as a popover.
        final corner = _corner!;
        final cornerAt =
            (corner.parentData! as AcpTrailingCornerParentData).offset;
        final surface = RRect.fromRectAndRadius(
          Rect.fromLTRB(
            at.dx - 4,
            math.min(at.dy, cornerAt.dy),
            cornerAt.dx + corner.size.width,
            math.max(
              at.dy + actions.size.height,
              cornerAt.dy + corner.size.height,
            ),
          ).shift(offset),
          const Radius.circular(16),
        );
        context.canvas
          ..drawRRect(surface, Paint()..color = _popoverColor)
          ..drawRRect(
            surface,
            Paint()
              ..color = _popoverBorderColor
              ..style = PaintingStyle.stroke,
          );
      }
      context.paintChild(actions, offset + at);
    }
    final corner = _corner;
    if (corner != null) {
      context.paintChild(
        corner,
        offset + (corner.parentData! as AcpTrailingCornerParentData).offset,
      );
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final corner = _corner;
    var child = lastChild;
    while (child != null) {
      final box = child;
      final data = box.parentData! as AcpTrailingCornerParentData;
      if (box != corner || !_cornerYields(position, data.offset, box.size)) {
        final hit = result.addWithPaintOffset(
          offset: data.offset,
          position: position,
          hitTest: (result, transformed) =>
              box.hitTest(result, position: transformed),
        );
        if (hit) return true;
      }
      child = data.previousSibling;
    }
    return false;
  }

  /// Whether a tap at [position] in the corner's box belongs to the content
  /// under it: outside what the corner draws, and on text or other content.
  /// Not while the open actions' surface hides that content.
  bool _cornerYields(Offset position, Offset offset, Size size) =>
      !(_actionsCoverText && _actions != null) &&
      (offset & size).contains(position) &&
      !_cornerVisible.shift(offset).contains(position) &&
      _contentBoxes.any((box) => box.contains(position));

  // The corner and its actions can reach above a one-line child and below
  // a shared last line; they still take taps there.
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      hitTestOverflow(result, position: position) ||
      super.hitTest(result, position: position);

  /// Hit tests the parts of the corner and its actions that lie outside
  /// this box. No content lies there, so nothing yields.
  ///
  /// Ancestors only pass on positions inside their own bounds, so one that
  /// should let those parts take taps wraps this in an
  /// [AcpTrailingCornerOverflow].
  bool hitTestOverflow(BoxHitTestResult result, {required Offset position}) {
    if (!hasSize || size.contains(position)) return false;
    for (final box in [_corner, _actions]) {
      if (box == null) continue;
      final offset = (box.parentData! as AcpTrailingCornerParentData).offset;
      if ((offset & box.size).contains(position) &&
          result.addWithPaintOffset(
            offset: offset,
            position: position,
            hitTest: (result, transformed) =>
                box.hitTest(result, position: transformed),
          )) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return false;
  }

  /// How far [position] is from the centre of the corner or actions box it
  /// falls in outside this box; null when it falls in neither.
  double? overflowDistance(Offset position) {
    if (!hasSize || size.contains(position)) return null;
    double? nearest;
    for (final box in [_corner, _actions]) {
      if (box == null) continue;
      final rect =
          (box.parentData! as AcpTrailingCornerParentData).offset & box.size;
      if (!rect.contains(position)) continue;
      final distance = (position - rect.center).distance;
      if (nearest == null || distance < nearest) nearest = distance;
    }
    return nearest;
  }
}

/// Lets the corners of [AcpTrailingCorner]s take taps where they reach
/// outside their row. Wrap each row of a list in one.
///
/// A corner on a shared last line adds no height, so its tap area hangs
/// below its row, into the gap that belongs to the next row, and above a
/// one-line row. The boxes between a row and its corner drop positions
/// outside their bounds. So a tap that nothing in this row takes is offered
/// to the corners of this row and of the rows before and after it; where
/// two corners reach the same spot, the nearer one takes it.
class AcpTrailingCornerOverflow extends SingleChildRenderObjectWidget {
  /// Creates the wrapper.
  const AcpTrailingCornerOverflow({required Widget super.child, super.key});

  @override
  RenderAcpTrailingCornerOverflow createRenderObject(BuildContext context) =>
      RenderAcpTrailingCornerOverflow();
}

/// Render object for [AcpTrailingCornerOverflow].
class RenderAcpTrailingCornerOverflow extends RenderProxyBox {
  /// How far outside its row a corner can reach: its tap area is at most
  /// this much taller than what it draws, on either side.
  static const reach = 16.0;

  /// The corners under this row; they register as they attach, so a missed
  /// hit never walks the row's subtree.
  final Set<RenderAcpTrailingCorner> _corners = {};

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (super.hitTest(result, position: position)) return true;
    // Only the row that owns the spot offers it around, so a neighbour
    // never takes a tap ahead of the row it lands in.
    if (!size.contains(position)) return false;
    final toGlobal = getTransformTo(null);
    final global = MatrixUtils.transformPoint(toGlobal, position);
    final candidates = <(double, RenderAcpTrailingCorner, Matrix4)>[];
    for (final row in _rows()) {
      if (row._corners.isEmpty || !row.attached || !row.hasSize) continue;
      final rowFromGlobal = Matrix4.tryInvert(row.getTransformTo(null));
      if (rowFromGlobal == null) continue;
      final local = MatrixUtils.transformPoint(rowFromGlobal, global);
      if (!(Offset.zero & row.size).inflate(reach).contains(local)) continue;
      for (final corner in row._corners) {
        if (!corner.attached || !corner.hasSize) continue;
        final fromGlobal = Matrix4.tryInvert(corner.getTransformTo(null));
        if (fromGlobal == null) continue;
        final distance = corner.overflowDistance(
          MatrixUtils.transformPoint(fromGlobal, global),
        );
        if (distance != null) {
          candidates.add((distance, corner, fromGlobal.multiplied(toGlobal)));
        }
      }
    }
    candidates.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (_, corner, transform) in candidates) {
      final hit = result.addWithRawTransform(
        transform: transform,
        position: position,
        hitTest: (result, transformed) =>
            corner.hitTestOverflow(result, position: transformed),
      );
      if (hit) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return false;
  }

  /// This row and, in a list, the rows either side of it. The first row of
  /// a list also gets the first row of every other list in its viewport,
  /// which is the row across the seam where an earlier list grows upwards
  /// from the same centre.
  Iterable<RenderAcpTrailingCornerOverflow> _rows() sync* {
    yield this;
    var child = this as RenderObject;
    while (child.parent != null && child.parent is! RenderSliver) {
      child = child.parent!;
    }
    final sliver = child.parent;
    final data = child.parentData;
    if (sliver is! RenderSliver ||
        data is! ContainerParentDataMixin<RenderBox>) {
      return;
    }
    final neighbours = <RenderObject?>[data.previousSibling, data.nextSibling];
    if (data.previousSibling == null) {
      var viewport = sliver.parent;
      while (viewport != null && viewport is! RenderViewportBase) {
        viewport = viewport.parent;
      }
      void visit(RenderObject node) {
        if (node is RenderSliverMultiBoxAdaptor) {
          if (node != sliver) neighbours.add(node.firstChild);
          return;
        }
        if (node is RenderSliver) node.visitChildren(visit);
      }

      viewport?.visitChildren(visit);
    }
    for (final neighbour in neighbours) {
      if (_wrapperIn(neighbour) case final row?) yield row;
    }
  }

  /// The row wrapper at or under [node], down through a list's own
  /// single-child wrappers.
  static RenderAcpTrailingCornerOverflow? _wrapperIn(RenderObject? start) {
    var node = start;
    while (node != null && node is! RenderAcpTrailingCornerOverflow) {
      RenderObject? first;
      node.visitChildren((child) => first ??= child);
      node = first;
    }
    return node is RenderAcpTrailingCornerOverflow ? node : null;
  }
}

final class _Geometry {
  const _Geometry({
    required this.line,
    required this.textBoxes,
    required this.visuals,
  });

  final _LastLine line;

  /// Glyph boxes of the text near the child's bottom.
  final List<Rect> textBoxes;

  /// Other visible boxes near the bottom: images, tables, decorations.
  final List<Rect> visuals;
}

final class _LastLine {
  const _LastLine({required this.end, required this.top, required this.bottom});

  /// Where the line's text ends, from the child's leading edge.
  final double end;

  /// Top and bottom of the line within the child.
  final double top;
  final double bottom;
}
