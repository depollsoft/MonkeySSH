import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;

/// Shared minimum for a normal row in both window lists. Long names and
/// large text can still increase the height.
const muxWindowRowMinHeight = 64.0;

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

/// The name and detail lines shared by Connections and the window switcher.
/// A status change never takes space from the name or moves the close target.
class MuxWindowLabel extends StatelessWidget {
  /// Builds the label between the identity icon and the row actions.
  const MuxWindowLabel({
    required this.title,
    required this.active,
    required this.pinned,
    required this.background,
    this.subtitle,
    this.status,
    this.progress,
    this.showPinIndicator = true,
    this.pinKey,
    this.subtitleKey,
    super.key,
  });

  /// The user-facing window title.
  final String title;

  /// Provider, location, or other secondary window information.
  final String? subtitle;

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

  /// The caller's identity for the detail text.
  final Key? subtitleKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = legibleColor(
      theme.colorScheme.onSurfaceVariant,
      background: background,
    );
    // The pin belongs with the details so a wrapped title can use both
    // full lines. Reserve its place while the pin control is in the lead.
    Widget withPin(Widget child) {
      if (!pinned) return child;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: child),
          const SizedBox(width: 5),
          if (showPinIndicator)
            Icon(
              Icons.push_pin,
              key: pinKey,
              size: 12,
              color: secondary,
              semanticLabel: 'Pinned',
            )
          else
            const SizedBox.square(dimension: 12),
        ],
      );
    }

    final detail = subtitle == null
        ? null
        : Text(
            subtitle!,
            key: subtitleKey,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: 12,
              color: secondary,
              height: 1.35,
              letterSpacing: 0,
            ),
          );

    final name = Text(
      title,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: FluttyTheme.itemTitle(
        theme,
        background: background,
        selected: active,
      ),
    );
    final lines = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (status == null && detail == null) withPin(name) else name,
        if (status != null || detail != null) ...[
          const SizedBox(height: 4),
          if (status == null || detail == null)
            withPin(status ?? detail!)
          else
            LayoutBuilder(
              builder: (context, constraints) {
                // At narrow widths and large text sizes keep both details
                // readable, with status first in either orientation.
                if (constraints.maxWidth <
                    MediaQuery.textScalerOf(context).scale(12) * 14) {
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      withPin(status!),
                      const SizedBox(height: 4),
                      detail,
                    ],
                  );
                }
                return Row(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth * .55,
                      ),
                      child: status,
                    ),
                    const SizedBox(width: 9),
                    Expanded(child: withPin(detail)),
                  ],
                );
              },
            ),
        ],
      ],
    );
    // Keep the progress line inside the row's lower inset. Starting a job
    // cannot move its title or the window below it.
    return Stack(
      children: [
        Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: lines),
        if (progress != null)
          Positioned(left: 0, right: 0, bottom: 2, height: 3, child: progress!),
      ],
    );
  }
}
