import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/window_linked_artifact.dart';
import 'linked_artifact_icon.dart';

/// Launches a validated HTTPS linked artifact URI in the external browser.
typedef LinkedArtifactUrlLauncher = Future<void> Function(Uri uri);

/// Default external URL opener for linked artifacts.
Future<void> launchLinkedArtifactUrl(Uri uri) async {
  await launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// Quiet, hairline-bordered shortcut pill for a window or chat's linked PRs
/// and other agent-reported artifacts.
///
/// Follows MonkeySSH's *The Quiet Terminal* system: flat neutral surface at
/// rest, 1px hairline border, JetBrains Mono tabular figures for references
/// and counts, Inter for category labels, and a full >=44px hit target.
class LinkedArtifactPill extends StatelessWidget {
  /// Creates a linked artifact pill.
  const LinkedArtifactPill({
    required this.artifacts,
    required this.onOpenSheet,
    this.onOpenUrl = launchLinkedArtifactUrl,
    this.compact = false,
    this.surfaceColor,
    this.minTouchHeight = 44,
    this.minTouchWidth = 44,
    this.pillKey,
    super.key,
  });

  /// Artifacts linked to the active window or conversation.
  final List<WindowLinkedArtifact> artifacts;

  /// Opens the linked-artifacts sheet (used for multi-artifact pills,
  /// unrecognized/non-PR destinations, and long-press/secondary-click).
  final VoidCallback onOpenSheet;

  /// Launches a single recognized PR directly in the external browser.
  final LinkedArtifactUrlLauncher onOpenUrl;

  /// When true, collapses to the glyph alone to preserve space alongside
  /// urgent ongoing activity or narrow toolbars.
  final bool compact;

  /// Optional resolved surface fill behind the pill content.
  final Color? surfaceColor;

  /// Minimum interactive hit height (at least 44pt on iOS, 48dp in Android bars).
  final double minTouchHeight;

  /// Minimum interactive hit width.
  final double minTouchWidth;

  /// Optional test key applied to the interactive pill button.
  final Key? pillKey;

  static const double _iconSize = 16;
  static const double _iconGap = 5;
  static const double _extraGap = 4;
  static const double _horizontalPadding = 9;
  static const double _compactHorizontalPadding = 8;

  static TextStyle _primaryTextStyle(
    ThemeData theme,
    LinkedArtifactsSummary summary,
    Color textColor,
  ) {
    final useMono =
        summary.isGenericCountOnly || summary.primary.isMonoCompactLabel;
    if (useMono) {
      return FluttyTheme.monoStyle.copyWith(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        height: 1.2,
        letterSpacing: 0,
        color: textColor,
        fontFeatures: const [FontFeature.tabularFigures()],
      );
    }
    return (theme.textTheme.labelMedium ?? const TextStyle()).copyWith(
      fontSize: 12.5,
      fontWeight: FontWeight.w500,
      height: 1.2,
      letterSpacing: 0,
      color: textColor,
    );
  }

  static TextStyle _extraCountStyle(Color color) =>
      FluttyTheme.monoStyle.copyWith(
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
        height: 1.2,
        letterSpacing: 0,
        color: color,
        fontFeatures: const [FontFeature.tabularFigures()],
      );

  /// Measures the exact logical width required to render [summary] without
  /// clipping any reference digits at the current [MediaQuery.textScalerOf].
  static double measureWidth(
    BuildContext context,
    LinkedArtifactsSummary summary, {
    required bool compact,
    double minTouchWidth = 44,
  }) {
    if (compact) {
      const visual = _iconSize + (_compactHorizontalPadding * 2) + 2;
      return math.max(minTouchWidth, visual);
    }
    final theme = Theme.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final primaryText = summary.isGenericCountOnly
        ? '${summary.count}'
        : summary.primary.compactLabel;
    final primaryPainter = TextPainter(
      text: TextSpan(
        text: primaryText,
        style: _primaryTextStyle(theme, summary, theme.colorScheme.onSurface),
      ),
      textScaler: scaler,
      textDirection: direction,
      maxLines: 1,
    )..layout();
    var width =
        (_horizontalPadding * 2) +
        _iconSize +
        _iconGap +
        primaryPainter.width +
        2;
    primaryPainter.dispose();

    if (!summary.isGenericCountOnly && summary.extraCount > 0) {
      final extraPainter = TextPainter(
        text: TextSpan(
          text: '+${summary.extraCount}',
          style: _extraCountStyle(theme.colorScheme.onSurfaceVariant),
        ),
        textScaler: scaler,
        textDirection: direction,
        maxLines: 1,
      )..layout();
      width += _extraGap + extraPainter.width;
      extraPainter.dispose();
    }
    return math.max(minTouchWidth, width.ceilToDouble());
  }

  static String _tooltipFor(LinkedArtifactsSummary summary) {
    final primary = summary.primary;
    final status = primary.statusLabel;
    final statusPart = status == null ? '' : ' · $status';
    final title = primary.title;
    final titlePart = title != null && title.isNotEmpty ? ' — $title' : '';
    if (summary.count == 1) {
      final header =
          '${primary.kind.displayLabel} ${primary.compactLabel}'
          '$statusPart$titlePart';
      return summary.opensDirectly
          ? '$header (tap to open, hold for details)'
          : '$header (tap to inspect)';
    }
    return 'Linked artifacts (${summary.count}): '
        '${primary.kind.displayLabel} ${primary.compactLabel}$statusPart';
  }

  static String _semanticsLabelFor(LinkedArtifactsSummary summary) {
    final primary = summary.primary;
    final status = primary.statusLabel;
    final statusPart = status == null ? '' : ', $status';
    if (summary.count == 1) {
      return '${primary.kind.displayLabel} ${primary.compactLabel}$statusPart';
    }
    return 'Linked artifacts, ${summary.count} items. '
        '${primary.kind.displayLabel} ${primary.compactLabel}$statusPart';
  }

  static String _semanticsHintFor(LinkedArtifactsSummary summary) =>
      summary.opensDirectly
      ? 'Double tap to open in browser, or long press for details'
      : 'Double tap to show linked artifacts';

  void _handleTap(LinkedArtifactsSummary summary) {
    if (summary.opensDirectly) {
      final uri = summary.primary.parsedUri;
      if (uri != null) {
        unawaited(onOpenUrl(uri));
        return;
      }
    }
    onOpenSheet();
  }

  @override
  Widget build(BuildContext context) {
    final summary = LinkedArtifactsSummary.from(artifacts);
    if (summary == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fill = surfaceColor ?? scheme.surfaceContainerLow;
    final borderColor = scheme.outlineVariant;
    final textColor = legibleColor(scheme.onSurface, background: fill);
    final mutedColor = legibleColor(scheme.onSurfaceVariant, background: fill);
    final primaryText = summary.isGenericCountOnly
        ? '${summary.count}'
        : summary.primary.compactLabel;
    final showExtra = !summary.isGenericCountOnly && summary.extraCount > 0;

    final pillVisual = DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: borderColor),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 28),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compact
                ? _compactHorizontalPadding
                : _horizontalPadding,
            vertical: 4,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinkedArtifactIcon(
                artifact: summary.primary,
                genericLink: summary.isGenericCountOnly,
                color: mutedColor,
              ),
              if (!compact) ...[
                const SizedBox(width: _iconGap),
                Text(
                  primaryText,
                  maxLines: 1,
                  softWrap: false,
                  style: _primaryTextStyle(theme, summary, textColor),
                ),
                if (showExtra) ...[
                  const SizedBox(width: _extraGap),
                  Text(
                    '+${summary.extraCount}',
                    maxLines: 1,
                    softWrap: false,
                    style: _extraCountStyle(mutedColor),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );

    return Semantics(
      container: true,
      button: true,
      label: _semanticsLabelFor(summary),
      hint: _semanticsHintFor(summary),
      child: Tooltip(
        message: _tooltipFor(summary),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: pillKey ?? const ValueKey('linked-artifact-pill'),
            onTap: () => _handleTap(summary),
            onLongPress: onOpenSheet,
            onSecondaryTap: onOpenSheet,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: minTouchWidth,
                minHeight: minTouchHeight,
              ),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: ExcludeSemantics(child: pillVisual),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
