import 'package:material_ui/material_ui.dart';

import '../models/acp_fork_points.dart';
import '../models/acp_timeline.dart';
import 'terminal_menu_style.dart';

/// One fork action offered on a transcript row.
typedef AcpForkAction = ({AcpForkPoint point, String label});

/// What the actions menu of one transcript row offers.
@immutable
final class AcpEntryMenu {
  /// Creates a menu description.
  const AcpEntryMenu({
    this.time,
    this.copyText,
    this.copyLabel = 'Message',
    this.forks = const [],
  });

  /// When the entry was sent or started arriving, if this client saw it live.
  final DateTime? time;

  /// The text Copy puts on the clipboard, if the entry has any.
  final String? copyText;

  /// What [copyText] is called in the copy confirmation.
  final String copyLabel;

  /// Fork points at this row.
  final List<AcpForkAction> forks;

  /// Whether the menu would offer nothing.
  bool get isEmpty => time == null && copyText == null && forks.isEmpty;
}

/// The actions a transcript offers on its entries: copying their text, the
/// time they were sent or started, and forking at their session cursors.
@immutable
final class AcpEntryActions {
  /// Creates entry actions.
  const AcpEntryActions({
    this.forkPoints = const {},
    this.onFork,
    this.onCopy,
    this.now = DateTime.now,
  });

  /// Fork points by [AcpTimelineEntry.id].
  final Map<String, List<AcpForkPoint>> forkPoints;

  /// Forks at the chosen point; null offers no fork items.
  final ValueChanged<AcpForkPoint>? onFork;

  /// Puts text on the clipboard and confirms it under [label]; null offers
  /// no Copy item. The text is the user's or agent's content: never log it.
  final void Function(String text, String label)? onCopy;

  /// The current time, for labels such as "Today".
  final DateTime Function() now;

  /// The menu for a row that shows [entries]: one entry, or a run of grouped
  /// tool calls. A run only offers the fork points at its two ends, since a
  /// point between two of its tool calls has no row of its own to sit on.
  ///
  /// Tool calls offer no Copy here: their cards already copy their output or
  /// code, and a second, different copy would only confuse.
  AcpEntryMenu menuFor(List<AcpTimelineEntry> entries) {
    if (entries.isEmpty) return const AcpEntryMenu();
    final first = entries.first;
    final time = switch (first) {
      AcpUserPromptEntry(:final startedAt) ||
      AcpAssistantMessageEntry(:final startedAt) ||
      AcpThoughtEntry(:final startedAt) => startedAt,
      AcpToolCallEntry(:final toolCall) => toolCall.startedAt,
      _ => null,
    };
    final (String? text, String label) = entries.length > 1 || onCopy == null
        ? (null, 'Message')
        : switch (first) {
            AcpUserPromptEntry(:final parts) => (
              _nonBlank(
                [
                  for (final part in parts)
                    if (part case AcpTextPart(:final text)) text,
                ].join('\n\n'),
              ),
              'Message',
            ),
            AcpAssistantMessageEntry(:final markdown) => (
              _nonBlank(markdown),
              'Message',
            ),
            AcpThoughtEntry(:final markdown) => (
              _nonBlank(markdown),
              'Thought',
            ),
            _ => (null, 'Message'),
          };
    return AcpEntryMenu(
      time: time,
      copyText: text,
      copyLabel: label,
      forks: onFork == null ? const [] : _forks(entries),
    );
  }

  List<AcpForkAction> _forks(List<AcpTimelineEntry> entries) {
    if (forkPoints.isEmpty) return const [];
    if (entries.length == 1) {
      return [
        for (final point
            in forkPoints[entries.single.id] ?? const <AcpForkPoint>[])
          (point: point, label: point.label),
      ];
    }
    return [
      for (final point
          in forkPoints[entries.first.id] ?? const <AcpForkPoint>[])
        if (point.side == AcpForkSide.before)
          (point: point, label: 'Fork before these tool calls'),
      for (final point in forkPoints[entries.last.id] ?? const <AcpForkPoint>[])
        if (point.side == AcpForkSide.after)
          (point: point, label: 'Fork after these tool calls'),
    ];
  }

  static String? _nonBlank(String text) => text.trim().isEmpty ? null : text;
}

/// A short time for an entry's menu: "Today 9:42 PM", "Yesterday 9:42 PM",
/// "Nov 28, 9:42 PM", or with the year once it is not the current one.
String acpEntryTimeLabel(
  BuildContext context,
  DateTime time, {
  required DateTime now,
}) {
  final local = time.toLocal();
  final today = now.toLocal();
  final localizations = MaterialLocalizations.of(context);
  final clock = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  // Calendar days, compared in UTC so a daylight-saving change cannot make
  // a 23-hour day count as no day at all.
  final days = DateTime.utc(
    today.year,
    today.month,
    today.day,
  ).difference(DateTime.utc(local.year, local.month, local.day)).inDays;
  if (days == 0) return 'Today $clock';
  if (days == 1) return 'Yesterday $clock';
  final date = local.year == today.year
      ? localizations.formatShortMonthDay(local)
      : localizations.formatShortDate(local);
  return '$date, $clock';
}

/// Shows [child], with a small actions button under it when [menu] offers
/// anything: the entry's time as a muted first line, Copy, and fork points.
class AcpEntryActionsRow extends StatelessWidget {
  /// Creates the row.
  const AcpEntryActionsRow({
    required this.menu,
    required this.actions,
    required this.child,
    super.key,
    this.alignEnd = false,
  });

  /// What the menu offers for this row.
  final AcpEntryMenu menu;

  /// The handlers the menu items call.
  final AcpEntryActions actions;

  /// The transcript row the actions belong to.
  final Widget child;

  /// Puts the button under the trailing edge, as for the user's own message.
  final bool alignEnd;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      child,
      if (!menu.isEmpty)
        Align(
          alignment: alignEnd
              ? AlignmentDirectional.centerEnd
              : AlignmentDirectional.centerStart,
          child: _EntryActionsButton(menu: menu, actions: actions),
        ),
    ],
  );
}

class _EntryActionsButton extends StatelessWidget {
  const _EntryActionsButton({required this.menu, required this.actions});

  final AcpEntryMenu menu;
  final AcpEntryActions actions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final itemStyle = TerminalMenuStyles.itemButtonStyle(context);
    final time = menu.time;
    final copyText = menu.copyText;
    final onCopy = actions.onCopy;
    final onFork = actions.onFork;
    return MenuAnchor(
      childFocusNode: TerminalMenuStyles.anchorFocusNode,
      animated: true,
      alignmentOffset: const Offset(0, TerminalMenuStyles.cascadeGap),
      style: TerminalMenuStyles.menuStyle(
        context,
        minimumSize: const Size(200, 0),
      ),
      menuChildren: [
        if (time != null)
          _EntryTime(
            label: acpEntryTimeLabel(context, time, now: actions.now()),
          ),
        if (copyText != null && onCopy != null)
          MenuItemButton(
            style: itemStyle,
            leadingIcon: const Icon(Icons.copy_rounded),
            onPressed: () => onCopy(copyText, menu.copyLabel),
            child: const Text('Copy'),
          ),
        if (onFork != null)
          for (final fork in menu.forks)
            MenuItemButton(
              style: itemStyle,
              leadingIcon: const Icon(Icons.call_split),
              onPressed: () => onFork(fork.point),
              child: Text(fork.label),
            ),
      ],
      builder: (context, controller, _) => IconButton(
        key: const ValueKey('acp-entry-actions'),
        tooltip: 'More actions',
        padding: EdgeInsets.zero,
        // Quiet: a low, muted glyph that reads as part of the gap between
        // entries, with a tap area wider than it is tall.
        constraints: const BoxConstraints.tightFor(width: 44, height: 32),
        iconSize: 18,
        color: scheme.onSurfaceVariant.withValues(alpha: .72),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
        icon: const Icon(Icons.more_horiz),
      ),
    );
  }
}

/// The entry's time, muted and not interactive, as the menu's first line.
class _EntryTime extends StatelessWidget {
  const _EntryTime({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ExcludeFocus(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          TerminalMenuStyles.itemHorizontalPadding,
          10,
          TerminalMenuStyles.itemHorizontalPadding,
          6,
        ),
        child: Text(
          label,
          key: const ValueKey('acp-entry-time'),
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
