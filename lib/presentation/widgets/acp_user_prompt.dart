import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownTapLinkCallback;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_chat_typography.dart';
import 'acp_inline_image.dart';
import 'acp_markdown.dart';
import 'acp_markdown_paths.dart';
import 'acp_markdown_virtualization.dart';
import 'acp_path_text.dart';
import 'acp_resource_chip.dart';
import 'acp_trailing_corner.dart';

final Expando<_LargeUserTextMeta> _largeUserTextMetaCache =
    Expando<_LargeUserTextMeta>('ACP large user text metadata');

final class _LargeUserTextMeta {
  const _LargeUserTextMeta({
    required this.lineCount,
    required this.byteLength,
    required this.preview,
  });

  final int lineCount;
  final int byteLength;
  final String preview;

  String get metaLabel {
    final lines = lineCount == 1 ? '1 line' : '$lineCount lines';
    return '$lines · ${formatResourceSize(byteLength)}';
  }
}

_LargeUserTextMeta _resolveLargeUserTextMeta(AcpTextPart part) =>
    _largeUserTextMetaCache[part] ??= _LargeUserTextMeta(
      lineCount: acpUserTextLineCount(part.text),
      byteLength: acpTextUtf8ByteLength(part.text),
      preview: acpUserTextPreview(part.text),
    );

String _displaySegmentText(
  String text, {
  required bool stripSingleTrailingNewline,
}) {
  if (!stripSingleTrailingNewline) return text;
  if (text.endsWith('\r\n')) return text.substring(0, text.length - 2);
  if (text.endsWith('\n')) return text.substring(0, text.length - 1);
  return text;
}

/// A submitted set of answers, using the same surface and time as a prompt.
/// Both the question and the reply are plain text, including any Markdown.
class AcpQuestionResponseView extends StatelessWidget {
  /// Creates a response bubble.
  const AcpQuestionResponseView({
    required this.entry,
    this.trailing,
    this.trailingActions,
    super.key,
  });

  /// The submitted questions and answers.
  final AcpQuestionResponseEntry entry;

  /// The time that opens the copy action.
  final Widget? trailing;

  /// The action shown beside [trailing].
  final Widget? trailingActions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final answerStyle = theme.textTheme.bodyLarge?.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w600,
    );
    const inset = AcpUserPromptView._inset;
    return Semantics(
      container: true,
      label: entry.answers.length == 1 ? 'Your answer' : 'Your answers',
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: scheme.surfaceContainerHighest,
          shape: AcpUserPromptBubbleShape(
            radius: const Radius.circular(FluttyTheme.radiusMd),
            side: BorderSide(color: scheme.outline),
            paintTop: true,
            paintBottom: true,
          ),
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            inset,
            inset,
            inset,
            trailing == null ? inset : FluttyTheme.spacingXs,
          ),
          child: AcpTrailingCorner(
            corner: trailing,
            actions: trailingActions,
            reserveTapArea: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: FluttyTheme.spacingMd,
              children: [
                for (final reply in entry.answers)
                  Semantics(
                    container: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: FluttyTheme.spacingXs,
                      children: [
                        Text(reply.question, style: muted),
                        if (reply.answer case final answer?)
                          Text(answer, style: answerStyle),
                        if (reply.note case final note?)
                          Text(
                            note,
                            style: reply.answer == null ? answerStyle : muted,
                            semanticsLabel: 'Note: $note',
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Border shape for one virtual segment of a user prompt bubble.
///
/// Omits the horizontal stroke on touching segment edges while keeping rounded
/// corners on the outer top and bottom segments, so a multi-segment prompt
/// renders as one continuous card without internal seams.
@immutable
class AcpUserPromptBubbleShape extends ShapeBorder {
  /// Creates a segmented user-prompt bubble shape.
  const AcpUserPromptBubbleShape({
    required this.radius,
    required this.side,
    required this.paintTop,
    required this.paintBottom,
  });

  /// Corner radius applied to the outer top and/or bottom edges.
  final Radius radius;

  /// Stroke style for the outer border.
  final BorderSide side;

  /// Whether this segment owns the bubble's top edge and top corners.
  final bool paintTop;

  /// Whether this segment owns the bubble's bottom edge and bottom corners.
  final bool paintBottom;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.fromLTRB(
    side.width,
    paintTop ? side.width : 0,
    side.width,
    paintBottom ? side.width : 0,
  );

  @override
  ShapeBorder scale(double t) => AcpUserPromptBubbleShape(
    radius: radius * t,
    side: side.scale(t),
    paintTop: paintTop,
    paintBottom: paintBottom,
  );

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) {
    final width = side.width;
    final inner = Rect.fromLTRB(
      rect.left + width,
      paintTop ? rect.top + width : rect.top,
      rect.right - width,
      paintBottom ? rect.bottom - width : rect.bottom,
    );
    final innerRadius = Radius.elliptical(
      math.max(0, radius.x - width),
      math.max(0, radius.y - width),
    );
    return Path()..addRRect(
      RRect.fromRectAndCorners(
        inner,
        topLeft: paintTop ? innerRadius : Radius.zero,
        topRight: paintTop ? innerRadius : Radius.zero,
        bottomLeft: paintBottom ? innerRadius : Radius.zero,
        bottomRight: paintBottom ? innerRadius : Radius.zero,
      ),
    );
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRRect(
        RRect.fromRectAndCorners(
          rect,
          topLeft: paintTop ? radius : Radius.zero,
          topRight: paintTop ? radius : Radius.zero,
          bottomLeft: paintBottom ? radius : Radius.zero,
          bottomRight: paintBottom ? radius : Radius.zero,
        ),
      );

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none ||
        side.width <= 0 ||
        rect.width <= side.width ||
        rect.height <= 0) {
      return;
    }
    final paint = side.toPaint();
    final half = side.width / 2;
    if (paintTop && paintBottom) {
      if (rect.height <= side.width) return;
      final strokeRadius = Radius.elliptical(
        math.max(0, radius.x - half),
        math.max(0, radius.y - half),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(half), strokeRadius),
        paint,
      );
      return;
    }
    final left = rect.left + half;
    final right = rect.right - half;
    if (left >= right) return;
    if (!paintTop && !paintBottom) {
      canvas
        ..drawLine(Offset(left, rect.top), Offset(left, rect.bottom), paint)
        ..drawLine(Offset(right, rect.top), Offset(right, rect.bottom), paint);
      return;
    }
    final maxRx = (right - left) / 2;
    if (paintTop) {
      final top = rect.top + half;
      final bottom = rect.bottom;
      final rx = math.min(math.max<double>(0, radius.x - half), maxRx);
      final ry = math.min(
        math.max<double>(0, radius.y - half),
        math.max<double>(0, bottom - top),
      );
      final path = Path()
        ..moveTo(left, bottom)
        ..lineTo(left, top + ry)
        ..arcToPoint(Offset(left + rx, top), radius: Radius.elliptical(rx, ry))
        ..lineTo(right - rx, top)
        ..arcToPoint(Offset(right, top + ry), radius: Radius.elliptical(rx, ry))
        ..lineTo(right, bottom);
      canvas.drawPath(path, paint);
      return;
    }
    final top = rect.top;
    final bottom = rect.bottom - half;
    final rx = math.min(math.max<double>(0, radius.x - half), maxRx);
    final ry = math.min(
      math.max<double>(0, radius.y - half),
      math.max<double>(0, bottom - top),
    );
    final path = Path()
      ..moveTo(left, top)
      ..lineTo(left, bottom - ry)
      ..arcToPoint(
        Offset(left + rx, bottom),
        radius: Radius.elliptical(rx, ry),
        clockwise: false,
      )
      ..lineTo(right - rx, bottom)
      ..arcToPoint(
        Offset(right, bottom - ry),
        radius: Radius.elliptical(rx, ry),
        clockwise: false,
      )
      ..lineTo(right, top);
    canvas.drawPath(path, paint);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpUserPromptBubbleShape &&
          radius == other.radius &&
          side == other.side &&
          paintTop == other.paintTop &&
          paintBottom == other.paintBottom;

  @override
  int get hashCode => Object.hash(radius, side, paintTop, paintBottom);
}

/// Returns the widget key anchoring part [sourcePartIndex] of [entryId] when
/// rendered inside an unsegmented [AcpUserPromptParts] column.
ValueKey<String> acpUserPromptPartAnchorKey(
  String entryId,
  int sourcePartIndex,
) => ValueKey<String>('acp-user-prompt-part-$entryId-$sourcePartIndex');

/// Renders the ordered content parts of an [AcpUserPromptEntry].
///
/// Text parts render as selectable Markdown (collapsing large pasted/long text
/// parts behind an expandable preview when [onTogglePartExpanded] is
/// supplied), image parts render inline via [AcpInlineImage], audio parts
/// render as an [AcpAudioPlayer], and file/resource parts render as
/// [AcpResourceChip]s — the prompt is never flattened to a single string.
class AcpUserPromptParts extends StatelessWidget {
  /// Creates an ordered user prompt parts column.
  const AcpUserPromptParts({
    required this.entry,
    super.key,
    this.parts,
    this.partSourceIndex,
    this.textChunkIndex,
    this.textChunkCount,
    this.continuesIntoNextText = false,
    this.stretch = false,
    this.compact = false,
    this.expandedPartIndices = const <int>{},
    this.onTogglePartExpanded,
    this.toggleFocusNodeForPart,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onCopyText,
    this.onTapLink,
    this.onCopyCode,
  });

  /// The prompt entry owning [parts].
  final AcpUserPromptEntry entry;

  /// Ordered content rendered by this column; defaults to [entry.parts].
  final List<AcpPromptPart>? parts;

  /// Index in [entry.parts] that [parts] came from, when virtually split.
  final int? partSourceIndex;

  /// Zero-based chunk index within a split expanded text part.
  final int? textChunkIndex;

  /// Total chunk count within a split expanded text part.
  final int? textChunkCount;

  /// Whether the following segment directly continues this text chunk.
  final bool continuesIntoNextText;

  /// Whether to stretch children across the cross axis.
  final bool stretch;

  /// Renders tighter body copy and single-line resource chips suited for
  /// expanded rows inside a queued-message stack.
  final bool compact;

  /// Part indices in [entry.parts] whose collapsible large text is expanded.
  final Set<int> expandedPartIndices;

  /// Toggles expansion of the collapsible text part at `partIndex`.
  final void Function(
    int partIndex, {
    bool scrollToEntryOnCollapse,
    bool restoreFocus,
  })?
  onTogglePartExpanded;

  /// Returns a persistent [FocusNode] for the disclosure control of `partIndex`
  /// so keyboard activation keeps focus on the replacement toggle.
  final FocusNode? Function(int partIndex)? toggleFocusNodeForPart;

  /// Resolver for non-inline image parts.
  final AcpImageResolver? imageResolver;

  /// Called when an image part is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called when a resource part is opened.
  final ValueChanged<AcpResourceRef>? onOpenResource;

  /// Called when a resource part is copied.
  final ValueChanged<AcpResourceRef>? onCopyResource;

  /// Copies full text from a collapsible block and announces [label].
  final void Function(String text, String label)? onCopyText;

  /// Opens Markdown links and detected remote paths in the prompt.
  final MarkdownTapLinkCallback? onTapLink;

  /// Called after copying a code block from the prompt.
  final ValueChanged<String>? onCopyCode;

  void _copyFullText(String text) {
    final handler = onCopyText;
    if (handler != null) {
      handler(text, 'Text');
      return;
    }
    unawaited(Clipboard.setData(ClipboardData(text: text)));
  }

  Widget _buildTextPart(
    BuildContext context,
    AcpTextPart part, {
    required int sourceIndex,
  }) {
    final theme = Theme.of(context);
    final textStyle = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurface,
      fontSize: compact ? 14 : 15,
      height: compact ? 1.38 : 1.5,
    );
    final original =
        sourceIndex >= 0 &&
            sourceIndex < entry.parts.length &&
            entry.parts[sourceIndex] is AcpTextPart
        ? entry.parts[sourceIndex] as AcpTextPart
        : part;
    final toggle = onTogglePartExpanded;
    final collapsible =
        toggle != null && shouldCollapseAcpUserText(original.text);
    Widget buildBody() {
      final text = _displaySegmentText(
        part.text,
        stripSingleTrailingNewline: continuesIntoNextText,
      );
      if (!mayContainAcpPromptMarkdown(text)) {
        return DefaultTextStyle.merge(
          textWidthBasis: TextWidthBasis.longestLine,
          child: AcpPathText(
            text: text,
            onTapPath: acpPathTapHandler(onTapLink),
            style: textStyle,
          ),
        );
      }
      return AcpMarkdown(
        data: text,
        proseStyle: textStyle,
        onTapLink: onTapLink,
        imageResolver: imageResolver,
        onTapImage: onTapImage,
        onCopyCode: onCopyCode,
      );
    }

    if (!collapsible) return buildBody();

    final isExpanded =
        textChunkCount != null || expandedPartIndices.contains(sourceIndex);
    final meta = _resolveLargeUserTextMeta(original);
    final toggleFocusNode = toggleFocusNodeForPart?.call(sourceIndex);
    if (!isExpanded) {
      return _CollapsedUserTextBlock(
        toggleKey: ValueKey('acp-user-text-toggle-${entry.id}-$sourceIndex'),
        copyKey: ValueKey('acp-user-text-copy-${entry.id}-$sourceIndex'),
        focusNode: toggleFocusNode,
        meta: meta,
        onExpand: () => toggle(
          sourceIndex,
          restoreFocus: toggleFocusNode?.hasPrimaryFocus ?? false,
        ),
        onCopy: () => _copyFullText(original.text),
      );
    }

    final isFirstChunk = textChunkIndex == null || textChunkIndex == 0;
    final isLastChunk =
        textChunkIndex == null ||
        textChunkCount == null ||
        textChunkIndex == textChunkCount! - 1;
    final body = buildBody();
    if (!isFirstChunk && !isLastChunk) {
      return body;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isFirstChunk) ...[
          _ExpandedUserTextHeader(
            toggleKey: ValueKey(
              'acp-user-text-toggle-${entry.id}-$sourceIndex',
            ),
            copyKey: ValueKey('acp-user-text-copy-${entry.id}-$sourceIndex'),
            focusNode: toggleFocusNode,
            meta: meta,
            onCollapse: () => toggle(
              sourceIndex,
              restoreFocus: toggleFocusNode?.hasPrimaryFocus ?? false,
            ),
            onCopy: () => _copyFullText(original.text),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
        body,
        if (isLastChunk) ...[
          const SizedBox(height: FluttyTheme.spacingSm),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: _CollapseFooterButton(
              key: ValueKey(
                'acp-user-text-collapse-footer-${entry.id}-$sourceIndex',
              ),
              onCollapse: ({required bool restoreFocus}) => toggle(
                sourceIndex,
                scrollToEntryOnCollapse: true,
                restoreFocus: restoreFocus,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPart(
    BuildContext context,
    AcpPromptPart part, {
    required int sourceIndex,
  }) {
    switch (part) {
      case AcpTextPart():
        return _buildTextPart(context, part, sourceIndex: sourceIndex);
      case AcpImagePart(:final image):
        return Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: stretch ? null : 1,
          child: AcpInlineImage(
            image: image,
            resolver: imageResolver,
            onTap: onTapImage,
          ),
        );
      case AcpAudioPart(:final clip):
        return Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: stretch ? null : 1,
          child: AcpAudioPlayer(clip: clip),
        );
      case AcpResourcePart(:final resource):
        return Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: stretch ? null : 1,
          child: compact
              ? _CompactResourceChip(
                  resource: resource,
                  onOpen: onOpenResource,
                  onCopy: onCopyResource,
                )
              : AcpResourceChip(
                  resource: resource,
                  onOpen: onOpenResource,
                  onCopy: onCopyResource,
                ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final visibleParts = parts ?? entry.parts;
    final anchorParts = parts == null;
    final partGap = compact ? 6.0 : FluttyTheme.spacingSm;
    return Column(
      crossAxisAlignment: stretch
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < visibleParts.length; i++) ...[
          if (i > 0) SizedBox(height: partGap),
          if (anchorParts)
            KeyedSubtree(
              key: acpUserPromptPartAnchorKey(entry.id, i),
              child: _buildPart(context, visibleParts[i], sourceIndex: i),
            )
          else
            _buildPart(
              context,
              visibleParts[i],
              sourceIndex: partSourceIndex ?? i,
            ),
        ],
      ],
    );
  }
}

class _CompactResourceChip extends StatelessWidget {
  const _CompactResourceChip({
    required this.resource,
    this.onOpen,
    this.onCopy,
  });

  final AcpResourceRef resource;
  final ValueChanged<AcpResourceRef>? onOpen;
  final ValueChanged<AcpResourceRef>? onCopy;

  IconData get _icon {
    if (resource.text != null) return Icons.article_outlined;
    final mime = resource.mimeType ?? '';
    if (mime.startsWith('image/')) return Icons.image_outlined;
    if (mime.startsWith('audio/')) return Icons.audio_file_outlined;
    if (mime.startsWith('text/') ||
        mime.contains('json') ||
        mime.contains('xml')) {
      return Icons.description_outlined;
    }
    final uri = resource.uri;
    if (uri.startsWith('http://') || uri.startsWith('https://')) {
      return Icons.link_rounded;
    }
    return Icons.insert_drive_file_outlined;
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: resource.uri));
    onCopy?.call(resource);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = scheme.surfaceContainerLow;
    final muted = legibleColor(scheme.onSurfaceVariant, background: fill);
    final mono = AcpChatTypography.monoStyleOf(context);
    final open = onOpen;
    final radius = BorderRadius.circular(FluttyTheme.radiusSm);

    final labelBody = ConstrainedBox(
      constraints: const BoxConstraints(
        minWidth: kMinInteractiveDimension,
        minHeight: kMinInteractiveDimension,
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 8, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_icon, size: 15, color: muted),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                resource.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: mono.copyWith(
                  fontSize: 12,
                  height: 1.25,
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    final openTarget = Semantics(
      container: true,
      label: 'File ${resource.displayName}',
      button: open != null,
      child: open == null
          ? labelBody
          : InkWell(onTap: () => open(resource), child: labelBody),
    );

    final copyTarget = Tooltip(
      message: 'Copy path',
      child: InkWell(
        onTap: _copy,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: kMinInteractiveDimension,
            minHeight: kMinInteractiveDimension,
          ),
          child: Center(
            widthFactor: 1,
            child: Icon(
              Icons.copy_rounded,
              size: 16,
              color: muted,
              semanticLabel: 'Copy path',
            ),
          ),
        ),
      ),
    );

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(color: fill, borderRadius: radius),
        child: ClipRRect(
          borderRadius: radius,
          child: Material(
            type: MaterialType.transparency,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: openTarget),
                SizedBox(
                  width: 1,
                  height: 20,
                  child: ColoredBox(color: scheme.outlineVariant),
                ),
                copyTarget,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders a user prompt, preserving the order of its content parts.
///
/// Text parts render as selectable Markdown (collapsing large pasted/long text
/// parts behind an expandable preview when [onTogglePartExpanded] is
/// supplied), image parts render inline via [AcpInlineImage], audio parts
/// render as an [AcpAudioPlayer], and file/resource parts render as
/// [AcpResourceChip]s — the prompt is never flattened to a single string.
class AcpUserPromptView extends StatelessWidget {
  /// Creates a user prompt view.
  const AcpUserPromptView({
    required this.entry,
    super.key,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onCopyText,
    this.onTapLink,
    this.onCopyCode,
    this.onSteer,
    this.steerEnabled = true,
    this.steering = false,
    this.onEdit,
    this.onCancel,
    this.editing = false,
    this.parts,
    this.segmentIndex,
    this.segmentCount,
    this.partSourceIndex,
    this.textChunkIndex,
    this.textChunkCount,
    this.continuesPreviousText = false,
    this.continuesIntoNextText = false,
    this.expandedPartIndices = const <int>{},
    this.onTogglePartExpanded,
    this.toggleFocusNodeForPart,
    this.trailing,
    this.trailingActions,
  });

  /// The prompt entry to render.
  final AcpUserPromptEntry entry;

  /// Resolver for non-inline image parts.
  final AcpImageResolver? imageResolver;

  /// Called when an image part is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called when a resource part is opened.
  final ValueChanged<AcpResourceRef>? onOpenResource;

  /// Called when a resource part is copied.
  final ValueChanged<AcpResourceRef>? onCopyResource;

  /// Copies full text from a collapsible block and announces [label].
  final void Function(String text, String label)? onCopyText;

  /// Opens Markdown links and detected remote paths in the prompt.
  final MarkdownTapLinkCallback? onTapLink;

  /// Called after copying a code block from the prompt.
  final ValueChanged<String>? onCopyCode;

  /// Offers this prompt to the running turn. Null when the agent cannot
  /// steer, which leaves the header without a Steer button.
  final ValueChanged<String>? onSteer;

  /// Whether Steer can be used right now. It is disabled rather than removed
  /// while it is not, such as while another prompt is steering, so the header
  /// keeps its layout.
  final bool steerEnabled;

  /// Whether the steering request is awaiting acknowledgement.
  final bool steering;

  /// Opens this queued prompt in the composer to replace it in-place.
  final ValueChanged<String>? onEdit;

  /// Cancels and removes this queued prompt before it is sent.
  final ValueChanged<String>? onCancel;

  /// Whether this queued prompt is currently open for editing in the composer.
  final bool editing;

  /// Ordered content rendered by this virtual segment.
  final List<AcpPromptPart>? parts;

  /// Zero-based virtual segment index, when this prompt is split.
  final int? segmentIndex;

  /// Total virtual segment count, when this prompt is split.
  final int? segmentCount;

  /// Index in [entry.parts] that this virtual segment came from, when split.
  final int? partSourceIndex;

  /// Zero-based chunk index within a split expanded text part.
  final int? textChunkIndex;

  /// Total chunk count within a split expanded text part.
  final int? textChunkCount;

  /// Whether this segment directly continues the preceding text chunk.
  final bool continuesPreviousText;

  /// Whether the following segment directly continues this text chunk.
  final bool continuesIntoNextText;

  /// Part indices in [entry.parts] whose collapsible large text is expanded.
  final Set<int> expandedPartIndices;

  /// Toggles expansion of the collapsible text part at `partIndex`.
  final void Function(
    int partIndex, {
    bool scrollToEntryOnCollapse,
    bool restoreFocus,
  })?
  onTogglePartExpanded;

  /// Returns a persistent [FocusNode] for the disclosure control of `partIndex`
  /// so keyboard activation keeps focus on the replacement toggle.
  final FocusNode? Function(int partIndex)? toggleFocusNodeForPart;

  /// Shown in the bubble's bottom-trailing corner, on its last line when
  /// there is room: the prompt's time, which opens its actions.
  final Widget? trailing;

  /// The prompt's actions, shown beside [trailing] while it is open.
  final Widget? trailingActions;

  /// Inset of the card's content from its border.
  static const double _inset = 14;

  /// Height of the queued status row: the Steer button's touch target, which
  /// meets Android's 48 dp minimum as well as iOS's 44 pt.
  static const double _headerHeight = kMinInteractiveDimension;

  /// Padding between the Steer button's label and the edge of its target.
  static const double _steerLabelInset = 10;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final index = segmentIndex;
    final count = segmentCount;
    final isFirstSegment = index == null || index == 0;
    final isLastSegment = index == null || count == null || index == count - 1;
    // The timestamp's tap target already leaves space below its label.
    final bottomInset = trailing != null
        ? FluttyTheme.spacingXs
        : isLastSegment
        ? _inset
        : 0.0;
    const radius = Radius.circular(FluttyTheme.radiusMd);
    final showStatus = entry.queued && isFirstSegment;
    final topInset = showStatus
        ? 0.0
        : isFirstSegment
        ? _inset
        : continuesPreviousText
        ? 0.0
        : FluttyTheme.spacingSm;
    // Steering keeps the action slot's size, hidden, so the header occupies
    // the same space whether or not it wrapped at a narrow width or large text.
    final hasSteerSlot =
        showStatus && onSteer != null && entry.localMessageId != null;
    final hasEditSlot =
        showStatus && onEdit != null && entry.localMessageId != null;
    final hasCancelSlot =
        showStatus && onCancel != null && entry.localMessageId != null;
    final hasActionSlot = hasSteerSlot || hasEditSlot || hasCancelSlot;
    final hasTrailingIcon = hasEditSlot || hasCancelSlot;
    final isSegmented = index != null && count != null && count > 1;
    final segmentDescription = isSegmented
        ? ', part ${index + 1} of $count'
        : '';

    Widget buildBadge({required bool steering, required bool editing}) {
      final accent = editing
          ? legibleColor(scheme.primary, background: scheme.surfaceContainerLow)
          : scheme.onSurfaceVariant;
      return DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingSm,
            vertical: FluttyTheme.spacingXs,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                steering
                    ? Icons.turn_right_rounded
                    : editing
                    ? Icons.edit_outlined
                    : Icons.schedule,
                size: 13,
                color: accent,
              ),
              const SizedBox(width: FluttyTheme.spacingXs),
              Flexible(
                child: Text(
                  steering
                      ? 'steering…'
                      : editing
                      ? 'editing'
                      : 'queued',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AcpChatTypography.monoStyleOf(context).copyWith(
                    color: accent,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final badge = buildBadge(steering: steering, editing: editing);
    final steerButton = hasSteerSlot
        ? TextButton.icon(
            onPressed: steering || !steerEnabled || editing
                ? null
                : () => onSteer!(entry.localMessageId!),
            style: TextButton.styleFrom(
              minimumSize: const Size.square(_headerHeight),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: _steerLabelInset),
              foregroundColor: legibleColor(
                scheme.primary,
                background: scheme.surfaceContainerHighest,
              ),
            ),
            icon: const Icon(Icons.turn_right_rounded, size: 18),
            label: const Text('Steer now'),
          )
        : null;
    final actionControls = !hasActionSlot
        ? null
        : (!hasTrailingIcon && steerButton != null)
        ? steerButton
        : Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ?steerButton,
              if (hasEditSlot)
                IconButton(
                  key: const ValueKey('acp-queued-edit'),
                  tooltip: 'Edit queued message',
                  onPressed: steering || editing
                      ? null
                      : () => onEdit!(entry.localMessageId!),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 44,
                    height: _headerHeight,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    minimumSize: const Size(44, _headerHeight),
                  ),
                  iconSize: 18,
                  color: scheme.onSurfaceVariant,
                  icon: const Icon(Icons.edit_outlined),
                ),
              if (hasCancelSlot)
                IconButton(
                  key: const ValueKey('acp-queued-cancel'),
                  tooltip: 'Cancel queued message',
                  onPressed: steering
                      ? null
                      : () => onCancel!(entry.localMessageId!),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 44,
                    height: _headerHeight,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    minimumSize: const Size(44, _headerHeight),
                  ),
                  iconSize: 18,
                  color: scheme.onSurfaceVariant,
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
          );

    return Semantics(
      container: true,
      label: showStatus
          ? 'Your message, ${steering
                ? 'steering'
                : editing
                ? 'editing'
                : 'queued'}$segmentDescription'
          : 'Your message$segmentDescription',
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: entry.queued
              ? scheme.surfaceContainerHighest
              : scheme.primaryContainer,
          shape: AcpUserPromptBubbleShape(
            radius: radius,
            side: BorderSide(
              color: editing && entry.queued
                  ? scheme.primary
                  : (entry.queued ? scheme.outline : scheme.primaryContainer),
            ),
            paintTop: isFirstSegment,
            paintBottom: isLastSegment,
          ),
        ),
        child: Column(
          crossAxisAlignment: isSegmented
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showStatus)
              Padding(
                // The action buttons' touch targets are the header: the card
                // adds no padding around them, and their visual edges line up
                // with the card inset.
                padding: EdgeInsetsDirectional.only(
                  start: _inset,
                  end: hasTrailingIcon
                      ? 2
                      : hasSteerSlot
                      ? _inset - _steerLabelInset
                      : _inset,
                ),
                child: actionControls != null
                    ? OverflowBar(
                        alignment: MainAxisAlignment.spaceBetween,
                        spacing: FluttyTheme.spacingSm,
                        overflowAlignment: OverflowBarAlignment.end,
                        children: [
                          // Room for the wider `steering…` label too, so a
                          // header that just fits on one row still fits once
                          // steering starts.
                          Stack(
                            alignment: AlignmentDirectional.centerStart,
                            children: [
                              Visibility(
                                visible: false,
                                maintainSize: true,
                                maintainAnimation: true,
                                maintainState: true,
                                child: buildBadge(
                                  steering: true,
                                  editing: false,
                                ),
                              ),
                              badge,
                            ],
                          ),
                          Visibility(
                            visible: !steering,
                            maintainSize: true,
                            maintainAnimation: true,
                            maintainState: true,
                            child: actionControls,
                          ),
                        ],
                      )
                    : ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: _headerHeight,
                        ),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          heightFactor: 1,
                          child: badge,
                        ),
                      ),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                _inset,
                topInset,
                _inset,
                bottomInset,
              ),
              child: AcpTrailingCorner(
                corner: trailing,
                actions: trailingActions,
                // Keeps the bubble's bottom inset and the corner inside it.
                reserveTapArea: true,
                shrinkWrap: !isSegmented && !entry.queued,
                child: AcpUserPromptParts(
                  entry: entry,
                  parts: parts,
                  partSourceIndex: partSourceIndex,
                  textChunkIndex: textChunkIndex,
                  textChunkCount: textChunkCount,
                  continuesIntoNextText: continuesIntoNextText,
                  stretch: isSegmented,
                  expandedPartIndices: expandedPartIndices,
                  onTogglePartExpanded: onTogglePartExpanded,
                  toggleFocusNodeForPart: toggleFocusNodeForPart,
                  imageResolver: imageResolver,
                  onTapImage: onTapImage,
                  onOpenResource: onOpenResource,
                  onCopyResource: onCopyResource,
                  onCopyText: onCopyText,
                  onTapLink: onTapLink,
                  onCopyCode: onCopyCode,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CollapsedUserTextBlock extends StatelessWidget {
  const _CollapsedUserTextBlock({
    required this.toggleKey,
    required this.copyKey,
    required this.meta,
    required this.onExpand,
    required this.onCopy,
    this.focusNode,
  });

  final Key toggleKey;
  final Key copyKey;
  final FocusNode? focusNode;
  final _LargeUserTextMeta meta;
  final VoidCallback onExpand;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final preview = meta.preview;
    final borderRadius = BorderRadius.circular(FluttyTheme.radiusSm);
    return Semantics(
      container: true,
      button: true,
      expanded: false,
      label: 'Collapsed text, ${meta.metaLabel}',
      hint: 'Show full text',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: borderRadius,
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: ClipRRect(
          borderRadius: borderRadius,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: toggleKey,
              focusNode: focusNode,
              onTap: onExpand,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: kMinInteractiveDimension,
                    ),
                    child: Row(
                      children: [
                        const SizedBox(width: 10),
                        Icon(
                          Icons.notes_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: FluttyTheme.spacingSm),
                        Expanded(
                          child: Text(
                            meta.metaLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AcpChatTypography.monoStyleOf(context)
                                .copyWith(
                                  fontSize: 12,
                                  color: scheme.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                        ),
                        Tooltip(
                          message: 'Copy text',
                          child: InkWell(
                            key: copyKey,
                            onTap: onCopy,
                            borderRadius: borderRadius,
                            child: Padding(
                              padding: const EdgeInsets.all(
                                FluttyTheme.spacingMd,
                              ),
                              child: Icon(
                                Icons.copy_rounded,
                                size: 16,
                                color: scheme.onSurfaceVariant,
                                semanticLabel: 'Copy text',
                              ),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsetsDirectional.only(
                            start: FluttyTheme.spacingXs,
                            end: 10,
                          ),
                          child: Icon(
                            Icons.expand_more_rounded,
                            size: 18,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (preview.isNotEmpty) ...[
                    Divider(
                      height: 1,
                      thickness: 1,
                      color: scheme.outlineVariant,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                      child: Text(
                        preview,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontSize: 13.5,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ExpandedUserTextHeader extends StatelessWidget {
  const _ExpandedUserTextHeader({
    required this.toggleKey,
    required this.copyKey,
    required this.meta,
    required this.onCollapse,
    required this.onCopy,
    this.focusNode,
  });

  final Key toggleKey;
  final Key copyKey;
  final FocusNode? focusNode;
  final _LargeUserTextMeta meta;
  final VoidCallback onCollapse;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final borderRadius = BorderRadius.circular(FluttyTheme.radiusSm);
    final labelStyle = mono.copyWith(
      fontSize: 11.5,
      color: scheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
    );
    return Semantics(
      container: true,
      button: true,
      expanded: true,
      label: 'Expanded text, ${meta.metaLabel}',
      hint: 'Show less',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: borderRadius,
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: ClipRRect(
          borderRadius: borderRadius,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: toggleKey,
              focusNode: focusNode,
              onTap: onCollapse,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final labelPainter = TextPainter(
                    text: TextSpan(text: 'Show less', style: labelStyle),
                    textDirection: Directionality.of(context),
                    textScaler: MediaQuery.textScalerOf(context),
                    maxLines: 1,
                  )..layout();
                  final labelWidth = labelPainter.width;
                  labelPainter.dispose();
                  // Fixed chrome without label: leading inset, icon, gap,
                  // 48px copy target, chevron, and trailing insets.
                  const fixedWidth =
                      10 + 16 + 8 + kMinInteractiveDimension + 4 + 18 + 10;
                  const minMetaWidth = 56.0;
                  final showCollapseLabel =
                      !constraints.maxWidth.isFinite ||
                      constraints.maxWidth >=
                          fixedWidth + labelWidth + 6 + minMetaWidth;
                  return ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: kMinInteractiveDimension,
                    ),
                    child: Row(
                      children: [
                        const SizedBox(width: 10),
                        Icon(
                          Icons.notes_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: FluttyTheme.spacingSm),
                        Expanded(
                          child: Text(
                            meta.metaLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'Copy text',
                          child: InkWell(
                            key: copyKey,
                            onTap: onCopy,
                            borderRadius: borderRadius,
                            child: Padding(
                              padding: const EdgeInsets.all(
                                FluttyTheme.spacingMd,
                              ),
                              child: Icon(
                                Icons.copy_rounded,
                                size: 16,
                                color: scheme.onSurfaceVariant,
                                semanticLabel: 'Copy text',
                              ),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsetsDirectional.only(
                            start: FluttyTheme.spacingXs,
                            end: 10,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (showCollapseLabel) ...[
                                Text('Show less', style: labelStyle),
                                const SizedBox(width: 2),
                              ],
                              Icon(
                                Icons.expand_less_rounded,
                                size: 18,
                                color: scheme.onSurfaceVariant,
                                semanticLabel: showCollapseLabel
                                    ? null
                                    : 'Show less',
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CollapseFooterButton extends StatefulWidget {
  const _CollapseFooterButton({required this.onCollapse, super.key});

  final void Function({required bool restoreFocus}) onCollapse;

  @override
  State<_CollapseFooterButton> createState() => _CollapseFooterButtonState();
}

class _CollapseFooterButtonState extends State<_CollapseFooterButton> {
  final FocusNode _focusNode = FocusNode(
    debugLabel: 'acp-user-text-collapse-footer',
  );

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final borderRadius = BorderRadius.circular(FluttyTheme.radiusSm);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: borderRadius,
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            focusNode: _focusNode,
            onTap: () =>
                widget.onCollapse(restoreFocus: _focusNode.hasPrimaryFocus),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: kMinInteractiveDimension,
                minWidth: kMinInteractiveDimension,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: FluttyTheme.spacingSm,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.expand_less_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: FluttyTheme.spacingXs),
                    Flexible(
                      child: Text(
                        'Show less',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AcpChatTypography.monoStyleOf(context).copyWith(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
