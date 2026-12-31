/// "Unread since you left" for a native agent chat.
///
/// Everything here is built from structured timeline data; no model reads the
/// transcript. A last-seen marker lives in memory for the app run and is never
/// logged or persisted. It keeps a short prefix of the last message only so it
/// can recognise that message again after the timeline is rebuilt.
library;

import 'package:flutter/foundation.dart';

import '../../domain/models/acp_content.dart';
import '../../domain/models/acp_timeline.dart' as d;
import '../../domain/models/acp_updates.dart' as d;
import 'acp_timeline.dart';
import 'acp_timeline_mapper.dart';

/// Characters of the last seen message kept to recognise it after a rebuild.
const int _markerTextPrefixChars = 48;

/// A shorter remembered prefix is only trusted when exactly one message of
/// the same role carries it, since "Let me" starts many replies.
const int _unambiguousPrefixChars = 16;

/// Most still-running tool calls a marker remembers, to report the ones that
/// finished or failed while the user was away.
const int _maxRunningTools = 64;

/// Most agent and reasoning messages a marker remembers the size of, to
/// report replies that kept streaming while the user was away.
const int _maxTrackedMessages = 64;

/// How far the user had got in a session's timeline when they left.
@immutable
final class AcpLastSeenMarker {
  AcpLastSeenMarker._({
    required this.order,
    required this.newestOrder,
    required this.source,
    required this.rewinds,
    required this.ordinal,
    required this.sessionErrorFingerprint,
    required Set<String> pendingRequestIds,
    required Set<String> runningToolIds,
    required Map<int, int> messageSizes,
    required Map<int, int> activityRevisions,
    this.activityId,
    this.toolCallId,
    this.role,
    this.messageId,
    this.textPrefix = '',
    this.textIsWhole = false,
  }) : pendingRequestIds = Set<String>.unmodifiable(pendingRequestIds),
       runningToolIds = Set<String>.unmodifiable(runningToolIds),
       activityRevisions = Map.unmodifiable(activityRevisions),
       messageSizes = Map<int, int>.unmodifiable(messageSizes);

  /// The entry of [timeline] the user had seen up to, or `null` when nothing
  /// is loaded.
  ///
  /// That is the newest entry, or the newest at or before [upToOrder] when
  /// the user had not scrolled to the end. [sessionErrorFingerprint] and
  /// [pendingRequestIds] record the session error and requests already
  /// showing, so they are not reported as news.
  static AcpLastSeenMarker? of(
    d.AcpTimeline timeline, {
    int? upToOrder,
    int? sessionErrorFingerprint,
    Set<String> pendingRequestIds = const <String>{},
  }) {
    final entries = timeline.entries;
    var index = entries.length - 1;
    if (upToOrder != null) {
      while (index >= 0 && entries[index].order > upToOrder) {
        index--;
      }
    }
    if (index < 0) return null;
    final seen = entries[index];
    final kind = _kindOf(seen);
    var ordinal = 0;
    final running = <String>[];
    for (var i = 0; i < index; i++) {
      final entry = entries[i];
      if (_kindOf(entry) == kind) ordinal++;
      if (entry case d.AcpToolCallEntry(:final toolCallId, :final status)
          when !_isTerminal(status)) {
        running.add(toolCallId);
      }
    }
    if (seen case d.AcpToolCallEntry(:final toolCallId, :final status)
        when !_isTerminal(status)) {
      running.add(toolCallId);
    }
    final tracked = running.length <= _maxRunningTools
        ? running
        : running.sublist(running.length - _maxRunningTools);
    // Streamed chunks grow a message in place, at the same order.
    final messageSizes = <int, int>{};
    final revisions = <int, int>{};
    for (
      var i = index;
      i >= 0 && messageSizes.length < _maxTrackedMessages;
      i--
    ) {
      final entry = entries[i];
      if (_streamedSize(entry) case final size?) {
        messageSizes[entry.order] = size;
        if (entry is d.AcpActivityRecord) {
          revisions[entry.order] = entry.contentRevision;
        }
      }
    }
    final newestOrder = entries.last.order;
    return switch (seen) {
      d.AcpQuestionResponseEntry(:final order) ||
      d.AcpModelChangeEntry(:final order) => AcpLastSeenMarker._(
        order: order,
        newestOrder: newestOrder,
        source: timeline.source,
        rewinds: timeline.rewinds,
        ordinal: ordinal,
        sessionErrorFingerprint: sessionErrorFingerprint,
        pendingRequestIds: pendingRequestIds,
        runningToolIds: tracked.toSet(),
        messageSizes: messageSizes,
        activityRevisions: revisions,
      ),
      d.AcpActivityRecord() => AcpLastSeenMarker._(
        order: seen.order,
        newestOrder: newestOrder,
        source: timeline.source,
        rewinds: timeline.rewinds,
        ordinal: ordinal,
        sessionErrorFingerprint: sessionErrorFingerprint,
        pendingRequestIds: pendingRequestIds,
        runningToolIds: tracked.toSet(),
        messageSizes: messageSizes,
        activityRevisions: revisions,
        activityId: _activityKey(seen),
      ),
      d.AcpToolCallEntry(:final order, :final toolCallId) =>
        AcpLastSeenMarker._(
          order: order,
          newestOrder: newestOrder,
          source: timeline.source,
          rewinds: timeline.rewinds,
          ordinal: ordinal,
          sessionErrorFingerprint: sessionErrorFingerprint,
          pendingRequestIds: pendingRequestIds,
          runningToolIds: tracked.toSet(),
          messageSizes: messageSizes,
          activityRevisions: revisions,
          toolCallId: toolCallId,
        ),
      d.AcpMessageEntry(:final order, :final role, :final messageId) =>
        AcpLastSeenMarker._(
          order: order,
          newestOrder: newestOrder,
          source: timeline.source,
          rewinds: timeline.rewinds,
          ordinal: ordinal,
          sessionErrorFingerprint: sessionErrorFingerprint,
          pendingRequestIds: pendingRequestIds,
          runningToolIds: tracked.toSet(),
          messageSizes: messageSizes,
          activityRevisions: revisions,
          role: role,
          // A user prompt carries a local identifier until the agent echoes
          // it, so only agent and reasoning identifiers identify a message.
          messageId: role == d.AcpMessageRole.user ? null : messageId,
          textPrefix: _leadingText(seen, _markerTextPrefixChars),
          // Only a prompt is known to be whole: a short agent or reasoning
          // reply may still have been streaming.
          textIsWhole:
              role == d.AcpMessageRole.user &&
              _leadingText(seen, _markerTextPrefixChars + 1).length <=
                  _markerTextPrefixChars,
        ),
    };
  }

  /// Order of the last seen entry in the timeline it was taken from.
  final int order;

  /// Order of the newest entry in that timeline when the user left, which
  /// may be below what they had scrolled to. A prompt newer than this was
  /// sent after they came back.
  final int newestOrder;

  /// The builder of that timeline; orders only compare within one source.
  final Object? source;

  /// How often that timeline had been rewound.
  final int rewinds;

  /// How many entries of the same kind (tool call, or message of the same
  /// role) came before the last seen one. Picks the nearest of several
  /// candidates in a rebuilt timeline.
  final int ordinal;

  /// A content-free fingerprint of the session error showing when the user
  /// left, or `null` when there was none. A different error since is news.
  final int? sessionErrorFingerprint;

  /// Requests that were already waiting for an answer when the user left, by
  /// identity, so one answered while away and a new one in its place still
  /// counts as new.
  final Set<String> pendingRequestIds;

  /// Tool calls that were still running when the user left.
  final Set<String> runningToolIds;

  /// Streamed size ([d.AcpMessageEntry.streamedSize]) of the newest agent
  /// and reasoning messages up to the last seen entry, by order, to notice
  /// one that kept streaming while the user was away. Only sizes are kept,
  /// never the text.
  final Map<int, int> messageSizes;

  /// Bounded content revisions of seen replaceable activities, by order.
  final Map<int, int> activityRevisions;

  /// Scoped identity of the last seen activity across history replay.
  final String? activityId;

  /// The last seen tool call, when the last entry was one.
  final String? toolCallId;

  /// The last seen message's role, when the last entry was a message.
  final d.AcpMessageRole? role;

  /// The last seen agent or reasoning message's identifier, when sent.
  final String? messageId;

  /// The start of the last seen message's text.
  final String textPrefix;

  /// Whether [textPrefix] is the whole text of a user prompt, as with a
  /// short prompt such as "continue". Prompts do not grow; agent and
  /// reasoning replies can, so this is never set for them.
  final bool textIsWhole;

  /// Where the last seen entry is in a rebuilt [entries], or `null` when it
  /// cannot be told apart from other entries.
  ///
  /// A tool call or an agent message with an identifier is found by that
  /// identifier. A replayed message with a different identifier is never
  /// matched by its text: identifiers are more trustworthy than text, so an
  /// agent that issues new identifiers on replay gets the fallback rather
  /// than a guess. Otherwise a message is found by role and the start of its
  /// text: an empty start never matches, and a short one only when a single
  /// message carries it, or when it was the whole of a user prompt and
  /// matches other prompts' whole text exactly. Of several matches, the one
  /// nearest the remembered position wins, and the earlier on a tie, which
  /// errs towards showing more as unread rather than hiding it.
  int? relocateIn(List<d.AcpTimelineEntry> entries) {
    if (activityId != null) {
      return entries
          .whereType<d.AcpActivityRecord>()
          .where((entry) => _activityKey(entry) == activityId)
          .firstOrNull
          ?.order;
    }
    if (toolCallId == null && role == null) return null;
    final kind = toolCallId != null ? _toolKind : role!.name;
    final byId = <(int, int)>[];
    final byPrefix = <(int, int)>[];
    final byWholeText = <(int, int)>[];
    final ordinals = <String, int>{};
    for (final entry in entries) {
      final entryKind = _kindOf(entry);
      final entryOrdinal = ordinals[entryKind] ?? 0;
      ordinals[entryKind] = entryOrdinal + 1;
      if (entryKind != kind) continue;
      switch (entry) {
        case d.AcpActivityRecord():
        case d.AcpQuestionResponseEntry():
        case d.AcpModelChangeEntry():
          break;
        case d.AcpToolCallEntry(:final toolCallId):
          if (toolCallId == this.toolCallId) {
            byId.add((entry.order, entryOrdinal));
          }
        case d.AcpMessageEntry(:final messageId):
          final ownId = this.messageId;
          if (ownId != null && messageId != null) {
            if (ownId == messageId) byId.add((entry.order, entryOrdinal));
            continue;
          }
          if (textPrefix.isNotEmpty &&
              _leadingText(entry, textPrefix.length) == textPrefix) {
            byPrefix.add((entry.order, entryOrdinal));
            if (textIsWhole &&
                _leadingText(entry, textPrefix.length + 1) == textPrefix) {
              byWholeText.add((entry.order, entryOrdinal));
            }
          }
      }
    }
    final short = textPrefix.length < _unambiguousPrefixChars;
    final candidates = byId.isNotEmpty
        ? byId
        : (short && byWholeText.isNotEmpty ? byWholeText : byPrefix);
    if (candidates.isEmpty) return null;
    if (identical(candidates, byPrefix) && candidates.length > 1 && short) {
      return null;
    }
    var best = candidates.first;
    for (final candidate in candidates.skip(1)) {
      if ((candidate.$2 - ordinal).abs() < (best.$2 - ordinal).abs()) {
        best = candidate;
      }
    }
    return best.$1;
  }
}

/// Whether a prompt was sent from this device since [marker] was taken from
/// a timeline: after it in the same timeline, or anywhere in a rebuilt one,
/// where every local prompt is newer than the rebuild.
///
/// It compares with the newest entry when the user left, not with how far
/// they had scrolled, so a prompt they sent before scrolling up and leaving
/// does not count.
bool acpPromptSentSince(AcpLastSeenMarker marker, d.AcpTimeline timeline) {
  final sameSource = identical(marker.source, timeline.source);
  return timeline.entries.any(
    (entry) =>
        entry is d.AcpMessageEntry &&
        entry.isLocalPrompt &&
        (!sameSource || entry.order > marker.newestOrder),
  );
}

/// Whether anything changed in [timeline] since the user left at [marker]:
/// a newer entry, a tracked tool call that finished, a new request or error,
/// or a rebuilt timeline.
bool acpChangedSince(
  AcpLastSeenMarker marker,
  d.AcpTimeline timeline, {
  Set<String> pendingRequestIds = const <String>{},
  int? sessionErrorFingerprint,
}) {
  if (!identical(marker.source, timeline.source)) return true;
  if (_hasNewRequest(marker, pendingRequestIds)) return true;
  if (_isNewError(marker, sessionErrorFingerprint)) return true;
  return timeline.entries.any(
    (entry) =>
        (entry is! d.AcpQuestionResponseEntry &&
            entry.order > marker.newestOrder) ||
        (entry is d.AcpToolCallEntry &&
            _isTerminal(entry.status) &&
            marker.runningToolIds.contains(entry.toolCallId)) ||
        _bodyChanged(marker, entry.order, entry),
  );
}

/// Whether [entry] is a message that has received more than [seenSize],
/// what it had when the user left. The streamed size counts content later
/// dropped to stay within memory limits, so a reply at the size cap still
/// grows.
bool _bodyChanged(
  AcpLastSeenMarker marker,
  int? order,
  d.AcpTimelineEntry entry,
) {
  final size = marker.messageSizes[order];
  if (size == null) return false;
  if (entry is d.AcpActivityRecord) {
    return entry.body.streamedSize != size ||
        entry.contentRevision != marker.activityRevisions[order];
  }
  return (_streamedSize(entry) ?? 0) > size;
}

int? _streamedSize(d.AcpTimelineEntry entry) => switch (entry) {
  d.AcpMessageEntry() when entry.role != d.AcpMessageRole.user =>
    entry.streamedSize,
  d.AcpActivityRecord(kind: 'compaction' || 'message') =>
    entry.body.streamedSize,
  _ => null,
};

/// What arrived since the user left, counted from structured data only.
@immutable
final class AcpUnreadDigest {
  /// Creates a digest.
  const AcpUnreadDigest({
    this.replies = 0,
    this.toolCalls = const <AcpToolKind, int>{},
    this.failedToolCalls = 0,
    this.reportedFileChanges = 0,
    this.pendingRequests = 0,
    this.sessionError = false,
    this.partial = false,
  });

  /// Agent turns that replied: one per run of agent replies between user
  /// prompts. Nested subagent messages are not counted.
  final int replies;

  /// Tool calls by kind, including ones that finished while the user was
  /// away.
  final Map<AcpToolKind, int> toolCalls;

  /// How many of [toolCalls] failed. Agents run commands that fail on the
  /// way to a fix, so these are reported with the tool calls rather than as
  /// errors.
  final int failedToolCalls;

  /// Distinct file paths that completed tool calls reported diffs for.
  /// Agents report changes voluntarily, so this is never a complete
  /// inventory.
  final int reportedFileChanges;

  /// Permission, write and input requests waiting for an answer now.
  final int pendingRequests;

  /// Whether the session error showing now appeared while the user was away.
  final bool sessionError;

  /// Whether earlier unread entries may be missing, so the timeline counts
  /// are minimums.
  final bool partial;

  /// Total tool calls.
  int get toolCallCount => toolCalls.values.fold(0, (sum, n) => sum + n);

  /// One line such as `1 request waiting · 1 error · 2 replies · 5 tool
  /// calls (3 edit, 2 run), 1 failed · 3 reported file changes`. What needs
  /// the user comes first, so it survives truncation. "at least" qualifies
  /// only the counts taken from the timeline.
  String get summary => summaryWith();

  /// [summary], leaving out the tool calls' breakdown by kind unless
  /// [toolKinds], for a line that has to fit a narrow screen.
  String summaryWith({bool toolKinds = true}) {
    final fromTimeline = <String>[
      if (replies > 0) _count(replies, 'reply', 'replies'),
      if (toolCallCount > 0) _toolSummary(toolKinds: toolKinds),
      if (reportedFileChanges > 0)
        _count(reportedFileChanges, 'reported file change'),
    ].join(' · ');
    final parts = <String>[
      if (pendingRequests > 0) '${_count(pendingRequests, 'request')} waiting',
      if (sessionError) '1 error',
      if (fromTimeline.isNotEmpty && partial)
        'at least $fromTimeline'
      else if (fromTimeline.isNotEmpty)
        fromTimeline,
    ];
    return parts.isEmpty ? 'new activity' : parts.join(' · ');
  }

  String _toolSummary({required bool toolKinds}) {
    final buffer = StringBuffer(_count(toolCallCount, 'tool call'));
    if (toolKinds) {
      final kinds = toolCalls.entries.where((entry) => entry.value > 0).toList()
        ..sort((a, b) {
          final byCount = b.value.compareTo(a.value);
          return byCount != 0 ? byCount : a.key.index.compareTo(b.key.index);
        });
      final shown = kinds
          .take(3)
          .map((entry) => '${entry.value} ${_kindLabel(entry.key)}');
      final more = kinds.length > 3 ? ', …' : '';
      buffer.write(' (${shown.join(', ')}$more)');
    }
    if (failedToolCalls > 0) buffer.write(', $failedToolCalls failed');
    return buffer.toString();
  }

  @override
  bool operator ==(Object other) =>
      other is AcpUnreadDigest &&
      replies == other.replies &&
      mapEquals(toolCalls, other.toolCalls) &&
      failedToolCalls == other.failedToolCalls &&
      reportedFileChanges == other.reportedFileChanges &&
      pendingRequests == other.pendingRequests &&
      sessionError == other.sessionError &&
      partial == other.partial;

  @override
  int get hashCode => Object.hash(
    replies,
    Object.hashAllUnordered(
      toolCalls.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
    failedToolCalls,
    reportedFileChanges,
    pendingRequests,
    sessionError,
    partial,
  );
}

/// Where to draw the unread divider, and what to say about what is below it.
@immutable
final class AcpUnreadState {
  /// Creates an unread state.
  const AcpUnreadState({
    required this.dividerEntryIndex,
    required this.earlierHistoryUnavailable,
    required this.digest,
  });

  /// Index of the top-level presentation entry the divider sits above, or
  /// `null` when only state changed (a new request or error) and there is
  /// no row to mark.
  final int? dividerEntryIndex;

  /// Locates the live divider in a view that may include earlier pages.
  /// Restoring a launch can rename a summary or nest it under its parent.
  int? dividerIndexIn(
    List<AcpTimelineEntry>? live,
    List<AcpTimelineEntry> shown,
  ) {
    final index = dividerEntryIndex;
    if (index == null || identical(live, shown)) return index;
    final target = live?.elementAtOrNull(index);
    if (target == null) return null;
    final match = shown.indexWhere((entry) => entry.id == target.id);
    if (match >= 0) return match;
    if (target is AcpSubagentTranscriptEntry) {
      for (final (i, entry) in shown.indexed) {
        if (entry is! AcpSubagentTranscriptEntry) continue;
        if (entry.launchToolCallId == target.launchToolCallId ||
            acpSubagents(entry.entries).any(
              (child) => child.launchToolCallId == target.launchToolCallId,
            )) {
          return i;
        }
      }
    }
    return null;
  }

  /// Whether the last seen entry is no longer loaded, so the divider marks
  /// the start of the loaded history rather than where the user left off.
  final bool earlierHistoryUnavailable;

  /// What arrived since the user left, or `null` when a rebuilt timeline
  /// cannot tell.
  final AcpUnreadDigest? digest;

  @override
  bool operator ==(Object other) =>
      other is AcpUnreadState &&
      dividerEntryIndex == other.dividerEntryIndex &&
      earlierHistoryUnavailable == other.earlierHistoryUnavailable &&
      digest == other.digest;

  @override
  int get hashCode =>
      Object.hash(dividerEntryIndex, earlierHistoryUnavailable, digest);
}

/// Compares [timeline] with where the user left it.
///
/// - Same timeline as the marker: everything after the last seen entry is
///   unread. If entries after it have since been trimmed away, everything
///   loaded is unread, the divider says earlier history is not available,
///   and the timeline counts are minimums.
/// - Rebuilt timeline (a reload replayed it afresh): the last seen entry is
///   looked up with [AcpLastSeenMarker.relocateIn]. If it cannot be found,
///   the divider falls back to "earlier history not available" at the top
///   with no digest, because what changed is unknown. When only the end of
///   the conversation was sent because so much came since, all of it is unread
///   and the counts are minimums.
///
/// Tool calls that were running when the user left and have since finished
/// or failed count too, even though they sit above the divider.
///
/// A new request or session error gets a digest even with no timeline row
/// to mark, including while the timeline is empty, such as during a reload.
///
/// Returns `null` when there is no marker or nothing changed. [entries] is
/// the presentation mapping of [timeline]; [pendingRequestIds] identifies the
/// requests waiting now.
AcpUnreadState? computeAcpUnreadState({
  required AcpLastSeenMarker? marker,
  required d.AcpTimeline timeline,
  required List<AcpTimelineEntry> entries,
  Set<String> pendingRequestIds = const <String>{},
  int? sessionErrorFingerprint,
}) {
  if (marker == null) return null;
  final newError = _isNewError(marker, sessionErrorFingerprint);
  // Requests and errors can arrive with no timeline row to mark; they are
  // still worth a digest.
  final stateOnly = _hasNewRequest(marker, pendingRequestIds) || newError
      ? AcpUnreadState(
          dividerEntryIndex: null,
          earlierHistoryUnavailable: false,
          digest: AcpUnreadDigest(
            pendingRequests: pendingRequestIds.length,
            sessionError: newError,
          ),
        )
      : null;
  final domainEntries = timeline.entries;
  if (domainEntries.isEmpty || entries.isEmpty) return stateOnly;

  int? anchor;
  var trimmed = false;
  var onlyEnd = false;
  final sameSource = identical(marker.source, timeline.source);
  if (sameSource) {
    anchor = marker.order;
    // Losing only the last seen entry itself loses nothing unread.
    trimmed = domainEntries.first.order > marker.order + 1;
  } else {
    anchor = marker.relocateIn(domainEntries);
    if (anchor == null &&
        timeline.endOf.contains((marker.source, marker.rewinds))) {
      // So much came since that the end of it is all that was sent.
      anchor = domainEntries.first.order - 1;
      onlyEnd = true;
    }
  }
  if (anchor == null) {
    // What changed in the timeline is unknown, but a request or error known
    // from the session state still deserves its digest.
    return AcpUnreadState(
      dividerEntryIndex: 0,
      earlierHistoryUnavailable: true,
      digest: stateOnly?.digest,
    );
  }

  final newIds = <String>{};
  final newPositions = <String>{};
  final finishedIds = <String>{};
  for (final entry in domainEntries) {
    // Our own answers can position a subagent summary, but only incoming
    // activity should mark that summary unread.
    if (entry.order > anchor) {
      final id = acpPresentationEntryId(entry);
      newPositions.add(id);
      if (entry is! d.AcpQuestionResponseEntry) newIds.add(id);
      continue;
    }
    // A message that kept streaming is unread from its start. In a rebuilt
    // timeline only the relocated last seen entry can be compared.
    final seenOrder = sameSource
        ? entry.order
        : (entry.order == anchor ? marker.order : null);
    if (_bodyChanged(marker, seenOrder, entry)) {
      newIds.add(acpPresentationEntryId(entry));
    } else if (entry case d.AcpToolCallEntry(:final toolCallId, :final status)
        when _isTerminal(status) &&
            marker.runningToolIds.contains(toolCallId)) {
      finishedIds.add(acpPresentationEntryId(entry));
    }
  }
  if (newIds.isEmpty && finishedIds.isEmpty) return stateOnly;

  final counter = _DigestCounter(newIds: newIds, finishedIds: finishedIds);
  int? firstNew;
  int? firstUpdatedSubagent;
  int? firstFinished;
  for (var index = 0; index < entries.length; index++) {
    final entry = entries[index];
    final (isNew, isFinished) = counter.visitTopLevel(entry);
    if (isNew) {
      // New work inside a previously seen summary can be far above where
      // the reader left. Prefer a new top-level row, even if the summary's
      // first message kept streaming while the reader was away.
      if (entry is AcpSubagentTranscriptEntry &&
          !newPositions.contains(entry.anchorEntryId)) {
        firstUpdatedSubagent ??= index;
      } else {
        firstNew ??= index;
      }
    }
    if (isFinished) firstFinished ??= index;
  }
  final dividerIndex = firstNew ?? firstUpdatedSubagent ?? firstFinished;
  if (dividerIndex == null) return stateOnly;
  return AcpUnreadState(
    dividerEntryIndex: dividerIndex,
    earlierHistoryUnavailable: trimmed,
    digest: AcpUnreadDigest(
      replies: counter.replies,
      toolCalls: Map<AcpToolKind, int>.unmodifiable(counter.toolCalls),
      failedToolCalls: counter.failedTools,
      reportedFileChanges: counter.changedPaths.length,
      pendingRequests: pendingRequestIds.length,
      sessionError: newError,
      partial: trimmed || onlyEnd,
    ),
  );
}

bool _hasNewRequest(AcpLastSeenMarker marker, Set<String> pendingRequestIds) =>
    pendingRequestIds.any((id) => !marker.pendingRequestIds.contains(id));

bool _isNewError(AcpLastSeenMarker marker, int? sessionErrorFingerprint) =>
    sessionErrorFingerprint != null &&
    sessionErrorFingerprint != marker.sessionErrorFingerprint;

final class _DigestCounter {
  _DigestCounter({required this.newIds, required this.finishedIds});

  final Set<String> newIds;
  final Set<String> finishedIds;
  int replies = 0;
  final Map<AcpToolKind, int> toolCalls = <AcpToolKind, int>{};
  final Set<String> changedPaths = <String>{};
  int failedTools = 0;
  var _repliedThisTurn = false;

  /// Counts top-level [entry]; returns whether it, or anything nested in it,
  /// is new or a tool call that finished while the user was away.
  (bool, bool) visitTopLevel(AcpTimelineEntry entry) {
    switch (entry) {
      case AcpUserPromptEntry():
        _repliedThisTurn = false;
        return (newIds.contains(entry.id), false);
      case AcpAssistantMessageEntry(:final markdown, :final audio):
        final isNew = newIds.contains(entry.id);
        if (isNew &&
            !_repliedThisTurn &&
            (markdown.trim().isNotEmpty || audio.isNotEmpty)) {
          replies++;
          _repliedThisTurn = true;
        }
        return (isNew, false);
      case AcpSubagentTranscriptEntry(allEntries: final entries):
        var anyNew = false;
        var anyFinished = false;
        for (final child in entries) {
          final (isNew, isFinished) = _visitNested(child);
          anyNew = anyNew || isNew;
          anyFinished = anyFinished || isFinished;
        }
        return (anyNew, anyFinished);
      case AcpQuestionResponseEntry() ||
          AcpToolCallEntry() ||
          AcpThoughtEntry() ||
          AcpPlanEntry() ||
          AcpUsageEntry() ||
          AcpStatusEntry() ||
          AcpModelChangeEntry() ||
          AcpInlineTerminalEntry():
        return _visitNested(entry);
    }
  }

  /// Counts a tool call or reasoning entry, top-level or nested in a
  /// subagent transcript; nested messages are not turns.
  (bool, bool) _visitNested(AcpTimelineEntry entry) {
    if (entry case AcpSubagentTranscriptEntry()) return visitTopLevel(entry);
    final isNew = newIds.contains(entry.id);
    final isFinished = finishedIds.contains(entry.id);
    if (entry case AcpToolCallEntry(:final toolCall) when isNew || isFinished) {
      toolCalls.update(toolCall.kind, (n) => n + 1, ifAbsent: () => 1);
      switch (toolCall.status) {
        case AcpToolStatus.failed:
          failedTools++;
        case AcpToolStatus.completed:
          for (final diff in toolCall.diffs) {
            // The path of a diff for several files says only how many.
            if (diff.changes.length > 1) {
              changedPaths.addAll(diff.changes.map((change) => change.path));
            } else {
              changedPaths.add(diff.path);
            }
          }
        case AcpToolStatus.pending ||
            AcpToolStatus.running ||
            AcpToolStatus.paused ||
            AcpToolStatus.cancelled:
          break;
      }
    }
    return (isNew, isFinished);
  }
}

const String _toolKind = 'tool';

String _activityKey(d.AcpActivityRecord entry) =>
    '${entry.kind}:${entry.scope?.length ?? -1}:${entry.scope ?? ''}${entry.id}';

String _kindOf(d.AcpTimelineEntry entry) => switch (entry) {
  d.AcpActivityRecord() => 'activity',
  d.AcpQuestionResponseEntry() => 'response',
  d.AcpModelChangeEntry() => 'model-change',
  d.AcpToolCallEntry() => _toolKind,
  d.AcpMessageEntry(:final role) => role.name,
};

bool _isTerminal(d.AcpToolStatus? status) =>
    status == d.AcpToolStatus.completed ||
    status == d.AcpToolStatus.failed ||
    status == d.AcpToolStatus.cancelled;

String _leadingText(d.AcpTimelineEntry entry, int maxChars) {
  if (entry is! d.AcpMessageEntry || maxChars <= 0) return '';
  final buffer = StringBuffer();
  for (final block in entry.content) {
    if (block is! AcpTextContent) continue;
    buffer.write(block.text);
    if (buffer.length >= maxChars) break;
  }
  final text = buffer.toString();
  return text.length <= maxChars ? text : text.substring(0, maxChars);
}

String _kindLabel(AcpToolKind kind) => switch (kind) {
  AcpToolKind.read => 'read',
  AcpToolKind.edit => 'edit',
  AcpToolKind.delete => 'delete',
  AcpToolKind.move => 'move',
  AcpToolKind.search => 'search',
  AcpToolKind.execute => 'run',
  AcpToolKind.fetch => 'fetch',
  AcpToolKind.think => 'think',
  AcpToolKind.switchMode => 'mode',
  AcpToolKind.other => 'other',
};

String _count(int value, String singular, [String? plural]) =>
    '$value ${value == 1 ? singular : (plural ?? '${singular}s')}';
