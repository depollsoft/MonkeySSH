import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart'
    show contrastRatio, legibleColor;
import '../../domain/services/user_engagement.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'cursor_block.dart';

/// Resolved tonal ladder for ACP tool cards and their expanded detail bodies.
///
/// Guarantees crisp separation from the chat canvas (`scaffoldBackgroundColor`)
/// and a clear header-to-body hierarchy across MonkeySSH's dark theme, light
/// theme, and terminal-driven palettes without nested card borders or dark
/// drop shadows.
@immutable
final class AcpToolSurfaces {
  /// Creates a resolved tool surface palette.
  const AcpToolSurfaces({
    required this.header,
    required this.subHeader,
    required this.body,
    required this.border,
    required this.divider,
    required this.rowDivider,
    required this.pillBackground,
    required this.mutedText,
  });

  /// Resolves the tool surface ladder from the ambient [Theme].
  factory AcpToolSurfaces.of(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final canvas = theme.scaffoldBackgroundColor;
    final card = scheme.surfaceContainerHighest;
    final outline = scheme.outline;
    final onSurface = scheme.onSurface;

    final Color header;
    final Color subHeader;
    final Color body;
    final Color border;
    final Color divider;
    final Color rowDivider;
    final Color pillBackground;

    if (isDark) {
      // Keep the theme's cool-slate hue by stepping along card -> outline so
      // both the expanded body and card header sit cleanly above the canvas.
      body = contrastRatio(card, canvas) >= 1.12
          ? card
          : Color.lerp(canvas, outline, 0.55)!;
      header = Color.lerp(body, outline, 0.52)!;
      subHeader = Color.lerp(body, outline, 0.26)!;
      border = Color.lerp(outline, onSurface, 0.11)!;
      divider = Color.lerp(outline, onSurface, 0.04)!;
      rowDivider = divider.withValues(alpha: 0.72);
      pillBackground = onSurface.withValues(alpha: 0.09);
    } else {
      // Crisp elevated card header over the pale canvas, paired with a clearly
      // shaded cool-slate expanded body well so expanded boxes never blend into
      // the chat canvas.
      header = card;
      var shadedBody = Color.lerp(canvas, outline, 0.78)!;
      if (contrastRatio(shadedBody, canvas) < 1.10) {
        shadedBody = Color.lerp(shadedBody, onSurface, 0.035)!;
      }
      body = shadedBody;
      subHeader = Color.lerp(header, body, 0.42)!;
      border = Color.lerp(outline, onSurface, 0.17)!;
      divider = Color.lerp(outline, onSurface, 0.09)!;
      rowDivider = divider.withValues(alpha: 0.8);
      pillBackground = onSurface.withValues(alpha: 0.075);
    }

    final rawMuted =
        theme.textTheme.bodySmall?.color ?? scheme.onSurfaceVariant;
    final mutedOnHeader = legibleDiffColor(
      rawMuted,
      background: header,
      ink: onSurface,
    );
    final mutedText = legibleDiffColor(
      mutedOnHeader,
      background: body,
      ink: onSurface,
    );

    return AcpToolSurfaces(
      header: header,
      subHeader: subHeader,
      body: body,
      border: border,
      divider: divider,
      rowDivider: rowDivider,
      pillBackground: pillBackground,
      mutedText: mutedText,
    );
  }

  /// Outer card container, collapsed row, and top header surface.
  final Color header;

  /// Secondary chrome bar inside an expanded card (file bar, command bar,
  /// search query bar, progress bar, structured inputs, footers).
  final Color subHeader;

  /// Expanded detail body surface (terminal output, diff lines, syntax code,
  /// search matches, fetch preview, batch rows, structured output).
  final Color body;

  /// Crisp 1px outer card hairline border.
  final Color border;

  /// Crisp 1px internal hairline divider between card sections.
  final Color divider;

  /// Subtle 1px divider between repeated rows inside [body].
  final Color rowDivider;

  /// Default subtle neutral fill for metadata pills.
  final Color pillBackground;

  /// Secondary label color guaranteed WCAG AA (>= 4.5:1) on both [header] and
  /// [body].
  final Color mutedText;
}

/// Geometry shared by the chat's tool cards, tool groups, thoughts, and the
/// rows inside them, so their leading icons, text, and disclosure chevrons
/// sit in the same columns down the transcript.
abstract final class AcpCardMetrics {
  /// Horizontal inset of a card row's content from the card's edge.
  static const double inset = 10;

  /// Square box every leading icon is centered in, whatever its glyph size.
  static const double leadingExtent = 16;

  /// Gap between the leading box and the text after it.
  static const double leadingGap = 8;

  /// Indent of a card's text column from the card's content inset.
  static const double textIndent = leadingExtent + leadingGap;

  /// Size of the expand/collapse chevron at a row's trailing edge.
  static const double disclosureSize = 18;

  /// Minimum height of a tappable card header row.
  static const double minRowHeight = 44;

  /// Vertical padding of a card header row.
  static const double rowVerticalPadding = 6;
}

/// The height of one line of [style] at the ambient text scale.
double acpLineHeight(BuildContext context, TextStyle? style) {
  final painter = TextPainter(
    text: TextSpan(text: 'Ag', style: style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final height = painter.height;
  painter.dispose();
  return height;
}

/// Centers [child] in the shared [AcpCardMetrics.leadingExtent] box.
class AcpCardLeading extends StatelessWidget {
  /// Creates a leading icon slot.
  const AcpCardLeading({required this.child, super.key});

  /// The icon or indicator to center.
  final Widget child;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: AcpCardMetrics.leadingExtent,
    child: Center(child: child),
  );
}

/// The rounded, hairline-bordered frame of a tool card.
///
/// The border is painted over [child], so full-bleed sections inside the
/// card (an expanded body's tinted background) cannot cover it.
class AcpCardFrame extends StatelessWidget {
  /// Creates a card frame.
  const AcpCardFrame({
    required this.color,
    required this.borderColor,
    required this.child,
    this.highlighted = false,
    super.key,
  });

  /// Card background.
  final Color color;

  /// Hairline border color.
  final Color borderColor;

  /// Whether this frame marks the current search or activity target.
  final bool highlighted;

  /// Card contents.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(FluttyTheme.radiusSm);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: highlighted
            ? Border.all(
                color: Theme.of(context).colorScheme.primary,
                width: 1.5,
              )
            : Border.all(color: borderColor),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(color: color, borderRadius: radius),
        child: ClipRRect(borderRadius: radius, child: child),
      ),
    );
  }
}

/// Formats a tool-call duration in a compact, terminal-native mono string.
///
/// Examples: `84ms`, `1.4s`, `18s`, `1m 04s`, `2h 15m`, `>1d`. Negative
/// durations clamp to `0ms`.
String formatAcpToolDuration(Duration duration) {
  final ms = duration.inMilliseconds;
  if (ms <= 0) return '0ms';
  if (ms < 1000) return '${ms}ms';
  if (ms < 10000) {
    final tenths = ms ~/ 100;
    return '${tenths ~/ 10}.${tenths % 10}s';
  }
  final totalSeconds = ms ~/ 1000;
  if (totalSeconds < 60) return '${totalSeconds}s';
  final totalMinutes = totalSeconds ~/ 60;
  if (totalMinutes < 60) {
    final seconds = totalSeconds % 60;
    return '${totalMinutes}m ${seconds.toString().padLeft(2, '0')}s';
  }
  final totalHours = totalMinutes ~/ 60;
  if (totalHours < 24) {
    final minutes = totalMinutes % 60;
    return '${totalHours}h ${minutes.toString().padLeft(2, '0')}m';
  }
  return '>1d';
}

/// Displays a tool call's elapsed or completed duration in JetBrains Mono.
///
/// While [active] is true and animations are enabled, a lightweight periodic
/// timer ticks the elapsed clock (`1.4s`, `12s`). When reduced motion is active
/// or the tool has completed, no timer runs.
class AcpToolElapsedLabel extends StatefulWidget {
  /// Creates an elapsed-duration label.
  const AcpToolElapsedLabel({
    required this.startedAt,
    required this.active,
    this.completedAt,
    this.style,
    this.now,
    super.key,
  });

  /// Timestamp when the tool call started.
  final DateTime startedAt;

  /// Timestamp when the tool call finished, when known.
  final DateTime? completedAt;

  /// Whether the tool call is still active.
  final bool active;

  /// Optional text style override.
  final TextStyle? style;

  /// Optional clock override for deterministic tests.
  final DateTime Function()? now;

  @override
  State<AcpToolElapsedLabel> createState() => _AcpToolElapsedLabelState();
}

class _AcpToolElapsedLabelState extends State<AcpToolElapsedLabel> {
  EngagementTimer? _timer;
  String? _shown;

  DateTime _currentTime() => (widget.now ?? DateTime.now)();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant AcpToolElapsedLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active ||
        oldWidget.startedAt != widget.startedAt ||
        oldWidget.completedAt != widget.completedAt) {
      _syncTimer();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _syncTimer() {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final tickersEnabled = TickerMode.valuesOf(context).enabled;
    final shouldTick =
        widget.active &&
        widget.completedAt == null &&
        !reduceMotion &&
        tickersEnabled;
    if (!shouldTick) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= EngagementTimer(
      interval: const Duration(milliseconds: 250),
      onTick: _tick,
    );
  }

  // After ten seconds the label changes only once a second.
  void _tick() {
    if (_label(_currentTime().difference(widget.startedAt)) != _shown) {
      setState(() {});
    }
  }

  static String _label(Duration elapsed) =>
      formatAcpToolDuration(elapsed.isNegative ? Duration.zero : elapsed);

  @override
  Widget build(BuildContext context) {
    final end = widget.completedAt ?? _currentTime();
    final elapsed = end.difference(widget.startedAt);
    if (elapsed.isNegative && widget.completedAt != null) {
      return const SizedBox.shrink();
    }
    final label = _shown = _label(elapsed);
    final mono = AcpChatTypography.monoStyleOf(context);
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final activeColor = legibleColor(
      scheme.primary,
      background: surfaces.header,
    );
    return Text(
      label,
      style:
          widget.style ??
          mono.copyWith(
            fontSize: 10.5,
            fontWeight: FontWeight.w500,
            color: widget.active ? activeColor : surfaces.mutedText,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
    );
  }
}

/// Compact mono metadata badge used inside tool headers (e.g. `exit 0`,
/// `12 matches`, `L15–42`, `2/4`).
class AcpToolMetaPill extends StatelessWidget {
  /// Creates a metadata pill.
  const AcpToolMetaPill({
    required this.label,
    this.icon,
    this.foreground,
    this.background,
    super.key,
  });

  /// Short monospace label.
  final String label;

  /// Optional leading icon.
  final IconData? icon;

  /// Foreground color for icon and label. Defaults to the tool muted text tone.
  final Color? foreground;

  /// Optional subtle tonal fill.
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final surfaces = AcpToolSurfaces.of(context);
    final fg = foreground ?? surfaces.mutedText;
    final bg = background ?? surfaces.pillBackground;
    final mono = AcpChatTypography.monoStyleOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final labelText = Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: mono.copyWith(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            height: 1.2,
            color: fg,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
        return DecoratedBox(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 11.5, color: fg),
                  const SizedBox(width: 3),
                ],
                if (constraints.hasBoundedWidth)
                  Flexible(child: labelText)
                else
                  labelText,
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Displays compact `+N -M` line-change statistics in WCAG-AA legible mono.
class AcpDiffStatBadge extends StatelessWidget {
  /// Creates a diff stat badge.
  const AcpDiffStatBadge({
    required this.addedLines,
    required this.removedLines,
    this.surface,
    this.fontSize = 10.5,
    super.key,
  });

  /// Total lines added.
  final int addedLines;

  /// Total lines removed.
  final int removedLines;

  /// Background surface behind the badge, used for contrast enforcement.
  final Color? surface;

  /// Monospace font size.
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    if (addedLines == 0 && removedLines == 0) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bg = surface ?? surfaces.header;
    final rawAdd = isDark ? const Color(0xFF3FB950) : const Color(0xFF1A7F37);
    final addColor = legibleDiffColor(
      rawAdd,
      background: bg,
      ink: scheme.onSurface,
    );
    final removeColor = legibleDiffColor(
      scheme.error,
      background: bg,
      ink: scheme.onSurface,
    );
    final mono = AcpChatTypography.monoStyleOf(context).copyWith(
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      height: 1.2,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return Semantics(
      label: '$addedLines additions, $removedLines deletions',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (addedLines > 0)
            Text('+$addedLines', style: mono.copyWith(color: addColor)),
          if (addedLines > 0 && removedLines > 0) const SizedBox(width: 5),
          if (removedLines > 0)
            Text('-$removedLines', style: mono.copyWith(color: removeColor)),
        ],
      ),
    );
  }
}

/// Live activity placeholder shown while an active tool has not emitted
/// output yet, using MonkeySSH's signature blinking [CursorBlock].
class AcpToolLiveActivityRow extends StatelessWidget {
  /// Creates a live activity row.
  const AcpToolLiveActivityRow({required this.label, this.detail, super.key});

  /// Contextual stage label (e.g. `Running command…`, `Searching…`).
  final String label;

  /// Optional secondary mono detail (e.g. target path or pattern).
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final activeSignal = legibleColor(
      scheme.primary,
      background: surfaces.body,
    );
    return ColoredBox(
      color: surfaces.body,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AcpCardMetrics.inset,
          vertical: 8,
        ),
        child: Row(
          children: [
            AcpCardLeading(child: CursorBlock(color: activeSignal, size: 11.5)),
            const SizedBox(width: AcpCardMetrics.leadingGap),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: surfaces.mutedText,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (detail != null && detail!.isNotEmpty) ...[
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  detail!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono.copyWith(fontSize: 11, color: surfaces.mutedText),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Smooth disclosure transition (150ms ease-out) that honors reduced motion.
///
/// Keeps its child mounted while collapsing so folding cards never flash an
/// empty box, and unmounts the child once fully collapsed.
class AcpToolExpandTransition extends StatefulWidget {
  /// Creates an expand/collapse transition wrapper around [child].
  const AcpToolExpandTransition({
    required this.expanded,
    required Widget this.child,
    this.duration = const Duration(milliseconds: 150),
    this.alignment = Alignment.topCenter,
    super.key,
  }) : childBuilder = null;

  /// Creates an expand/collapse transition wrapper that only calls
  /// [childBuilder] while expanded or animating closed.
  const AcpToolExpandTransition.builder({
    required this.expanded,
    required WidgetBuilder this.childBuilder,
    this.duration = const Duration(milliseconds: 150),
    this.alignment = Alignment.topCenter,
    super.key,
  }) : child = null;

  /// Whether the content is currently revealed.
  final bool expanded;

  /// Content revealed when [expanded] is true or collapsing.
  final Widget? child;

  /// Lazy builder for content revealed when [expanded] is true or collapsing.
  final WidgetBuilder? childBuilder;

  /// Expand and collapse animation duration.
  final Duration duration;

  /// Alignment passed to [SizeTransition].
  ///
  /// [Alignment.topCenter] anchors the top edge (cards expanding downward);
  /// [Alignment.bottomCenter] anchors the bottom edge (bars sliding upward
  /// from the dock).
  final AlignmentGeometry alignment;

  @override
  State<AcpToolExpandTransition> createState() =>
      _AcpToolExpandTransitionState();
}

class _AcpToolExpandTransitionState extends State<AcpToolExpandTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
    value: widget.expanded ? 1.0 : 0.0,
  );
  late final CurvedAnimation _animation = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOut,
    reverseCurve: Curves.easeIn,
  );
  var _reduceMotion = false;
  var _tickersEnabled = true;

  bool get _snapTransitions => _reduceMotion || !_tickersEnabled;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_handleStatus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _tickersEnabled = TickerMode.valuesOf(context).enabled;
    if (_snapTransitions) {
      final target = widget.expanded ? 1.0 : 0.0;
      if (_controller.value != target || _controller.isAnimating) {
        _controller.value = target;
      }
    }
  }

  void _handleStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.expanded && mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant AcpToolExpandTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.duration != oldWidget.duration) {
      _controller.duration = widget.duration;
    }
    if (widget.expanded != oldWidget.expanded) {
      if (_snapTransitions) {
        _controller.value = widget.expanded ? 1.0 : 0.0;
      } else if (widget.expanded) {
        unawaited(_controller.forward());
      } else {
        unawaited(_controller.reverse());
      }
    }
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_handleStatus);
    _animation.dispose();
    _controller.dispose();
    super.dispose();
  }

  Widget _buildContent(BuildContext context) =>
      widget.child ?? widget.childBuilder!(context);

  @override
  Widget build(BuildContext context) {
    if (_reduceMotion) {
      return widget.expanded
          ? _buildContent(context)
          : const SizedBox(width: double.infinity);
    }
    if (!widget.expanded && _controller.isDismissed) {
      return const SizedBox(width: double.infinity);
    }
    final content = IgnorePointer(
      ignoring: !widget.expanded,
      child: ExcludeSemantics(
        excluding: !widget.expanded,
        child: _buildContent(context),
      ),
    );
    return ClipRect(
      child: SizeTransition(
        sizeFactor: _animation,
        alignment: widget.alignment,
        child: content,
      ),
    );
  }
}
