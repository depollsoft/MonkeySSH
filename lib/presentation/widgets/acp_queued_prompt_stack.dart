import 'dart:math' as math;

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownTapLinkCallback;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_inline_image.dart';
import 'acp_subagent_row.dart' show kAcpStackStatusTextScaleThreshold;
import 'acp_thread_projection.dart' show acpUserPromptSummary;
import 'acp_tool_chrome.dart' show AcpCardMetrics, AcpToolExpandTransition;
import 'acp_user_prompt.dart';

/// Number of queued prompts revealed per page inside an expanded stack.
const int kAcpQueuedStackPageSize = 6;
const double _kDeckLipStep = 5;
const double _kCardInset = 14;
const double _kIndexBadgeSize = 20;
const double _kIndexGap = 10;
const double _kTrailingIconWidth = 44;
const double _kActionEndInset = 1;
const double _kSteerStartPadding = 6;
const double _kSteerGlyphInset = 5;
const double _kNarrowCollapsedWidth = 260;

final class _QueuedStackPalette {
  const _QueuedStackPalette({
    required this.cardFill,
    required this.headerFill,
    required this.canvas,
    required this.borderColor,
    required this.dividerColor,
    required this.mutedOnCard,
    required this.mutedOnHeader,
    required this.primaryOnCard,
    required this.editingRowFill,
    required this.steeringRowFill,
  });

  factory _QueuedStackPalette.of(ThemeData theme) {
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final cardFill = isDark
        ? Color.lerp(
            scheme.surfaceContainerLow,
            scheme.surfaceContainerHighest,
            0.45,
          )!
        : scheme.surfaceContainerHighest;
    final headerFill = scheme.surfaceContainerLow;
    final canvas = theme.scaffoldBackgroundColor;
    // Stay quieter than the floating composer dock
    // (`resolveAcpFloatingBorderColor` blends 8% toward `onSurface` in dark
    // mode and uses `scheme.outline` with a shadow in light mode) while
    // keeping a crisp 1px hairline from the canvas.
    final borderColor = isDark
        ? Color.lerp(scheme.outline, scheme.onSurface, 0.03)!
        : scheme.outline;
    final dividerColor = isDark
        ? scheme.outline.withValues(alpha: 0.85)
        : scheme.outline;
    return _QueuedStackPalette(
      cardFill: cardFill,
      headerFill: headerFill,
      canvas: canvas,
      borderColor: borderColor,
      dividerColor: dividerColor,
      mutedOnCard: legibleColor(scheme.onSurfaceVariant, background: cardFill),
      mutedOnHeader: legibleColor(
        scheme.onSurfaceVariant,
        background: headerFill,
      ),
      primaryOnCard: legibleColor(scheme.primary, background: cardFill),
      editingRowFill: Color.lerp(
        cardFill,
        scheme.primary,
        isDark ? 0.09 : 0.055,
      )!,
      steeringRowFill: Color.lerp(
        cardFill,
        scheme.primary,
        isDark ? 0.06 : 0.04,
      )!,
    );
  }

  final Color cardFill;
  final Color headerFill;
  final Color canvas;
  final Color borderColor;
  final Color dividerColor;
  final Color mutedOnCard;
  final Color mutedOnHeader;
  final Color primaryOnCard;
  final Color editingRowFill;
  final Color steeringRowFill;

  Color rowBackground(
    ThemeData theme, {
    required bool editing,
    required bool steering,
    required bool highlighted,
  }) {
    if (editing) return editingRowFill;
    if (steering) return steeringRowFill;
    if (highlighted) {
      final isDark = theme.brightness == Brightness.dark;
      return Color.lerp(
        cardFill,
        theme.colorScheme.primary,
        isDark ? 0.14 : 0.08,
      )!;
    }
    return cardFill;
  }
}

AcpUserPromptEntry _resolveQueuedLeadEntry(
  List<AcpUserPromptEntry> entries, {
  String? steeringMessageId,
  String? editingMessageId,
}) {
  if (steeringMessageId != null) {
    for (final entry in entries) {
      if (entry.localMessageId == steeringMessageId) return entry;
    }
  }
  if (editingMessageId != null) {
    for (final entry in entries) {
      if (entry.localMessageId == editingMessageId) return entry;
    }
  }
  return entries.first;
}

({IconData icon, int count})? _queuedAttachmentIndicator(
  AcpUserPromptEntry entry,
) {
  var hasText = false;
  var images = 0;
  var audio = 0;
  var files = 0;
  for (final part in entry.parts) {
    switch (part) {
      case AcpTextPart(:final text):
        if (text.trim().isNotEmpty) hasText = true;
      case AcpImagePart():
        images += 1;
      case AcpAudioPart():
        audio += 1;
      case AcpResourcePart():
        files += 1;
    }
  }
  final total = images + audio + files;
  if (!hasText || total == 0) return null;
  if (images == total) {
    return (icon: Icons.image_outlined, count: total);
  }
  if (audio == total) {
    return (icon: Icons.graphic_eq_rounded, count: total);
  }
  return (icon: Icons.attach_file_rounded, count: total);
}

String _queuedStackHeaderSemanticsLabel({
  required bool expanded,
  required bool isMultiple,
  required int count,
  required bool anySteering,
  required bool anyEditing,
  required AcpUserPromptEntry leadEntry,
}) {
  if (isMultiple) {
    final statusSuffix = anySteering
        ? ', steering'
        : anyEditing
        ? ', editing'
        : '';
    return expanded
        ? '$count queued messages$statusSuffix'
        : '$count queued messages$statusSuffix. Next: '
              '${acpUserPromptSummary(leadEntry)}';
  }
  final statusWord = anySteering
      ? 'steering'
      : anyEditing
      ? 'editing'
      : 'queued';
  return expanded
      ? 'Your message, $statusWord'
      : 'Your message, $statusWord: ${acpUserPromptSummary(leadEntry)}';
}

Widget _buildQueuedStackHeader(
  BuildContext context, {
  required ThemeData theme,
  required TextStyle mono,
  required bool expanded,
  required AcpUserPromptEntry leadEntry,
  required int count,
  required bool isMultiple,
  required bool anySteering,
  required bool anyEditing,
  required Color headerSurface,
  required Color mutedOnRow,
  required Color onSurface,
  required Duration animDuration,
}) {
  final scheme = theme.colorScheme;
  final isDark = theme.brightness == Brightness.dark;
  final textScale = MediaQuery.textScalerOf(context).scale(1);
  final iconScale = textScale.clamp(1.0, 1.35);

  // When expanded with multiple items, the active row carries its own
  // inline editing/steering pill so the header stays calm and avoids
  // repeating the active Signal Teal badge.
  final showActiveInHeader =
      (anySteering || anyEditing) && (!expanded || !isMultiple);
  final badgeFill = showActiveInHeader
      ? Color.alphaBlend(
          scheme.primary.withValues(alpha: isDark ? 0.16 : 0.11),
          headerSurface,
        )
      : !isDark && !expanded
      ? scheme.surfaceContainerLow
      : Color.alphaBlend(
          onSurface.withValues(alpha: isDark ? 0.08 : 0.055),
          headerSurface,
        );
  final badgeMuted = legibleColor(
    scheme.onSurfaceVariant,
    background: badgeFill,
  );
  final badgePrimary = legibleColor(scheme.primary, background: badgeFill);
  final badgeIcon = showActiveInHeader
      ? (anySteering ? Icons.turn_right_rounded : Icons.edit_outlined)
      : Icons.schedule;
  final badgeAccent = showActiveInHeader ? badgePrimary : badgeMuted;
  final rowMuted = mutedOnRow;

  final Widget badgeLabel;
  if (showActiveInHeader) {
    badgeLabel = Text(
      anySteering ? 'steering…' : 'editing',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: mono.copyWith(
        color: badgeAccent,
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  } else if (isMultiple) {
    badgeLabel = Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$count',
            style: mono.copyWith(
              color: onSurface,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          TextSpan(
            text: ' queued',
            style: mono.copyWith(
              color: badgeMuted,
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  } else {
    badgeLabel = Text(
      'queued',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: mono.copyWith(
        color: badgeMuted,
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
      ),
    );
  }

  final badge = DecoratedBox(
    decoration: BoxDecoration(
      color: badgeFill,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(badgeIcon, size: 13 * iconScale, color: badgeAccent),
          const SizedBox(width: 4),
          Flexible(child: badgeLabel),
        ],
      ),
    ),
  );

  final extraCountPill = (!expanded && isMultiple && showActiveInHeader)
      ? Padding(
          padding: const EdgeInsetsDirectional.only(start: 6),
          child: Text(
            '+${count - 1}',
            style: mono.copyWith(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: rowMuted,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        )
      : null;

  final attachment = !expanded ? _queuedAttachmentIndicator(leadEntry) : null;
  final attachmentChip = attachment == null
      ? null
      : Padding(
          padding: const EdgeInsetsDirectional.only(start: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(attachment.icon, size: 13 * iconScale, color: rowMuted),
              const SizedBox(width: 2),
              Text(
                '${attachment.count}',
                style: mono.copyWith(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: rowMuted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        );

  final chevronSize = AcpCardMetrics.disclosureSize * iconScale;
  // Align the disclosure chevron's center on the exact vertical axis as the
  // trailing Cancel icon button in expanded rows (`_kActionEndInset +
  // _kTrailingIconWidth / 2`). At 1.0x scale this equals `_kCardInset` (14).
  final headerEndInset = math.max<double>(
    6,
    (_kActionEndInset + _kTrailingIconWidth / 2) - chevronSize / 2,
  );

  final chevron = Padding(
    padding: const EdgeInsetsDirectional.only(start: 6),
    child: AnimatedRotation(
      turns: expanded ? 0.5 : 0,
      duration: animDuration,
      curve: Curves.easeOut,
      child: Icon(
        Icons.expand_more_rounded,
        size: chevronSize,
        color: rowMuted,
      ),
    ),
  );

  final previewText = Text(
    acpUserPromptSummary(leadEntry),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: theme.textTheme.bodyMedium?.copyWith(
      color: onSurface,
      fontSize: 14,
      height: 1.35,
    ),
  );

  return ConstrainedBox(
    constraints: const BoxConstraints(minHeight: AcpCardMetrics.minRowHeight),
    child: Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        _kCardInset,
        6,
        headerEndInset,
        6,
      ),
      child: expanded
          ? Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(child: badge),
                chevron,
              ],
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final stackLines =
                    textScale >= kAcpStackStatusTextScaleThreshold ||
                    (constraints.maxWidth.isFinite &&
                        constraints.maxWidth < _kNarrowCollapsedWidth);
                if (stackLines) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(child: badge),
                                ?extraCountPill,
                              ],
                            ),
                          ),
                          ?attachmentChip,
                          chevron,
                        ],
                      ),
                      const SizedBox(height: 4),
                      previewText,
                    ],
                  );
                }
                return Row(
                  children: [
                    badge,
                    ?extraCountPill,
                    const SizedBox(width: 10),
                    Expanded(child: previewText),
                    ?attachmentChip,
                    chevron,
                  ],
                );
              },
            ),
    ),
  );
}

/// Renders the top header sliver row of a virtualized expanded queued stack.
class AcpQueuedPromptStackHeaderSegment extends StatelessWidget {
  /// Creates a virtualized queued stack header row.
  const AcpQueuedPromptStackHeaderSegment({
    required this.entries,
    required this.onCollapse,
    super.key,
    this.headerFocusNode,
    this.steeringMessageId,
    this.editingMessageId,
  }) : assert(entries.length > 0, 'entries must not be empty');

  /// Ordered queued prompts represented by this stack.
  final List<AcpUserPromptEntry> entries;

  /// Called when the user taps the header to collapse the stack.
  final VoidCallback onCollapse;

  /// Optional focus node attached to the header disclosure button so keyboard
  /// focus persists across grouped/virtualized projection switches.
  final FocusNode? headerFocusNode;

  /// Local message ID currently awaiting steer acknowledgement.
  final String? steeringMessageId;

  /// Local message ID currently open for editing in the composer.
  final String? editingMessageId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = _QueuedStackPalette.of(theme);
    final mono = AcpChatTypography.monoStyleOf(context);
    final count = entries.length;
    final isMultiple = count >= 2;
    final anySteering =
        steeringMessageId != null &&
        entries.any((entry) => entry.localMessageId == steeringMessageId);
    final anyEditing =
        editingMessageId != null &&
        entries.any((entry) => entry.localMessageId == editingMessageId);
    final leadEntry = _resolveQueuedLeadEntry(
      entries,
      steeringMessageId: steeringMessageId,
      editingMessageId: editingMessageId,
    );
    final shape = AcpUserPromptBubbleShape(
      radius: const Radius.circular(FluttyTheme.radiusMd),
      side: BorderSide(color: palette.borderColor),
      paintTop: true,
      paintBottom: false,
    );
    final label = _queuedStackHeaderSemanticsLabel(
      expanded: true,
      isMultiple: isMultiple,
      count: count,
      anySteering: anySteering,
      anyEditing: anyEditing,
      leadEntry: leadEntry,
    );

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: ShapeDecoration(shape: shape),
      child: ClipPath(
        clipper: ShapeBorderClipper(shape: shape),
        child: Material(
          color: palette.headerFill,
          child: Semantics(
            container: true,
            button: true,
            expanded: true,
            onTap: onCollapse,
            label: label,
            hint: isMultiple
                ? 'Collapse queued messages'
                : 'Collapse queued message',
            child: ExcludeSemantics(
              child: InkWell(
                key: const ValueKey('acp-queued-stack-header'),
                focusNode: headerFocusNode,
                onTap: onCollapse,
                child: _buildQueuedStackHeader(
                  context,
                  theme: theme,
                  mono: mono,
                  expanded: true,
                  leadEntry: leadEntry,
                  count: count,
                  isMultiple: isMultiple,
                  anySteering: anySteering,
                  anyEditing: anyEditing,
                  headerSurface: palette.headerFill,
                  mutedOnRow: palette.mutedOnHeader,
                  onSurface: theme.colorScheme.onSurface,
                  animDuration: Duration.zero,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders one sliver segment of an expanded queued prompt inside a
/// virtualized queued stack.
class AcpQueuedPromptStackItemSegment extends StatelessWidget {
  /// Creates a virtualized queued stack item segment.
  const AcpQueuedPromptStackItemSegment({
    required this.entry,
    required this.index,
    required this.totalCount,
    required this.paintBottom,
    required this.isFirstSegment,
    required this.isLastSegment,
    super.key,
    this.steering = false,
    this.editing = false,
    this.highlighted = false,
    this.parts,
    this.partSourceIndex,
    this.textChunkIndex,
    this.textChunkCount,
    this.segmentIndex,
    this.segmentCount,
    this.continuesPreviousText = false,
    this.continuesIntoNextText = false,
    this.onSteer,
    this.steerEnabled = true,
    this.onEdit,
    this.onCancel,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onCopyText,
    this.onTapLink,
    this.onCopyCode,
    this.expandedPartIndices = const <int>{},
    this.onTogglePartExpanded,
    this.toggleFocusNodeForPart,
  });

  /// The queued prompt entry this segment belongs to.
  final AcpUserPromptEntry entry;

  /// Zero-based index of [entry] in the queued stack.
  final int index;

  /// Total queued prompts in the stack.
  final int totalCount;

  /// Whether this segment closes the stack's bottom border and corners.
  final bool paintBottom;

  /// Whether this segment begins [entry] (renders the divider and index pill).
  final bool isFirstSegment;

  /// Whether this segment ends [entry] (renders the row action bar).
  final bool isLastSegment;

  /// Whether this prompt is currently awaiting steer acknowledgement.
  final bool steering;

  /// Whether this prompt is currently open for editing in the composer.
  final bool editing;

  /// Whether this segment matches the active transcript search focus.
  final bool highlighted;

  /// Subset of prompt parts rendered in this virtual segment.
  final List<AcpPromptPart>? parts;

  /// Index in [entry.parts] that [parts] came from, when split.
  final int? partSourceIndex;

  /// Zero-based chunk index within a split expanded text part.
  final int? textChunkIndex;

  /// Total chunk count within a split expanded text part.
  final int? textChunkCount;

  /// Zero-based virtual segment index within [entry].
  final int? segmentIndex;

  /// Total virtual segments emitted for [entry].
  final int? segmentCount;

  /// Whether this segment directly continues the preceding text chunk.
  final bool continuesPreviousText;

  /// Whether the following segment directly continues this text chunk.
  final bool continuesIntoNextText;

  /// Offers this queued prompt to the active turn.
  final ValueChanged<String>? onSteer;

  /// Whether Steer can be used right now.
  final bool steerEnabled;

  /// Opens this queued prompt in the composer to edit in-place.
  final ValueChanged<String>? onEdit;

  /// Cancels and removes this queued prompt before it is sent.
  final ValueChanged<String>? onCancel;

  /// Resolver for non-inline image parts.
  final AcpImageResolver? imageResolver;

  /// Called when an image part is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called when a resource part is opened.
  final ValueChanged<AcpResourceRef>? onOpenResource;

  /// Called when a resource part is copied.
  final ValueChanged<AcpResourceRef>? onCopyResource;

  /// Copies full text from a collapsible block and announces label.
  final void Function(String text, String label)? onCopyText;

  /// Opens Markdown links and detected remote paths in the prompt.
  final MarkdownTapLinkCallback? onTapLink;

  /// Called after copying a code block from the prompt.
  final ValueChanged<String>? onCopyCode;

  /// Expanded collapsible-text part indices for [entry].
  final Set<int> expandedPartIndices;

  /// Toggles expansion of a collapsible text part at `partIndex`.
  final void Function(
    int partIndex, {
    bool scrollToEntryOnCollapse,
    bool restoreFocus,
  })?
  onTogglePartExpanded;

  /// Returns a persistent [FocusNode] for a collapsible text part toggle.
  final FocusNode? Function(int partIndex)? toggleFocusNodeForPart;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = _QueuedStackPalette.of(theme);
    final rowBackground = palette.rowBackground(
      theme,
      editing: editing,
      steering: steering,
      highlighted: highlighted,
    );
    final shape = AcpUserPromptBubbleShape(
      radius: const Radius.circular(FluttyTheme.radiusMd),
      side: BorderSide(color: palette.borderColor),
      paintTop: false,
      paintBottom: paintBottom,
    );

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: ShapeDecoration(shape: shape),
      child: ClipPath(
        clipper: ShapeBorderClipper(shape: shape),
        child: Material(
          color: rowBackground,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isFirstSegment)
                Divider(height: 1, thickness: 1, color: palette.dividerColor),
              _QueuedPromptStackItem(
                key: isFirstSegment
                    ? ValueKey('queued-stack-item-${entry.id}')
                    : null,
                entry: entry,
                index: index,
                totalCount: totalCount,
                steering: steering,
                editing: editing,
                highlighted: highlighted,
                cardFill: palette.cardFill,
                editingRowFill: palette.editingRowFill,
                steeringRowFill: palette.steeringRowFill,
                paintBackground: false,
                parts: parts,
                partSourceIndex: partSourceIndex,
                textChunkIndex: textChunkIndex,
                textChunkCount: textChunkCount,
                segmentIndex: segmentIndex,
                segmentCount: segmentCount,
                continuesPreviousText: continuesPreviousText,
                continuesIntoNextText: continuesIntoNextText,
                isFirstSegment: isFirstSegment,
                isLastSegment: isLastSegment,
                onSteer: onSteer,
                steerEnabled: steerEnabled,
                onEdit: onEdit,
                onCancel: onCancel,
                imageResolver: imageResolver,
                onTapImage: onTapImage,
                onOpenResource: onOpenResource,
                onCopyResource: onCopyResource,
                onCopyText: onCopyText,
                onTapLink: onTapLink,
                onCopyCode: onCopyCode,
                expandedPartIndices: expandedPartIndices,
                onTogglePartExpanded: onTogglePartExpanded,
                toggleFocusNodeForPart: toggleFocusNodeForPart,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders one or more consecutive queued user prompts as a compact,
/// expandable card or stack.
///
/// Collapsed by default, a single queued prompt occupies one compact row with a
/// mono status badge and single-line preview; multiple consecutive queued
/// prompts collapse into one expandable stack with subtle stepped deck edges
/// indicating queue depth. Expanding reveals every queued prompt in FIFO order
/// inside a single hairline-bordered container (no nested cards), each with its
/// full prompt parts and Steer / Edit / Cancel controls.
class AcpQueuedPromptStack extends StatefulWidget {
  /// Creates a queued prompt stack.
  const AcpQueuedPromptStack({
    required this.entries,
    super.key,
    this.expanded,
    this.initiallyExpanded = false,
    this.onExpandedChanged,
    this.headerFocusNode,
    this.visibleLimit,
    this.onVisibleLimitChanged,
    this.revealEntryId,
    this.revealToken,
    this.onSteer,
    this.steerEnabled = true,
    this.steeringMessageId,
    this.onEdit,
    this.onCancel,
    this.editingMessageId,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onCopyText,
    this.onTapLink,
    this.onCopyCode,
    this.expandedPartIndicesForEntry,
    this.onTogglePartExpanded,
    this.toggleFocusNodeForPart,
  }) : assert(entries.length > 0, 'entries must not be empty');

  /// Ordered queued user prompt entries in FIFO send order.
  final List<AcpUserPromptEntry> entries;

  /// Controlled expansion state. When null, expansion is managed internally
  /// starting from [initiallyExpanded].
  final bool? expanded;

  /// Whether an uncontrolled stack starts expanded.
  final bool initiallyExpanded;

  /// Called when the user toggles expansion.
  final ValueChanged<bool>? onExpandedChanged;

  /// Optional focus node attached to the header disclosure button so keyboard
  /// focus persists across grouped/virtualized projection switches.
  final FocusNode? headerFocusNode;

  /// Controlled maximum number of queued prompts revealed before "Show more".
  /// When null, pagination is managed internally starting at
  /// [kAcpQueuedStackPageSize].
  final int? visibleLimit;

  /// Called when the user taps "Show more" with the new visible limit.
  final ValueChanged<int>? onVisibleLimitChanged;

  /// Entry ID inside [entries] to reveal and highlight when [revealToken]
  /// changes (used by transcript search).
  final String? revealEntryId;

  /// Reveals [revealEntryId] whenever this changes to a new non-null value.
  final Object? revealToken;

  /// Offers one local queued prompt to the active turn. Null when the agent
  /// cannot steer.
  final ValueChanged<String>? onSteer;

  /// Whether [onSteer] can be used right now; Steer shows disabled while it
  /// cannot.
  final bool steerEnabled;

  /// Local message ID currently awaiting steer acknowledgement.
  final String? steeringMessageId;

  /// Opens one local queued prompt in the composer to replace it in-place.
  final ValueChanged<String>? onEdit;

  /// Cancels and removes one local queued prompt before it is sent.
  final ValueChanged<String>? onCancel;

  /// Local message ID currently open for editing in the composer.
  final String? editingMessageId;

  /// Resolver for non-inline image parts.
  final AcpImageResolver? imageResolver;

  /// Called when an image part is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called when a resource part is opened.
  final ValueChanged<AcpResourceRef>? onOpenResource;

  /// Called when a resource part is copied.
  final ValueChanged<AcpResourceRef>? onCopyResource;

  /// Copies full text from a collapsible large-text block and announces label.
  final void Function(String text, String label)? onCopyText;

  /// Opens Markdown links and detected remote paths in the prompt.
  final MarkdownTapLinkCallback? onTapLink;

  /// Called after copying a code block from the prompt.
  final ValueChanged<String>? onCopyCode;

  /// Returns the expanded collapsible-text part indices for [entry].
  final Set<int> Function(AcpUserPromptEntry entry)?
  expandedPartIndicesForEntry;

  /// Toggles expansion of a collapsible large-text part inside [entry].
  final void Function(
    AcpUserPromptEntry entry,
    int partIndex, {
    bool scrollToEntryOnCollapse,
    bool restoreFocus,
  })?
  onTogglePartExpanded;

  /// Returns a persistent [FocusNode] for a collapsible text part toggle.
  final FocusNode? Function(AcpUserPromptEntry entry, int partIndex)?
  toggleFocusNodeForPart;

  @override
  State<AcpQueuedPromptStack> createState() => _AcpQueuedPromptStackState();
}

class _AcpQueuedPromptStackState extends State<AcpQueuedPromptStack> {
  late bool _internalExpanded =
      widget.initiallyExpanded ||
      widget.revealToken != null ||
      _hasEditingEntry(widget.entries, widget.editingMessageId);
  int _internalVisibleLimit = kAcpQueuedStackPageSize;

  bool get _isExpanded => widget.expanded ?? _internalExpanded;

  static bool _hasEditingEntry(
    List<AcpUserPromptEntry> entries,
    String? editingMessageId,
  ) =>
      editingMessageId != null &&
      entries.any((entry) => entry.localMessageId == editingMessageId);

  static int _pageLimitForIndex(int index) =>
      ((index ~/ kAcpQueuedStackPageSize) + 1) * kAcpQueuedStackPageSize;

  int _minimumVisibleLimitForTargets() {
    var requiredLimit = 0;
    final revealEntryId = widget.revealEntryId;
    if (widget.revealToken != null && revealEntryId != null) {
      final index = widget.entries.indexWhere(
        (entry) => entry.id == revealEntryId,
      );
      if (index >= 0) {
        requiredLimit = math.max(requiredLimit, _pageLimitForIndex(index));
      }
    }
    final editingId = widget.editingMessageId;
    if (editingId != null) {
      final index = widget.entries.indexWhere(
        (entry) => entry.localMessageId == editingId,
      );
      if (index >= 0) {
        requiredLimit = math.max(requiredLimit, _pageLimitForIndex(index));
      }
    }
    return requiredLimit;
  }

  int get _effectiveVisibleLimit {
    final controlled = widget.visibleLimit;
    if (controlled == null) return _internalVisibleLimit;
    return math.max(controlled, _minimumVisibleLimitForTargets());
  }

  void _ensureTargetEntriesVisible() {
    if (widget.visibleLimit != null) return;
    final requiredLimit = _minimumVisibleLimitForTargets();
    if (requiredLimit > _internalVisibleLimit) {
      _internalVisibleLimit = requiredLimit;
    }
  }

  @override
  void initState() {
    super.initState();
    _ensureTargetEntriesVisible();
  }

  @override
  void didUpdateWidget(covariant AcpQueuedPromptStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.revealToken != null &&
        (widget.revealToken != oldWidget.revealToken ||
            widget.revealEntryId != oldWidget.revealEntryId)) {
      if (widget.expanded == null) _internalExpanded = true;
      _ensureTargetEntriesVisible();
    }
    if (widget.editingMessageId != oldWidget.editingMessageId &&
        _hasEditingEntry(widget.entries, widget.editingMessageId)) {
      if (widget.expanded == null) _internalExpanded = true;
      _ensureTargetEntriesVisible();
    }
  }

  void _toggleExpanded() {
    final next = !_isExpanded;
    if (widget.expanded == null) {
      setState(() => _internalExpanded = next);
    }
    widget.onExpandedChanged?.call(next);
  }

  void _showMore() {
    final next = _effectiveVisibleLimit + kAcpQueuedStackPageSize;
    if (widget.visibleLimit == null) {
      setState(() => _internalVisibleLimit = next);
    }
    widget.onVisibleLimitChanged?.call(next);
  }

  bool _isSteering(AcpUserPromptEntry entry) =>
      widget.steeringMessageId != null &&
      widget.steeringMessageId == entry.localMessageId;

  bool _isEditing(AcpUserPromptEntry entry) =>
      widget.editingMessageId != null &&
      widget.editingMessageId == entry.localMessageId;

  AcpUserPromptEntry _leadEntry() => _resolveQueuedLeadEntry(
    widget.entries,
    steeringMessageId: widget.steeringMessageId,
    editingMessageId: widget.editingMessageId,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 150);
    final mono = AcpChatTypography.monoStyleOf(context);
    final count = widget.entries.length;
    final isMultiple = count >= 2;
    final expanded = _isExpanded;
    final leadEntry = _leadEntry();
    final anyEditing = widget.entries.any(_isEditing);
    final anySteering = widget.entries.any(_isSteering);
    final palette = _QueuedStackPalette.of(theme);
    final cardFill = palette.cardFill;
    final headerFill = palette.headerFill;
    final canvas = palette.canvas;
    final borderColor = palette.borderColor;
    final dividerColor = palette.dividerColor;
    final mutedOnCard = palette.mutedOnCard;
    final mutedOnHeader = palette.mutedOnHeader;
    final primaryOnCard = palette.primaryOnCard;
    final editingRowFill = palette.editingRowFill;
    final steeringRowFill = palette.steeringRowFill;

    final deckLayers = !expanded ? math.min(count - 1, 2) : 0;
    final deckPadding = deckLayers * _kDeckLipStep;
    const cardRadius = BorderRadius.all(Radius.circular(FluttyTheme.radiusMd));

    final headerSemanticsLabel = _queuedStackHeaderSemanticsLabel(
      expanded: expanded,
      isMultiple: isMultiple,
      count: count,
      anySteering: anySteering,
      anyEditing: anyEditing,
      leadEntry: leadEntry,
    );

    final visibleCount = math.min(count, _effectiveVisibleLimit);
    final remainingCount = count - visibleCount;

    final card = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: cardRadius,
        border: Border.all(color: borderColor),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(color: cardFill, borderRadius: cardRadius),
        child: ClipRRect(
          borderRadius: cardRadius,
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(
                  container: true,
                  button: true,
                  expanded: expanded,
                  onTap: _toggleExpanded,
                  label: headerSemanticsLabel,
                  hint: expanded
                      ? (isMultiple
                            ? 'Collapse queued messages'
                            : 'Collapse queued message')
                      : (isMultiple
                            ? 'Expand queued messages'
                            : 'Expand queued message'),
                  child: ExcludeSemantics(
                    child: InkWell(
                      key: const ValueKey('acp-queued-stack-header'),
                      focusNode: widget.headerFocusNode,
                      onTap: _toggleExpanded,
                      child: AnimatedContainer(
                        duration: animDuration,
                        curve: Curves.easeOut,
                        color: expanded ? headerFill : cardFill,
                        child: _buildQueuedStackHeader(
                          context,
                          theme: theme,
                          mono: mono,
                          expanded: expanded,
                          leadEntry: leadEntry,
                          count: count,
                          isMultiple: isMultiple,
                          anySteering: anySteering,
                          anyEditing: anyEditing,
                          headerSurface: expanded ? headerFill : cardFill,
                          mutedOnRow: expanded ? mutedOnHeader : mutedOnCard,
                          onSurface: scheme.onSurface,
                          animDuration: animDuration,
                        ),
                      ),
                    ),
                  ),
                ),
                AcpToolExpandTransition.builder(
                  expanded: expanded,
                  childBuilder: (context) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < visibleCount; i++) ...[
                        Divider(height: 1, thickness: 1, color: dividerColor),
                        _QueuedPromptStackItem(
                          key: ValueKey(
                            'queued-stack-item-${widget.entries[i].id}',
                          ),
                          entry: widget.entries[i],
                          index: i,
                          totalCount: count,
                          steering: _isSteering(widget.entries[i]),
                          editing: _isEditing(widget.entries[i]),
                          highlighted:
                              widget.revealToken != null &&
                              widget.revealEntryId == widget.entries[i].id,
                          onSteer: widget.onSteer,
                          steerEnabled: widget.steerEnabled,
                          onEdit: widget.onEdit,
                          onCancel: widget.onCancel,
                          cardFill: cardFill,
                          editingRowFill: editingRowFill,
                          steeringRowFill: steeringRowFill,
                          imageResolver: widget.imageResolver,
                          onTapImage: widget.onTapImage,
                          onOpenResource: widget.onOpenResource,
                          onCopyResource: widget.onCopyResource,
                          onCopyText: widget.onCopyText,
                          onTapLink: widget.onTapLink,
                          onCopyCode: widget.onCopyCode,
                          expandedPartIndices:
                              widget.expandedPartIndicesForEntry?.call(
                                widget.entries[i],
                              ) ??
                              const <int>{},
                          onTogglePartExpanded:
                              widget.onTogglePartExpanded == null
                              ? null
                              : (
                                  partIndex, {
                                  bool scrollToEntryOnCollapse = false,
                                  bool restoreFocus = false,
                                }) => widget.onTogglePartExpanded!(
                                  widget.entries[i],
                                  partIndex,
                                  scrollToEntryOnCollapse:
                                      scrollToEntryOnCollapse,
                                  restoreFocus: restoreFocus,
                                ),
                          toggleFocusNodeForPart:
                              widget.toggleFocusNodeForPart == null
                              ? null
                              : (partIndex) => widget.toggleFocusNodeForPart!(
                                  widget.entries[i],
                                  partIndex,
                                ),
                        ),
                      ],
                      if (remainingCount > 0) ...[
                        Divider(height: 1, thickness: 1, color: dividerColor),
                        InkWell(
                          key: const ValueKey('acp-queued-stack-show-more'),
                          onTap: _showMore,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minHeight: AcpCardMetrics.minRowHeight,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              child: Center(
                                child: Text(
                                  'Show '
                                  '${math.min(kAcpQueuedStackPageSize, remainingCount)}'
                                  ' more ($remainingCount remaining)',
                                  style: mono.copyWith(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    color: primaryOnCard,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (count < 2) return card;

    final lip1Fill = isDark
        ? Color.lerp(cardFill, canvas, 0.35)!
        : scheme.surfaceContainerLow;
    final lip2Fill = isDark
        ? Color.lerp(cardFill, canvas, 0.62)!
        : Color.lerp(scheme.surfaceContainerLow, scheme.onSurface, 0.045)!;
    final lip1Border = isDark
        ? Color.lerp(scheme.outline, scheme.onSurface, 0.02)!
        : scheme.outline;
    final lip2Border = isDark ? scheme.outline : scheme.outlineVariant;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        if (deckLayers >= 2)
          Positioned(
            left: 14,
            right: 14,
            bottom: 0,
            height: 22,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('acp-queued-stack-deck-2'),
                decoration: BoxDecoration(
                  color: lip2Fill,
                  borderRadius: const BorderRadius.vertical(
                    bottom: Radius.circular(10),
                  ),
                  border: Border.all(color: lip2Border),
                ),
              ),
            ),
          ),
        if (deckLayers >= 1)
          Positioned(
            left: 7,
            right: 7,
            bottom: deckLayers >= 2 ? _kDeckLipStep : 0,
            height: 22,
            child: IgnorePointer(
              child: DecoratedBox(
                key: const ValueKey('acp-queued-stack-deck-1'),
                decoration: BoxDecoration(
                  color: lip1Fill,
                  borderRadius: const BorderRadius.vertical(
                    bottom: Radius.circular(11),
                  ),
                  border: Border.all(color: lip1Border),
                ),
              ),
            ),
          ),
        AnimatedPadding(
          duration: animDuration,
          curve: Curves.easeOut,
          padding: EdgeInsets.only(bottom: deckPadding),
          child: card,
        ),
      ],
    );
  }
}

class _QueuedPromptStackItem extends StatelessWidget {
  const _QueuedPromptStackItem({
    required this.entry,
    required this.index,
    required this.totalCount,
    required this.steering,
    required this.editing,
    required this.highlighted,
    required this.cardFill,
    required this.editingRowFill,
    required this.steeringRowFill,
    this.paintBackground = true,
    this.parts,
    this.partSourceIndex,
    this.textChunkIndex,
    this.textChunkCount,
    this.segmentIndex,
    this.segmentCount,
    this.continuesPreviousText = false,
    this.continuesIntoNextText = false,
    this.isFirstSegment = true,
    this.isLastSegment = true,
    this.onSteer,
    this.steerEnabled = true,
    this.onEdit,
    this.onCancel,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onCopyText,
    this.onTapLink,
    this.onCopyCode,
    this.expandedPartIndices = const <int>{},
    this.onTogglePartExpanded,
    this.toggleFocusNodeForPart,
    super.key,
  });

  final AcpUserPromptEntry entry;
  final int index;
  final int totalCount;
  final bool steering;
  final bool editing;
  final bool highlighted;
  final Color cardFill;
  final Color editingRowFill;
  final Color steeringRowFill;
  final bool paintBackground;
  final List<AcpPromptPart>? parts;
  final int? partSourceIndex;
  final int? textChunkIndex;
  final int? textChunkCount;
  final int? segmentIndex;
  final int? segmentCount;
  final bool continuesPreviousText;
  final bool continuesIntoNextText;
  final bool isFirstSegment;
  final bool isLastSegment;
  final ValueChanged<String>? onSteer;
  final bool steerEnabled;
  final ValueChanged<String>? onEdit;
  final ValueChanged<String>? onCancel;
  final AcpImageResolver? imageResolver;
  final ValueChanged<AcpImageContent>? onTapImage;
  final ValueChanged<AcpResourceRef>? onOpenResource;
  final ValueChanged<AcpResourceRef>? onCopyResource;
  final void Function(String text, String label)? onCopyText;
  final MarkdownTapLinkCallback? onTapLink;
  final ValueChanged<String>? onCopyCode;
  final Set<int> expandedPartIndices;
  final void Function(
    int partIndex, {
    bool scrollToEntryOnCollapse,
    bool restoreFocus,
  })?
  onTogglePartExpanded;
  final FocusNode? Function(int partIndex)? toggleFocusNodeForPart;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final mono = AcpChatTypography.monoStyleOf(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final iconScale = textScale.clamp(1.0, 1.35);
    final isMultiple = totalCount >= 2;
    final localId = entry.localMessageId;

    final hasSteerSlot = onSteer != null && localId != null;
    final hasEditSlot = onEdit != null && localId != null;
    final hasCancelSlot = onCancel != null && localId != null;
    final hasTrailingIcon = hasEditSlot || hasCancelSlot;
    final hasActionSlot = hasSteerSlot || hasTrailingIcon;

    final rowBackground = editing
        ? editingRowFill
        : steering
        ? steeringRowFill
        : highlighted
        ? Color.lerp(cardFill, scheme.primary, isDark ? 0.14 : 0.08)!
        : cardFill;
    final mutedOnRow = legibleColor(
      scheme.onSurfaceVariant,
      background: rowBackground,
    );
    final steerForeground = Color.lerp(scheme.onSurface, mutedOnRow, 0.28)!;
    // Keep disabled controls cleanly readable (~3:1) so they read as
    // intentionally inactive rather than vanishing on tinted rows.
    final disabledForeground = Color.lerp(
      rowBackground,
      mutedOnRow,
      isDark ? 0.60 : 0.52,
    )!;
    final disabledIconColor = Color.lerp(
      rowBackground,
      mutedOnRow,
      isDark ? 0.58 : 0.50,
    )!;
    final indexPillFill = !isDark && !editing && !steering && !highlighted
        ? scheme.surfaceContainerLow
        : Color.alphaBlend(
            scheme.onSurface.withValues(alpha: isDark ? 0.08 : 0.055),
            rowBackground,
          );
    final mutedOnIndexPill = legibleColor(
      scheme.onSurfaceVariant,
      background: indexPillFill,
    );
    final activePillFill = Color.alphaBlend(
      scheme.primary.withValues(alpha: isDark ? 0.16 : 0.11),
      rowBackground,
    );
    final primaryOnActivePill = legibleColor(
      scheme.primary,
      background: activePillFill,
    );

    final statusPillTextStyle = mono.copyWith(
      color: primaryOnActivePill,
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
    );

    Widget buildInlineStatusPill({
      required IconData icon,
      required String label,
    }) => DecoratedBox(
      decoration: BoxDecoration(
        color: activePillFill,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13 * iconScale, color: primaryOnActivePill),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: statusPillTextStyle,
              ),
            ),
          ],
        ),
      ),
    );

    Size measureInlineStatusPillSize(String label) {
      final resolvedStyle = DefaultTextStyle.of(context).style
          .merge(statusPillTextStyle);
      final painter = TextPainter(
        text: TextSpan(text: label, style: resolvedStyle),
        maxLines: 1,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        locale: Localizations.maybeLocaleOf(context),
        textHeightBehavior: DefaultTextHeightBehavior.maybeOf(context),
      )..layout();
      final iconSize = 13 * iconScale;
      final size = Size(
        7 + iconSize + 4 + painter.width + 7,
        3 + math.max(iconSize, painter.height) + 3,
      );
      painter.dispose();
      return size;
    }

    final partsWidget = AcpUserPromptParts(
      entry: entry,
      parts: parts,
      partSourceIndex: partSourceIndex,
      textChunkIndex: textChunkIndex,
      textChunkCount: textChunkCount,
      continuesIntoNextText: continuesIntoNextText,
      stretch: parts != null,
      compact: true,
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
    );

    final showEditingInActionBar = isMultiple && editing && hasActionSlot;
    final showEditingAboveContent =
        isFirstSegment && isMultiple && editing && !hasActionSlot;
    final showSteeringAboveContent =
        isFirstSegment && isMultiple && steering && !hasActionSlot;

    final contentColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showEditingAboveContent) ...[
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: buildInlineStatusPill(
              icon: Icons.edit_outlined,
              label: 'editing',
            ),
          ),
          const SizedBox(height: 6),
        ] else if (showSteeringAboveContent) ...[
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: buildInlineStatusPill(
              icon: Icons.turn_right_rounded,
              label: 'steering…',
            ),
          ),
          const SizedBox(height: 6),
        ],
        partsWidget,
      ],
    );

    final contentStartInset = isMultiple
        ? _kCardInset + _kIndexBadgeSize + _kIndexGap
        : _kCardInset;
    final actionStartInset = hasSteerSlot
        ? math.max<double>(
            2,
            contentStartInset - (_kSteerStartPadding + _kSteerGlyphInset),
          )
        : contentStartInset;
    final actionEndInset = hasTrailingIcon ? _kActionEndInset : _kCardInset;

    final steerButton = hasSteerSlot
        ? TextButton.icon(
            onPressed: steering || !steerEnabled || editing
                ? null
                : () => onSteer!(localId),
            style: TextButton.styleFrom(
              minimumSize: const Size.square(kMinInteractiveDimension),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsetsDirectional.fromSTEB(
                _kSteerStartPadding,
                0,
                10,
                0,
              ),
              foregroundColor: steerForeground,
              disabledForegroundColor: disabledForeground,
              textStyle: theme.textTheme.labelMedium?.copyWith(
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
            icon: Icon(
              Icons.turn_right_rounded,
              size: 16 * textScale.clamp(1.0, 1.25),
            ),
            label: const Text('Steer now'),
          )
        : null;

    final Widget leadingAction;
    if (showEditingInActionBar) {
      final pill = Padding(
        padding: EdgeInsetsDirectional.only(
          start: contentStartInset - actionStartInset,
        ),
        child: buildInlineStatusPill(
          icon: Icons.edit_outlined,
          label: 'editing',
        ),
      );
      leadingAction = steerButton == null
          ? pill
          : Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [
                Visibility(
                  visible: false,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: steerButton,
                ),
                pill,
              ],
            );
    } else if (isMultiple && hasActionSlot) {
      final editingPillSlot = Padding(
        padding: EdgeInsetsDirectional.only(
          start: contentStartInset - actionStartInset,
        ),
        child: SizedBox.fromSize(size: measureInlineStatusPillSize('editing')),
      );
      leadingAction = steerButton == null
          ? editingPillSlot
          : Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [editingPillSlot, steerButton],
            );
    } else {
      leadingAction = steerButton ?? const SizedBox.shrink();
    }

    final trailingIcons = hasTrailingIcon
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasEditSlot)
                // When the row's own action bar already shows the `editing`
                // pill, hide the redundant disabled pencil while preserving
                // its footprint so narrow/large-text rows never reflow.
                Visibility(
                  visible: !showEditingInActionBar,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: IconButton(
                    key: const ValueKey('acp-queued-edit'),
                    tooltip: 'Edit queued message',
                    onPressed: steering || editing
                        ? null
                        : () => onEdit!(localId),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: _kTrailingIconWidth,
                      height: kMinInteractiveDimension,
                    ),
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(
                        _kTrailingIconWidth,
                        kMinInteractiveDimension,
                      ),
                    ),
                    iconSize: 17 * textScale.clamp(1.0, 1.25),
                    color: mutedOnRow,
                    disabledColor: disabledIconColor,
                    icon: const Icon(Icons.edit_outlined),
                  ),
                ),
              if (hasCancelSlot)
                IconButton(
                  key: const ValueKey('acp-queued-cancel'),
                  tooltip: 'Cancel queued message',
                  onPressed: steering ? null : () => onCancel!(localId),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: _kTrailingIconWidth,
                    height: kMinInteractiveDimension,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    minimumSize: const Size(
                      _kTrailingIconWidth,
                      kMinInteractiveDimension,
                    ),
                  ),
                  iconSize: 17 * textScale.clamp(1.0, 1.25),
                  color: mutedOnRow,
                  disabledColor: disabledIconColor,
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
          )
        : null;

    final statusWord = steering
        ? 'steering'
        : editing
        ? 'editing'
        : 'queued';
    final segIndex = segmentIndex;
    final segCount = segmentCount;
    final segmentSuffix = segIndex != null && segCount != null && segCount > 1
        ? ', part ${segIndex + 1} of $segCount'
        : '';
    final semanticsLabel = isMultiple
        ? 'Your message ${index + 1} of $totalCount, $statusWord$segmentSuffix'
        : 'Your message, $statusWord$segmentSuffix';

    final topPad = isFirstSegment
        ? 10.0
        : continuesPreviousText
        ? 0.0
        : 6.0;
    final bottomPad = isLastSegment ? (hasActionSlot ? 0.0 : 10.0) : 0.0;
    final bodyPadding = isFirstSegment
        ? EdgeInsetsDirectional.fromSTEB(
            _kCardInset,
            topPad,
            _kCardInset,
            bottomPad,
          )
        : EdgeInsetsDirectional.fromSTEB(
            contentStartInset,
            topPad,
            _kCardInset,
            bottomPad,
          );

    return Semantics(
      container: true,
      label: semanticsLabel,
      child: ColoredBox(
        color: !paintBackground || rowBackground == cardFill
            ? Colors.transparent
            : rowBackground,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: bodyPadding,
              child: isMultiple && isFirstSegment
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: _kIndexBadgeSize,
                              minHeight: _kIndexBadgeSize,
                            ),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: indexPillFill,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 2,
                                ),
                                child: Center(
                                  widthFactor: 1,
                                  child: Text(
                                    '${index + 1}',
                                    style: mono.copyWith(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: (editing || steering)
                                          ? scheme.onSurface
                                          : mutedOnIndexPill,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: _kIndexGap),
                        Expanded(child: contentColumn),
                      ],
                    )
                  : contentColumn,
            ),
            if (hasActionSlot && isLastSegment)
              Padding(
                padding: EdgeInsetsDirectional.only(
                  start: actionStartInset,
                  end: actionEndInset,
                ),
                child: Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [
                    Visibility(
                      visible: !steering,
                      maintainSize: true,
                      maintainAnimation: true,
                      maintainState: true,
                      child: OverflowBar(
                        alignment: MainAxisAlignment.spaceBetween,
                        spacing: FluttyTheme.spacingSm,
                        overflowAlignment: OverflowBarAlignment.end,
                        children: [leadingAction, ?trailingIcons],
                      ),
                    ),
                    if (steering && isMultiple)
                      Padding(
                        padding: EdgeInsetsDirectional.only(
                          start: contentStartInset - actionStartInset,
                        ),
                        child: buildInlineStatusPill(
                          icon: Icons.turn_right_rounded,
                          label: 'steering…',
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
