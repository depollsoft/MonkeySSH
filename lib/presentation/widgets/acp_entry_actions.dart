import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_fork_points.dart';
import '../models/acp_timeline.dart';

/// One fork action offered on a transcript row.
typedef AcpForkAction = ({AcpForkPoint point, String label});

/// Editing one of the user's messages: what it says, and the session cursor
/// before it. [attachments] counts the parts that are not text.
typedef AcpEditAction = ({String cursorId, String text, int attachments});

/// What the corner of one transcript row shows.
@immutable
final class AcpEntryCorner {
  /// Creates a corner description.
  const AcpEntryCorner({
    this.time,
    this.sent = false,
    this.inSubmittedPrompt = false,
    this.copyText,
    this.copyLabel = 'Message',
    this.fork,
    this.edit,
  });

  /// When the entry was sent or started arriving, if this client saw it live.
  final DateTime? time;

  /// Whether the user sent the entry, as opposed to receiving it.
  final bool sent;

  /// Submitted prompts use a tinted bubble. Queued prompts and answers
  /// keep the regular card background even though both count as sent.
  final bool inSubmittedPrompt;

  /// Ink for the time, overflow marker and expanded action icons.
  Color foreground(ColorScheme scheme) => inSubmittedPrompt
      ? legibleColor(
          scheme.onSurfaceVariant,
          background: scheme.primaryContainer,
        )
      : scheme.onSurfaceVariant;

  /// The text Copy puts on the clipboard, if the entry has any.
  final String? copyText;

  /// What [copyText] is called in the copy confirmation.
  final String copyLabel;

  /// The fork point the rewind icon forks at.
  final AcpForkAction? fork;

  /// How to go back to before the message and edit it.
  final AcpEditAction? edit;

  /// Whether opening the corner offers anything.
  bool get hasActions => copyText != null || fork != null || edit != null;

  /// Whether the corner would show nothing.
  bool get isEmpty => time == null && !hasActions;
}

/// The actions a transcript offers in its entries' corners: the time they
/// were sent or started, copying their text, editing a sent message, and
/// forking at a session cursor.
@immutable
final class AcpEntryActions {
  /// Creates entry actions.
  const AcpEntryActions({
    this.forkPoints = const {},
    this.onFork,
    this.rewindCursors = const {},
    this.onEdit,
    this.onCopy,
    this.now = DateTime.now,
  });

  /// Fork points by [AcpTimelineEntry.id].
  final Map<String, List<AcpForkPoint>> forkPoints;

  /// Forks at the chosen point; null offers no rewind icon.
  final ValueChanged<AcpForkPoint>? onFork;

  /// The cursor before each message that can be edited, by
  /// [AcpTimelineEntry.id].
  final Map<String, String> rewindCursors;

  /// Goes back to before a message to edit it; null offers no edit icon.
  final ValueChanged<AcpEditAction>? onEdit;

  /// Puts text on the clipboard and confirms it under [label]; null offers
  /// no Copy icon. The text is the user's or agent's content: never log it.
  final void Function(String text, String label)? onCopy;

  /// The current time, for labels such as "Yesterday".
  final DateTime Function() now;

  /// The corner for a row that shows [entries]: a prompt, answer, reply
  /// or thought. Every other row, tool calls and their runs included, shows
  /// nothing: their cards carry their own duration and copy.
  ///
  /// One fork point is offered: before the user's own message, after a
  /// reply or thought, or whichever side exists.
  AcpEntryCorner cornerFor(List<AcpTimelineEntry> entries) {
    if (entries.length != 1) return const AcpEntryCorner();
    final entry = entries.single;
    if (entry is AcpQuestionResponseEntry) {
      return AcpEntryCorner(
        time: entry.sentAt,
        sent: true,
        copyText: onCopy == null ? null : entry.displayText,
        copyLabel: entry.answers.length == 1 ? 'Answer' : 'Answers',
      );
    }
    if (entry is! AcpUserPromptEntry &&
        entry is! AcpAssistantMessageEntry &&
        entry is! AcpThoughtEntry) {
      return const AcpEntryCorner();
    }
    final (DateTime? time, String? text, String label) = switch (entry) {
      AcpUserPromptEntry(:final startedAt, :final parts) => (
        startedAt,
        _nonBlank(
          [
            for (final part in parts)
              if (part case AcpTextPart(:final text)) text,
          ].join('\n\n'),
        ),
        'Message',
      ),
      AcpAssistantMessageEntry(:final startedAt, :final markdown) => (
        startedAt,
        _nonBlank(markdown),
        'Message',
      ),
      AcpThoughtEntry(:final startedAt, :final markdown) => (
        startedAt,
        _nonBlank(markdown),
        'Thought',
      ),
      _ => (null, null, 'Message'),
    };
    return AcpEntryCorner(
      time: time,
      sent: entry is AcpUserPromptEntry,
      inSubmittedPrompt: entry is AcpUserPromptEntry && !entry.queued,
      copyText: onCopy == null ? null : text,
      copyLabel: label,
      fork: onFork == null ? null : _fork(entry),
      edit: onEdit == null ? null : _edit(entry, text),
    );
  }

  AcpEditAction? _edit(AcpTimelineEntry entry, String? text) {
    final cursorId = rewindCursors[entry.id];
    if (cursorId == null || entry is! AcpUserPromptEntry || entry.queued) {
      return null;
    }
    return (
      cursorId: cursorId,
      text: text ?? '',
      attachments: entry.parts.where((part) => part is! AcpTextPart).length,
    );
  }

  AcpForkAction? _fork(AcpTimelineEntry entry) {
    final points = forkPoints[entry.id];
    if (points == null || points.isEmpty) return null;
    AcpForkPoint? side(AcpForkSide side) =>
        points.where((point) => point.side == side).lastOrNull;
    final point = entry is AcpUserPromptEntry
        ? side(AcpForkSide.before) ?? side(AcpForkSide.after)
        : side(AcpForkSide.after) ?? side(AcpForkSide.before);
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

/// The collapsed corner of an entry: its time, or a small muted marker
/// when the time is unknown, which opens the entry's actions.
///
/// Open, it closes on a tap anywhere outside [group], on Escape, and when
/// it leaves the tree, such as when its entry scrolls away.
class AcpEntryCornerToggle extends StatefulWidget {
  /// Creates the toggle.
  const AcpEntryCornerToggle({
    required this.corner,
    required this.actions,
    required this.expanded,
    required this.group,
    required this.onToggle,
    required this.onDismiss,
    super.key,
  });

  /// What the corner shows.
  final AcpEntryCorner corner;

  /// The clock the time label reads.
  final AcpEntryActions actions;

  /// Whether the actions are showing.
  final bool expanded;

  /// The tap region group of this corner and its actions.
  final Object group;

  /// Opens or closes the actions.
  final VoidCallback onToggle;

  /// Closes the actions if they are open.
  final VoidCallback onDismiss;

  @override
  State<AcpEntryCornerToggle> createState() => _AcpEntryCornerToggleState();
}

class _AcpEntryCornerToggleState extends State<AcpEntryCornerToggle> {
  var _listening = false;

  @override
  void initState() {
    super.initState();
    _syncKeyHandler();
  }

  @override
  void didUpdateWidget(AcpEntryCornerToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncKeyHandler();
  }

  @override
  void dispose() {
    _setListening(false);
    if (widget.expanded) {
      // Leaving the screen closes it; the owner may still be building.
      final dismiss = widget.onDismiss;
      WidgetsBinding.instance.addPostFrameCallback((_) => dismiss());
    }
    super.dispose();
  }

  void _syncKeyHandler() => _setListening(widget.expanded);

  void _setListening(bool listen) {
    if (listen == _listening) return;
    _listening = listen;
    if (listen) {
      HardwareKeyboard.instance.addHandler(_onKey);
    } else {
      HardwareKeyboard.instance.removeHandler(_onKey);
    }
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    widget.onDismiss();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final corner = widget.corner;
    final muted = corner.foreground(theme.colorScheme);
    final time = corner.time;
    final label = time == null
        ? null
        : acpEntryTimeLabel(context, time, now: widget.actions.now());
    final noun = corner.copyLabel == 'Thought' ? 'Thought' : 'Message';
    final visual = label == null
        ? Icon(
            Icons.more_horiz,
            key: const ValueKey('acp-entry-marker'),
            size: 16,
            color: muted,
          )
        : Text(
            label,
            key: const ValueKey('acp-entry-time'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: muted,
              fontWeight: FontWeight.w400,
            ),
          );
    final body = ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Center(widthFactor: 1, child: visual),
      ),
    );
    final when = label == null
        ? null
        : '${corner.sent ? 'Sent' : 'Received'} $label';
    if (!corner.hasActions) {
      // Nothing to open: the time is plain text.
      return Semantics(
        key: const ValueKey('acp-entry-corner'),
        container: true,
        label: when,
        excludeSemantics: true,
        child: body,
      );
    }
    final button = InkWell(
      onTap: widget.onToggle,
      borderRadius: BorderRadius.circular(16),
      child: body,
    );
    return TapRegion(
      key: const ValueKey('acp-entry-corner'),
      groupId: widget.group,
      onTapOutside: widget.expanded ? (_) => widget.onDismiss() : null,
      child: Semantics(
        container: true,
        button: true,
        expanded: widget.expanded,
        label: when == null
            ? '$noun actions'
            : '$when, ${widget.expanded ? 'hide' : 'show'} actions',
        excludeSemantics: true,
        child: when == null
            ? Tooltip(
                message: '$noun actions',
                excludeFromSemantics: true,
                child: button,
              )
            : button,
      ),
    );
  }
}

/// The Copy, edit and fork icons an open corner shows beside its time. They
/// fade in briefly, or appear at once when motion is reduced, and close the
/// corner once used.
class AcpEntryCornerIcons extends StatelessWidget {
  /// Creates the icons.
  const AcpEntryCornerIcons({
    required this.corner,
    required this.actions,
    required this.group,
    required this.onDone,
    super.key,
  });

  /// What the corner offers.
  final AcpEntryCorner corner;

  /// The handlers the icons call.
  final AcpEntryActions actions;

  /// The tap region group shared with the time.
  final Object group;

  /// Closes the corner after an action.
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final muted = corner.foreground(Theme.of(context).colorScheme);
    final copyText = corner.copyText;
    final onCopy = actions.onCopy;
    final fork = corner.fork;
    final onFork = actions.onFork;
    final edit = corner.edit;
    final onEdit = actions.onEdit;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return TapRegion(
      groupId: group,
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: reduceMotion ? 1 : 0, end: 1),
        duration: reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        builder: (context, opacity, child) =>
            Opacity(opacity: opacity, child: child),
        child: Row(
          key: const ValueKey('acp-entry-actions'),
          mainAxisSize: MainAxisSize.min,
          children: [
            if (copyText != null && onCopy != null)
              _CornerIcon(
                key: const ValueKey('acp-entry-copy'),
                icon: Icons.copy_rounded,
                tooltip: 'Copy ${corner.copyLabel.toLowerCase()}',
                color: muted,
                onPressed: () {
                  onCopy(copyText, corner.copyLabel);
                  onDone();
                },
              ),
            if (edit != null && onEdit != null)
              _CornerIcon(
                key: const ValueKey('acp-entry-edit'),
                icon: Icons.edit_outlined,
                tooltip: 'Edit message',
                color: muted,
                onPressed: () {
                  onEdit(edit);
                  onDone();
                },
              ),
            if (fork != null && onFork != null)
              _CornerIcon(
                key: const ValueKey('acp-entry-fork'),
                icon: Icons.history_rounded,
                tooltip: fork.label,
                color: muted,
                onPressed: () {
                  onFork(fork.point);
                  onDone();
                },
              ),
          ],
        ),
      ),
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
