import 'package:material_ui/material_ui.dart';

import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'acp_tool_call.dart' show AcpToolKindPresentation;
import 'acp_tool_call_summary.dart';
import 'acp_tool_chrome.dart';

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
