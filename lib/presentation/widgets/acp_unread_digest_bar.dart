/// Floating top "since you left" pill over the native chat transcript.
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_unread.dart';

/// Minimum touch target height/width for the pill's actions.
const double _actionSize = 48;

/// Transparent vertical tap overhang above and below the visual capsule so a
/// sleek ~40 pt floating pill still offers 48 pt vertical touch targets.
const double _pillVerticalOverhang = 4;

/// Corner radius of the floating capsule (half of a 40 pt single-line pill,
/// staying a clean rounded card if large text wraps to multiple lines).
const double _pillRadius = 20;

/// The space after a count, as in "2 replies".
final RegExp _countGap = RegExp(r'(\d) ');

/// Summarises what arrived since the user left a chat as a compact floating
/// pill at the top of the transcript.
///
/// When a divider exists to jump to, tapping anywhere on the pill's body
/// scrolls to it; the trailing close button dismisses the pill without
/// removing the divider. The digest drops its breakdown of tool calls by kind
/// to stay on one line when possible, and wraps gracefully at large text
/// sizes so nothing is truncated.
class AcpUnreadDigestBar extends StatelessWidget {
  /// Creates a floating unread digest pill for [state].
  const AcpUnreadDigestBar({
    required this.state,
    required this.onJump,
    required this.onDismiss,
    super.key,
  });

  /// The unread divider and digest to describe.
  final AcpUnreadState state;

  /// Scrolls the transcript to the unread divider.
  final VoidCallback onJump;

  /// Hides the pill for the rest of this visit.
  final VoidCallback onDismiss;

  /// The sentence shown, with or without the tool calls' breakdown by
  /// kind. Screen readers always get it with the breakdown.
  static String messageFor(AcpUnreadState state, {bool toolKinds = true}) {
    final digest = state.digest;
    if (digest == null) return 'Can’t tell what changed since you left.';
    return 'Since you left: ${digest.summaryWith(toolKinds: toolKinds)}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final known = state.digest != null;
    final style = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w500,
    );
    final spoken = messageFor(state);
    // A count never wraps away from what it counts.
    String keepCounts(String text) =>
        text.replaceAllMapped(_countGap, (match) => '${match[1]}\u00A0');
    final full = keepCounts(spoken);
    final short = keepCounts(messageFor(state, toolKinds: false));
    final jumpable = state.dividerEntryIndex != null;
    // With the history before it gone, the divider is at the top of what is
    // loaded, so the action says where it goes.
    final toTop = state.earlierHistoryUnavailable;
    final jumpTooltip = toTop
        ? 'Jump to the oldest loaded message'
        : 'Jump to first unread';
    // Not a single up arrow, which is the composer's Send at the bottom.
    final jumpIcon = toTop
        ? Icons.vertical_align_top
        : Icons.keyboard_double_arrow_up;

    final baseSurface = isDark
        ? scheme.surfaceContainerHighest
        : scheme.surfaceContainerLowest;
    final surface = Color.alphaBlend(
      scheme.primary.withValues(alpha: isDark ? 0.08 : 0.05),
      baseSurface,
    );
    final borderColor = Color.alphaBlend(
      scheme.primary.withValues(alpha: isDark ? 0.34 : 0.26),
      scheme.outlineVariant,
    );
    final jumpColor = legibleColor(scheme.primary, background: surface);
    final topLabelStyle = (theme.textTheme.labelMedium ?? const TextStyle())
        .copyWith(color: jumpColor, fontWeight: FontWeight.w700);
    final leadingIcon = Icon(
      jumpable
          ? jumpIcon
          : (known
                ? Icons.mark_chat_unread_outlined
                : Icons.history_toggle_off),
      size: 16,
      color: jumpable ? jumpColor : scheme.onSurfaceVariant,
    );
    final statusIcon = Icon(
      known ? Icons.mark_chat_unread_outlined : Icons.history_toggle_off,
      size: 16,
      color: scheme.onSurfaceVariant,
    );

    final dismiss = IconButton(
      tooltip: 'Dismiss',
      padding: const EdgeInsetsDirectional.only(end: 2),
      constraints: const BoxConstraints(
        minWidth: _actionSize,
        minHeight: _actionSize,
      ),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(_actionSize, _actionSize),
        padding: const EdgeInsetsDirectional.only(end: 2),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadiusDirectional.horizontal(
            end: Radius.circular(_pillRadius),
          ),
        ),
      ),
      icon: Icon(Icons.close, size: 16, color: scheme.onSurfaceVariant),
      onPressed: onDismiss,
    );

    Widget buildInlineMessage(String shown) => Semantics(
      label: spoken,
      excludeSemantics: true,
      child: Text(
        shown,
        key: const ValueKey('acp-unread-digest-text'),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );

    Widget buildElevatedSurface({
      required Widget child,
      double verticalInset = _pillVerticalOverhang,
    }) => Stack(
      alignment: Alignment.center,
      children: [
        Positioned.fill(
          top: verticalInset,
          bottom: verticalInset,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(_pillRadius),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.10),
                    blurRadius: isDark ? 14 : 12,
                    offset: Offset(0, isDark ? 4 : 3),
                  ),
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.20 : 0.05),
                    blurRadius: 3,
                    offset: const Offset(0, 1),
                  ),
                ],
              ),
              child: Material(
                key: const ValueKey('acp-unread-digest-surface'),
                color: surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(_pillRadius),
                  side: BorderSide(color: borderColor),
                ),
              ),
            ),
          ),
        ),
        Material(type: MaterialType.transparency, child: child),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final topBadgeWidth = jumpable && toTop
            ? _topBadgeWidth(context, topLabelStyle)
            : 0.0;
        // Leading padding (14) + icon (16) + gap (6) + trailing gap (12)
        // + optional "Top" label + 1 px divider + 48 px dismiss target.
        const fixedChrome = 14 + 16 + 6 + 12 + 1 + _actionSize;
        final inlineTextWidth =
            constraints.maxWidth - fixedChrome - topBadgeWidth;
        final inlineCandidate = _selectInlineText(
          context,
          full: full,
          short: short,
          style: style,
          width: inlineTextWidth,
        );
        final inline =
            inlineCandidate != null &&
            (!constraints.hasBoundedHeight ||
                math.max(_actionSize, inlineCandidate.height + 20) <=
                    constraints.maxHeight);

        if (inline) {
          final bodyContent = ConstrainedBox(
            constraints: const BoxConstraints(minHeight: _actionSize),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 12, 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  leadingIcon,
                  const SizedBox(width: 6),
                  Flexible(child: buildInlineMessage(inlineCandidate.text)),
                  if (jumpable && toTop) ...[
                    const SizedBox(width: 8),
                    Text('Top', style: topLabelStyle),
                  ],
                ],
              ),
            ),
          );

          final interactiveBody = jumpable
              ? Tooltip(
                  message: jumpTooltip,
                  child: Semantics(
                    button: true,
                    child: InkWell(
                      key: const ValueKey('acp-unread-jump'),
                      customBorder: const RoundedRectangleBorder(
                        borderRadius: BorderRadiusDirectional.horizontal(
                          start: Radius.circular(_pillRadius),
                        ),
                      ),
                      onTap: onJump,
                      child: bodyContent,
                    ),
                  ),
                )
              : bodyContent;

          // A live region announces the pill when it appears. The counts inside
          // are separate nodes (explicitChildNodes), so the live region's label
          // stays the same while they grow and streaming output is not
          // re-announced.
          return Semantics(
            key: const ValueKey('acp-unread-digest'),
            container: true,
            liveRegion: true,
            explicitChildNodes: true,
            label: known
                ? 'Unread since you left'
                : 'Earlier history not available',
            child: IntrinsicWidth(
              child: buildElevatedSurface(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(child: interactiveBody),
                    Container(
                      width: 1,
                      height: 18,
                      color: scheme.outlineVariant.withValues(alpha: 0.7),
                    ),
                    dismiss,
                  ],
                ),
              ),
            ),
          );
        }

        // Too narrow or large-text for a compact single-row pill: let the
        // digest span the full card width without truncating any count and
        // place the jump and dismiss controls on their own row below.
        const stackedChrome = 14 + 16 + 6 + 14;
        final stackedTextWidth = constraints.maxWidth - stackedChrome;
        final stackedShown =
            _fits(context, full, style, stackedTextWidth, maxLines: 3)
            ? full
            : short;
        final stackedMessage = Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: statusIcon,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Semantics(
                  label: spoken,
                  excludeSemantics: true,
                  child: Text(
                    stackedShown,
                    key: const ValueKey('acp-unread-digest-text'),
                    style: style,
                  ),
                ),
              ),
            ],
          ),
        );
        final pinActions =
            constraints.hasBoundedHeight &&
            constraints.maxHeight >= _actionSize * 2 + 12;
        final scrollWholeCard = constraints.hasBoundedHeight && !pinActions;
        final stackedColumn = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (pinActions)
              Flexible(child: SingleChildScrollView(child: stackedMessage))
            else
              stackedMessage,
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(6, 0, 2, 2),
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (jumpable)
                    Tooltip(
                      message: jumpTooltip,
                      child: TextButton.icon(
                        key: const ValueKey('acp-unread-jump'),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(_actionSize, _actionSize),
                          foregroundColor: jumpColor,
                        ),
                        onPressed: onJump,
                        icon: Icon(jumpIcon, size: 16),
                        label: Text(toTop ? 'Top' : 'Jump'),
                      ),
                    ),
                  IconButton(
                    tooltip: 'Dismiss',
                    constraints: const BoxConstraints(
                      minWidth: _actionSize,
                      minHeight: _actionSize,
                    ),
                    icon: Icon(
                      Icons.close,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                    onPressed: onDismiss,
                  ),
                ],
              ),
            ),
          ],
        );
        return Semantics(
          key: const ValueKey('acp-unread-digest'),
          container: true,
          liveRegion: true,
          explicitChildNodes: true,
          label: known
              ? 'Unread since you left'
              : 'Earlier history not available',
          child: buildElevatedSurface(
            verticalInset: 0,
            child: scrollWholeCard
                ? SingleChildScrollView(child: stackedColumn)
                : stackedColumn,
          ),
        );
      },
    );
  }
}

/// Picks the richest inline digest copy that fits [width] in at most 3 lines,
/// together with its laid-out text height, or `null` when it cannot fit.
({String text, double height})? _selectInlineText(
  BuildContext context, {
  required String full,
  required String short,
  required TextStyle? style,
  required double width,
}) {
  final fullOneLine = _measureFit(context, full, style, width, maxLines: 1);
  if (fullOneLine != null) return (text: full, height: fullOneLine);
  final shortOneLine = _measureFit(context, short, style, width, maxLines: 1);
  if (shortOneLine != null) return (text: short, height: shortOneLine);
  final fullTwoLines = _measureFit(context, full, style, width, maxLines: 2);
  if (fullTwoLines != null) return (text: full, height: fullTwoLines);
  final shortThreeLines = _measureFit(
    context,
    short,
    style,
    width,
    maxLines: 3,
  );
  if (shortThreeLines != null) return (text: short, height: shortThreeLines);
  return null;
}

/// Height of [text] when it fits [width] in at most [maxLines] lines, or
/// `null` when it exceeds [maxLines].
double? _measureFit(
  BuildContext context,
  String text,
  TextStyle? style,
  double width, {
  required int maxLines,
}) {
  if (width <= 0) return null;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: maxLines,
  )..layout(maxWidth: width);
  final height = painter.didExceedMaxLines ? null : painter.height;
  painter.dispose();
  return height;
}

/// Whether [text] fits [width] in at most [maxLines] lines.
bool _fits(
  BuildContext context,
  String text,
  TextStyle? style,
  double width, {
  required int maxLines,
}) => _measureFit(context, text, style, width, maxLines: maxLines) != null;

/// Width of the inline "Top" cue when earlier history is unavailable.
double _topBadgeWidth(BuildContext context, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: 'Top', style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final width = painter.width + 8;
  painter.dispose();
  return width;
}
