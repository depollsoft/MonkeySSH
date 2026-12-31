import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/window_linked_artifact.dart';
import 'linked_artifact_icon.dart';
import 'mux_window_status_badge.dart' show muxRoutineStatusWidth;

/// Shared minimum for a normal row in both window lists. Long names and
/// large text can still increase the height.
const muxWindowRowMinHeight = 52.0;

/// A scalable, single-line window number. Give two digits enough space at
/// large text sizes, and shrink exceptionally long indices as a last resort.
class MuxWindowNumber extends StatelessWidget {
  /// Builds a number in the leading column.
  const MuxWindowNumber({
    required this.index,
    required this.background,
    required this.foreground,
    this.minimumSize = 22,
    super.key,
  });

  /// Number supplied by the multiplexer or local session projection.
  final int index;

  /// Color behind the number.
  final Color background;

  /// Readable text color for the background.
  final Color foreground;

  /// Smallest extent of the number column in this layout.
  final double minimumSize;

  @override
  Widget build(BuildContext context) {
    final size = (MediaQuery.textScalerOf(context).scale(12) * 1.7).clamp(
      minimumSize,
      38.0,
    );
    return Container(
      constraints: BoxConstraints(
        minWidth: size,
        maxWidth: 48,
        minHeight: size,
        maxHeight: 38,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(5),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          '$index',
          softWrap: false,
          maxLines: 1,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            fontSize: 12,
            height: 1.2,
            color: foreground,
            letterSpacing: 0,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

/// A title and trailing status shared by Connections and the window switcher.
class MuxWindowLabel extends StatelessWidget {
  /// Builds the label between the identity icon and the row actions.
  const MuxWindowLabel({
    required this.title,
    required this.active,
    required this.pinned,
    required this.background,
    this.subtitle,
    this.folder,
    this.status,
    this.progress,
    this.showPinIndicator = true,
    this.pinKey,
    this.linkedArtifact,
    this.showLinkedArtifactIndicator = true,
    this.linkedArtifactKey,
    this.subtitleKey,
    super.key,
  });

  /// The user-facing window title.
  final String title;

  /// Context that distinguishes this window or calls for attention.
  final String? subtitle;

  /// A literal path at the start of the detail, when names collide.
  final String? folder;

  /// Whether this is the selected window.
  final bool active;

  /// Whether the window is pinned in the remote layout.
  final bool pinned;

  /// Background beneath the text, including selection tint.
  final Color background;

  /// Reported or inferred window status, retained in Arrange mode.
  final Widget? status;

  /// Progress supplied by the terminal or agent.
  final Widget? progress;

  /// Reserve the indicator's space while its control is in the leading slot.
  final bool showPinIndicator;

  /// The caller's identity for the pin indicator.
  final Key? pinKey;

  /// Primary linked artifact (e.g. a PR) shown as a passive muted glyph beside
  /// the pin indicator when space permits.
  final WindowLinkedArtifact? linkedArtifact;

  /// Reserve the artifact glyph's width consistently while in Arrange mode.
  final bool showLinkedArtifactIndicator;

  /// Optional test key for the passive linked-artifact glyph.
  final Key? linkedArtifactKey;

  /// The caller's identity for the detail text.
  final Key? subtitleKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = legibleColor(
      theme.colorScheme.onSurfaceVariant,
      background: background,
    );
    final detail = subtitle == null
        ? null
        : Text(
            subtitle!,
            key: subtitleKey,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style:
                (folder == null
                        ? theme.textTheme.bodySmall
                        : FluttyTheme.monoStyle)
                    ?.copyWith(
                      fontSize: 12,
                      color: secondary,
                      height: 1.3,
                      letterSpacing: 0,
                    ),
          );
    // In Arrange the interactive pin takes the agent icon's place. Keep
    // this slot so the name has exactly the same wrapping width.
    final pin = pinned
        ? SizedBox.square(
            dimension: 13,
            child: showPinIndicator
                ? Icon(
                    Icons.push_pin,
                    key: pinKey,
                    size: 13,
                    color: secondary,
                    semanticLabel: 'Pinned',
                  )
                : null,
          )
        : null;
    final artifact = linkedArtifact == null
        ? null
        : SizedBox.square(
            dimension: 14,
            child: showLinkedArtifactIndicator
                ? LinkedArtifactIcon(
                    key: linkedArtifactKey,
                    artifact: linkedArtifact,
                    size: 14,
                    color: secondary,
                  )
                : null,
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        final em = MediaQuery.textScalerOf(context).scale(11);
        final statusLimit = constraints.maxWidth * .48;
        // A narrow sidebar or enlarged text can leave less than a word's
        // width for the title. In that case let the status use its own line.
        final stacked = status != null && constraints.maxWidth < em * 16;
        final narrow = constraints.maxWidth < 210;
        final showArtifactSlot = artifact != null && !narrow;
        final name = Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: FluttyTheme.itemTitle(
            theme,
            background: background,
            selected: active,
            fontSize: narrow ? 13 : 14,
          ),
        );
        final content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            name,
            if (detail != null) ...[const SizedBox(height: 2), detail],
            if (stacked) ...[const SizedBox(height: 3), status!],
          ],
        );
        final line = Row(
          children: [
            Expanded(child: content),
            if (showArtifactSlot) ...[const SizedBox(width: 4), artifact],
            if (pin != null) ...[const SizedBox(width: 4), pin],
            if (status != null && !stacked) ...[
              SizedBox(width: narrow ? 4 : 6),
              // Reserve enough width for both routine states. An alert
              // may use more of the row for its explicit action label.
              ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: muxRoutineStatusWidth(context)
                      .clamp(0.0, statusLimit),
                  maxWidth: statusLimit,
                ),
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  widthFactor: 1,
                  heightFactor: 1,
                  child: status,
                ),
              ),
            ],
          ],
        );
        return Stack(
          children: [
            Padding(
              // Keep clearance for the track even when the name wraps.
              // Reserve it while idle too so the label stays put.
              padding: const EdgeInsets.only(top: 5, bottom: 9),
              child: line,
            ),
            if (progress != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 3,
                height: 2,
                child: progress!,
              ),
          ],
        );
      },
    );
  }
}
