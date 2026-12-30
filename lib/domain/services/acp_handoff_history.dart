import 'dart:async';
import 'dart:convert';

import '../models/acp_content.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_session_state.dart';
import '../models/acp_timeline.dart';
import 'acp_history_pages.dart';
import 'diagnostics_log_service.dart';

/// Most entries read for a note, counting those that the chat has loaded. A
/// chat that loads its whole conversation keeps as many.
const _maxEntries = 2000;

/// Builds the note that hands [session] to another agent, see
/// [buildAcpHandoffContext].
///
/// A long chat that was opened again has loaded only its newest messages. What
/// else the note has room for, and the prompt that the conversation began with,
/// is read with [request] from the host first. The chat does not show it.
/// Without [request], or when the host does not answer within [timeLimit], the
/// note says that messages are missing.
///
/// [current] is the chat as it is now. If the user starts over or goes back
/// while the host is asked, the note is built from that, in what is left of
/// [timeLimit].
Future<AcpPendingHandoffContext?> loadAcpHandoffContext(
  AcpSessionState session, {
  required Future<String> Function(AcpJsonMap request)? request,
  AcpSessionState? Function()? current,
  Duration timeLimit = const Duration(seconds: 10),
}) async {
  final history = _HandoffHistory(session);
  final first = session.timeline.entries.firstOrNull?.order;
  final startedOver = _startedOver(session);
  if ((startedOver == null || first != null && first > startedOver) &&
      (session.earlierMessages != AcpEarlierMessages.none ||
          session.timeline.overflowed)) {
    history.missingBefore = first;
    final spent = Stopwatch()..start();
    if (request != null) {
      try {
        await history.load(request).timeout(timeLimit);
      } on Object catch (error) {
        DiagnosticsLogService.instance.info(
          'acp.history',
          'handoff_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
      history.isDone = true;
    }
    DiagnosticsLogService.instance.info(
      'acp.history',
      'handoff',
      fields: {
        'pages': history.pages,
        'entries': history.entries.length,
        'whole': history.missingBefore == null,
      },
    );
    final now = current?.call();
    if (now != null &&
        (_startedOver(now) != startedOver ||
            now.timeline.source != session.timeline.source ||
            now.timeline.rewinds != session.timeline.rewinds)) {
      final left = timeLimit - spent.elapsed;
      return loadAcpHandoffContext(
        now,
        request: left > Duration.zero ? request : null,
        current: current,
        timeLimit: left,
      );
    }
  }
  return history.note();
}

/// The entry after which the conversation of [session] starts, if the user has
/// started over. The chat may no longer have it.
int? _startedOver(AcpSessionState session) =>
    session.timeline.entries.where(_startsOver).lastOrNull?.order ??
    session.handoffContextResetAfterOrder;

/// Whether [entry] is a prompt that makes the agent forget what came before.
bool _startsOver(AcpTimelineEntry entry) =>
    entry is AcpMessageEntry &&
    entry.role == AcpMessageRole.user &&
    !entry.queued &&
    entry.parentToolCallId == null &&
    acpStartsOver(
      parseAcpHandoffContextBlocks(entry.content)?.userBlocks ?? entry.content,
    );

/// As much of a conversation as is read for a note.
final class _HandoffHistory {
  _HandoffHistory(this.session) : entries = session.timeline.entries;

  final AcpSessionState session;

  /// What is read, oldest first.
  List<AcpTimelineEntry> entries;

  /// The entry before which messages are missing.
  int? missingBefore;

  /// How many pages the host sent.
  int pages = 0;

  /// Whether what the host still sends comes too late.
  bool isDone = false;

  /// Whether the user has started over since [session] was read.
  bool isCleared = false;

  AcpPendingHandoffContext? note() => isCleared
      ? null
      : buildAcpHandoffContext(
          timeline: AcpTimeline(entries: entries),
          sourceAgentLabel: session.providerLabel,
          sourceModelLabel:
              session.activeModel?.routedModel?.label ??
              session.activeModel?.label,
          plan: session.plan,
          previousHandoff: session.pendingHandoffContext,
          resetAfterOrder: switch (session.handoffContextResetAfterOrder) {
            // Pages are only read from after it, and numbered below the rest.
            _? when pages > 0 => entries.first.order - 1,
            final order => order,
          },
          missingBefore: missingBefore,
        );

  /// Whether earlier messages would hardly get into the note: it leaves out
  /// some already, and not just because one of them is very long.
  bool get _isFull {
    final read = parseAcpHandoffContextBlocks([
      AcpTextContent(note()?.note ?? ''),
    ]);
    return read != null &&
        acpHandoffTranscript(read).omitted != null &&
        utf8.encode(read.contextBody).length >=
            kAcpHandoffContextBudgetBytes * 3 ~/ 4;
  }

  Future<void> load(Future<String> Function(AcpJsonMap request) request) async {
    final anchors = acpHistoryAnchors(session.timeline);
    final index = await readAcpHistoryIndex(
      await request({
        'op': 'index',
        'anchors': [for (final anchor in anchors) anchor.wire],
      }),
    );
    final anchor = index.anchor;
    final start = index.anchorStart;
    if (isDone || anchor == null || start == null || anchor >= anchors.length) {
      return;
    }

    Future<AcpHistoryPage?> page(AcpJsonMap range) async {
      final page = await readAcpHistoryPage(
        await request({...range, 'op': 'page', 'epoch': index.epoch}),
        sessionId: session.key.acpSessionId,
      );
      if (isDone || page.stale) return null;
      pages++;
      return page;
    }

    // Nothing is needed from before the user last started over.
    final reset = index.prompts.lastIndexWhere(
      (prompt) => acpStartsOver([AcpTextContent(prompt.text)]),
    );
    final begin = reset < 0 ? null : index.prompts[reset].start;
    if (begin != null && begin >= start) {
      isCleared = true;
      return;
    }
    // The chat knows of one that the list does not show.
    if (begin == null && session.handoffContextResetAfterOrder != null) return;
    // Where the chat's messages are is only known from the anchor on. The host
    // sends those before it once more.
    final loaded = entries
        .skipWhile((entry) => entry.order < anchors[anchor].order)
        .toList();
    var before = start;
    while (pages == 0 && loaded.length < entries.length ||
        entries.length < _maxEntries && !_isFull) {
      final earlier = await page({'before': before});
      if (earlier == null) return;
      entries = _join(earlier.timeline.entries, pages == 1 ? loaded : entries);
      missingBefore = entries.firstOrNull?.order;
      if (earlier.first && earlier.complete ||
          begin != null && earlier.from <= begin) {
        missingBefore = null;
        return;
      }
      if (earlier.first || earlier.isEmpty) return;
      before = earlier.from;
    }

    // The note has what the user asked for first, however long ago. A host
    // that lost the start of the conversation does not know that.
    if (begin == null && !index.complete) return;
    final first = index.prompts.elementAtOrNull(reset + 1);
    if (first == null || first.start >= before) {
      if (begin != null) missingBefore = null;
      return;
    }
    final unread = index.prompts
        .skip(reset + 2)
        .takeWhile((prompt) => prompt.start < before);
    // The list does not show whether the user started over in one of these.
    if (unread.any((prompt) => prompt.text == acpHandedOffPrompt)) return;
    final opening = await page({
      'from': first.start,
      'until': unread.firstOrNull?.start ?? before,
    });
    if (opening == null || opening.from != first.start) return;
    // The list may be too long to have the first prompt of all.
    if (begin == null && !(opening.first && opening.complete)) return;
    final hasGap = opening.to < before;
    missingBefore = hasGap ? entries.firstOrNull?.order : null;
    entries = _join(opening.timeline.entries, entries, hasGap: hasGap);
  }

  /// Puts [earlier] before [later]. A tool call or a message that both have is
  /// one that went on for long. The host sent [earlier] last, and has all of
  /// the tool call. What it lacks of the message is added.
  static List<AcpTimelineEntry> _join(
    List<AcpTimelineEntry> earlier,
    List<AcpTimelineEntry> later, {
    bool hasGap = false,
  }) {
    bool isPrompt(AcpTimelineEntry entry) =>
        entry is AcpMessageEntry &&
        entry.role == AcpMessageRole.user &&
        entry.parentToolCallId == null;
    final entries = [...earlier];
    // The agent can use the ID of a message again after the next prompt.
    var sameTurn = !hasGap;
    final turn = earlier.lastIndexWhere(isPrompt);
    final places = {
      for (final (place, entry) in earlier.indexed)
        if (entry is AcpToolCallEntry || place > turn)
          ?acpTimelineEntryIdentity(entry): place,
    };
    for (final entry in later) {
      sameTurn &= !isPrompt(entry);
      final place = places[acpTimelineEntryIdentity(entry)];
      final had = place == null ? null : entries[place];
      if (entry is AcpMessageEntry && had is AcpMessageEntry && sameTurn) {
        if (!_text(had).contains(_text(entry))) {
          entries[place!] = had.continuedBy(entry, order: had.order);
        }
      } else if (had is! AcpToolCallEntry) {
        entries.add(entry);
      }
    }
    return entries;
  }

  static String _text(AcpMessageEntry message) => [
    for (final block in message.content.whereType<AcpTextContent>()) block.text,
  ].join();
}
