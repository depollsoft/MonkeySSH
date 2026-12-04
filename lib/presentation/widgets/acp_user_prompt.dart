import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_chat_typography.dart';
import 'acp_inline_image.dart';
import 'acp_path_text.dart';
import 'acp_resource_chip.dart';
import 'acp_trailing_corner.dart';

/// Renders a user prompt, preserving the order of its content parts.
///
/// Text parts render as selectable text, image parts render inline via
/// [AcpInlineImage], audio parts render as an [AcpAudioPlayer], and
/// file/resource parts render as [AcpResourceChip]s — the prompt is never
/// flattened to a single string.
class AcpUserPromptView extends StatelessWidget {
  /// Creates a user prompt view.
  const AcpUserPromptView({
    required this.entry,
    super.key,
    this.imageResolver,
    this.onTapImage,
    this.onOpenResource,
    this.onCopyResource,
    this.onTapPath,
    this.onSteer,
    this.steerEnabled = true,
    this.steering = false,
    this.onEdit,
    this.onCancel,
    this.editing = false,
    this.parts,
    this.segmentIndex,
    this.segmentCount,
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

  /// Opens detected remote paths in literal prompt text.
  final ValueChanged<String>? onTapPath;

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

  Widget _buildPart(BuildContext context, AcpPromptPart part) {
    switch (part) {
      case AcpTextPart(:final text):
        final theme = Theme.of(context);
        return AcpPathText(
          text: text,
          onTapPath: onTapPath,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface,
            fontSize: 15,
            height: 1.5,
          ),
        );
      case AcpImagePart(:final image):
        return Align(
          alignment: Alignment.centerLeft,
          child: AcpInlineImage(
            image: image,
            resolver: imageResolver,
            onTap: onTapImage,
          ),
        );
      case AcpAudioPart(:final clip):
        return Align(
          alignment: Alignment.centerLeft,
          child: AcpAudioPlayer(clip: clip),
        );
      case AcpResourcePart(:final resource):
        return Align(
          alignment: Alignment.centerLeft,
          child: AcpResourceChip(
            resource: resource,
            onOpen: onOpenResource,
            onCopy: onCopyResource,
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final visibleParts = parts ?? entry.parts;
    final index = segmentIndex;
    final count = segmentCount;
    final isFirstSegment = index == null || index == 0;
    final isLastSegment = index == null || count == null || index == count - 1;
    // The timestamp's tap target already leaves space below its label.
    final bottomInset = trailing != null
        ? FluttyTheme.spacingXs
        : isLastSegment
        ? _inset
        : FluttyTheme.spacingSm;
    const radius = Radius.circular(FluttyTheme.radiusMd);
    final showStatus = entry.queued && isFirstSegment;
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
    final segmentDescription = index != null && count != null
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
        : Row(
            mainAxisSize: MainAxisSize.min,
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
                  disabledColor: editing
                      ? legibleColor(
                          scheme.primary,
                          background: scheme.surfaceContainerHighest,
                        )
                      : null,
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
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.vertical(
            top: isFirstSegment ? radius : Radius.zero,
            bottom: isLastSegment ? radius : Radius.zero,
          ),
          border: Border.all(
            color: editing && entry.queued ? scheme.primary : scheme.outline,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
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
                showStatus
                    ? 0
                    : isFirstSegment
                    ? _inset
                    : FluttyTheme.spacingSm,
                _inset,
                bottomInset,
              ),
              child: AcpTrailingCorner(
                corner: trailing,
                actions: trailingActions,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < visibleParts.length; i++) ...[
                      if (i > 0) const SizedBox(height: FluttyTheme.spacingSm),
                      _buildPart(context, visibleParts[i]),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
