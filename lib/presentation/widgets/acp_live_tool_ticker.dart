import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'acp_tool_call.dart' show AcpToolKindPresentation;
import 'acp_tool_call_summary.dart';
import 'acp_tool_chrome.dart';

/// Dwell duration before a collapsed live tool ticker appears.
///
/// Sub-second tool calls finish before this elapses so collapsed groups and
/// subagent rows do not bounce up and down during rapid bursts of quick tools.
const Duration kAcpLiveToolTickerAppearDelay = Duration(milliseconds: 400);

/// Grace duration a visible live tool ticker stays shown across short idle
/// gaps between consecutive tool calls.
const Duration kAcpLiveToolTickerHideDelay = Duration(milliseconds: 250);

/// Wraps [AcpLiveToolTicker] with appear dwell, disappear grace, and a smooth
/// height transition so quick tool bursts never bounce surrounding rows.
class AcpDebouncedLiveToolTicker extends StatefulWidget {
  /// Creates a debounced live tool ticker.
  const AcpDebouncedLiveToolTicker({
    required this.active,
    required this.additionalActiveCount,
    required this.isRunning,
    this.visible = true,
    this.holdWhenIdle = true,
    this.showTopDivider = false,
    this.padding = EdgeInsets.zero,
    this.appearDelay = kAcpLiveToolTickerAppearDelay,
    this.hideDelay = kAcpLiveToolTickerHideDelay,
    this.now,
    super.key,
  });

  /// Active tool call to display, or `null` when idle.
  final AcpToolCall? active;

  /// Other tools running or queued in this group or subagent.
  final int additionalActiveCount;

  /// Whether the selected tool is running.
  final bool isRunning;

  /// Whether the ticker slot is allowed to show (for example, `false` when a
  /// tool group is expanded).
  final bool visible;

  /// Whether a visible ticker should wait [hideDelay] after [active] becomes
  /// `null`. Set to `false` once the owning agent or turn is idle so the
  /// ticker clears immediately.
  final bool holdWhenIdle;

  /// Whether to render a hairline divider above the ticker.
  final bool showTopDivider;

  /// Padding applied around the inner [AcpLiveToolTicker].
  final EdgeInsetsGeometry padding;

  /// Dwell duration before showing the ticker for newly active tools.
  final Duration appearDelay;

  /// Grace duration before hiding a visible ticker after activity ends.
  final Duration hideDelay;

  /// Optional clock override for deterministic tests.
  final DateTime Function()? now;

  @override
  State<AcpDebouncedLiveToolTicker> createState() =>
      _AcpDebouncedLiveToolTickerState();
}

class _AcpDebouncedLiveToolTickerState
    extends State<AcpDebouncedLiveToolTicker> {
  var _shown = false;
  AcpToolCall? _retainedCall;
  var _retainedAdditionalCount = 0;
  var _retainedIsRunning = false;
  Timer? _appearTimer;
  Timer? _hideTimer;

  DateTime _currentTime() => (widget.now ?? DateTime.now)();

  void _cancelTimers() {
    _appearTimer?.cancel();
    _appearTimer = null;
    _hideTimer?.cancel();
    _hideTimer = null;
  }

  void _rememberActive() {
    final active = widget.active;
    if (active == null) return;
    _retainedCall = active;
    _retainedAdditionalCount = widget.additionalActiveCount;
    _retainedIsRunning = widget.isRunning;
  }

  Duration _remainingAppearDelay(
    AcpToolCall active, {
    required bool isInitialMount,
  }) {
    final delay = widget.appearDelay;
    if (delay <= Duration.zero) return Duration.zero;
    final startedAt = active.startedAt;
    if (startedAt == null) {
      return isInitialMount ? Duration.zero : delay;
    }
    final elapsed = _currentTime().difference(startedAt);
    if (elapsed >= delay) return Duration.zero;
    if (elapsed.isNegative) return delay;
    return delay - elapsed;
  }

  void _armAppearTimer(Duration delay) {
    _appearTimer?.cancel();
    _appearTimer = Timer(delay, () {
      _appearTimer = null;
      if (!mounted || !widget.visible || widget.active == null || _shown) {
        return;
      }
      setState(() {
        _rememberActive();
        _shown = true;
      });
    });
  }

  void _armHideTimer() {
    if (_hideTimer != null) return;
    final delay = widget.hideDelay;
    if (delay <= Duration.zero) {
      _shown = false;
      return;
    }
    _hideTimer = Timer(delay, () {
      _hideTimer = null;
      if (!mounted || !_shown || (widget.visible && widget.active != null)) {
        return;
      }
      setState(() => _shown = false);
    });
  }

  @override
  void initState() {
    super.initState();
    final active = widget.active;
    if (!widget.visible || active == null) return;
    final remaining = _remainingAppearDelay(active, isInitialMount: true);
    if (remaining <= Duration.zero) {
      _rememberActive();
      _shown = true;
    } else {
      _armAppearTimer(remaining);
    }
  }

  @override
  void didUpdateWidget(covariant AcpDebouncedLiveToolTicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible) {
      _cancelTimers();
      _shown = false;
      return;
    }
    final active = widget.active;
    if (active != null) {
      _hideTimer?.cancel();
      _hideTimer = null;
      if (_shown) {
        _rememberActive();
        return;
      }
      final activeChanged =
          oldWidget.active?.id != active.id ||
          oldWidget.active?.startedAt != active.startedAt;
      if (_appearTimer != null &&
          !activeChanged &&
          oldWidget.appearDelay == widget.appearDelay) {
        return;
      }
      final remaining = _remainingAppearDelay(active, isInitialMount: false);
      if (remaining <= Duration.zero) {
        _appearTimer?.cancel();
        _appearTimer = null;
        _rememberActive();
        _shown = true;
      } else {
        _armAppearTimer(remaining);
      }
      return;
    }
    _appearTimer?.cancel();
    _appearTimer = null;
    if (_shown) {
      _retainedIsRunning = false;
      _retainedAdditionalCount = 0;
      if (!widget.holdWhenIdle) {
        _hideTimer?.cancel();
        _hideTimer = null;
        _shown = false;
      } else {
        _armHideTimer();
      }
    }
  }

  @override
  void dispose() {
    _cancelTimers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final call = _shown ? (widget.active ?? _retainedCall) : _retainedCall;
    final expanded = _shown && widget.visible && call != null;
    return AcpToolExpandTransition.builder(
      expanded: expanded,
      childBuilder: (context) {
        final displayCall = _shown
            ? (widget.active ?? _retainedCall)
            : _retainedCall;
        if (displayCall == null) return const SizedBox(width: double.infinity);
        final useLive = _shown && widget.active != null;
        final ticker = AcpLiveToolTicker(
          active: displayCall,
          additionalActiveCount: useLive
              ? widget.additionalActiveCount
              : _retainedAdditionalCount,
          isRunning: useLive ? widget.isRunning : _retainedIsRunning,
        );
        final padded = widget.padding == EdgeInsets.zero
            ? ticker
            : Padding(padding: widget.padding, child: ticker);
        if (!widget.showTopDivider) return padded;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Divider(
              height: 1,
              thickness: 1,
              color: AcpToolSurfaces.of(context).divider,
            ),
            padded,
          ],
        );
      },
    );
  }
}

/// One line of live tool activity for a collapsed tool group or a subagent.
class AcpLiveToolTicker extends StatelessWidget {
  /// Creates an activity line for the selected tool.
  const AcpLiveToolTicker({
    required this.active,
    required this.additionalActiveCount,
    required this.isRunning,
    super.key,
  });

  /// Tool to display.
  final AcpToolCall active;

  /// Other tools running or queued in this group.
  final int additionalActiveCount;

  /// Whether the selected tool is running.
  final bool isRunning;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final header = acpToolCallHeaderText(
      active,
      target: acpToolCallCompactTarget(active),
    );
    final tickerTint = isRunning
        ? legibleDiffColor(
            scheme.primary,
            background: surfaces.subHeader,
            ink: scheme.onSurface,
          )
        : surfaces.mutedText;
    final detailStyle = monoStyle.copyWith(
      color: surfaces.mutedText,
      fontSize: 11,
    );
    return ColoredBox(
      color: surfaces.subHeader,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AcpCardMetrics.inset,
          vertical: 6,
        ),
        child: Row(
          children: [
            AcpCardLeading(
              child: Icon(active.kind.icon, size: 13, color: tickerTint),
            ),
            const SizedBox(width: AcpCardMetrics.leadingGap),
            Expanded(
              // A reason keeps all the room it needs; the detail after it
              // only fills what is left.
              child: header.headlineIsReason
                  ? Text.rich(
                      TextSpan(
                        text: header.headline,
                        children: [
                          if (header.detail case final detail?)
                            TextSpan(text: ' · $detail', style: detailStyle),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: scheme.onSurface),
                    )
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Flexible(
                          flex: 2,
                          child: Text(
                            header.headline,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: monoStyle.copyWith(
                              color: scheme.onSurface,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                        if (header.detail case final detail?)
                          Flexible(
                            flex: 3,
                            child: Text(
                              ' · $detail',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            ),
                          ),
                      ],
                    ),
            ),
            if (additionalActiveCount > 0) ...[
              const SizedBox(width: 6),
              Flexible(
                flex: 0,
                child: Text(
                  '+$additionalActiveCount',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: monoStyle.copyWith(fontSize: 11, color: tickerTint),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
