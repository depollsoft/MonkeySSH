import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show contrastRatio;

/// Resolves the fill of native-chat chrome that floats over the transcript.
///
/// Transcript cards scroll behind that chrome, so it sits one tonal step
/// above them. A dark theme lifts the card tone toward the text color, unless
/// primary or muted text would then fall under WCAG AA, as in a low-contrast
/// terminal theme, which keeps the card tone. [tint] blends an accent in, for
/// shell mode and attached MCP context.
Color resolveAcpFloatingSurfaceColor(
  ColorScheme scheme, {
  Color? tint,
  double tintOpacity = 0,
}) {
  final card = scheme.surfaceContainerHighest;
  final Color base;
  if (scheme.brightness == Brightness.dark) {
    final lifted = Color.lerp(card, scheme.onSurface, 0.035)!;
    base =
        contrastRatio(scheme.onSurface, lifted) >= 4.5 &&
            contrastRatio(scheme.onSurfaceVariant, lifted) >= 4.5
        ? lifted
        : card;
  } else {
    base = Color.lerp(card, Colors.white, 0.25)!;
  }
  if (tint == null || tintOpacity <= 0) return base;
  return Color.lerp(base, tint, tintOpacity.clamp(0, 1))!;
}

/// Resolves the hairline around floating native-chat chrome.
///
/// Stronger than a transcript card's: on a dark theme it and the fill are all
/// that separate the chrome from a card scrolling behind it.
Color resolveAcpFloatingBorderColor(ColorScheme scheme) =>
    scheme.brightness == Brightness.dark
    ? Color.lerp(scheme.outline, scheme.onSurface, 0.08)!
    : scheme.outline;

// Dark themes are flat. On a light theme the chrome and the cards behind it
// are both white, so a restrained neutral shadow stands in for the tonal step.
List<BoxShadow> _shadowsFor(Brightness brightness) =>
    brightness == Brightness.dark
    ? const []
    : [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.05),
          blurRadius: 2,
          offset: const Offset(0, 1),
        ),
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.07),
          blurRadius: 10,
          offset: const Offset(0, 3),
        ),
      ];

/// An opaque, bordered surface for native-chat chrome that floats over the
/// scrolling transcript: the composer and the cards stacked on it.
///
/// It takes every tap inside its bounds, so one never reaches a transcript
/// row hidden behind it. Padding around it stays open to the transcript.
class AcpFloatingSurface extends StatelessWidget {
  /// Creates a floating surface around [child].
  const AcpFloatingSurface({
    required this.child,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(FluttyTheme.radiusMd),
    ),
    this.surfaceKey,
    this.color,
    this.borderColor,
    this.borderWidth = 1,
    super.key,
  });

  /// What the surface holds.
  final Widget child;

  /// Corner radius of the fill, the border and the clip.
  final BorderRadius borderRadius;

  /// Key for the [DecoratedBox] that paints the fill and border.
  final Key? surfaceKey;

  /// The fill; [resolveAcpFloatingSurfaceColor] when null.
  final Color? color;

  /// The border; [resolveAcpFloatingBorderColor] when null.
  final Color? borderColor;

  /// Border stroke width.
  final double borderWidth;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // Outermost, so a tap on the border is taken too.
    return Listener(
      behavior: HitTestBehavior.opaque,
      child: DecoratedBox(
        key: surfaceKey,
        decoration: BoxDecoration(
          color: color ?? resolveAcpFloatingSurfaceColor(scheme),
          borderRadius: borderRadius,
          border: Border.all(
            color: borderColor ?? resolveAcpFloatingBorderColor(scheme),
            width: borderWidth,
          ),
          boxShadow: _shadowsFor(scheme.brightness),
        ),
        // Clipped inside the border, so a row's highlight never paints over
        // the hairline that separates the surface from the transcript.
        child: ClipRRect(
          clipper: _InsideBorderClipper(
            borderRadius: borderRadius,
            borderWidth: borderWidth,
          ),
          child: Material(type: MaterialType.transparency, child: child),
        ),
      ),
    );
  }
}

class _InsideBorderClipper extends CustomClipper<RRect> {
  const _InsideBorderClipper({
    required this.borderRadius,
    required this.borderWidth,
  });

  final BorderRadius borderRadius;
  final double borderWidth;

  @override
  RRect getClip(Size size) =>
      borderRadius.toRRect(Offset.zero & size).deflate(borderWidth);

  @override
  bool shouldReclip(_InsideBorderClipper oldClipper) =>
      borderRadius != oldClipper.borderRadius ||
      borderWidth != oldClipper.borderWidth;
}
