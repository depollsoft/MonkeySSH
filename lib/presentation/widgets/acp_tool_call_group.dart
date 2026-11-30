import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'acp_terminal_output.dart';
import 'acp_tool_call.dart';
import 'acp_tool_call_summary.dart';
import 'acp_tool_chrome.dart';
import 'cursor_block.dart';

const int _kToolGroupPageSize = 20;

/// Renders a consecutive run of ACP tool calls inside a single collapsible
/// hairline container.
///
/// When collapsed, the header displays a compact count/headline summary,
/// status-plus-shape badge or diff tally, and—while active—a single-line live
/// ticker of the active tool call. Expanding reveals individual
/// [AcpToolCallView] rows separated by hairline dividers with no nested cards.
class AcpToolCallGroupView extends StatefulWidget {
  /// Creates a grouped tool call view.
  const AcpToolCallGroupView({
    required this.entries,
    super.key,
    this.initiallyExpanded = false,
    this.revealEntryId,
    this.revealToken,
    this.onOpenLocation,
    this.onTapLink,
  });

  /// Ordered tool call entries belonging to this group.
  final List<AcpToolCallEntry> entries;

  /// Whether the group starts expanded.
  final bool initiallyExpanded;

  /// Entry ID of a child tool call to expand when [revealToken] changes.
  final String? revealEntryId;

  /// Keeps the group expanded while non-null and re-expands when changed.
  final Object? revealToken;

  /// Called when a file location inside a child tool call is tapped.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Handles links and detected paths inside child tool call results.
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<AcpToolCallGroupView> createState() => _AcpToolCallGroupViewState();
}

class _AcpToolCallGroupViewState extends State<AcpToolCallGroupView> {
  late bool _expanded = widget.initiallyExpanded || widget.revealToken != null;
  late AcpToolGroupSummary _summary = acpSummarizeToolCallGroup(widget.entries);
  int _visibleLimit = _kToolGroupPageSize;

  void _toggleExpanded() => setState(() => _expanded = !_expanded);

  void _ensureRevealTargetVisible() {
    final revealEntryId = widget.revealEntryId;
    if (widget.revealToken == null || revealEntryId == null) return;
    final index = widget.entries.indexWhere(
      (entry) => entry.id == revealEntryId,
    );
    if (index >= _visibleLimit) {
      _visibleLimit =
          ((index ~/ _kToolGroupPageSize) + 1) * _kToolGroupPageSize;
    }
  }

  @override
  void initState() {
    super.initState();
    _ensureRevealTargetVisible();
  }

  @override
  void didUpdateWidget(covariant AcpToolCallGroupView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.revealToken != null &&
        (widget.revealToken != oldWidget.revealToken ||
            widget.revealEntryId != oldWidget.revealEntryId)) {
      _expanded = true;
      _ensureRevealTargetVisible();
    }
    if (!listEquals(oldWidget.entries, widget.entries)) {
      _summary = acpSummarizeToolCallGroup(widget.entries);
      if (widget.revealToken != null) {
        _ensureRevealTargetVisible();
      }
    }
  }

  Widget _leadingIndicator(
    AcpToolSurfaces surfaces,
    AcpToolGroupSummary summary, {
    required bool hasExpandedLiveTerminal,
    required Color primaryText,
    required Color errorText,
  }) {
    if (summary.isRunning) {
      if (hasExpandedLiveTerminal) {
        return Icon(Icons.sync, size: 14, color: primaryText);
      }
      return CursorBlock(size: 11, color: primaryText);
    }
    if (summary.isPending) {
      return Icon(Icons.schedule, size: 15, color: surfaces.mutedText);
    }
    if (summary.hasFailures) {
      return Icon(Icons.error_outline, size: 15, color: errorText);
    }
    if (summary.allCancelled) {
      return Icon(Icons.cancel_outlined, size: 15, color: surfaces.mutedText);
    }
    return Icon(Icons.check_rounded, size: 15, color: surfaces.mutedText);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final summary = _summary;
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final active = summary.activeCall;
    final surfaceBackground = surfaces.header;
    final primaryText = legibleDiffColor(
      scheme.primary,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final errorText = legibleDiffColor(
      scheme.error,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final hasExpandedLiveTerminal =
        _expanded &&
        AcpTerminalOutputScope.maybeOf(context) != null &&
        widget.entries.any(
          (entry) =>
              entry.toolCall.status == AcpToolStatus.running &&
              entry.toolCall.terminalIds.isNotEmpty,
        );

    final visibleCount = math.min(widget.entries.length, _visibleLimit);
    final remainingCount = widget.entries.length - visibleCount;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: surfaceBackground,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(
          color: summary.hasFailures && !summary.isActive
              ? scheme.error.withValues(alpha: 0.65)
              : summary.isRunning
              ? scheme.primary.withValues(alpha: 0.55)
              : surfaces.border,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm - 1),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              container: true,
              button: true,
              expanded: _expanded,
              onTap: _toggleExpanded,
              label: summary.semanticsLabel,
              child: ExcludeSemantics(
                child: InkWell(
                  key: const ValueKey('acp-tool-group-header'),
                  onTap: _toggleExpanded,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 44),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final trailingMaxWidth =
                                  constraints.maxWidth.isFinite &&
                                      constraints.maxWidth > 0
                                  ? constraints.maxWidth * 0.48
                                  : double.infinity;
                              return Row(
                                children: [
                                  SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: Center(
                                      child: _leadingIndicator(
                                        surfaces,
                                        summary,
                                        hasExpandedLiveTerminal:
                                            hasExpandedLiveTerminal,
                                        primaryText: primaryText,
                                        errorText: errorText,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.baseline,
                                      textBaseline: TextBaseline.alphabetic,
                                      children: [
                                        Flexible(
                                          flex: 2,
                                          child: Text(
                                            summary.headline,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            // No line height: an ellipsized line
                                            // clips to its box, and one shorter
                                            // than the font cuts off descenders.
                                            style: monoStyle.copyWith(
                                              color: scheme.onSurface,
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        if (summary.detail case final detail?)
                                          Flexible(
                                            flex: 3,
                                            child: Text(
                                              ' · $detail',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: monoStyle.copyWith(
                                                color: surfaces.mutedText,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w400,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: trailingMaxWidth,
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.centerRight,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (summary.hasFailures) ...[
                                            if (summary.isActive) ...[
                                              Icon(
                                                Icons.error_outline,
                                                size: 13,
                                                color: errorText,
                                              ),
                                              const SizedBox(width: 3),
                                            ],
                                            Text(
                                              '${summary.failedCount} failed',
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: errorText,
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                          ],
                                          if (summary.isRunning) ...[
                                            Text(
                                              '${summary.settledCount}/${summary.totalCount}',
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: primaryText,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ] else if (summary.isPending) ...[
                                            Text(
                                              'pending',
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                color: surfaces.mutedText,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ] else if (summary.allCancelled) ...[
                                            Text(
                                              'cancelled',
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                color: surfaces.mutedText,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ] else if (summary.cancelledCount >
                                              0) ...[
                                            Text(
                                              '${summary.cancelledCount} cancelled',
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                color: surfaces.mutedText,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ] else if (summary.diffTally
                                              case final tally?) ...[
                                            Text(
                                              tally,
                                              style: monoStyle.copyWith(
                                                fontSize: 11,
                                                color: surfaces.mutedText,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                          ],
                                          Icon(
                                            _expanded
                                                ? Icons.expand_less
                                                : Icons.expand_more,
                                            size: 18,
                                            color: surfaces.mutedText,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                      if (!_expanded && active != null) ...[
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: surfaces.divider,
                        ),
                        _CollapsedLiveTicker(
                          active: active,
                          additionalActiveCount: summary.additionalActiveCount,
                          isRunning: summary.isRunning,
                          accentColor: primaryText,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            _ToolGroupBody(
              reduceMotion: reduceMotion,
              child: _expanded
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var index = 0; index < visibleCount; index++) ...[
                          Divider(
                            height: 1,
                            thickness: 1,
                            color: surfaces.divider,
                          ),
                          AcpToolCallView(
                            key: ValueKey(
                              'group-tool-${widget.entries[index].id}',
                            ),
                            toolCall: widget.entries[index].toolCall,
                            grouped: true,
                            autoExpandWhenActive: false,
                            revealToken:
                                widget.revealEntryId == widget.entries[index].id
                                ? widget.revealToken
                                : null,
                            onOpenLocation: widget.onOpenLocation,
                            onTapLink: widget.onTapLink,
                          ),
                        ],
                        if (remainingCount > 0) ...[
                          Divider(
                            height: 1,
                            thickness: 1,
                            color: surfaces.divider,
                          ),
                          InkWell(
                            key: const ValueKey('acp-tool-group-show-more'),
                            onTap: () => setState(
                              () => _visibleLimit += _kToolGroupPageSize,
                            ),
                            borderRadius: const BorderRadius.vertical(
                              bottom: Radius.circular(FluttyTheme.radiusSm),
                            ),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 44),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                child: Center(
                                  child: Text(
                                    'Show ${math.min(_kToolGroupPageSize, remainingCount)} more '
                                    '($remainingCount remaining)',
                                    style: monoStyle.copyWith(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: primaryText,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ),
      ),
    );
  }
}

class _CollapsedLiveTicker extends StatelessWidget {
  const _CollapsedLiveTicker({
    required this.active,
    required this.additionalActiveCount,
    required this.isRunning,
    required this.accentColor,
  });

  final AcpToolCall active;
  final int additionalActiveCount;
  final bool isRunning;
  final Color accentColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final header = acpToolCallHeaderText(
      active,
      target: acpToolCallCompactTarget(active),
    );
    final tickerTint = isRunning ? accentColor : surfaces.mutedText;
    final detailStyle = monoStyle.copyWith(
      color: surfaces.mutedText,
      fontSize: 11,
    );
    return ColoredBox(
      color: surfaces.subHeader,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          children: [
            Icon(active.kind.icon, size: 13, color: tickerTint),
            const SizedBox(width: 6),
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

class _ToolGroupBody extends StatelessWidget {
  const _ToolGroupBody({required this.reduceMotion, required this.child});

  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) {
      return child;
    }
    return AnimatedSize(
      duration: const Duration(milliseconds: 150),
      alignment: Alignment.topCenter,
      curve: Curves.easeOut,
      child: child,
    );
  }
}
