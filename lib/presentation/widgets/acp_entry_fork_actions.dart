import 'package:material_ui/material_ui.dart';

import '../models/acp_fork_points.dart';
import '../models/acp_timeline.dart';
import 'terminal_menu_style.dart';

/// One fork action offered on a transcript row.
typedef AcpForkAction = ({AcpForkPoint point, String label});

/// The fork actions a transcript offers on its entries.
@immutable
final class AcpEntryForkActions {
  /// Creates fork actions from [points], keyed by presentation entry id.
  const AcpEntryForkActions({required this.points, required this.onFork});

  /// Fork points by [AcpTimelineEntry.id].
  final Map<String, List<AcpForkPoint>> points;

  /// Forks at the chosen point.
  final ValueChanged<AcpForkPoint> onFork;

  /// Actions for a row that shows [entries]: one entry, or a run of grouped
  /// tool calls. A run only offers the points at its two ends, since a point
  /// between two of its tool calls has no row of its own to sit on.
  List<AcpForkAction> forRow(List<AcpTimelineEntry> entries) {
    if (entries.isEmpty || points.isEmpty) return const [];
    if (entries.length == 1) {
      return [
        for (final point in points[entries.single.id] ?? const <AcpForkPoint>[])
          (point: point, label: point.label),
      ];
    }
    return [
      for (final point in points[entries.first.id] ?? const <AcpForkPoint>[])
        if (point.side == AcpForkSide.before)
          (point: point, label: 'Fork before these tool calls'),
      for (final point in points[entries.last.id] ?? const <AcpForkPoint>[])
        if (point.side == AcpForkSide.after)
          (point: point, label: 'Fork after these tool calls'),
    ];
  }
}

/// Shows [child], with a small actions button under it that opens its fork
/// actions when there are any.
class AcpEntryForkActionsRow extends StatelessWidget {
  /// Creates the row.
  const AcpEntryForkActionsRow({
    required this.actions,
    required this.onFork,
    required this.child,
    super.key,
    this.alignEnd = false,
  });

  /// The actions in the menu, in order.
  final List<AcpForkAction> actions;

  /// Forks at the chosen point.
  final ValueChanged<AcpForkPoint> onFork;

  /// The transcript row the actions belong to.
  final Widget child;

  /// Puts the button under the trailing edge, as for the user's own message.
  final bool alignEnd;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final itemStyle = TerminalMenuStyles.itemButtonStyle(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        child,
        if (actions.isNotEmpty)
          Align(
            alignment: alignEnd
                ? AlignmentDirectional.centerEnd
                : AlignmentDirectional.centerStart,
            child: MenuAnchor(
              childFocusNode: TerminalMenuStyles.anchorFocusNode,
              animated: true,
              alignmentOffset: const Offset(0, TerminalMenuStyles.cascadeGap),
              style: TerminalMenuStyles.menuStyle(
                context,
                minimumSize: const Size(220, 0),
              ),
              menuChildren: [
                for (final action in actions)
                  MenuItemButton(
                    style: itemStyle,
                    leadingIcon: const Icon(Icons.call_split),
                    onPressed: () => onFork(action.point),
                    child: Text(action.label),
                  ),
              ],
              builder: (context, menu, _) => IconButton(
                key: const ValueKey('acp-entry-fork-actions'),
                tooltip: 'More actions',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 40,
                  height: 40,
                ),
                iconSize: 18,
                color: scheme.onSurfaceVariant,
                onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                icon: const Icon(Icons.more_horiz),
              ),
            ),
          ),
      ],
    );
  }
}
