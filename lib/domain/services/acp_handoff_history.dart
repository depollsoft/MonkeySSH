import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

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
Future<AcpPendingHandoffContext?> loadAcpHandoffContext(
  AcpSessionState session, {
  required Future<String> Function(AcpJsonMap request)? request,
  Duration timeLimit = const Duration(seconds: 10),
}) async {
  final history = _HandoffHistory(session);
  if (session.handoffContextResetAfterOrder == null &&
      (session.earlierMessages != AcpEarlierMessages.none ||
          session.timeline.overflowed)) {
    history.missingBefore = session.timeline.entries.firstOrNull?.order;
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
  }
  return history.note();
}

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

  AcpPendingHandoffContext? note() => buildAcpHandoffContext(
    timeline: AcpTimeline(entries: entries),
    sourceAgentLabel: session.providerLabel,
    sourceModelLabel:
        session.activeModel?.routedModel?.label ?? session.activeModel?.label,
    plan: session.plan,
    previousHandoff: session.pendingHandoffContext,
    resetAfterOrder: session.handoffContextResetAfterOrder,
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

    // The pages also have what the chat loaded before the anchor.
    final loaded = session.timeline.entries
        .skipWhile((entry) => entry.order < anchors[anchor].order)
        .toList();
    var before = start;
    while (entries.length < _maxEntries && !_isFull) {
      final earlier = await page({'before': before});
      if (earlier == null) return;
      final rest = pages == 1 ? loaded : entries;
      entries = [...earlier.timeline.entries, ...rest];
      missingBefore = entries.firstOrNull?.order;
      if (earlier.first) {
        if (earlier.complete) missingBefore = null;
        return;
      }
      if (earlier.isEmpty) return;
      before = earlier.from;
    }

    // The note has what the user asked for first, however long ago.
    final first = index.prompts.firstOrNull;
    if (first == null || first.start >= before) return;
    final next = index.prompts.elementAtOrNull(1)?.start ?? before;
    final opening = await page({
      'from': first.start,
      'until': math.min(next, before),
    });
    if (opening == null || opening.from != first.start) return;
    missingBefore = entries.firstOrNull?.order;
    entries = [...opening.timeline.entries, ...entries];
  }
}
