import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_ongoing_activity.dart';
import 'acp_subagent_controls.dart';

/// Thumb-reachable overview of the work still visible to this ACP client.
class AcpOngoingActivityBar extends StatefulWidget {
  /// Creates a disclosure above the composer.
  const AcpOngoingActivityBar({
    required this.items,
    required this.onSelect,
    required this.maxDetailHeight,
    this.onStop,
    super.key,
  });

  /// Current activities, with decisions first and checklists last.
  final List<AcpOngoingItem> items;

  /// Opens the corresponding transcript row, decision or terminal.
  final ValueChanged<AcpActivityTarget> onSelect;

  /// Available vertical space for the scrollable list.
  final double maxDetailHeight;

  /// Stops the subagent with this child session ID; null hides Stop.
  final ValueChanged<String>? onStop;

  @override
  State<AcpOngoingActivityBar> createState() => _AcpOngoingActivityBarState();
}

class _AcpOngoingActivityBarState extends State<AcpOngoingActivityBar> {
  bool _expanded = false;

  @override
  void didUpdateWidget(AcpOngoingActivityBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.items.isEmpty) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    if (items.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final secondary = legibleColor(
      Color.lerp(colors.onSurface, colors.surfaceContainerLow, .32)!,
      background: colors.surfaceContainerLow,
    );
    final first = items.first;
    final needsInput = first.phase == AcpActivityPhase.needsInput;
    final summary = acpActivitySummary(items);
    return Material(
      color: colors.surfaceContainerLow,
      shape: Border(top: BorderSide(color: colors.outlineVariant)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            expanded: _expanded,
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: FluttyTheme.spacingMd,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        needsInput
                            ? Icons.pending_actions_outlined
                            : first.phase == AcpActivityPhase.plan
                            ? Icons.checklist_rounded
                            : Icons.graphic_eq_rounded,
                        size: 18,
                        color: needsInput ? colors.error : colors.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          summary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _expanded
                            ? Icons.keyboard_arrow_down
                            : Icons.keyboard_arrow_up,
                        size: 20,
                        color: colors.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.maxDetailHeight),
              child: ListView.builder(
                primary: false,
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final item = items[index];
                  final icon = switch (item.kind) {
                    AcpActivityKind.subagent => Icons.account_tree_outlined,
                    AcpActivityKind.terminal => Icons.terminal,
                    AcpActivityKind.tool => Icons.build_outlined,
                    AcpActivityKind.decision => Icons.front_hand_outlined,
                    AcpActivityKind.checklist => Icons.checklist_rounded,
                    AcpActivityKind.background => Icons.terminal,
                    AcpActivityKind.watch => Icons.visibility_outlined,
                  };
                  return InkWell(
                    onTap: () {
                      setState(() => _expanded = false);
                      widget.onSelect(item.target);
                    },
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        24,
                        8,
                        16,
                        8,
                      ),
                      child: Row(
                        children: [
                          Icon(icon, size: 17, color: colors.onSurfaceVariant),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: item.titleIsCommand
                                      ? FluttyTheme.monoStyle.copyWith(
                                          fontSize: 13,
                                          color: colors.onSurface,
                                        )
                                      : theme.textTheme.bodyMedium?.copyWith(
                                          color: colors.onSurface,
                                          fontWeight: FontWeight.w500,
                                        ),
                                ),
                                Text(
                                  item.kind == AcpActivityKind.checklist
                                      ? 'Plan · ${item.detail}'
                                      : _detailWithEnd(context, item),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: secondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if ((item.sessionId, widget.onStop) case (
                            final child?,
                            final onStop?,
                          ))
                            AcpSubagentStopButton(
                              name: item.title,
                              stop: item.stop,
                              onStop: () => onStop(child),
                            ),
                          Icon(
                            Icons.chevron_right,
                            size: 16,
                            color: colors.onSurfaceVariant,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// Appends the latest time an activity with no reported end can still run.
String _detailWithEnd(BuildContext context, AcpOngoingItem item) {
  final until = item.until;
  if (until == null) return item.detail;
  final time = MaterialLocalizations.of(context)
      .formatTimeOfDay(TimeOfDay.fromDateTime(until.toLocal()));
  return '${item.detail} · Ends by $time';
}
