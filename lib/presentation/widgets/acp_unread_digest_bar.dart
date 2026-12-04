/// One-line "since you left" digest above the native chat composer.
library;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_unread.dart';
import 'acp_message_thread.dart' show kAcpMessageThreadPadding;
import 'acp_tool_chrome.dart' show AcpCardLeading, AcpCardMetrics;

/// Below this width the Jump action shows only its icon, giving the digest
/// about 70 pt more room on a phone.
const double _narrowBarWidth = 400;

/// Side of the square action buttons, the minimum touch target.
const double _actionSize = 48;

/// Start padding inside a 48 pt trailing icon button so its 18 pt icon lands
/// at [AcpCardMetrics.inset] from the card edge, lining up with card chevrons.
const double _trailingActionStartPadding =
    _actionSize - AcpCardMetrics.disclosureSize - AcpCardMetrics.inset;

/// Leading padding, icon and gap before the digest text.
const double _leadingWidth = AcpCardMetrics.inset + AcpCardMetrics.textIndent;

/// The space after a count, as in "2 replies".
final RegExp _countGap = RegExp(r'(\d) ');

/// Summarises what arrived since the user left a chat, with a jump to the
/// unread divider. It sits above the composer, in thumb reach.
///
/// The digest drops its breakdown of tool calls by kind before it would
/// wrap past two lines, and moves its actions below the text when even the
/// shorter line does not fit beside them, as at large text sizes.
class AcpUnreadDigestBar extends StatelessWidget {
  /// Creates a digest bar for [state].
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

  /// Hides the bar for the rest of this visit.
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
    final known = state.digest != null;
    final style = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface);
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
    final jumpLabel = toTop ? 'Top' : 'Jump';
    final jumpTooltip = toTop
        ? 'Jump to the oldest loaded message'
        : 'Jump to first unread';
    // Not a single up arrow, which is the composer's Send just below.
    final jumpIcon = toTop
        ? Icons.vertical_align_top
        : Icons.keyboard_double_arrow_up;

    Widget message({required int preferredLines, required int maxLines}) =>
        LayoutBuilder(
          builder: (context, constraints) {
            final shown =
                _fits(
                  context,
                  full,
                  style,
                  constraints.maxWidth,
                  maxLines: preferredLines,
                )
                ? full
                : short;
            return Semantics(
              label: spoken,
              excludeSemantics: true,
              child: Text(
                shown,
                key: const ValueKey('acp-unread-digest-text'),
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            );
          },
        );

    final surface = scheme.surfaceContainerLow;
    final jumpColor = legibleColor(scheme.primary, background: surface);
    final jumpTextStyle = (theme.textTheme.labelLarge ?? const TextStyle())
        .copyWith(fontSize: 13, fontWeight: FontWeight.w600);
    final icon = AcpCardLeading(
      child: Icon(
        known ? Icons.mark_chat_unread_outlined : Icons.history_toggle_off,
        size: AcpCardMetrics.leadingExtent,
        color: scheme.onSurfaceVariant,
      ),
    );
    final dismiss = IconButton(
      tooltip: 'Dismiss',
      padding: const EdgeInsetsDirectional.only(
        start: _trailingActionStartPadding,
        end: AcpCardMetrics.inset,
      ),
      constraints: const BoxConstraints(
        minWidth: _actionSize,
        minHeight: _actionSize,
      ),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(_actionSize, _actionSize),
        padding: const EdgeInsetsDirectional.only(
          start: _trailingActionStartPadding,
          end: AcpCardMetrics.inset,
        ),
      ),
      icon: Icon(
        Icons.close,
        size: AcpCardMetrics.disclosureSize,
        color: scheme.onSurfaceVariant,
      ),
      onPressed: onDismiss,
    );
    final labelledJump = Tooltip(
      message: jumpTooltip,
      child: TextButton.icon(
        key: const ValueKey('acp-unread-jump'),
        style: TextButton.styleFrom(
          minimumSize: const Size(_actionSize, _actionSize),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsetsDirectional.only(start: 10, end: 4),
          foregroundColor: jumpColor,
          textStyle: jumpTextStyle,
        ),
        onPressed: onJump,
        icon: Icon(jumpIcon, size: 15),
        label: Text(jumpLabel),
      ),
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(
        kAcpMessageThreadPadding.left,
        6,
        kAcpMessageThreadPadding.right,
        0,
      ),
      // A live region announces the bar when it appears. The counts below
      // are separate nodes (explicitChildNodes), so the live region's label
      // stays the same while they grow and streaming output is not
      // re-announced.
      child: Semantics(
        container: true,
        liveRegion: true,
        explicitChildNodes: true,
        label: known
            ? 'Unread since you left'
            : 'Earlier history not available',
        child: Material(
          key: const ValueKey('acp-unread-digest'),
          color: surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            side: BorderSide(color: scheme.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < _narrowBarWidth;
              final jumpWidth = !jumpable
                  ? 0.0
                  : narrow
                  ? _actionSize
                  : _labelledJumpWidth(context, jumpLabel, jumpTextStyle);
              final besideActions =
                  constraints.maxWidth -
                  _leadingWidth -
                  _actionSize -
                  jumpWidth;
              final inline = _fits(
                context,
                short,
                style,
                besideActions,
                maxLines: 3,
              );
              if (inline) {
                return Padding(
                  padding: const EdgeInsetsDirectional.only(
                    start: AcpCardMetrics.inset,
                  ),
                  child: Row(
                    children: [
                      icon,
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: FluttyTheme.spacingSm,
                          ),
                          child: message(preferredLines: 2, maxLines: 3),
                        ),
                      ),
                      if (jumpable)
                        if (narrow)
                          IconButton(
                            key: const ValueKey('acp-unread-jump'),
                            tooltip: jumpTooltip,
                            padding: const EdgeInsetsDirectional.only(
                              start: _trailingActionStartPadding,
                              end: AcpCardMetrics.inset,
                            ),
                            constraints: const BoxConstraints(
                              minWidth: _actionSize,
                              minHeight: _actionSize,
                            ),
                            style: IconButton.styleFrom(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              minimumSize: const Size(_actionSize, _actionSize),
                              padding: const EdgeInsetsDirectional.only(
                                start: _trailingActionStartPadding,
                                end: AcpCardMetrics.inset,
                              ),
                            ),
                            icon: Icon(
                              jumpIcon,
                              size: AcpCardMetrics.disclosureSize,
                              color: jumpColor,
                            ),
                            onPressed: onJump,
                          )
                        else
                          labelledJump,
                      dismiss,
                    ],
                  ),
                );
              }
              // Too little room beside the actions: the text takes the full
              // width and the actions sit on their own row below it.
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(
                      AcpCardMetrics.inset,
                      10,
                      AcpCardMetrics.inset,
                      0,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        icon,
                        const SizedBox(width: AcpCardMetrics.leadingGap),
                        Expanded(
                          child: message(preferredLines: 3, maxLines: 8),
                        ),
                      ],
                    ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [if (jumpable) labelledJump, dismiss],
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Whether [text] fits [width] in at most [maxLines] lines.
bool _fits(
  BuildContext context,
  String text,
  TextStyle? style,
  double width, {
  required int maxLines,
}) {
  if (width <= 0) return false;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: maxLines,
  )..layout(maxWidth: width);
  final fits = !painter.didExceedMaxLines;
  painter.dispose();
  return fits;
}

/// About how wide the labelled Jump button is: its label, a 15 pt icon, the
/// gap between them and the button's side padding at their unscaled sizes.
double _labelledJumpWidth(BuildContext context, String label, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: label, style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final width = painter.width + 15 + 8 + 14;
  painter.dispose();
  return width < _actionSize ? _actionSize : width;
}
