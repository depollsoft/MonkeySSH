import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../domain/models/window_linked_artifact.dart';

/// Cohesive stroke-aligned vector glyph for [WindowLinkedArtifact] kinds and
/// states (open PR, draft PR, merged PR, closed PR, issue, CI run, preview,
/// deployment, document, and generic link).
///
/// Drawn on a normalized 16x16 grid with uniform 1.5px stroke weight so status
/// and kind read by shape alone without relying on color or Unicode symbols.
class LinkedArtifactIcon extends StatelessWidget {
  /// Creates a glyph for [artifact] (or a generic link when [genericLink] is
  /// true).
  const LinkedArtifactIcon({
    required this.color,
    this.artifact,
    this.size = 16,
    this.genericLink = false,
    super.key,
  }) : assert(
         genericLink || artifact != null,
         'Provide either artifact or genericLink: true',
       );

  /// Artifact whose kind and status select the glyph shape.
  final WindowLinkedArtifact? artifact;

  /// Overrides [artifact] to draw the generic link glyph (used when multiple
  /// non-PR links condense into a single count pill).
  final bool genericLink;

  /// Logical width and height of the icon box.
  final double size;

  /// Contrast-resolved ink color for the glyph stroke.
  final Color color;

  _ArtifactGlyphKind get _glyphKind {
    if (genericLink || artifact == null) return _ArtifactGlyphKind.link;
    final a = artifact!;
    return switch (a.kind) {
      LinkedArtifactKind.pullRequest => switch (a.status) {
        LinkedArtifactStatus.draft => _ArtifactGlyphKind.prDraft,
        LinkedArtifactStatus.merged => _ArtifactGlyphKind.prMerged,
        LinkedArtifactStatus.closed => _ArtifactGlyphKind.prClosed,
        _ => _ArtifactGlyphKind.prOpen,
      },
      LinkedArtifactKind.issue => switch (a.status) {
        LinkedArtifactStatus.closed => _ArtifactGlyphKind.issueClosed,
        _ => _ArtifactGlyphKind.issueOpen,
      },
      LinkedArtifactKind.ciRun => switch (a.status) {
        LinkedArtifactStatus.passed => _ArtifactGlyphKind.ciPassed,
        LinkedArtifactStatus.failed => _ArtifactGlyphKind.ciFailed,
        LinkedArtifactStatus.cancelled => _ArtifactGlyphKind.ciCancelled,
        _ => _ArtifactGlyphKind.ciRunning,
      },
      LinkedArtifactKind.preview => _ArtifactGlyphKind.preview,
      LinkedArtifactKind.deployment => _ArtifactGlyphKind.deployment,
      LinkedArtifactKind.document => _ArtifactGlyphKind.document,
      LinkedArtifactKind.link => _ArtifactGlyphKind.link,
    };
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _LinkedArtifactGlyphPainter(kind: _glyphKind, color: color),
      ),
    ),
  );
}

enum _ArtifactGlyphKind {
  prOpen,
  prDraft,
  prMerged,
  prClosed,
  issueOpen,
  issueClosed,
  ciRunning,
  ciPassed,
  ciFailed,
  ciCancelled,
  preview,
  deployment,
  document,
  link,
}

class _LinkedArtifactGlyphPainter extends CustomPainter {
  const _LinkedArtifactGlyphPainter({required this.kind, required this.color});

  final _ArtifactGlyphKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height) / 16.0;
    final dx = (size.width - 16.0 * s) / 2;
    final dy = (size.height - 16.0 * s) / 2;
    canvas
      ..save()
      ..translate(dx, dy)
      ..scale(s);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    switch (kind) {
      case _ArtifactGlyphKind.prOpen:
        _paintPrOpen(canvas, stroke);
      case _ArtifactGlyphKind.prDraft:
        _paintPrDraft(canvas, stroke);
      case _ArtifactGlyphKind.prMerged:
        _paintPrMerged(canvas, stroke);
      case _ArtifactGlyphKind.prClosed:
        _paintPrClosed(canvas, stroke);
      case _ArtifactGlyphKind.issueOpen:
        _paintIssueOpen(canvas, stroke, fill);
      case _ArtifactGlyphKind.issueClosed:
        _paintCircleCheck(canvas, stroke);
      case _ArtifactGlyphKind.ciRunning:
        _paintCiRunning(canvas, stroke, fill);
      case _ArtifactGlyphKind.ciPassed:
        _paintCircleCheck(canvas, stroke);
      case _ArtifactGlyphKind.ciFailed:
        _paintCiFailed(canvas, stroke);
      case _ArtifactGlyphKind.ciCancelled:
        _paintCiCancelled(canvas, stroke);
      case _ArtifactGlyphKind.preview:
        _paintPreview(canvas, stroke);
      case _ArtifactGlyphKind.deployment:
        _paintDeployment(canvas, stroke);
      case _ArtifactGlyphKind.document:
        _paintDocument(canvas, stroke);
      case _ArtifactGlyphKind.link:
        _paintLink(canvas, stroke);
    }

    canvas.restore();
  }

  void _paintPrOpen(Canvas canvas, Paint stroke) {
    // Left trunk with top & bottom nodes.
    canvas
      ..drawCircle(const Offset(4.2, 3.8), 1.8, stroke)
      ..drawCircle(const Offset(4.2, 12.2), 1.8, stroke)
      ..drawLine(const Offset(4.2, 5.6), const Offset(4.2, 10.4), stroke)
      // Right branch curving into top left, plus bottom node.
      ..drawCircle(const Offset(11.8, 12.2), 1.8, stroke);
    final branch = Path()
      ..moveTo(11.8, 10.4)
      ..lineTo(11.8, 6.4)
      ..quadraticBezierTo(11.8, 3.8, 9.2, 3.8)
      ..lineTo(8.3, 3.8);
    canvas.drawPath(branch, stroke);
    // Crisp directional chevron pointing toward the base branch.
    final arrow = Path()
      ..moveTo(9.8, 2.3)
      ..lineTo(8.1, 3.8)
      ..lineTo(9.8, 5.3);
    canvas.drawPath(arrow, stroke);
  }

  void _paintPrDraft(Canvas canvas, Paint stroke) {
    // Solid left trunk.
    canvas
      ..drawCircle(const Offset(4.2, 3.8), 1.8, stroke)
      ..drawCircle(const Offset(4.2, 12.2), 1.8, stroke)
      ..drawLine(const Offset(4.2, 5.6), const Offset(4.2, 10.4), stroke)
      // Bottom-right draft node and dotted/dashed branch track above it.
      ..drawCircle(const Offset(11.8, 12.2), 1.8, stroke)
      ..drawLine(const Offset(11.8, 8.9), const Offset(11.8, 10.4), stroke)
      ..drawLine(const Offset(11.8, 6.2), const Offset(11.8, 7.1), stroke)
      ..drawLine(const Offset(11.2, 3.9), const Offset(11.8, 4.5), stroke)
      ..drawLine(const Offset(8.5, 3.8), const Offset(9.5, 3.8), stroke);
  }

  void _paintPrMerged(Canvas canvas, Paint stroke) {
    // Left trunk with top & bottom nodes.
    canvas
      ..drawCircle(const Offset(4.2, 3.8), 1.8, stroke)
      ..drawCircle(const Offset(4.2, 12.2), 1.8, stroke)
      ..drawLine(const Offset(4.2, 5.6), const Offset(4.2, 10.4), stroke)
      // Right branch merging smoothly into the left trunk.
      ..drawCircle(const Offset(11.8, 11.2), 1.8, stroke);
    final merge = Path()
      ..moveTo(11.8, 9.4)
      ..cubicTo(11.8, 6.2, 7.2, 6.6, 4.2, 5.6);
    canvas.drawPath(merge, stroke);
  }

  void _paintPrClosed(Canvas canvas, Paint stroke) {
    // Left trunk.
    canvas
      ..drawCircle(const Offset(4.2, 3.8), 1.8, stroke)
      ..drawCircle(const Offset(4.2, 12.2), 1.8, stroke)
      ..drawLine(const Offset(4.2, 5.6), const Offset(4.2, 10.4), stroke)
      // Right node with short stem and crisp x mark above it.
      ..drawCircle(const Offset(11.8, 12.2), 1.8, stroke)
      ..drawLine(const Offset(11.8, 8.2), const Offset(11.8, 10.4), stroke)
      ..drawLine(const Offset(10, 2.6), const Offset(13.6, 6.2), stroke)
      ..drawLine(const Offset(13.6, 2.6), const Offset(10, 6.2), stroke);
  }

  void _paintIssueOpen(Canvas canvas, Paint stroke, Paint fill) {
    canvas
      ..drawCircle(const Offset(8, 8), 5.6, stroke)
      ..drawCircle(const Offset(8, 8), 1.4, fill);
  }

  void _paintCircleCheck(Canvas canvas, Paint stroke) {
    canvas.drawCircle(const Offset(8, 8), 5.6, stroke);
    final check = Path()
      ..moveTo(5.6, 8.1)
      ..lineTo(7.3, 9.8)
      ..lineTo(10.7, 6.2);
    canvas.drawPath(check, stroke);
  }

  void _paintCiRunning(Canvas canvas, Paint stroke, Paint fill) {
    canvas.drawCircle(const Offset(8, 8), 5.6, stroke);
    final play = Path()
      ..moveTo(6.8, 5.7)
      ..lineTo(10.6, 8)
      ..lineTo(6.8, 10.3)
      ..close();
    canvas.drawPath(play, fill);
  }

  void _paintCiFailed(Canvas canvas, Paint stroke) {
    canvas
      ..drawCircle(const Offset(8, 8), 5.6, stroke)
      ..drawLine(const Offset(6, 6), const Offset(10, 10), stroke)
      ..drawLine(const Offset(10, 6), const Offset(6, 10), stroke);
  }

  void _paintCiCancelled(Canvas canvas, Paint stroke) {
    canvas
      ..drawCircle(const Offset(8, 8), 5.6, stroke)
      ..drawLine(const Offset(5.6, 10.4), const Offset(10.4, 5.6), stroke);
  }

  void _paintPreview(Canvas canvas, Paint stroke) {
    canvas
      ..drawCircle(const Offset(8, 8), 5.6, stroke)
      ..drawLine(const Offset(2.6, 8), const Offset(13.4, 8), stroke)
      ..drawOval(
        Rect.fromCenter(center: const Offset(8, 8), width: 5.4, height: 11.2),
        stroke,
      );
  }

  void _paintDeployment(Canvas canvas, Paint stroke) {
    final arrow = Path()
      ..moveTo(8, 11.2)
      ..lineTo(8, 3.2)
      ..moveTo(5.1, 6)
      ..lineTo(8, 3.1)
      ..lineTo(10.9, 6);
    final tray = Path()
      ..moveTo(3.2, 10.4)
      ..lineTo(3.2, 12.2)
      ..quadraticBezierTo(3.2, 13, 4, 13)
      ..lineTo(12, 13)
      ..quadraticBezierTo(12.8, 13, 12.8, 12.2)
      ..lineTo(12.8, 10.4);
    canvas
      ..drawPath(arrow, stroke)
      ..drawPath(tray, stroke);
  }

  void _paintDocument(Canvas canvas, Paint stroke) {
    final page = Path()
      ..moveTo(4, 2.4)
      ..lineTo(9.4, 2.4)
      ..lineTo(12.4, 5.4)
      ..lineTo(12.4, 13.6)
      ..lineTo(4, 13.6)
      ..close();
    final fold = Path()
      ..moveTo(9.2, 2.4)
      ..lineTo(9.2, 5.6)
      ..lineTo(12.4, 5.6);
    canvas
      ..drawPath(page, stroke)
      ..drawPath(fold, stroke)
      ..drawLine(const Offset(6, 8.6), const Offset(10.4, 8.6), stroke)
      ..drawLine(const Offset(6, 11), const Offset(9.2, 11), stroke);
  }

  void _paintLink(Canvas canvas, Paint stroke) {
    canvas
      ..save()
      ..translate(8, 8)
      ..rotate(-math.pi / 4);
    final leftLoop = Path()
      ..moveTo(-1.2, -2.5)
      ..lineTo(-3.4, -2.5)
      ..arcToPoint(
        const Offset(-3.4, 2.5),
        radius: const Radius.circular(2.5),
        clockwise: false,
      )
      ..lineTo(-1.2, 2.5);
    final rightLoop = Path()
      ..moveTo(1.2, -2.5)
      ..lineTo(3.4, -2.5)
      ..arcToPoint(const Offset(3.4, 2.5), radius: const Radius.circular(2.5))
      ..lineTo(1.2, 2.5);
    canvas
      ..drawPath(leftLoop, stroke)
      ..drawPath(rightLoop, stroke)
      ..drawLine(const Offset(-2.6, 0), const Offset(2.6, 0), stroke)
      ..restore();
  }

  @override
  bool shouldRepaint(_LinkedArtifactGlyphPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.color != color;
}
