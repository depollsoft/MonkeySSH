import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widget_previews.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/agent_usage_rings.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/agent_usage_rings_provider.dart';
import 'agent_tool_icon.dart';
import 'agent_usage_reset.dart';

/// Adds read-only account rings while the current MonkeyMux handle is visible.
/// Contains no gesture recognizer: window navigation belongs to the parent bar.
class AgentUsageRingIcon extends ConsumerStatefulWidget {
  /// Wraps the unchanged agent identity and optional native-chat badge.
  const AgentUsageRingIcon({
    required this.session,
    required this.tool,
    required this.child,
    this.modelProvider,
    this.diameter = 28,
    super.key,
  });

  /// Current SSH session.
  final SshSession session;

  /// Current foreground agent.
  final AgentLaunchTool tool;

  /// Live model provider for multi-provider agents such as Pi.
  final String? modelProvider;

  /// Existing agent mark, including any native badge.
  final Widget child;

  /// Native badges need slightly more clearance than a plain 16dp mark.
  final double diameter;

  @override
  ConsumerState<AgentUsageRingIcon> createState() => _AgentUsageRingIconState();
}

class _AgentUsageRingIconState extends ConsumerState<AgentUsageRingIcon>
    with WidgetsBindingObserver {
  bool _foreground =
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_foreground != foreground) setState(() => _foreground = foreground);
  }

  // The same handle can move between the bottom bar and a sidebar or
  // remount after switching panes. Offer once per exhausted window.
  static final _offers = Expando<Map<String, (String, DateTime?)>>();

  void _offerReset(AgentUsageRingRequest request, AgentUsageRings rings) {
    final seen = _offers[request.session] ??= {};
    final provider = request.modelProvider ?? request.tool.name;
    final reset = rings.resetOffer;
    if (reset == null) {
      if (rings.segments.every((segment) => segment.remaining > 0)) {
        seen.remove(provider);
      }
      return;
    }
    final window = reset.exhausted!;
    final period = (window.label, window.resetsAt);
    if (seen[provider] == period) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      bool current() =>
          mounted &&
          _foreground &&
          widget.session == request.session &&
          widget.tool == request.tool &&
          widget.modelProvider == request.modelProvider &&
          ModalRoute.isCurrentOf(context) != false &&
          TickerMode.valuesOf(context).enabled &&
          ref
                  .read(agentUsageRingsProvider(request))
                  .asData
                  ?.value
                  ?.resetOffer ==
              reset;
      if (!current() || seen[provider] == period) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null || Scaffold.maybeOf(context) == null) return;
      seen[provider] = period;
      final view = MediaQuery.of(context);
      // On phones the handle is inside the body. Keep navigation reachable
      // unless a short landscape viewport or keyboard leaves too little room.
      final aboveHandle =
          view.size.width < 750 &&
          view.size.height - view.viewInsets.bottom > 260;
      messenger.showSnackBar(
        SnackBar(
          content: Text('${reset.account} limit reached. ${reset.countLabel}.'),
          duration: const Duration(seconds: 10),
          persist: false,
          behavior: SnackBarBehavior.floating,
          margin: aboveHandle ? const EdgeInsets.fromLTRB(16, 0, 16, 56) : null,
          action: SnackBarAction(
            label: reset.key == null ? 'Open usage' : 'Review',
            onPressed: () {
              if (!current()) return;
              if (reset.key == null) {
                unawaited(openUsageSettings(context, reset));
                return;
              }
              unawaited(
                reviewUsageReset(context, reset, (key) async {
                  try {
                    return await ref
                        .read(agentManagementServiceProvider)
                        .consumeCodexReset(request.session, key);
                  } finally {
                    if (mounted) {
                      ref.invalidate(agentUsageRingsProvider(request));
                    }
                  }
                }),
              );
            },
          ),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    // Support, the preference and the connection state are gated by the
    // provider, which yields null while any of them is missing.
    if (!_foreground ||
        !TickerMode.valuesOf(context).enabled ||
        ModalRoute.isCurrentOf(context) == false) {
      return widget.child;
    }
    final request = (
      session: widget.session,
      tool: widget.tool,
      modelProvider: widget.modelProvider,
    );
    final rings = ref.watch(agentUsageRingsProvider(request)).asData?.value;
    if (rings == null) return widget.child;
    // An immediately cached result can arrive before the first layout.
    if (!MediaQuery.sizeOf(context).isEmpty) _offerReset(request, rings);
    return SplitUsageRing(
      rings: rings,
      agentLabel: widget.tool.label,
      diameter: widget.diameter,
      child: widget.child,
    );
  }
}

/// Remaining-allowance meter: one quota uses the whole circle, two use halves,
/// and additional reported groups use equal segments. Unknown is never zero.
class SplitUsageRing extends StatelessWidget {
  /// Creates a non-interactive ring around an existing icon.
  const SplitUsageRing({
    required this.rings,
    required this.agentLabel,
    required this.child,
    this.diameter = 28,
    super.key,
  });

  /// Account-wide percentages remaining.
  final AgentUsageRings rings;

  /// Accessible agent identity, never a user-provided account name.
  final String agentLabel;

  /// Unchanged mark at the center.
  final Widget child;

  /// Outer size, including stroke clearance.
  final double diameter;

  @override
  Widget build(BuildContext context) {
    if (!rings.isAvailable) return child;
    String value(double remaining) => '${remaining.round()} percent remaining';
    final values = [
      for (final segment in rings.segments)
        '${segment.label}: ${value(segment.remaining)}',
    ];
    final palette = _ringPalette(Theme.of(context).colorScheme);
    return Semantics(
      label: '$agentLabel account allowance',
      value: values.join('; '),
      child: SizedBox.square(
        dimension: diameter,
        child: CustomPaint(
          key: const ValueKey('split-usage-ring'),
          painter: _SplitUsageRingPainter(
            rings: rings,
            primary: palette.primary,
            secondary: palette.secondary,
            warning: palette.warning,
            track: palette.track,
          ),
          child: Center(child: child),
        ),
      ),
    );
  }
}

typedef _RingPalette = ({
  Color primary,
  Color secondary,
  Color warning,
  Color track,
});

// The contrast search costs hundreds of luminance computations; the bar that
// hosts the ring rebuilds on every terminal event with the same scheme.
final _ringPalettes = Expando<_RingPalette>('usage ring palette');

_RingPalette _ringPalette(ColorScheme scheme) => _ringPalettes[scheme] ??= (
  primary: _readableColor(scheme.primary, scheme),
  secondary: _readableColor(scheme.onSurfaceVariant, scheme),
  warning: _readableColor(scheme.tertiary, scheme),
  track: _readableColor(scheme.surfaceContainerHighest, scheme, minContrast: 3),
);

Color _readableColor(
  Color color,
  ColorScheme scheme, {
  double minContrast = 4.5,
}) {
  double contrast(Color a, Color b) {
    final x = a.computeLuminance();
    final y = b.computeLuminance();
    return (math.max(x, y) + .05) / (math.min(x, y) + .05);
  }

  // Default light-theme ink is translucent black87. Composite it before
  // measuring contrast; raw RGB luminance ignores alpha.
  final background = Color.alphaBlend(
    scheme.surfaceContainerHighest,
    scheme.surface,
  );
  final start = Color.alphaBlend(color, background);
  final foreground = Color.alphaBlend(scheme.onSurface, background);
  for (var step = 0; step <= 20; step++) {
    final candidate = Color.lerp(start, foreground, step / 20)!;
    if (contrast(candidate, scheme.surface) >= minContrast &&
        contrast(candidate, background) >= minContrast) {
      return candidate;
    }
  }
  return foreground;
}

class _SplitUsageRingPainter extends CustomPainter {
  const _SplitUsageRingPainter({
    required this.rings,
    required this.primary,
    required this.secondary,
    required this.warning,
    required this.track,
  });
  final AgentUsageRings rings;
  final Color primary;
  final Color secondary;
  final Color warning;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.shortestSide / 2 - 1,
    );
    void meter(double start, double sweep, double remaining, Color color) {
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..strokeCap = StrokeCap.round
        ..color = track;
      canvas.drawArc(rect, start, sweep, false, paint);
      if (remaining <= 0) return;
      // A thin neutral capacity track stays visible at zero. Remaining quota
      // is distinguished by both color and a heavier stroke, not color alone.
      paint
        ..color = remaining <= agentUsageLowRemainingPercent ? warning : color
        ..strokeWidth = 1.8;
      canvas.drawArc(
        rect,
        start,
        sweep * (remaining / 100).clamp(0, 1),
        false,
        paint,
      );
    }

    final segments = rings.segments;
    if (segments.length == 1) {
      meter(-math.pi / 2, math.pi * 2, segments.single.remaining, primary);
    } else if (segments.isNotEmpty) {
      final span = math.pi * 2 / segments.length;
      final gap = math.min(math.pi / 22.5, span * 0.06);
      // Keep the established top/bottom layout for two quotas.
      final origin = segments.length == 2 ? -math.pi : -math.pi / 2;
      for (var index = 0; index < segments.length; index++) {
        meter(
          origin + index * span + gap,
          span - 2 * gap,
          segments[index].remaining,
          index.isEven ? primary : secondary,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_SplitUsageRingPainter oldDelegate) =>
      !listEquals(rings.segments, oldDelegate.rings.segments) ||
      primary != oldDelegate.primary ||
      secondary != oldDelegate.secondary ||
      warning != oldDelegate.warning ||
      track != oldDelegate.track;
}

/// Isolated preview; no SSH reads or entitlement checks are performed.
@Preview(name: 'Split usage rings', size: Size(160, 64))
Widget splitUsageRingPreview() => const MaterialApp(
  home: Scaffold(
    body: Center(
      child: SplitUsageRing(
        rings: AgentUsageRings(shortTerm: 12, weekly: 64),
        agentLabel: 'Claude Code',
        child: AgentToolIcon(tool: AgentLaunchTool.claudeCode, size: 16),
      ),
    ),
  ),
);
