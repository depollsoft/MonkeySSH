import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'cursor_block.dart';

/// Formats a tool-call duration in a compact, terminal-native mono string.
///
/// Examples: `84ms`, `1.4s`, `18s`, `1m 04s`. Negative durations clamp to `0ms`.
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
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes}m ${seconds.toString().padLeft(2, '0')}s';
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
  Timer? _timer;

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
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final shouldTick =
        widget.active && widget.completedAt == null && !reduceMotion;
    if (!shouldTick) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final end = widget.completedAt ?? _currentTime();
    final elapsed = end.difference(widget.startedAt);
    if (elapsed.isNegative && widget.completedAt != null) {
      return const SizedBox.shrink();
    }
    final clamped = elapsed.isNegative ? Duration.zero : elapsed;
    final mono = AcpChatTypography.monoStyleOf(context);
    final scheme = Theme.of(context).colorScheme;
    final activeColor = legibleColor(
      scheme.primary,
      background: scheme.surfaceContainerHighest,
    );
    return Text(
      formatAcpToolDuration(clamped),
      style:
          widget.style ??
          mono.copyWith(
            fontSize: 10.5,
            fontWeight: FontWeight.w500,
            color: widget.active ? activeColor : scheme.onSurfaceVariant,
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

  /// Foreground color for icon and label. Defaults to `onSurfaceVariant`.
  final Color? foreground;

  /// Optional subtle tonal fill.
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = foreground ?? scheme.onSurfaceVariant;
    final bg = background ?? scheme.onSurface.withValues(alpha: 0.06);
    final mono = AcpChatTypography.monoStyleOf(context);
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
            Text(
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
            ),
          ],
        ),
      ),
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
    final isDark = theme.brightness == Brightness.dark;
    final bg = surface ?? scheme.surfaceContainerHigh;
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
    final mono = AcpChatTypography.monoStyleOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Row(
        children: [
          CursorBlock(color: scheme.primary, size: 11.5),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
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
                style: mono.copyWith(
                  fontSize: 11,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Smooth disclosure transition (150ms ease-out) that honors reduced motion.
class AcpToolExpandTransition extends StatelessWidget {
  /// Creates an expand/collapse transition wrapper.
  const AcpToolExpandTransition({
    required this.expanded,
    required this.child,
    super.key,
  });

  /// Whether [child] is currently revealed.
  final bool expanded;

  /// Content revealed when [expanded] is true.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final body = expanded ? child : const SizedBox(width: double.infinity);
    if (reduceMotion) return body;
    return AnimatedSize(
      duration: const Duration(milliseconds: 150),
      alignment: Alignment.topCenter,
      curve: Curves.easeOut,
      child: body,
    );
  }
}
