import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../models/acp_timeline.dart';
import 'acp_markdown.dart' show launchAcpLink;
import 'agent_usage_summary.dart' show agentUsageResetLabel;

/// Renders a status, stop-reason, or error entry as a compact, icon-tagged
/// line.
///
/// Severity is conveyed with both an icon and colour so it is legible without
/// relying on colour alone.
class AcpStatusEntryView extends StatelessWidget {
  /// Creates a status entry view.
  const AcpStatusEntryView({required this.entry, super.key});

  /// The status entry to render.
  final AcpStatusEntry entry;

  ({IconData icon, Color color}) _visual(ColorScheme scheme) =>
      switch (entry.severity) {
        AcpStatusSeverity.info => (
          icon: entry.groupId == null
              ? Icons.info_outline
              : Icons.account_tree_outlined,
          color: scheme.onSurfaceVariant,
        ),
        AcpStatusSeverity.warning => (
          icon: Icons.warning_amber_rounded,
          color: scheme.tertiary,
        ),
        AcpStatusSeverity.error => (
          icon: Icons.error_outline,
          color: scheme.error,
        ),
      };

  /// What the message leaves out about the limit it reports: its name, and
  /// when it resets in this device's time.
  String? _limitDetail(BuildContext context) {
    final limit = entry.limit;
    if (limit == null) return null;
    final said = entry.message.toLowerCase();
    final label = limit.label;
    final resetsAt = limit.resetsAt;
    final now = DateTime.now();
    final parts = [
      if (label != null && !said.contains(label.toLowerCase())) label,
      if (resetsAt != null && resetsAt.isAfter(now) && !said.contains('reset'))
        agentUsageResetLabel(context, resetsAt, now),
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    const iconSize = 16.0;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final visual = _visual(scheme);
    final detail = entry.detail ?? _limitDetail(context);
    final usagePage = entry.limit?.url;
    final messageStyle = theme.textTheme.bodySmall?.copyWith(
      color: visual.color,
      fontWeight: FontWeight.w600,
      height: 4 / 3,
    );
    final fontSize = messageStyle?.fontSize ?? 12;
    final lineHeight =
        MediaQuery.textScalerOf(context).scale(fontSize) *
        (messageStyle?.height ?? 4 / 3);
    final iconBoxHeight = math.max(iconSize, lineHeight);
    final textTopInset = math.max<double>(0, (iconSize - lineHeight) / 2);

    return Semantics(
      container: true,
      label: '${entry.severity.name}: ${entry.message}',
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: iconBoxHeight,
            child: Center(
              child: Icon(visual.icon, size: iconSize, color: visual.color),
            ),
          ),
          const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: textTopInset),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(entry.message, style: messageStyle),
                  if (detail != null && detail.isNotEmpty)
                    Text(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (usagePage != null)
                    TextButton(
                      onPressed: () =>
                          unawaited(launchAcpLink(usagePage.toString())),
                      style: TextButton.styleFrom(
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(48, 48),
                      ),
                      child: const Text('Open usage'),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
