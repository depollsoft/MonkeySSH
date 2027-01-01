import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../domain/models/window_linked_artifact.dart';

/// Glyph variants painted by [LinkedArtifactIcon].
///
/// Exposed for unit and widget tests so glyph dispatch can be asserted
/// directly without inspecting painter internals.
@visibleForTesting
enum LinkedArtifactGlyphKind {
  /// Open pull request.
  prOpen,

  /// Draft pull request.
  prDraft,

  /// Merged pull request.
  prMerged,

  /// Closed pull request.
  prClosed,

  /// Open issue.
  issueOpen,

  /// Closed issue.
  issueClosed,

  /// Markdown file (`M↓`).
  fileMarkdown,

  /// Image file (framed landscape with sun).
  fileImage,

  /// Video file (widescreen frame with play triangle).
  fileVideo,

  /// HTML page (globe).
  fileHtml,

  /// PDF document (document with bookmark ribbon).
  filePdf,

  /// Audio file (beamed eighth notes).
  fileAudio,

  /// Source code file (`</>`).
  fileCode,

  /// Structured data or config file (`{ }`).
  fileData,

  /// Tabular or spreadsheet file (grid).
  fileSpreadsheet,

  /// Shell or command script (`>_`).
  fileShell,

  /// Diff or patch file (`±`).
  fileDiff,

  /// Archive or package file (archive box).
  fileArchive,

  /// Plain text or prose document (folded page with text lines).
  fileText,

  /// Generic fallback file (plain folded page).
  fileGeneric,

  /// Generic fallback web link (chain link).
  link,
}

/// Cohesive stroke-aligned vector glyph for [WindowLinkedArtifact] kinds,
/// states, and file types (PR states, issue states, Markdown, images, videos,
/// HTML, PDF, audio, code, data/config, spreadsheets, shell scripts, diffs,
/// archives, text documents, generic files, and fallback links).
///
/// Drawn on a normalized 16x16 grid with uniform 1.5px stroke weight so status
/// and artifact type read by shape alone without relying on color or Unicode
/// symbols.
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

  /// Artifact whose kind, status, and file type select the glyph shape.
  final WindowLinkedArtifact? artifact;

  /// Overrides [artifact] to draw the generic link glyph (used when multiple
  /// non-PR links condense into a single count pill).
  final bool genericLink;

  /// Logical width and height of the icon box.
  final double size;

  /// Contrast-resolved ink color for the glyph stroke.
  final Color color;

  /// Resolves the glyph variant drawn for [artifact].
  @visibleForTesting
  static LinkedArtifactGlyphKind resolveGlyphKind(
    WindowLinkedArtifact? artifact, {
    bool genericLink = false,
  }) {
    if (genericLink || artifact == null) return LinkedArtifactGlyphKind.link;
    return switch (artifact.kind) {
      LinkedArtifactKind.pullRequest => switch (artifact.status) {
        LinkedArtifactStatus.draft => LinkedArtifactGlyphKind.prDraft,
        LinkedArtifactStatus.merged => LinkedArtifactGlyphKind.prMerged,
        LinkedArtifactStatus.closed => LinkedArtifactGlyphKind.prClosed,
        _ => LinkedArtifactGlyphKind.prOpen,
      },
      LinkedArtifactKind.issue => switch (artifact.status) {
        LinkedArtifactStatus.closed => LinkedArtifactGlyphKind.issueClosed,
        _ => LinkedArtifactGlyphKind.issueOpen,
      },
      LinkedArtifactKind.file => switch (artifact.fileType) {
        LinkedArtifactFileType.markdown => LinkedArtifactGlyphKind.fileMarkdown,
        LinkedArtifactFileType.image => LinkedArtifactGlyphKind.fileImage,
        LinkedArtifactFileType.video => LinkedArtifactGlyphKind.fileVideo,
        LinkedArtifactFileType.html => LinkedArtifactGlyphKind.fileHtml,
        LinkedArtifactFileType.pdf => LinkedArtifactGlyphKind.filePdf,
        LinkedArtifactFileType.audio => LinkedArtifactGlyphKind.fileAudio,
        LinkedArtifactFileType.code => LinkedArtifactGlyphKind.fileCode,
        LinkedArtifactFileType.data => LinkedArtifactGlyphKind.fileData,
        LinkedArtifactFileType.spreadsheet =>
          LinkedArtifactGlyphKind.fileSpreadsheet,
        LinkedArtifactFileType.shell => LinkedArtifactGlyphKind.fileShell,
        LinkedArtifactFileType.diff => LinkedArtifactGlyphKind.fileDiff,
        LinkedArtifactFileType.archive => LinkedArtifactGlyphKind.fileArchive,
        LinkedArtifactFileType.text => LinkedArtifactGlyphKind.fileText,
        LinkedArtifactFileType.generic ||
        null => LinkedArtifactGlyphKind.fileGeneric,
      },
      LinkedArtifactKind.link => LinkedArtifactGlyphKind.link,
    };
  }

  /// Resolved glyph kind painted by this widget.
  @visibleForTesting
  LinkedArtifactGlyphKind get resolvedGlyphKind =>
      resolveGlyphKind(artifact, genericLink: genericLink);

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _LinkedArtifactGlyphPainter(
          kind: resolvedGlyphKind,
          color: color,
        ),
      ),
    ),
  );
}

class _LinkedArtifactGlyphPainter extends CustomPainter {
  const _LinkedArtifactGlyphPainter({required this.kind, required this.color});

  final LinkedArtifactGlyphKind kind;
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
      case LinkedArtifactGlyphKind.prOpen:
        _paintPrOpen(canvas, stroke);
      case LinkedArtifactGlyphKind.prDraft:
        _paintPrDraft(canvas, stroke);
      case LinkedArtifactGlyphKind.prMerged:
        _paintPrMerged(canvas, stroke);
      case LinkedArtifactGlyphKind.prClosed:
        _paintPrClosed(canvas, stroke);
      case LinkedArtifactGlyphKind.issueOpen:
        _paintIssueOpen(canvas, stroke, fill);
      case LinkedArtifactGlyphKind.issueClosed:
        _paintCircleCheck(canvas, stroke);
      case LinkedArtifactGlyphKind.fileMarkdown:
        _paintMarkdown(canvas, stroke);
      case LinkedArtifactGlyphKind.fileImage:
        _paintImage(canvas, stroke, fill);
      case LinkedArtifactGlyphKind.fileVideo:
        _paintVideo(canvas, stroke, fill);
      case LinkedArtifactGlyphKind.fileHtml:
        _paintHtml(canvas, stroke);
      case LinkedArtifactGlyphKind.filePdf:
        _paintPdf(canvas, stroke, fill);
      case LinkedArtifactGlyphKind.fileAudio:
        _paintAudio(canvas, stroke);
      case LinkedArtifactGlyphKind.fileCode:
        _paintCode(canvas, stroke);
      case LinkedArtifactGlyphKind.fileData:
        _paintData(canvas, stroke);
      case LinkedArtifactGlyphKind.fileSpreadsheet:
        _paintSpreadsheet(canvas, stroke);
      case LinkedArtifactGlyphKind.fileShell:
        _paintShell(canvas, stroke);
      case LinkedArtifactGlyphKind.fileDiff:
        _paintDiff(canvas, stroke);
      case LinkedArtifactGlyphKind.fileArchive:
        _paintArchive(canvas, stroke);
      case LinkedArtifactGlyphKind.fileText:
        _paintTextDocument(canvas, stroke);
      case LinkedArtifactGlyphKind.fileGeneric:
        _paintFoldedPage(canvas, stroke);
      case LinkedArtifactGlyphKind.link:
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

  void _paintMarkdown(Canvas canvas, Paint stroke) {
    // Crisp M on the left, down arrow on the right (universal Markdown mark).
    final letterM = Path()
      ..moveTo(1.6, 11.7)
      ..lineTo(1.6, 4.3)
      ..lineTo(4.65, 8.1)
      ..lineTo(7.7, 4.3)
      ..lineTo(7.7, 11.7);
    final arrowHead = Path()
      ..moveTo(10.6, 9.6)
      ..lineTo(12.5, 11.7)
      ..lineTo(14.4, 9.6);
    canvas
      ..drawPath(letterM, stroke)
      ..drawLine(const Offset(12.5, 4.3), const Offset(12.5, 11.7), stroke)
      ..drawPath(arrowHead, stroke);
  }

  void _paintImage(Canvas canvas, Paint stroke, Paint fill) {
    final frame = RRect.fromLTRBR(
      2.2,
      2.8,
      13.8,
      13.2,
      const Radius.circular(1.8),
    );
    canvas
      ..drawRRect(frame, stroke)
      ..drawCircle(const Offset(5.7, 5.9), 1.05, fill)
      ..save()
      ..clipRRect(frame);
    final mountains = Path()
      ..moveTo(2.4, 12.6)
      ..lineTo(6, 9.1)
      ..lineTo(8, 11)
      ..lineTo(10.7, 7.6)
      ..lineTo(13.8, 11.4);
    canvas
      ..drawPath(mountains, stroke)
      ..restore();
  }

  void _paintVideo(Canvas canvas, Paint stroke, Paint fill) {
    final frame = RRect.fromLTRBR(1.9, 3, 14.1, 13, const Radius.circular(2));
    final play = Path()
      ..moveTo(6.6, 5.5)
      ..lineTo(10.9, 8)
      ..lineTo(6.6, 10.5)
      ..close();
    canvas
      ..drawRRect(frame, stroke)
      ..drawPath(play, fill);
  }

  void _paintHtml(Canvas canvas, Paint stroke) {
    canvas
      ..drawCircle(const Offset(8, 8), 5.6, stroke)
      ..drawLine(const Offset(2.4, 8), const Offset(13.6, 8), stroke)
      ..drawOval(
        Rect.fromCenter(center: const Offset(8, 8), width: 5.4, height: 11.2),
        stroke,
      );
  }

  void _paintPdf(Canvas canvas, Paint stroke, Paint fill) {
    // Bound document with a filled bookmark ribbon and footer line.
    final page = RRect.fromLTRBR(
      3.3,
      2.2,
      12.7,
      13.8,
      const Radius.circular(1.6),
    );
    final ribbon = Path()
      ..moveTo(7.4, 2.2)
      ..lineTo(7.4, 8.3)
      ..lineTo(9.1, 6.9)
      ..lineTo(10.8, 8.3)
      ..lineTo(10.8, 2.2)
      ..close();
    canvas
      ..drawRRect(page, stroke)
      ..drawPath(ribbon, fill)
      ..drawLine(const Offset(5.6, 11.1), const Offset(10.4, 11.1), stroke);
  }

  void _paintAudio(Canvas canvas, Paint stroke) {
    canvas
      ..drawCircle(const Offset(4.5, 11.6), 1.65, stroke)
      ..drawCircle(const Offset(11.1, 10.6), 1.65, stroke)
      ..drawLine(const Offset(6.15, 11.6), const Offset(6.15, 4.3), stroke)
      ..drawLine(const Offset(12.75, 10.6), const Offset(12.75, 3.1), stroke)
      ..drawLine(const Offset(6.15, 4.3), const Offset(12.75, 3.1), stroke);
  }

  void _paintCode(Canvas canvas, Paint stroke) {
    final left = Path()
      ..moveTo(4.9, 5)
      ..lineTo(2, 8)
      ..lineTo(4.9, 11);
    final right = Path()
      ..moveTo(11.1, 5)
      ..lineTo(14, 8)
      ..lineTo(11.1, 11);
    canvas
      ..drawPath(left, stroke)
      ..drawLine(const Offset(9.1, 3.6), const Offset(6.9, 12.4), stroke)
      ..drawPath(right, stroke);
  }

  void _paintData(Canvas canvas, Paint stroke) {
    final leftBrace = Path()
      ..moveTo(5.9, 2.8)
      ..quadraticBezierTo(4.3, 2.8, 4.3, 4.5)
      ..lineTo(4.3, 6.4)
      ..quadraticBezierTo(4.3, 8, 2.6, 8)
      ..quadraticBezierTo(4.3, 8, 4.3, 9.6)
      ..lineTo(4.3, 11.5)
      ..quadraticBezierTo(4.3, 13.2, 5.9, 13.2);
    final rightBrace = Path()
      ..moveTo(10.1, 2.8)
      ..quadraticBezierTo(11.7, 2.8, 11.7, 4.5)
      ..lineTo(11.7, 6.4)
      ..quadraticBezierTo(11.7, 8, 13.4, 8)
      ..quadraticBezierTo(11.7, 8, 11.7, 9.6)
      ..lineTo(11.7, 11.5)
      ..quadraticBezierTo(11.7, 13.2, 10.1, 13.2);
    canvas
      ..drawPath(leftBrace, stroke)
      ..drawPath(rightBrace, stroke);
  }

  void _paintSpreadsheet(Canvas canvas, Paint stroke) {
    final frame = RRect.fromLTRBR(
      2.2,
      2.8,
      13.8,
      13.2,
      const Radius.circular(1.6),
    );
    canvas
      ..drawRRect(frame, stroke)
      ..drawLine(const Offset(2.2, 6.3), const Offset(13.8, 6.3), stroke)
      ..drawLine(const Offset(2.2, 9.8), const Offset(13.8, 9.8), stroke)
      ..drawLine(const Offset(6.5, 6.3), const Offset(6.5, 13.2), stroke);
  }

  void _paintShell(Canvas canvas, Paint stroke) {
    final prompt = Path()
      ..moveTo(2.5, 4.5)
      ..lineTo(6.6, 8)
      ..lineTo(2.5, 11.5);
    canvas
      ..drawPath(prompt, stroke)
      ..drawLine(const Offset(8.1, 11.5), const Offset(13.5, 11.5), stroke);
  }

  void _paintDiff(Canvas canvas, Paint stroke) {
    canvas
      ..drawLine(const Offset(5, 5.8), const Offset(11, 5.8), stroke)
      ..drawLine(const Offset(8, 2.8), const Offset(8, 8.8), stroke)
      ..drawLine(const Offset(5, 12), const Offset(11, 12), stroke);
  }

  void _paintArchive(Canvas canvas, Paint stroke) {
    final lid = RRect.fromLTRBR(1.9, 2.8, 14.1, 5.9, const Radius.circular(1));
    final body = Path()
      ..moveTo(3, 5.9)
      ..lineTo(3, 12)
      ..quadraticBezierTo(3, 13.2, 4.2, 13.2)
      ..lineTo(11.8, 13.2)
      ..quadraticBezierTo(13, 13.2, 13, 12)
      ..lineTo(13, 5.9);
    canvas
      ..drawRRect(lid, stroke)
      ..drawPath(body, stroke)
      ..drawLine(const Offset(6.3, 9.1), const Offset(9.7, 9.1), stroke);
  }

  void _paintFoldedPage(Canvas canvas, Paint stroke) {
    final page = Path()
      ..moveTo(3.8, 2.4)
      ..lineTo(9.4, 2.4)
      ..lineTo(12.4, 5.4)
      ..lineTo(12.4, 13.6)
      ..lineTo(3.8, 13.6)
      ..close();
    final fold = Path()
      ..moveTo(9.2, 2.4)
      ..lineTo(9.2, 5.6)
      ..lineTo(12.4, 5.6);
    canvas
      ..drawPath(page, stroke)
      ..drawPath(fold, stroke);
  }

  void _paintTextDocument(Canvas canvas, Paint stroke) {
    _paintFoldedPage(canvas, stroke);
    canvas
      ..drawLine(const Offset(5.9, 8.6), const Offset(10.3, 8.6), stroke)
      ..drawLine(const Offset(5.9, 11), const Offset(9.1, 11), stroke);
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
