import 'package:material_ui/material_ui.dart';

import '../models/acp_fork_points.dart';
import '../models/acp_timeline.dart';

/// One fork action offered on a transcript row.
typedef AcpForkAction = ({AcpForkPoint point, String label});

/// What the corner of one transcript row shows.
@immutable
final class AcpEntryCorner {
  /// Creates a corner description.
  const AcpEntryCorner({
    this.time,
    this.sent = false,
    this.copyText,
    this.copyLabel = 'Message',
    this.fork,
  });

  /// When the entry was sent or started arriving, if this client saw it live.
  final DateTime? time;

  /// Whether the user sent the entry, as opposed to receiving it.
  final bool sent;

  /// The text Copy puts on the clipboard, if the entry has any.
  final String? copyText;

  /// What [copyText] is called in the copy confirmation.
  final String copyLabel;

  /// The fork point the rewind icon forks at.
  final AcpForkAction? fork;

  /// Whether the corner would show nothing.
  bool get isEmpty => time == null && copyText == null && fork == null;
}

/// The actions a transcript offers in its entries' corners: the time they
/// were sent or started, copying their text, and forking at a session cursor.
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

  /// Forks at the chosen point; null offers no rewind icon.
  final ValueChanged<AcpForkPoint>? onFork;

  /// Puts text on the clipboard and confirms it under [label]; null offers
  /// no Copy icon. The text is the user's or agent's content: never log it.
  final void Function(String text, String label)? onCopy;

  /// The current time, for labels such as "Yesterday".
  final DateTime Function() now;

  /// The corner for a row that shows [entries]: one entry, or a run of
  /// grouped tool calls.
  ///
  /// Tool calls show neither a time, since their cards show a duration, nor
  /// Copy, since their cards copy their own output or code. A run only forks
  /// at its two ends, since a point between two of its tool calls has no row
  /// of its own to sit on. One fork point is offered: before the user's own
  /// message, after anything else, or whichever side exists.
  AcpEntryCorner cornerFor(List<AcpTimelineEntry> entries) {
    if (entries.isEmpty) return const AcpEntryCorner();
    final first = entries.first;
    final time = switch (first) {
      AcpUserPromptEntry(:final startedAt) ||
      AcpAssistantMessageEntry(:final startedAt) ||
      AcpThoughtEntry(:final startedAt) => startedAt,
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
    return AcpEntryCorner(
      time: time,
      sent: first is AcpUserPromptEntry,
      copyText: text,
      copyLabel: label,
      fork: onFork == null ? null : _fork(entries),
    );
  }

  AcpForkAction? _fork(List<AcpTimelineEntry> entries) {
    if (forkPoints.isEmpty) return null;
    AcpForkPoint? side(String id, AcpForkSide side) =>
        forkPoints[id]?.where((point) => point.side == side).lastOrNull;
    if (entries.length > 1) {
      final after = side(entries.last.id, AcpForkSide.after);
      final before = side(entries.first.id, AcpForkSide.before);
      return after != null
          ? (point: after, label: 'Fork after these tool calls')
          : before != null
          ? (point: before, label: 'Fork before these tool calls')
          : null;
    }
    final id = entries.single.id;
    final before = side(id, AcpForkSide.before);
    final after = side(id, AcpForkSide.after);
    final point = entries.single is AcpUserPromptEntry
        ? before ?? after
        : after ?? before;
    return point == null ? null : (point: point, label: point.label);
  }

  static String? _nonBlank(String text) => text.trim().isEmpty ? null : text;
}

/// A short time for an entry: "9:42 PM" today, "Yesterday 9:42 PM",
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
  if (days == 0) return clock;
  if (days == 1) return 'Yesterday $clock';
  final date = local.year == today.year
      ? localizations.formatShortMonthDay(local)
      : localizations.formatShortDate(local);
  return '$date, $clock';
}

/// The time, Copy and rewind icons shown in an entry's bottom-trailing
/// corner: small and muted, so a corner under every message stays quiet.
class AcpEntryCornerActions extends StatelessWidget {
  /// Creates the corner actions.
  const AcpEntryCornerActions({
    required this.corner,
    required this.actions,
    super.key,
  });

  /// What the corner shows.
  final AcpEntryCorner corner;

  /// The handlers the icons call.
  final AcpEntryActions actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final time = corner.time;
    final copyText = corner.copyText;
    final onCopy = actions.onCopy;
    final fork = corner.fork;
    final onFork = actions.onFork;
    final label = time == null
        ? null
        : acpEntryTimeLabel(context, time, now: actions.now());
    return Row(
      key: const ValueKey('acp-entry-corner'),
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, end: 4),
            // Its own stop for a screen reader, after the message text.
            child: Semantics(
              container: true,
              child: Text(
                label,
                key: const ValueKey('acp-entry-time'),
                semanticsLabel: '${corner.sent ? 'Sent' : 'Received'} $label',
                maxLines: 1,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: muted,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
          ),
        if (copyText != null && onCopy != null)
          _CornerIcon(
            key: const ValueKey('acp-entry-copy'),
            icon: Icons.copy_rounded,
            tooltip: corner.copyLabel == 'Thought'
                ? 'Copy thought'
                : 'Copy message',
            color: muted,
            onPressed: () => onCopy(copyText, corner.copyLabel),
          ),
        if (fork != null && onFork != null)
          _CornerIcon(
            key: const ValueKey('acp-entry-fork'),
            icon: Icons.history_rounded,
            tooltip: fork.label,
            color: muted,
            onPressed: () => onFork(fork.point),
          ),
      ],
    );
  }
}

class _CornerIcon extends StatelessWidget {
  const _CornerIcon({
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
    iconSize: 16,
    color: color,
    style: IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      minimumSize: const Size.square(32),
    ),
    icon: Icon(icon),
  );
}
