import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_audio_player.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart';
import 'acp_inline_image.dart';
import 'acp_live_terminal_pane.dart';
import 'acp_markdown.dart';
import 'acp_markdown_paths.dart';
import 'acp_mcp_app_card.dart';
import 'acp_path_text.dart';
import 'acp_resource_chip.dart';
import 'acp_subagent_controls.dart';
import 'acp_terminal_output.dart';
import 'acp_tool_call_summary.dart';
import 'acp_tool_chrome.dart';
import 'acp_tool_presentations.dart';
import 'cursor_block.dart';

final _fenceLine = RegExp('^```', multiLine: true);
final _headingLine = RegExp(r'^#{1,6}\s', multiLine: true);
final _quoteLine = RegExp(r'^>\s', multiLine: true);
final _listLine = RegExp(r'^\s*(?:[-*+]|\d+\.)\s+', multiLine: true);
final _inlineLink = RegExp(r'\[[^\]]+\]\([^)]+\)');
final _inlineCode = RegExp('`[^`]+`');
final _tableLine = RegExp(r'^\|.+\|$', multiLine: true);

/// Whether a call's raw output renders as Markdown, decided once per call.
final _richOutputCache = Expando<bool>('ACP rich tool output');

/// Presentation helpers for [AcpToolStatus].
extension AcpToolStatusPresentation on AcpToolStatus {
  /// Short human-readable label for the status.
  String get label => switch (this) {
    AcpToolStatus.pending => 'Pending',
    AcpToolStatus.running => 'Running',
    AcpToolStatus.paused => 'Paused',
    AcpToolStatus.completed => 'Completed',
    AcpToolStatus.failed => 'Failed',
    AcpToolStatus.cancelled => 'Cancelled',
  };
}

/// Presentation helpers for [AcpToolKind].
extension AcpToolKindPresentation on AcpToolKind {
  /// Icon representing the tool kind.
  IconData get icon => switch (this) {
    AcpToolKind.read => Icons.description_outlined,
    AcpToolKind.edit => Icons.edit_outlined,
    AcpToolKind.delete => Icons.delete_outline,
    AcpToolKind.move => Icons.drive_file_move_outlined,
    AcpToolKind.search => Icons.search,
    AcpToolKind.execute => Icons.terminal_rounded,
    AcpToolKind.fetch => Icons.cloud_download_outlined,
    AcpToolKind.think => Icons.psychology_outlined,
    AcpToolKind.switchMode => Icons.swap_horiz_rounded,
    AcpToolKind.other => Icons.build_outlined,
  };
}

/// Dwell duration before a standalone active tool call auto-expands.
///
/// Sub-second tool calls (such as quick edits, reads, or searches) finish
/// before this elapses and stay as compact single-line cards instead of
/// flashing open and shutting again.
const Duration kAcpToolAutoExpandDelay = Duration(milliseconds: 400);

/// Renders a single tool call as a compact, expandable status row with rich
/// specialized presentations when available.
///
/// The header shows a kind icon, a headline (the host-provided reason when
/// there is one, with the title and compact target as muted detail; the
/// title and target otherwise), optional outcome metadata (diff tally, exit
/// code, match count, line range, batch progress, or elapsed timer), and a
/// status indicator conveyed with both icon/shape and label (never colour
/// alone). Standalone active calls expand automatically once live output,
/// terminals, diffs, or structured items persist past [autoExpandDelay], stay
/// expanded on failure, and honor manual user toggles across streaming
/// updates.
class AcpToolCallView extends StatefulWidget {
  /// Creates a tool call view.
  const AcpToolCallView({
    required this.toolCall,
    super.key,
    this.initiallyExpanded = false,
    this.grouped = false,
    this.autoExpandWhenActive = true,
    this.autoExpandDelay = kAcpToolAutoExpandDelay,
    this.now,
    this.revealToken,
    this.onOpenLocation,
    this.onTapLink,
  });

  /// The merged tool call state to render.
  final AcpToolCall toolCall;

  /// Whether the detail section is expanded initially.
  final bool initiallyExpanded;

  /// Whether this row sits inside an [AcpToolCallGroupView] container.
  ///
  /// When `true`, the outer hairline border container is omitted so the group
  /// owns the single surface boundary and dividers.
  final bool grouped;

  /// Whether active calls auto-expand when output, terminals, or diffs arrive.
  final bool autoExpandWhenActive;

  /// Minimum active age before an active call with live content auto-expands.
  final Duration autoExpandDelay;

  /// Optional clock override for deterministic dwell-delay tests.
  final DateTime Function()? now;

  /// Keeps the details expanded while non-null, even when the call finishes,
  /// and expands them again whenever it changes. Transcript search uses it
  /// to reveal a match inside the details.
  final Object? revealToken;

  /// Called when a file location is tapped.
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  /// Handles links and detected paths in rich tool results.
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<AcpToolCallView> createState() => _AcpToolCallViewState();
}

class _AcpToolCallViewState extends State<AcpToolCallView> {
  var _userToggled = false;
  late bool _expanded = _initialExpanded(widget.toolCall);
  late String? _headerPreview = acpToolCallCompactTarget(widget.toolCall);
  Timer? _autoExpandTimer;

  DateTime _currentTime() => (widget.now ?? DateTime.now)();

  static bool _isActive(AcpToolCall call) =>
      call.status == AcpToolStatus.pending ||
      call.status == AcpToolStatus.running;

  static bool _presentationHasDetails(AcpToolPresentation presentation) =>
      switch (presentation) {
        final AcpCommandToolPresentation p =>
          (p.command?.isNotEmpty ?? false) ||
              (p.cwd?.isNotEmpty ?? false) ||
              (p.streamedOutput?.isNotEmpty ?? false) ||
              (p.stdout?.isNotEmpty ?? false) ||
              (p.stderr?.isNotEmpty ?? false),
        final AcpEditToolPresentation p =>
          (p.filePath?.isNotEmpty ?? false) || p.diffs.isNotEmpty,
        final AcpReadToolPresentation p =>
          (p.filePath?.isNotEmpty ?? false) || (p.content?.isNotEmpty ?? false),
        final AcpSearchToolPresentation p =>
          (p.pattern?.isNotEmpty ?? false) ||
              (p.scopePath?.isNotEmpty ?? false) ||
              p.matches.isNotEmpty,
        final AcpFetchToolPresentation p =>
          (p.url?.isNotEmpty ?? false) ||
              (p.host?.isNotEmpty ?? false) ||
              (p.content?.isNotEmpty ?? false),
        final AcpBatchToolPresentation p => p.items.isNotEmpty,
        final AcpStructuredToolPresentation p =>
          p.inputs.isNotEmpty ||
              p.outputFields.isNotEmpty ||
              (p.outputText?.isNotEmpty ?? false),
      };

  static bool _presentationHasLiveContent(AcpToolPresentation presentation) =>
      switch (presentation) {
        final AcpCommandToolPresentation p =>
          (p.streamedOutput?.isNotEmpty ?? false) ||
              (p.stdout?.isNotEmpty ?? false) ||
              (p.stderr?.isNotEmpty ?? false),
        final AcpEditToolPresentation p => p.diffs.isNotEmpty,
        final AcpReadToolPresentation p => p.content?.isNotEmpty ?? false,
        final AcpSearchToolPresentation p => p.matches.isNotEmpty,
        final AcpFetchToolPresentation p => p.content?.isNotEmpty ?? false,
        final AcpBatchToolPresentation p => p.items.isNotEmpty,
        final AcpStructuredToolPresentation p =>
          p.outputFields.isNotEmpty || (p.outputText?.isNotEmpty ?? false),
      };

  static bool _hasBodyDetailsFor(AcpToolCall call) =>
      _isActive(call) ||
      (call.rawInput?.isNotEmpty ?? false) ||
      (call.rawOutput?.isNotEmpty ?? false) ||
      call.locations.isNotEmpty ||
      call.diffs.isNotEmpty ||
      call.resources.isNotEmpty ||
      call.terminalIds.isNotEmpty ||
      call.displayTerminals.isNotEmpty ||
      (call.presentation != null &&
          _presentationHasDetails(call.presentation!));

  static bool _hasDetailsFor(AcpToolCall call) =>
      _hasBodyDetailsFor(call) || (call.reason?.trim().isNotEmpty ?? false);

  static bool _hasActiveLiveContent(AcpToolCall call) =>
      _isActive(call) &&
      ((call.rawOutput?.isNotEmpty ?? false) ||
          call.terminalIds.isNotEmpty ||
          call.displayTerminals.isNotEmpty ||
          call.diffs.isNotEmpty ||
          (call.presentation != null &&
              _presentationHasLiveContent(call.presentation!)));

  bool _shouldAutoExpandFailed(AcpToolCall call) =>
      !widget.grouped &&
      call.status == AcpToolStatus.failed &&
      _hasDetailsFor(call);

  Duration _remainingAutoExpandDelay(
    AcpToolCall call, {
    required bool isInitialMount,
  }) {
    final delay = widget.autoExpandDelay;
    if (delay <= Duration.zero) return Duration.zero;
    final startedAt = call.startedAt;
    if (startedAt == null) {
      return isInitialMount ? Duration.zero : delay;
    }
    final elapsed = _currentTime().difference(startedAt);
    if (elapsed >= delay) return Duration.zero;
    if (elapsed.isNegative) return delay;
    return delay - elapsed;
  }

  bool _shouldAutoExpandImmediately(
    AcpToolCall call, {
    required bool isInitialMount,
  }) {
    if (_hasActiveLiveContent(call)) {
      return _remainingAutoExpandDelay(call, isInitialMount: isInitialMount) <=
          Duration.zero;
    }
    return _shouldAutoExpandFailed(call);
  }

  bool _initialExpanded(AcpToolCall call) =>
      widget.initiallyExpanded ||
      widget.revealToken != null ||
      (widget.autoExpandWhenActive &&
          _shouldAutoExpandImmediately(call, isInitialMount: true));

  void _cancelAutoExpandTimer() {
    _autoExpandTimer?.cancel();
    _autoExpandTimer = null;
  }

  void _syncAutoExpandTimer({required bool isInitialMount}) {
    if (!widget.autoExpandWhenActive ||
        _userToggled ||
        _expanded ||
        !_hasActiveLiveContent(widget.toolCall)) {
      _cancelAutoExpandTimer();
      return;
    }
    if (_autoExpandTimer != null) return;
    final remaining = _remainingAutoExpandDelay(
      widget.toolCall,
      isInitialMount: isInitialMount,
    );
    if (remaining <= Duration.zero) {
      _expanded = true;
      return;
    }
    _autoExpandTimer = Timer(remaining, () {
      _autoExpandTimer = null;
      if (!mounted ||
          _userToggled ||
          _expanded ||
          !widget.autoExpandWhenActive ||
          !_hasActiveLiveContent(widget.toolCall)) {
        return;
      }
      setState(() => _expanded = true);
    });
  }

  @override
  void initState() {
    super.initState();
    _syncAutoExpandTimer(isInitialMount: true);
  }

  @override
  void didUpdateWidget(covariant AcpToolCallView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final toolIdChanged = oldWidget.toolCall.id != widget.toolCall.id;
    if (toolIdChanged) {
      _cancelAutoExpandTimer();
      _userToggled = false;
      _expanded = _initialExpanded(widget.toolCall);
      _syncAutoExpandTimer(isInitialMount: true);
    } else if (widget.autoExpandWhenActive) {
      if (_shouldAutoExpandImmediately(
            widget.toolCall,
            isInitialMount: false,
          ) &&
          !_userToggled) {
        _cancelAutoExpandTimer();
        _expanded = true;
      } else if (_isActive(oldWidget.toolCall) &&
          !_isActive(widget.toolCall) &&
          !_userToggled) {
        _cancelAutoExpandTimer();
        final keepFailedOpen = _shouldAutoExpandFailed(widget.toolCall);
        _expanded =
            keepFailedOpen ||
            widget.initiallyExpanded ||
            widget.revealToken != null;
      } else {
        if (oldWidget.autoExpandDelay != widget.autoExpandDelay) {
          _cancelAutoExpandTimer();
        }
        _syncAutoExpandTimer(isInitialMount: false);
      }
    } else {
      _cancelAutoExpandTimer();
    }
    if (widget.revealToken != null &&
        widget.revealToken != oldWidget.revealToken) {
      _cancelAutoExpandTimer();
      _expanded = true;
    }
    if (oldWidget.toolCall != widget.toolCall) {
      _headerPreview = acpToolCallCompactTarget(widget.toolCall);
    }
  }

  @override
  void dispose() {
    _cancelAutoExpandTimer();
    super.dispose();
  }

  /// The command an expanded body prints in its `$ command` pane, or `null`
  /// when client-run terminals show the output in place of that pane.
  static String? _bodyCommand(BuildContext context, AcpToolCall call) {
    if (call.presentation case final AcpCommandToolPresentation presentation) {
      final showsClientTerminals =
          call.terminalIds.isNotEmpty &&
          AcpTerminalOutputScope.maybeOf(context) != null;
      return acpCommandBodyShowsPane(
            presentation,
            showsClientTerminals: showsClientTerminals,
          )
          ? presentation.command
          : null;
    }
    return null;
  }

  bool get _hasDetails => _hasDetailsFor(widget.toolCall);

  void _toggleExpanded() {
    _cancelAutoExpandTimer();
    setState(() {
      _expanded = !_expanded;
      _userToggled = true;
    });
  }

  bool _bodyShowsCursorBlock(BuildContext context, AcpToolCall call) {
    if (call.terminalIds.isNotEmpty &&
        AcpTerminalOutputScope.maybeOf(context) != null) {
      return true;
    }
    final presentation = call.presentation;
    if (presentation == null) return false;
    return switch (presentation) {
      AcpCommandToolPresentation() => true,
      final AcpEditToolPresentation p => p.diffs.isEmpty,
      final AcpReadToolPresentation p => p.content?.isEmpty ?? true,
      final AcpSearchToolPresentation p => p.matches.isEmpty,
      AcpFetchToolPresentation() => true,
      final AcpBatchToolPresentation p =>
        p.items.isEmpty ||
            p.items.any((item) => item.status == AcpToolStatus.running),
      final AcpStructuredToolPresentation p => p.outputFields.isEmpty,
    };
  }

  Widget _buildStatusIndicator(
    BuildContext context,
    ColorScheme scheme,
    AcpToolSurfaces surfaces,
    Color primaryText,
    Color errorText,
    TextStyle monoStyle,
    AcpToolCall call, {
    required bool expanded,
  }) {
    switch (call.status) {
      case AcpToolStatus.completed:
        return Icon(Icons.check_rounded, size: 15, color: surfaces.mutedText);
      case AcpToolStatus.running:
        final showsBodyCursor =
            expanded && _bodyShowsCursorBlock(context, call);
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!widget.grouped && !showsBodyCursor) ...[
              CursorBlock(size: 10, color: primaryText),
              const SizedBox(width: 5),
            ] else ...[
              Icon(Icons.sync, size: 13, color: primaryText),
              const SizedBox(width: 3),
            ],
            Flexible(
              child: Text(
                call.backgroundStatusLabel ??
                    switch (call.presentation) {
                      AcpCommandToolPresentation(runsInBackground: true) =>
                        'in background',
                      _ => 'running',
                    },
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(fontSize: 11, color: primaryText),
              ),
            ),
          ],
        );
      case AcpToolStatus.paused:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.pause_circle_outline,
              size: 13,
              color: surfaces.mutedText,
            ),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'paused',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  color: surfaces.mutedText,
                ),
              ),
            ),
          ],
        );
      case AcpToolStatus.pending:
        final label = call.backgroundStatusLabel ?? 'pending';
        final color = call.backgroundStatusLabel != null
            ? primaryText
            : surfaces.mutedText;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.schedule, size: 13, color: color),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(fontSize: 11, color: color),
              ),
            ),
          ],
        );
      case AcpToolStatus.failed:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 14, color: errorText),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'failed',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: errorText,
                ),
              ),
            ),
          ],
        );
      case AcpToolStatus.cancelled:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cancel_outlined, size: 13, color: surfaces.mutedText),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                'cancelled',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: monoStyle.copyWith(
                  fontSize: 11,
                  color: surfaces.mutedText,
                ),
              ),
            ),
          ],
        );
    }
  }

  Widget? _buildPresentationMeta(
    ColorScheme scheme,
    AcpToolSurfaces surfaces,
    Color primaryText,
    Color errorText,
    AcpToolCall call,
  ) {
    final presentation = call.presentation;
    if (presentation == null) return null;
    switch (presentation) {
      case final AcpCommandToolPresentation p:
        final exit = AcpTerminalExitBadge.resolve(
          running: _isActive(call) && !p.exited,
          exited: p.exited,
          exitCode: p.exitCode,
          signal: p.signal,
          interrupted: p.interrupted,
        );
        if (exit == null) return null;
        return AcpToolMetaPill(
          label: exit.label,
          foreground: exit.failed ? errorText : surfaces.mutedText,
          background: exit.failed ? scheme.error.withValues(alpha: 0.14) : null,
        );
      case final AcpReadToolPresentation p:
        final start = p.startLine;
        if (start == null) return null;
        final label = p.endLine != null && p.endLine != start
            ? 'L$start–${p.endLine}'
            : 'L$start';
        return AcpToolMetaPill(label: label);
      case final AcpSearchToolPresentation p:
        final count = p.totalMatchCount ?? p.matches.length;
        if (count <= 0) return null;
        return AcpToolMetaPill(
          label: count == 1 ? '1 match' : '$count matches',
        );
      case final AcpBatchToolPresentation p:
        if (p.items.isEmpty) return null;
        final active = _isActive(call);
        return AcpToolMetaPill(
          label: '${p.completedCount}/${p.items.length}',
          foreground: active ? primaryText : surfaces.mutedText,
          background: active ? scheme.primary.withValues(alpha: 0.14) : null,
        );
      case AcpEditToolPresentation():
      case AcpFetchToolPresentation():
      case AcpStructuredToolPresentation():
        return null;
    }
  }

  Widget _buildHeaderDiffTally({
    required Brightness brightness,
    required ColorScheme scheme,
    required Color surfaceBackground,
    required TextStyle monoStyle,
    required int additions,
    required int deletions,
  }) {
    final rawAdd = brightness == Brightness.dark
        ? const Color(0xFF3FB950)
        : const Color(0xFF1A7F37);
    final addColor = legibleDiffColor(
      rawAdd,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final removeColor = legibleDiffColor(
      scheme.error,
      background: surfaceBackground,
      ink: scheme.onSurface,
    );
    final style = monoStyle.copyWith(
      fontSize: 11,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          if (additions > 0)
            TextSpan(
              text: '+$additions',
              style: TextStyle(color: addColor),
            ),
          if (additions > 0 && deletions > 0) const TextSpan(text: ' '),
          if (deletions > 0)
            TextSpan(
              text: '-$deletions',
              style: TextStyle(color: removeColor),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final monoStyle = AcpChatTypography.monoStyleOf(context);
    final call = widget.toolCall;
    final status = call.status;
    final active = _isActive(call);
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
    final kindColor = switch (status) {
      AcpToolStatus.failed => errorText,
      AcpToolStatus.running => primaryText,
      _ => surfaces.mutedText,
    };

    final diffStats = !active
        ? acpToolCallDiffStats(call)
        : (additions: 0, deletions: 0);
    final diffTally = acpFormatDiffTally(
      additions: diffStats.additions,
      deletions: diffStats.deletions,
    );
    final presentationMeta = _buildPresentationMeta(
      scheme,
      surfaces,
      primaryText,
      errorText,
      call,
    );

    final expanded = _expanded;
    final hasDisclosure = _hasDetails;
    final onHeaderTap = _hasDetails ? _toggleExpanded : null;
    final hasBodyDetails = _hasBodyDetailsFor(call);
    // An expanded card shows the whole reason, and its detail line leaves
    // out the command the body's `$ command` header prints.
    final headerText = acpToolCallHeaderText(
      call,
      target: _headerPreview,
      shownBelow: expanded && hasBodyDetails
          ? _bodyCommand(context, call)
          : null,
    );
    final headlineIsReason = headerText.headlineIsReason;
    final title = headerText.headline;
    final wrapHeadline = headlineIsReason && expanded;
    final detail = headerText.detail;
    final detailOnOwnLine =
        detail != null && headlineIsReason && (!widget.grouped || expanded);
    final inlineDetail = detailOnOwnLine ? null : detail;
    final detailStyle = monoStyle.copyWith(
      color: surfaces.mutedText,
      fontSize: 11.5,
      fontWeight: FontWeight.w400,
    );

    final headlineStyle = theme.textTheme.bodyMedium?.copyWith(
      color: scheme.onSurface,
      fontSize: 13,
      fontWeight: FontWeight.w600,
    );
    // A wrapped headline keeps the icon and the trailing status on its first
    // line instead of centering them on the whole block.
    // Never shorter than the icon and chevron it holds: at a small chat zoom
    // the line is, and the slot would squeeze them.
    final firstLineHeight = wrapHeadline
        ? math.max(
            acpLineHeight(context, headlineStyle),
            AcpCardMetrics.disclosureSize,
          )
        : null;
    Widget onFirstLine(Widget child, AlignmentGeometry alignment) =>
        firstLineHeight == null
        ? child
        : SizedBox(
            height: firstLineHeight,
            child: Align(alignment: alignment, child: child),
          );

    final headerRow = LayoutBuilder(
      builder: (context, constraints) {
        final trailingMaxWidth =
            constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth * 0.48
            : double.infinity;
        return Row(
          crossAxisAlignment: firstLineHeight == null
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: [
            onFirstLine(
              AcpCardLeading(
                child: Icon(
                  call.kind.icon,
                  size: AcpCardMetrics.leadingExtent,
                  color: kindColor,
                ),
              ),
              Alignment.center,
            ),
            const SizedBox(width: AcpCardMetrics.leadingGap),
            Expanded(
              // A reason keeps all the room it needs; the detail after it
              // only fills what is left.
              child: headlineIsReason
                  ? Text.rich(
                      TextSpan(
                        text: title,
                        children: [
                          if (inlineDetail != null)
                            TextSpan(
                              text: ' · $inlineDetail',
                              style: detailStyle,
                            ),
                        ],
                      ),
                      maxLines: wrapHeadline ? null : 1,
                      overflow: wrapHeadline ? null : TextOverflow.ellipsis,
                      style: headlineStyle,
                    )
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Flexible(
                          flex: 2,
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            // No line height: an ellipsized line clips to
                            // its box, and one shorter than the font cuts
                            // off descenders.
                            style: monoStyle.copyWith(
                              color: scheme.onSurface,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (inlineDetail != null)
                          Flexible(
                            flex: 3,
                            child: Text(
                              ' · $inlineDetail',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            ),
                          ),
                      ],
                    ),
            ),
            const SizedBox(width: 6),
            onFirstLine(
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: trailingMaxWidth),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (diffTally != null) ...[
                        _buildHeaderDiffTally(
                          brightness: theme.brightness,
                          scheme: scheme,
                          surfaceBackground: surfaceBackground,
                          monoStyle: monoStyle,
                          additions: diffStats.additions,
                          deletions: diffStats.deletions,
                        ),
                        const SizedBox(width: 6),
                      ],
                      if (presentationMeta != null) ...[
                        presentationMeta,
                        const SizedBox(width: 6),
                      ],
                      if (call.startedAt != null) ...[
                        AcpToolElapsedLabel(
                          startedAt: call.startedAt!,
                          completedAt: call.completedAt,
                          active: active,
                          style: monoStyle.copyWith(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: active ? primaryText : surfaces.mutedText,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      _buildStatusIndicator(
                        context,
                        scheme,
                        surfaces,
                        primaryText,
                        errorText,
                        monoStyle,
                        call,
                        expanded: expanded,
                      ),
                      if (hasDisclosure) ...[
                        const SizedBox(width: 4),
                        Icon(
                          expanded ? Icons.expand_less : Icons.expand_more,
                          size: AcpCardMetrics.disclosureSize,
                          color: surfaces.mutedText,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Alignment.centerRight,
            ),
          ],
        );
      },
    );

    final header = ExcludeSemantics(
      child: InkWell(
        onTap: onHeaderTap,
        borderRadius: widget.grouped
            ? BorderRadius.zero
            : BorderRadius.circular(FluttyTheme.radiusSm),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: hasDisclosure || !widget.grouped
                ? AcpCardMetrics.minRowHeight
                : 36,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AcpCardMetrics.inset,
              vertical: AcpCardMetrics.rowVerticalPadding,
            ),
            child: detailOnOwnLine
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      headerRow,
                      Padding(
                        padding: const EdgeInsets.only(
                          left: AcpCardMetrics.textIndent,
                          top: 2,
                          bottom: 1,
                        ),
                        child: Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: detailStyle,
                        ),
                      ),
                    ],
                  )
                : headerRow,
          ),
        ),
      ),
    );

    final imageActions = AcpImageActions.maybeOf(context);
    final hasPresentation = call.presentation != null;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        header,
        if (call.sessionLinks.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: AcpSessionLinks(links: call.sessionLinks),
          ),
        if (call.images.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < call.images.length; index++) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpInlineImage(
                    image: call.images[index],
                    resolver: imageActions?.resolver,
                    onTap: imageActions?.onTap,
                  ),
                ],
              ],
            ),
          ),
        if (call.audio.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var index = 0; index < call.audio.length; index++) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpAudioPlayer(clip: call.audio[index]),
                ],
              ],
            ),
          ),
        if (call.mcpUiAttachments.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingSm,
              0,
              FluttyTheme.spacingSm,
              FluttyTheme.spacingSm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (
                  var index = 0;
                  index < call.mcpUiAttachments.length;
                  index++
                ) ...[
                  if (index > 0) const SizedBox(height: FluttyTheme.spacingSm),
                  AcpMcpAppCard(
                    key: ValueKey(
                      'tool-mcp-app-${call.mcpUiAttachments[index].id}',
                    ),
                    attachment: call.mcpUiAttachments[index],
                    toolTitle: call.title,
                  ),
                ],
              ],
            ),
          ),
        AcpToolExpandTransition(
          expanded: expanded && hasBodyDetails,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Divider(height: 1, thickness: 1, color: surfaces.divider),
              if (hasBodyDetails)
                if (hasPresentation)
                  _ToolCallDetails(
                    toolCall: call,
                    onOpenLocation: widget.onOpenLocation,
                    onTapLink: widget.onTapLink,
                  )
                else
                  ColoredBox(
                    color: surfaces.body,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        FluttyTheme.spacingSm,
                        FluttyTheme.spacingSm,
                        FluttyTheme.spacingSm,
                        FluttyTheme.spacingSm,
                      ),
                      child: _ToolCallDetails(
                        toolCall: call,
                        onOpenLocation: widget.onOpenLocation,
                        onTapLink: widget.onTapLink,
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ],
    );

    final surface = widget.grouped
        ? body
        : AcpCardFrame(
            highlighted: widget.revealToken != null,
            color: surfaceBackground,
            borderColor: switch (status) {
              AcpToolStatus.failed => scheme.error.withValues(alpha: 0.65),
              AcpToolStatus.running => scheme.primary.withValues(alpha: 0.55),
              _ => surfaces.border,
            },
            child: body,
          );

    final semanticLabel = <String>[
      title,
      if (headlineIsReason) call.title,
      ?_headerPreview,
      ?diffTally,
      status.label,
    ].join(', ');

    return Semantics(
      container: true,
      button: hasDisclosure,
      expanded: hasDisclosure ? expanded : null,
      onTap: onHeaderTap,
      label: semanticLabel,
      child: surface,
    );
  }
}

class _ToolCallDetails extends StatelessWidget {
  const _ToolCallDetails({
    required this.toolCall,
    this.onOpenLocation,
    this.onTapLink,
  });

  final AcpToolCall toolCall;
  final ValueChanged<AcpToolLocation>? onOpenLocation;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active =
        toolCall.status == AcpToolStatus.pending ||
        toolCall.status == AcpToolStatus.running;
    final terminals = AcpTerminalOutputScope.maybeOf(context);
    final showsTerminals = terminals != null && toolCall.terminalIds.isNotEmpty;
    final presentation = toolCall.presentation;

    if (presentation != null) {
      return _buildStructuredDetails(
        context,
        scheme: scheme,
        presentation: presentation,
        active: active,
        terminals: terminals,
        showsTerminals: showsTerminals,
      );
    }

    return _buildFallbackDetails(
      context,
      active: active,
      terminals: terminals,
      showsTerminals: showsTerminals,
    );
  }

  String? _failureOutputForStructured(
    AcpToolPresentation presentation, {
    required bool showsTerminals,
  }) {
    if (toolCall.status != AcpToolStatus.failed) return null;
    final rawOutput = toolCall.rawOutput?.trim();
    if (rawOutput == null || rawOutput.isEmpty) return null;
    final alreadyDisplayed = switch (presentation) {
      AcpEditToolPresentation() => false,
      AcpSearchToolPresentation() => false,
      final AcpReadToolPresentation p => p.content?.trim().isNotEmpty ?? false,
      final AcpFetchToolPresentation p => p.content?.trim().isNotEmpty ?? false,
      final AcpCommandToolPresentation p =>
        showsTerminals ||
            (p.primaryOutput?.trim().isNotEmpty ?? false) ||
            (p.stderr?.trim().isNotEmpty ?? false),
      final AcpBatchToolPresentation p =>
        (p.error?.trim().isNotEmpty ?? false) || p.items.isNotEmpty,
      AcpStructuredToolPresentation() => true,
    };
    return alreadyDisplayed ? null : toolCall.rawOutput;
  }

  Widget _buildStructuredDetails(
    BuildContext context, {
    required ColorScheme scheme,
    required AcpToolPresentation presentation,
    required bool active,
    required AcpTerminalOutputScope? terminals,
    required bool showsTerminals,
  }) {
    final surfaces = AcpToolSurfaces.of(context);
    final presentationHandlesLocations =
        presentation is AcpEditToolPresentation ||
        presentation is AcpReadToolPresentation ||
        presentation is AcpSearchToolPresentation;
    final presentationHandlesDiffs = presentation is AcpEditToolPresentation;
    final failureOutput = _failureOutputForStructured(
      presentation,
      showsTerminals: showsTerminals,
    );
    final commandBodySuppressed =
        presentation is AcpCommandToolPresentation &&
        showsTerminals &&
        (presentation.primaryOutput?.isEmpty ?? true) &&
        (presentation.stderr?.isEmpty ?? true) &&
        (() {
          final desc = presentation.description?.trim();
          if (desc == null || desc.isEmpty) return true;
          final lower = desc.toLowerCase();
          return lower == toolCall.title.trim().toLowerCase() ||
              lower == toolCall.reason?.trim().toLowerCase();
        })();
    final sections = <Widget>[
      if (!commandBodySuppressed)
        AcpToolPresentationBody(
          presentation: presentation,
          toolCall: toolCall,
          active: active,
          showsClientTerminals: showsTerminals,
          onOpenLocation: onOpenLocation,
          onTapLink: onTapLink,
        ),
    ];

    if (failureOutput != null) {
      sections.add(
        _StructuredFailureOutputSection(
          output: failureOutput,
          isStructured: toolCall.rawOutputIsStructured,
          onTapLink: onTapLink,
        ),
      );
    }

    if (showsTerminals && terminals != null) {
      for (final terminalId in toolCall.terminalIds) {
        sections.add(
          AcpTerminalOutputView(
            key: ValueKey('terminal-$terminalId'),
            display: terminals.resolver(terminalId),
            embedded: true,
            onTapPath: acpPathTapHandler(onTapLink),
          ),
        );
      }
      if (toolCall.omittedTerminalCount > 0) {
        final count = toolCall.omittedTerminalCount;
        sections.add(
          ColoredBox(
            color: surfaces.subHeader,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Text(
                '$count more ${count == 1 ? 'terminal' : 'terminals'} not shown',
                style: AcpChatTypography.monoStyleOf(context)
                    .copyWith(fontSize: 11.5, color: surfaces.mutedText),
              ),
            ),
          ),
        );
      }
    }

    final primaryDisplayTerminalId =
        presentation is AcpCommandToolPresentation && !commandBodySuppressed
        ? presentation.terminalId
        : null;
    for (final displayTerminal in toolCall.displayTerminals) {
      if (displayTerminal.terminalId == primaryDisplayTerminalId) continue;
      final running = active && !displayTerminal.exited;
      final exitBadge = AcpTerminalExitBadge.resolve(
        running: running,
        exited: displayTerminal.exited,
        exitCode: displayTerminal.exitCode,
        signal: displayTerminal.signal,
      );
      sections.add(
        AcpLiveTerminalPane(
          key: ValueKey('display-terminal-${displayTerminal.terminalId}'),
          command: displayTerminal.command,
          cwd: displayTerminal.cwd,
          stdout: displayTerminal.output,
          running: running,
          truncated: displayTerminal.outputTruncated,
          exitBadge: exitBadge,
          embedded: true,
          onTapPath: acpPathTapHandler(onTapLink),
        ),
      );
    }

    if (!presentationHandlesDiffs && toolCall.diffs.isNotEmpty) {
      final canOpen = onOpenLocation != null || onTapLink != null;
      void openDiffPath(String path) {
        if (onOpenLocation != null) {
          onOpenLocation!(AcpToolLocation(path: path));
        } else {
          acpPathTapHandler(onTapLink)?.call(path);
        }
      }

      for (final diff in toolCall.diffs) {
        sections.add(
          AcpDiffView(
            diff: diff,
            embedded: true,
            onTapPath: canOpen ? openDiffPath : null,
          ),
        );
      }
    }

    if (!presentationHandlesLocations && toolCall.locations.isNotEmpty) {
      sections.add(
        ColoredBox(
          color: surfaces.subHeader,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: _LocationsSection(
              locations: toolCall.locations,
              onOpenLocation: onOpenLocation,
            ),
          ),
        ),
      );
    }

    if (toolCall.resources.isNotEmpty) {
      final actions = AcpResourceActions.maybeOf(context);
      sections.add(
        ColoredBox(
          color: surfaces.subHeader,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Wrap(
              spacing: FluttyTheme.spacingXs,
              runSpacing: FluttyTheme.spacingXs,
              children: [
                for (final resource in toolCall.resources)
                  AcpResourceChip(
                    resource: resource,
                    onOpen: actions?.onOpen,
                    onCopy: actions?.onCopy,
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < sections.length; i++) ...[
          if (i > 0) Divider(height: 1, thickness: 1, color: surfaces.divider),
          sections[i],
        ],
      ],
    );
  }

  Widget _buildFallbackDetails(
    BuildContext context, {
    required bool active,
    required AcpTerminalOutputScope? terminals,
    required bool showsTerminals,
  }) {
    final children = <Widget>[];
    final input = toolCall.rawInput;
    final output = toolCall.rawOutput;
    final hasOutput = output?.isNotEmpty ?? false;
    final richOutput =
        hasOutput &&
        !toolCall.rawOutputIsStructured &&
        (_richOutputCache[toolCall] ??= _looksLikeRichToolOutput(output!));
    if ((input?.isNotEmpty ?? false) ||
        (hasOutput && !richOutput) ||
        (active && !showsTerminals && !hasOutput)) {
      children.add(
        _ToolPayloadStream(
          input: input,
          output: richOutput ? null : output,
          active: active && !showsTerminals && !richOutput,
          onTapLink: onTapLink,
        ),
      );
    }
    if (showsTerminals && terminals != null) {
      for (final terminalId in toolCall.terminalIds) {
        children.add(
          AcpTerminalOutputView(
            key: ValueKey('terminal-$terminalId'),
            display: terminals.resolver(terminalId),
            embedded: true,
            onTapPath: acpPathTapHandler(onTapLink),
          ),
        );
      }
      if (toolCall.omittedTerminalCount > 0) {
        final count = toolCall.omittedTerminalCount;
        children.add(
          Text(
            '$count more ${count == 1 ? 'terminal' : 'terminals'} not shown',
            style: AcpChatTypography.monoStyleOf(context).copyWith(
              fontSize: 11.5,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        );
      }
    }
    if (toolCall.displayTerminals.isNotEmpty) {
      for (final displayTerminal in toolCall.displayTerminals) {
        final running = active && !displayTerminal.exited;
        final exitBadge = AcpTerminalExitBadge.resolve(
          running: running,
          exited: displayTerminal.exited,
          exitCode: displayTerminal.exitCode,
          signal: displayTerminal.signal,
        );
        children.add(
          AcpLiveTerminalPane(
            key: ValueKey('display-terminal-${displayTerminal.terminalId}'),
            command: displayTerminal.command,
            cwd: displayTerminal.cwd,
            stdout: displayTerminal.output,
            running: running,
            truncated: displayTerminal.outputTruncated,
            exitBadge: exitBadge,
            embedded: true,
            onTapPath: acpPathTapHandler(onTapLink),
          ),
        );
      }
    }
    if (richOutput) {
      final markdown = output!;
      children.add(
        _RichToolResult(
          onTapLink: onTapLink,
          markdown: active
              ? _ToolPayloadStream._boundedLiveValue(
                  markdown,
                  keepTail: !markdown.contains('```'),
                )
              : markdown,
        ),
      );
    }
    if (toolCall.locations.isNotEmpty) {
      children.add(
        _LocationsSection(
          locations: toolCall.locations,
          onOpenLocation: onOpenLocation,
        ),
      );
    }
    for (final diff in toolCall.diffs) {
      children.add(AcpDiffView(diff: diff, embedded: true));
    }
    if (toolCall.resources.isNotEmpty) {
      final actions = AcpResourceActions.maybeOf(context);
      children.add(
        Wrap(
          spacing: FluttyTheme.spacingXs,
          runSpacing: FluttyTheme.spacingXs,
          children: [
            for (final resource in toolCall.resources)
              AcpResourceChip(
                resource: resource,
                onOpen: actions?.onOpen,
                onCopy: actions?.onCopy,
              ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          children[i],
        ],
      ],
    );
  }
}

bool _looksLikeRichToolOutput(String value) {
  // Markdown syntax shows up early; the live view is bounded to 4 KiB anyway.
  const probeChars = 8192;
  final text = value.length > probeChars
      ? value.substring(0, probeChars).trimLeft()
      : value.trimLeft();
  return _fenceLine.hasMatch(text) ||
      _headingLine.hasMatch(text) ||
      _quoteLine.hasMatch(text) ||
      _listLine.hasMatch(text) ||
      _inlineLink.hasMatch(text) ||
      _inlineCode.hasMatch(text) ||
      text.contains('**') ||
      _tableLine.hasMatch(text);
}

class _StructuredFailureOutputSection extends StatelessWidget {
  const _StructuredFailureOutputSection({
    required this.output,
    required this.isStructured,
    this.onTapLink,
  });

  final String output;
  final bool isStructured;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final mono = AcpChatTypography.monoStyleOf(context);
    final errorColor = legibleDiffColor(
      scheme.error,
      background: surfaces.body,
      ink: scheme.onSurface,
    );
    final richOutput = !isStructured && _looksLikeRichToolOutput(output);
    return ColoredBox(
      color: surfaces.body,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 240),
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: richOutput
              // Scrolling moves the output instead of painting it again.
              ? RepaintBoundary(
                  child: _RichToolResult(
                    markdown: output,
                    onTapLink: onTapLink,
                  ),
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.error_outline,
                        size: 14,
                        color: errorColor,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: AcpPathText(
                        text: output,
                        onTapPath: acpPathTapHandler(onTapLink),
                        style: mono.copyWith(
                          fontSize: 11.5,
                          height: 1.4,
                          color: errorColor,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _RichToolResult extends StatelessWidget {
  const _RichToolResult({required this.markdown, this.onTapLink});

  final String markdown;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final surfaces = AcpToolSurfaces.of(context);
    final imageActions = AcpImageActions.maybeOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'result',
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: surfaces.mutedText),
        ),
        const SizedBox(height: 2),
        AcpMarkdown(
          data: markdown,
          onTapLink: onTapLink,
          machineContent: true,
          imageResolver: imageActions?.resolver,
          onTapImage: imageActions?.onTap,
        ),
      ],
    );
  }
}

class _ToolPayloadStream extends StatefulWidget {
  const _ToolPayloadStream({
    required this.input,
    required this.output,
    required this.active,
    this.onTapLink,
  });

  final String? input;
  final String? output;
  final bool active;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  State<_ToolPayloadStream> createState() => _ToolPayloadStreamState();

  String get _text {
    final sections = <String>[];
    final input = this.input;
    if (input != null && input.isNotEmpty) {
      sections.add(
        _section(
          'input',
          active ? _boundedLiveValue(input, keepTail: false) : input,
        ),
      );
    }
    final output = this.output;
    if (output != null && output.isNotEmpty) {
      sections.add(
        _section(
          'result',
          active ? _boundedLiveValue(output, keepTail: true) : output,
        ),
      );
    } else if (active) {
      sections.add('result: …');
    }
    return sections.join('\n');
  }

  static String _boundedLiveValue(String value, {required bool keepTail}) {
    const maxChars = 4096;
    const maxLines = 16;
    var bounded = value;
    var clipped = false;
    if (bounded.length > maxChars) {
      bounded = keepTail
          ? bounded.substring(bounded.length - maxChars)
          : bounded.substring(0, maxChars);
      clipped = true;
    }
    final lines = bounded.split('\n');
    if (lines.length > maxLines) {
      bounded =
          (keepTail
                  ? lines.sublist(lines.length - maxLines)
                  : lines.sublist(0, maxLines))
              .join('\n');
      clipped = true;
    }
    if (!clipped) return bounded;
    return keepTail ? '…\n$bounded' : '$bounded\n…';
  }

  static String _section(String label, String value) {
    final indented = value.split('\n').map((line) => '  $line').join('\n');
    return '$label:\n$indented';
  }
}

class _ToolPayloadStreamState extends State<_ToolPayloadStream> {
  // The indented payload is re-derived only when the payload itself changes,
  // not on every thread rebuild while a long-running call streams.
  late String _text = widget._text;

  @override
  void didUpdateWidget(_ToolPayloadStream oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.input != widget.input ||
        oldWidget.output != widget.output ||
        oldWidget.active != widget.active) {
      _text = widget._text;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: AcpPathText(
          text: _text,
          onTapPath: acpPathTapHandler(widget.onTapLink),
          style: AcpChatTypography.monoStyleOf(context)
              .copyWith(fontSize: 11.5, color: scheme.onSurface, height: 1.35),
        ),
      ),
    );
  }
}

class _LocationsSection extends StatelessWidget {
  const _LocationsSection({required this.locations, this.onOpenLocation});

  final List<AcpToolLocation> locations;
  final ValueChanged<AcpToolLocation>? onOpenLocation;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final surfaces = AcpToolSurfaces.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          locations.length == 1 ? 'Location' : 'Locations',
          style: theme.textTheme.labelSmall?.copyWith(
            color: surfaces.mutedText,
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingXs),
        for (final location in locations)
          _LocationRow(location: location, onOpen: onOpenLocation),
      ],
    );
  }
}

class _LocationRow extends StatelessWidget {
  const _LocationRow({required this.location, this.onOpen});

  final AcpToolLocation location;
  final ValueChanged<AcpToolLocation>? onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = AcpToolSurfaces.of(context);
    final linkColor = legibleDiffColor(
      scheme.primary,
      background: surfaces.subHeader,
      ink: scheme.onSurface,
    );
    final label = location.line == null
        ? location.path
        : '${location.path}:${location.line}';
    return InkWell(
      onTap: onOpen == null ? null : () => onOpen!(location),
      borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
        child: Row(
          children: [
            Icon(Icons.description_outlined, size: 14, color: linkColor),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AcpChatTypography.monoStyleOf(context).copyWith(
                  fontSize: 12,
                  color: onOpen == null ? scheme.onSurface : linkColor,
                  decoration: onOpen == null ? null : TextDecoration.underline,
                  decorationColor: linkColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
