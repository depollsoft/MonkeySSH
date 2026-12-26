import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;

/// All window status indicators share a baseline, including inferred activity.
const muxWindowStatusPadding = EdgeInsets.symmetric(horizontal: 5, vertical: 3);

TextStyle? _statusText(ThemeData theme) => theme.textTheme.labelSmall?.copyWith(
  fontSize: 11,
  letterSpacing: 0,
  fontWeight: FontWeight.w600,
);

const _iconGap = 2.0;
(TextStyle?, TextScaler, double)? _lastRunningWidth;

/// Width reserved for the wider of the two routine statuses. With a shared
/// style and text scale the entire list needs just one text measurement.
double muxRoutineStatusWidth(BuildContext context) {
  final style = _statusText(Theme.of(context));
  final scale = MediaQuery.textScalerOf(context);
  final cache = _lastRunningWidth;
  if (cache != null && cache.$1 == style && cache.$2 == scale) return cache.$3;
  final painter = TextPainter(
    text: TextSpan(text: 'running', style: style),
    textDirection: TextDirection.ltr,
    textScaler: scale,
    maxLines: 1,
  )..layout();
  final width =
      painter.width.ceilToDouble() +
      statusPillIconSize(context) +
      _iconGap +
      muxWindowStatusPadding.horizontal;
  painter.dispose();
  _lastRunningWidth = (style, scale, width);
  return width;
}

/// Returns [foreground] and a [background] it can be read on.
///
/// Theme container colors were not chosen for 10 px labels: white on the
/// default Alert Red is about 3.3:1. When the pair falls below 4.5:1, WCAG AA
/// for small text, the background is shaded away from the label (darker under
/// a light label, lighter under a dark one) only as far as it takes, so the
/// hue stays recognizable on every theme.
(Color, Color) legiblePillColors(Color foreground, Color background) =>
    (foreground, legibleColor(background, background: foreground));

/// Shared visual treatment for native and terminal MonkeyMux status pills.
class MuxWindowStatusBadge extends StatelessWidget {
  /// Creates a compact status pill with explicit semantic colors.
  const MuxWindowStatusBadge({
    required this.semanticsLabel,
    required this.label,
    required this.icon,
    required this.foregroundColor,
    required this.backgroundColor,
    super.key,
  });

  /// Screen-reader label that includes the kind of mux window.
  final String semanticsLabel;

  /// Short visible status label.
  final String label;

  /// Status icon shown before [label].
  final IconData icon;

  /// High-contrast content color.
  final Color foregroundColor;

  /// Semantic container color, shaded if needed so [label] stays legible.
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (foreground, background) = legiblePillColors(
      foregroundColor,
      backgroundColor,
    );
    return Semantics(
      label: semanticsLabel,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: background,
          // A running window and the selection highlight use the same
          // accent surface. Keep the running badge distinct on both.
          border: backgroundColor == theme.colorScheme.primaryContainer
              ? Border.all(color: foreground.withValues(alpha: 0.24))
              : null,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Padding(
          padding: muxWindowStatusPadding,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: statusPillIconSize(context), color: foreground),
              const SizedBox(width: _iconGap),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _statusText(theme)?.copyWith(color: foreground),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Icon size for a status pill: 12 px, growing with the user's text size so
/// the icon keeps pace with its label, up to twice that.
double statusPillIconSize(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12).clamp(12, 24).toDouble();
