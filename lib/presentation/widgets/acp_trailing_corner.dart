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
class AcpTrailingCorner extends MultiChildRenderObjectWidget {
  /// Creates the layout.
  AcpTrailingCorner({required Widget child, Widget? corner, super.key})
    : super(children: [child, ?corner]);

  @override
  RenderAcpTrailingCorner createRenderObject(BuildContext context) =>
      RenderAcpTrailingCorner(textDirection: Directionality.of(context));

  @override
  void updateRenderObject(
    BuildContext context,
    RenderAcpTrailingCorner renderObject,
  ) {
    renderObject.textDirection = Directionality.of(context);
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
  RenderAcpTrailingCorner({required TextDirection textDirection})
    : _textDirection = textDirection;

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

  /// Whether the last layout put the corner on the child's last line.
  bool get debugSharesLastLine => _sharesLastLine;
  bool _sharesLastLine = false;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! AcpTrailingCornerParentData) {
      child.parentData = AcpTrailingCornerParentData();
    }
  }

  RenderBox? get _content => firstChild;
  RenderBox? get _corner => _content == null ? null : childAfter(_content!);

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
    if (content == null) {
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
    final width = constraints.hasBoundedWidth
        ? constraints.maxWidth
        : math.max(content.size.width, corner.size.width);
    final rtl = _textDirection == TextDirection.rtl;
    final x = rtl ? 0.0 : width - corner.size.width;
    // Reading the geometry of the child's descendants is outside the usual
    // parent-reads-child rule, which a layout callback permits. Any
    // descendant that changes size relays this out, since every box between
    // here and the text was laid out with parentUsesSize.
    _LastLine? line;
    if (!rtl) {
      invokeLayoutCallback<BoxConstraints>((_) => line = _lastLine(content));
    }
    double y;
    final shared = line;
    if (shared != null &&
        shared.end + gap <= x &&
        shared.bottom >= content.size.height - bottomSlack) {
      // Centred on the last line, so the time reads as part of it. Taller
      // tap targets reach a few pixels into the leading between lines, or
      // above a one-line child into the padding over it, never over glyphs.
      y = (shared.top + shared.bottom) / 2 - corner.size.height / 2;
      _sharesLastLine = true;
    } else {
      y = content.size.height;
      _sharesLastLine = false;
    }
    (corner.parentData! as AcpTrailingCornerParentData).offset = Offset(x, y);
    size = constraints.constrain(
      Size(width, math.max(content.size.height, y + corner.size.height)),
    );
  }

  /// Where the bottom-most text in [root] ends, or null when the child does
  /// not end in plain text with room after it.
  _LastLine? _lastLine(RenderBox root) {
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

    root.visitChildren((child) => visit(child, false));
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
    // Nothing else may sit beside the end of that line.
    final beside = Rect.fromLTRB(
      line.end + 1,
      line.top + 1,
      double.infinity,
      line.bottom - 1,
    );
    for (final (box, rect, _) in visuals) {
      if (identical(box, text)) continue;
      if (rect.overlaps(beside)) return null;
    }
    return line;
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
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  // The corner can reach above a one-line child; it still takes taps there.
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final corner = _corner;
    if (corner != null && !size.contains(position)) {
      final offset = (corner.parentData! as AcpTrailingCornerParentData).offset;
      if ((offset & corner.size).contains(position) &&
          result.addWithPaintOffset(
            offset: offset,
            position: position,
            hitTest: (result, transformed) =>
                corner.hitTest(result, position: transformed),
          )) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return super.hitTest(result, position: position);
  }
}

final class _LastLine {
  const _LastLine({required this.end, required this.top, required this.bottom});

  /// Where the line's text ends, from the child's leading edge.
  final double end;

  /// Top and bottom of the line within the child.
  final double top;
  final double bottom;
}
