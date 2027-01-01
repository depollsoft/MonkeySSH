/// Maps the domain-layer ACP session state onto the presentation-layer
/// timeline view models consumed by [AcpMessageThread].
///
/// The mapper is a pure, bounded function of a single [d.AcpSessionState]
/// snapshot. It never performs I/O, never mutates its input, and never
/// persists or logs transcript content: every byte it produces already lives
/// in the in-memory domain timeline. Ordering of user content, streamed
/// Markdown chunks, thoughts, tool calls (with their locations and diffs),
/// plans, usage, and status is preserved exactly as the domain timeline
/// reports it.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../domain/models/acp_active_model.dart';
import '../../domain/models/acp_attachment.dart';
import '../../domain/models/acp_background_work.dart' as d;
import '../../domain/models/acp_content.dart' as d;
import '../../domain/models/acp_handoff.dart';
import '../../domain/models/acp_protocol.dart' as d;
import '../../domain/models/acp_session_state.dart' as d;
import '../../domain/models/acp_timeline.dart' as d;
import '../../domain/models/acp_tool_meta.dart';
import '../../domain/models/acp_updates.dart' as d;
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/services/acp_copilot_event_bridge.dart'
    show kAcpCopilotTaskSessionPrefix;
import '../../domain/services/remote_file_service.dart'
    show joinRemotePath, normalizeSftpAbsolutePath, resolveRequestedSftpPath;
import '../screens/sftp_browser_logic.dart'
    show isPreviewableImageFileName, isSvgFileName;
import '../widgets/syntax_highlight_language.dart';
import 'acp_subagent_presentation.dart';
import 'acp_timeline.dart';
import 'acp_tool_presentation_mapper.dart';

/// Maximum characters of formatted tool input/output surfaced by the mapper.
const int kAcpMapperMaxToolTextChars = 16 * 1024;

/// Maximum characters of a change that are shown per side before the diff
/// widget's own bounding takes over.
const int kAcpMapperMaxDiffSourceChars = 128 * 1024;

/// How often two texts have been compared, to count or to show their lines.
@visibleForTesting
int debugAcpDiffComparisons = 0;

/// How many characters were compared to find which long line replaced another.
@visibleForTesting
int debugAcpPairComparisons = 0;

/// What a diff says in place of a change that was too large to compare or keep.
const String kAcpDiffLeftOutNotice = 'This change is too large to show here.';

/// What a diff says after a change that it shows only a part of.
const String kAcpDiffCutNotice = 'Not all of this change is shown.';

/// Maximum characters of an embedded text resource kept for in-app viewing.
const int kAcpMapperMaxResourceTextChars = 64 * 1024;

/// Most session links one tool call renders.
const int _maxSessionLinks = 8;

final Expando<List<AcpTimelineEntry>> _sharedTimelineMappings =
    Expando<List<AcpTimelineEntry>>('ACP presentation timeline');
final Expando<_CachedTimelinePreview> _sharedTimelinePreviews =
    Expando<_CachedTimelinePreview>('ACP connection preview');

/// The conversation carried by a handoff note, keyed by the pending context
/// or the prompt that delivered it.
final Expando<List<AcpTimelineEntry>> _sharedHandoffTranscripts =
    Expando<List<AcpTimelineEntry>>('ACP handoff transcript');
final Expando<_CachedMappedEntry> _sharedStableEntryMappings =
    Expando<_CachedMappedEntry>('ACP stable timeline entry');
final Expando<_CachedMappedEntry> _sharedStreamingEntryMappings =
    Expando<_CachedMappedEntry>('ACP streaming timeline entry');
final Expando<_CachedMappedEntry> _sharedBackgroundEntryMappings =
    Expando<_CachedMappedEntry>('ACP background command entry');
final Expando<_CachedMappedEntry> _sharedWatchEntryMappings =
    Expando<_CachedMappedEntry>('ACP background watch entry');

// The builder reuses tool-content and image objects across successive entry
// snapshots (status updates, appended chunks), so expensive per-object work
// is memoised by identity rather than redone for every new entry object.
final Expando<String> _sharedUnifiedDiffs = Expando<String>('ACP unified diff');
final Expando<({int added, int removed})> _sharedDiffLineCounts =
    Expando<({int added, int removed})>('ACP diff line counts');
final Expando<AcpImageContent> _sharedMappedImages = Expando<AcpImageContent>(
  'ACP presentation image',
);
final Expando<({String? text, bool isStructured})> _sharedFormattedInputs =
    Expando('ACP formatted tool input');
final Expando<({String? text, bool isStructured})> _sharedFormattedOutputs =
    Expando('ACP formatted tool output');
final Expando<AcpUserPromptEntry> _sharedIncomingChildPrompts =
    Expando<AcpUserPromptEntry>('ACP incoming child prompt');
final Expando<Map<String, AcpUserPromptEntry>> _sharedFallbackSubagentPrompts =
    Expando<Map<String, AcpUserPromptEntry>>('ACP fallback subagent prompt');

final class _CachedMappedEntry {
  const _CachedMappedEntry(this.value, {this.sessionCwd});

  final AcpTimelineEntry? value;
  final String? sessionCwd;
}

final class _CachedTimelinePreview {
  const _CachedTimelinePreview(this.value);

  final String? value;
}

/// Memoizes one immutable session-to-presentation mapping.
///
/// Theme changes, navigation, and parent mux rebuilds commonly rebuild the
/// chat with the identical session object. Reusing this result avoids walking
/// the full transcript and rebuilding old image payloads again.
class AcpTimelineMapperCache {
  /// Creates a timeline mapper cache.
  AcpTimelineMapperCache();
  d.AcpSessionState? _session;
  List<AcpTimelineEntry>? _entries;

  /// Returns the cached mapping when [state] is the same immutable snapshot.
  List<AcpTimelineEntry> map(d.AcpSessionState state) {
    if (identical(state, _session)) {
      return _entries!;
    }
    final shared = _sharedTimelineMappings[state];
    if (shared != null) {
      _session = state;
      _entries = shared;
      return shared;
    }
    final entries = mapAcpSessionTimeline(state);
    _sharedTimelineMappings[state] = entries;
    _session = state;
    _entries = entries;
    return entries;
  }

  /// Returns a cached bounded connection preview for [state].
  String? preview(d.AcpSessionState state) {
    final cached = _sharedTimelinePreviews[state];
    if (cached != null) {
      return cached.value;
    }
    final value = buildAcpConversationPreview(map(state));
    _sharedTimelinePreviews[state] = _CachedTimelinePreview(value);
    return value;
  }

  /// Drops the retained local snapshot and mapped entries.
  void clear() {
    _session = null;
    _entries = null;
  }
}

/// Builds a bounded plain-text preview for Hosts/Connections cards.
final _previewMarkdownImagePattern = RegExp(r'!\[[^\]]*\]\([^)]+\)');
final _previewWhitespacePattern = RegExp(r'\s+');

/// Summarizes the most recent timeline entries into a compact preview string
/// for window switchers and attention cards.
String? buildAcpConversationPreview(
  List<AcpTimelineEntry> entries, {
  int maxLines = 8,
  int maxChars = 900,
}) {
  final lines = <String>[];

  String clean(String value) {
    const scanLimit = 4096;
    final sample = value.length <= scanLimit
        ? value
        : value.substring(0, scanLimit);
    return sample
        .replaceAll(_previewMarkdownImagePattern, '[image]')
        .replaceAll(_previewWhitespacePattern, ' ')
        .trim();
  }

  void collectNewestFirst(List<AcpTimelineEntry> source, {String prefix = ''}) {
    for (var index = source.length - 1; index >= 0; index--) {
      if (lines.length >= maxLines) return;
      final entry = source[index];
      if (entry is AcpSubagentTranscriptEntry) {
        final name = switch (entry.owner) {
          AcpStatusEntry(:final message) when message != 'Subagent' => message,
          _ => null,
        };
        collectNewestFirst(
          entry.entries,
          prefix: name == null ? 'Subagent · ' : '$name · ',
        );
        if (entry.owner case final owner?) {
          collectNewestFirst([owner], prefix: prefix);
        }
        continue;
      }
      final line = switch (entry) {
        AcpUserPromptEntry() =>
          'You: ${clean(entry.parts.whereType<AcpTextPart>().map((part) => part.text).join(' '))}',
        AcpAssistantMessageEntry()
            when entry.audio.isNotEmpty || entry.mcpUiAttachments.isNotEmpty =>
          'Agent: ${[clean(entry.markdown), if (entry.audio.isNotEmpty) '[audio]', for (final app in entry.mcpUiAttachments) '[${app.title}]'].where((part) => part.isNotEmpty).join(' ')}',
        AcpAssistantMessageEntry() => 'Agent: ${clean(entry.markdown)}',
        AcpToolCallEntry() =>
          '${entry.isSubagent ? 'Subagent' : 'Tool'}: '
              '${entry.toolCall.title} · ${entry.toolCall.status.name}',
        AcpPlanEntry() =>
          entry.plan.markdown != null
              ? 'Plan: ${clean(entry.plan.markdown!)}'
              : entry.plan.isFileReference
              ? 'Plan file: ${clean(entry.plan.path ?? entry.plan.uri!)}'
              : 'Plan: ${entry.plan.completedCount}/${entry.plan.totalCount}',
        // Keep form values in the chat, out of connection previews.
        AcpQuestionResponseEntry() ||
        AcpUsageEntry() ||
        AcpThoughtEntry() ||
        AcpModelChangeEntry() => '',
        AcpStatusEntry() => clean(entry.message),
        AcpInlineTerminalEntry(:final command) =>
          'Terminal: ${entry.prefix}${clean(command)}',
        AcpSubagentTranscriptEntry() => '',
      };
      if (line.isNotEmpty) {
        lines.add('$prefix${_bound(line, 240)}');
      }
    }
  }

  collectNewestFirst(entries);
  if (lines.isEmpty) return null;
  return _bound(lines.reversed.join('\n'), maxChars);
}

/// The [AcpTimelineEntry.id] the mapper gives the presentation entry for
/// domain [entry], so callers can relate rendered rows to domain entries.
String acpPresentationEntryId(d.AcpTimelineEntry entry) => switch (entry) {
  d.AcpActivityRecord(:final order) => 'activity-$order',
  d.AcpQuestionResponseEntry(:final order) => 'response-$order',
  d.AcpModelChangeEntry(:final order) => 'model-change-$order',
  d.AcpMessageEntry() when entry.isLocalPrompt => entry.messageId!,
  d.AcpMessageEntry(:final order) => 'msg-$order',
  d.AcpToolCallEntry(:final toolCallId) => 'tool-$toolCallId',
};

/// Maps [state] into an ordered list of presentation timeline entries.
///
/// A chat handed off from another agent opens with the conversation it took
/// over. The returned list then holds: the conversation timeline (user prompts,
/// assistant Markdown, thoughts, and tool calls in first-seen order), followed
/// by the latest plan, the latest usage, and finally any terminal status or
/// error surfaced for the turn. Waiting prompts appear below those rows.
List<AcpTimelineEntry> mapAcpSessionTimeline(d.AcpSessionState state) {
  final entries = <AcpTimelineEntry>[];
  final domainEntries = state.timeline.entries;
  final streamingTailOrder = _streamingTailOrder(state, domainEntries);

  final announced = <String, Map<String, Object?>>{};
  final announcedRecords = <String, d.AcpActivityRecord>{};
  final announcedParentScope = <String, String?>{};
  final messageIds = <({String? scope, String id}), String>{};
  for (final child in domainEntries.whereType<d.AcpActivityRecord>()) {
    if (child.kind == 'message') {
      messageIds[(scope: child.scope, id: child.id)] = acpPresentationEntryId(
        child,
      );
    }
    if (child.kind != 'child') continue;
    announced[child.id] = child.fields;
    announcedRecords[child.id] = child;
    announcedParentScope[child.id] = child.scope;
  }
  final rememberedLabels = state.timeline.childLabels;
  final runtimeResolver = _SubagentRuntimeResolver(
    state,
    announcedRecords: announcedRecords,
    announcedParentScope: announcedParentScope,
  );
  final participants = {
    state.key.acpSessionId: 'Main agent',
    for (final id in {
      ...rememberedLabels.keys,
      ...announced.keys,
      ...state.childStates.keys,
    })
      id: acpSubagentLabel(
        state.childStates[id]?.title ??
            announced[id]?['title'] ??
            rememberedLabels[id]?.title,
        state.childStates[id]?.description ??
            announced[id]?['description'] ??
            rememberedLabels[id]?.description,
      ).name,
  };
  final timelineTerminals = state.timeline.terminals;
  // The earlier chat comes before anything said here, whether its note is
  // still waiting for a prompt or went out with one.
  final handoffDelivery = _handoffDelivery(domainEntries);
  if (handoffDelivery != null) {
    entries.addAll(
      _sharedHandoffTranscripts[handoffDelivery.entry] ??=
          _mapHandoffTranscript(handoffDelivery.handoff, delivered: true),
    );
  } else if (state.pendingHandoffContext case final pending?) {
    entries.addAll(
      _sharedHandoffTranscripts[pending] ??=
          switch (parseAcpHandoffContextBlocks([
            d.AcpTextContent(pending.note),
          ])) {
            final handoff? => _mapHandoffTranscript(handoff, delivered: false),
            null => const <AcpTimelineEntry>[],
          },
    );
  }
  for (final entry in domainEntries) {
    if (entry is d.AcpMessageEntry &&
        entry.role == d.AcpMessageRole.user &&
        !entry.queued) {
      final handoffPrompt = parseAcpHandoffContextBlocks(entry.content);
      if (handoffPrompt != null) {
        final id = acpPresentationEntryId(entry);
        if (!identical(entry, handoffDelivery?.entry)) {
          entries.add(
            AcpStatusEntry(
              id: '$id-handoff',
              parentToolCallId: entry.parentToolCallId,
              message: 'Handed off from ${handoffPrompt.sourceLabel}',
              body: handoffPrompt.contextBody.isEmpty
                  ? null
                  : AcpAssistantMessageEntry(
                      id: '$id-handoff-body',
                      parentToolCallId: entry.parentToolCallId,
                      markdown: handoffPrompt.contextBody,
                    ),
            ),
          );
        }
        final parts = _mapPromptParts(handoffPrompt.userBlocks);
        if (parts.isNotEmpty) {
          entries.add(
            AcpUserPromptEntry(
              id: id,
              parts: parts,
              parentToolCallId: entry.parentToolCallId,
              queued: entry.queued,
              localMessageId: entry.isLocalPrompt ? entry.messageId : null,
              startedAt: entry.startedAt,
            ),
          );
        }
        continue;
      }
    }
    final mapped = switch (entry) {
      d.AcpActivityRecord(kind: 'child') => _mapActivity(
        entry,
        live: state.childStates[entry.id],
        remembered: rememberedLabels[entry.id],
      ),
      d.AcpActivityRecord(kind: 'message') => _mapActivity(
        entry,
        participants: participants,
        announcedParentScope: announcedParentScope,
        rootSessionId: state.key.acpSessionId,
        messageIds: messageIds,
      ),
      d.AcpToolCallEntry()
          when entry.content.any((item) => item is d.AcpToolSessionReference) ||
              (timelineTerminals.isNotEmpty &&
                  (entry.streamedTerminalId != null ||
                      entry.content.any(
                        (item) => item is d.AcpToolTerminal,
                      ))) =>
        _mapToolCall(
          entry,
          sessions:
              entry.content.any((item) => item is d.AcpToolSessionReference)
              ? (
                  root: state.key.acpSessionId,
                  announced: announced,
                  labels: rememberedLabels,
                  live: state.childStates,
                  runtimeFor: runtimeResolver.resolveForChildId,
                )
              : null,
          terminals: timelineTerminals,
          inBackground: state.backgroundWork.commands.containsKey(
            entry.toolCallId,
          ),
          liveWatch: state.backgroundWork.watchForToolCall(entry.toolCallId),
          sessionCwd: state.cwd,
        ),
      _ => _mapTimelineEntryCached(
        entry,
        streaming: entry.order == streamingTailOrder,
        inBackground:
            entry is d.AcpToolCallEntry &&
            state.backgroundWork.commands.containsKey(entry.toolCallId),
        liveWatch: entry is d.AcpToolCallEntry
            ? state.backgroundWork.watchForToolCall(entry.toolCallId)
            : null,
        sessionCwd: entry is d.AcpToolCallEntry ? state.cwd : null,
      ),
    };
    if (mapped != null) entries.add(mapped);
  }

  final nestedConversation = _nestSubagentEntries(
    entries,
    state,
    announcedRecords: announcedRecords,
    runtimeResolver: runtimeResolver,
  );
  entries
    ..clear()
    ..addAll(nestedConversation);

  final plan = _mapPlan(state.plan);
  if (plan != null) {
    entries.add(
      AcpPlanEntry(
        id: 'plan',
        plan: plan,
        updateSequence: state.timeline.legacyPlanUpdateSequence,
      ),
    );
  }

  final usage = _mapUsage(
    state.usage,
    lastTurnUsage: state.lastTurnUsage,
    modelLabel: state.usage != null || state.lastTurnUsage != null
        ? runtimeResolver.rootUsageModelLabel
        : null,
  );
  if (usage != null) {
    entries.add(AcpUsageEntry(id: 'usage', usage: usage));
  }

  entries.addAll(_mapStatuses(state));
  for (final queued in state.timeline.queuedPrompts) {
    final prompt = _mapTimelineEntryCached(queued, streaming: false);
    if (prompt != null) entries.add(prompt);
  }

  return List<AcpTimelineEntry>.unmodifiable(entries);
}

/// Maps the timeline of [state] when it ends before the newest message: the
/// conversation alone, without what describes the chat as it is now, such as
/// its plan, its usage and the state of its connection.
List<AcpTimelineEntry> mapAcpSessionHistory(d.AcpSessionState state) =>
    List.unmodifiable(
      mapAcpSessionTimeline(
        state.copyWith(
          promptStatus: d.AcpPromptStatus.idle,
          backgroundWork: d.AcpBackgroundWork.none,
          liveTools: const {},
          plan: const [],
          clearPendingHandoffContext: true,
        ),
      ).where(
        (entry) => switch (entry) {
          AcpUsageEntry(id: 'usage') => false,
          AcpStatusEntry(:final id) => !id.startsWith('status-'),
          _ => true,
        },
      ),
    );

/// The first prompt of this chat that delivered a handoff note.
({d.AcpMessageEntry entry, AcpParsedHandoffPrompt handoff})? _handoffDelivery(
  List<d.AcpTimelineEntry> entries,
) {
  for (final entry in entries) {
    if (entry is! d.AcpMessageEntry ||
        entry.role != d.AcpMessageRole.user ||
        entry.queued ||
        entry.parentToolCallId != null) {
      continue;
    }
    final handoff = parseAcpHandoffContextBlocks(entry.content);
    if (handoff != null) return (entry: entry, handoff: handoff);
  }
  return null;
}

/// Maps the conversation in [handoff] to rows that read like the chat it came
/// from. Row ids do not depend on [delivered], so sending the note keeps the
/// rows in place. While the note waits, the banner above the composer names
/// the source; once [delivered], a row closing the transcript does.
List<AcpTimelineEntry> _mapHandoffTranscript(
  AcpParsedHandoffPrompt handoff, {
  required bool delivered,
}) {
  final (:items, :omitted) = acpHandoffTranscript(handoff);
  final entries = <AcpTimelineEntry>[
    if (omitted != null)
      AcpStatusEntry(id: 'handoff-omitted', message: 'Earlier chat: $omitted'),
  ];
  var speaker = handoff.sourceLabel;
  for (final (index, item) in items.indexed) {
    final id = 'handoff-$index';
    if (item.command case final command?) {
      entries.add(
        AcpToolCallEntry(
          id: id,
          toolCall: AcpToolCall(
            id: id,
            title: command.command,
            kind: AcpToolKind.execute,
            status: _handoffToolStatus(command.status),
            presentation: AcpCommandToolPresentation(
              command: command.command,
              stdout: command.output.isEmpty ? null : command.output,
              exitCode: command.exitCode,
              exited: true,
            ),
          ),
        ),
      );
      continue;
    }
    if (item.files case final files?) {
      entries.add(
        AcpToolCallEntry(
          id: id,
          toolCall: AcpToolCall(
            id: id,
            title: files.target,
            kind: AcpToolKind.edit,
            status: _handoffToolStatus(files.status),
            // The title is one line; a long list is read in the body.
            presentation: AcpStructuredToolPresentation(
              inputs: [AcpToolField(key: 'files', value: files.target)],
            ),
          ),
        ),
      );
      continue;
    }
    switch (item.kind) {
      case AcpHandoffItemKind.user:
        entries.add(
          AcpUserPromptEntry(id: id, parts: [AcpTextPart(item.body)]),
        );
      case AcpHandoffItemKind.agent:
        // After several handoffs the replies come from different agents.
        if (item.who != speaker) {
          speaker = item.who;
          entries.add(AcpStatusEntry(id: '$id-speaker', message: speaker));
        }
        entries.add(AcpAssistantMessageEntry(id: id, markdown: item.body));
      case AcpHandoffItemKind.command ||
          AcpHandoffItemKind.files ||
          AcpHandoffItemKind.plan ||
          AcpHandoffItemKind.priorContext:
        entries.add(
          AcpStatusEntry(
            id: id,
            message: item.who,
            body: AcpAssistantMessageEntry(id: '$id-body', markdown: item.body),
          ),
        );
    }
  }
  if (delivered) {
    entries.add(
      AcpStatusEntry(
        id: 'handoff-source',
        message: 'Handed off from ${handoff.sourceLabel}',
      ),
    );
  }
  return List<AcpTimelineEntry>.unmodifiable(entries);
}

/// A tool call still open at the handoff ended with its agent. One with no
/// reported status is not known to have succeeded.
AcpToolStatus _handoffToolStatus(String status) => switch (status) {
  'completed' => AcpToolStatus.completed,
  'failed' => AcpToolStatus.failed,
  _ => AcpToolStatus.cancelled,
};

AcpTimelineEntry? _mapTimelineEntryCached(
  d.AcpTimelineEntry entry, {
  required bool streaming,
  bool inBackground = false,
  d.AcpLiveBackgroundWatch? liveWatch,
  String? sessionCwd,
}) {
  if (liveWatch != null && entry is d.AcpToolCallEntry) {
    final cached = _sharedWatchEntryMappings[entry];
    final desiredLabel = _watchStatusLabel(liveWatch.kind);
    if (cached?.sessionCwd == sessionCwd &&
        cached?.value is AcpToolCallEntry &&
        (cached!.value! as AcpToolCallEntry).toolCall.backgroundStatusLabel ==
            desiredLabel) {
      return cached.value;
    }
    final mapped = _mapToolCall(
      entry,
      inBackground: inBackground,
      liveWatch: liveWatch,
      sessionCwd: sessionCwd,
    );
    _sharedWatchEntryMappings[entry] = _CachedMappedEntry(
      mapped,
      sessionCwd: sessionCwd,
    );
    return mapped;
  }
  final mappings = inBackground
      ? _sharedBackgroundEntryMappings
      : streaming
      ? _sharedStreamingEntryMappings
      : _sharedStableEntryMappings;
  final cached = mappings[entry];
  if (cached != null &&
      (entry is! d.AcpToolCallEntry || cached.sessionCwd == sessionCwd)) {
    return cached.value;
  }

  final mapped = switch (entry) {
    d.AcpActivityRecord() => _mapActivity(entry),
    d.AcpQuestionResponseEntry() => AcpQuestionResponseEntry(
      id: acpPresentationEntryId(entry),
      parentToolCallId: entry.parentToolCallId,
      answers: entry.answers,
      sentAt: entry.sentAt,
    ),
    d.AcpModelChangeEntry() => AcpModelChangeEntry(
      id: acpPresentationEntryId(entry),
      previousModelLabel: entry.previousModelLabel,
      modelLabel: entry.modelLabel,
      changedAt: entry.changedAt,
    ),
    d.AcpMessageEntry() => _mapMessage(entry, streaming: streaming),
    d.AcpToolCallEntry() => _mapToolCall(
      entry,
      inBackground: inBackground,
      sessionCwd: sessionCwd,
    ),
  };
  mappings[entry] = _CachedMappedEntry(
    mapped,
    sessionCwd: entry is d.AcpToolCallEntry ? sessionCwd : null,
  );
  return mapped;
}

AcpTimelineEntry? _mapActivity(
  d.AcpActivityRecord record, {
  d.AcpChildActivity? live,
  d.AcpChildLabel? remembered,
  Map<String, String> participants = const {},
  Map<String, String?> announcedParentScope = const {},
  String? rootSessionId,
  Map<({String? scope, String id}), String> messageIds = const {},
}) {
  final id = acpPresentationEntryId(record);
  final parent = record.scope == null ? null : d.acpChildGroup(record.scope!);
  final fields = record.fields;
  if (record.kind == 'plan' || record.kind == 'legacyPlan') {
    final plan = switch (fields['type']) {
      'items' => _mapPlan(d.AcpPlanUpdate.fromJson(fields).entries),
      'markdown' => AcpPlan(
        markdown: _markdownFromContent(record.body.content),
        path: fields['path'] as String?,
        uri: fields['uri'] as String?,
      ),
      'file' => _mapFilePlan(fields),
      _ => null,
    };
    return plan == null
        ? null
        : AcpPlanEntry(
            id: id,
            parentToolCallId: parent,
            plan: plan,
            updateSequence: record.updateSequence,
          );
  }
  if (record.kind == 'child') {
    final label = acpSubagentLabel(
      live?.title ?? fields['title'] ?? remembered?.title,
      live?.description ?? fields['description'] ?? remembered?.description,
    );
    final status = acpSubagentStateLabel(live?.status);
    return AcpStatusEntry(
      id: id,
      parentToolCallId: parent,
      groupId: d.acpChildGroup(record.id),
      subagentStatus: status,
      subagentDescription: label.role,
      message: label.name,
      detail: [status, label.role].nonNulls.join(' · '),
      stop: acpSubagentStop(live),
    );
  }
  if (record.kind == 'message') {
    final scope = record.scope;
    if (scope != null) {
      final senderId = fields['senderSessionId'];
      final recipientId = fields['recipientSessionId'];
      final hasSender = senderId is String && senderId.isNotEmpty;
      final isReplyFromChild =
          hasSender &&
          _isDescendantChild(senderId, scope, announcedParentScope);
      final expectedParent = announcedParentScope[scope] ?? rootSessionId;
      final senderAllowed = !hasSender
          ? recipientId == scope
          : senderId != scope &&
                (senderId == expectedParent || senderId == rootSessionId);
      final recipientAllowed =
          recipientId == scope || (recipientId == null && hasSender);
      if (senderAllowed && recipientAllowed && !isReplyFromChild) {
        final cached = _sharedIncomingChildPrompts[record];
        if (cached != null) return cached;
        final parts = _mapPromptParts(record.body.content);
        if (_hasVisiblePromptParts(parts)) {
          final prompt = AcpUserPromptEntry(
            id: id,
            parentToolCallId: parent,
            parts: parts,
            startedAt: record.body.startedAt,
          );
          _sharedIncomingChildPrompts[record] = prompt;
          return prompt;
        }
      }
    }
  }
  final label = record.kind == 'message'
      ? switch ((
          participants[fields['senderSessionId']],
          participants[fields['recipientSessionId']],
        )) {
          (final String sender, final String recipient) =>
            '$sender → $recipient',
          (final String sender, null) => 'Message from $sender',
          (null, final String recipient) => 'Message to $recipient',
          _ => 'Inter-session message',
        }
      : switch (fields['status']) {
          'completed' => 'Context compacted',
          'failed' => 'Compaction failed',
          'cancelled' => 'Compaction cancelled',
          null || 'in_progress' => 'Compacting context',
          _ => 'Context compaction',
        };
  return AcpStatusEntry(
    id: id,
    parentToolCallId: parent,
    message: label,
    severity: fields['status'] == 'failed'
        ? AcpStatusSeverity.warning
        : AcpStatusSeverity.info,
    body: record.body.content.isEmpty
        ? null
        : _mapMessage(record.body, streaming: false)
              as AcpAssistantMessageEntry?,
    linkedMessage: record.kind == 'message'
        ? _linkedMessage(record, rootSessionId, participants, messageIds)
        : null,
  );
}

/// Finds a message's row in the subagent at its other end. There is none
/// while the agent has not linked the two, once that row left the transcript,
/// or when the other end is the main chat, which is a Back away.
AcpLinkedMessage? _linkedMessage(
  d.AcpActivityRecord record,
  String? rootSessionId,
  Map<String, String> participants,
  Map<({String? scope, String id}), String> messageIds,
) {
  final fields = record.fields;
  final here = record.scope ?? rootSessionId;
  // Each end names the other's copy: a sender the recipient's, and back.
  for (final (session, message) in [
    (fields['recipientSessionId'], fields['recipientMessageId']),
    (fields['senderSessionId'], fields['senderMessageId']),
  ]) {
    if (session is! String || message is! String) continue;
    if (session == here || session == rootSessionId) continue;
    final entryId = messageIds[(scope: session, id: message)];
    if (entryId == null) continue;
    return AcpLinkedMessage(
      groupId: d.acpChildGroup(session),
      entryId: entryId,
      sessionName: participants[session] ?? 'Subagent',
    );
  }
  return null;
}

// A transcript can replay a tool that was running when the session ended.
// Only the live registry confirms work. Use the mapped row for richer titles
// and for legacy agents whose tools belong to a launch call, not a session.
Map<String, AcpSubagentToolActivity> _subagentToolActivity(
  d.AcpSessionState state,
  Iterable<AcpTimelineEntry> flatEntries,
) {
  if (!state.attached ||
      state.status != d.AcpConnectionStatus.ready ||
      state.liveTools.isEmpty) {
    return const {};
  }
  final rows = {
    for (final entry in flatEntries.whereType<AcpToolCallEntry>())
      if (state.liveTools.containsKey(entry.toolCall.id))
        entry.toolCall.id: entry,
  };
  final activity = <String, AcpSubagentToolActivity>{};
  for (final entry in state.liveTools.entries) {
    final live = entry.value;
    final row = rows[entry.key];
    final group =
        row?.parentToolCallId ??
        (live.sessionId == state.key.acpSessionId
            ? null
            : d.acpChildGroup(live.sessionId));
    if (group == null || state.childStates[live.sessionId]?.status == 'idle') {
      continue;
    }
    final running = live.status == 'in_progress';
    final previous = activity[group];
    final keepPrevious = previous != null && (previous.running || !running);
    activity[group] = (
      call: keepPrevious
          ? previous.call
          : row?.toolCall ??
                AcpToolCall(
                  id: entry.key,
                  title: live.title,
                  status: running
                      ? AcpToolStatus.running
                      : AcpToolStatus.pending,
                  startedAt: live.startedAt,
                ),
      additionalCount: previous == null ? 0 : previous.additionalCount + 1,
      running: running || (previous?.running ?? false),
    );
  }
  return activity;
}

/// All windows still known to the session, even if the bounded timeline has
/// dropped the child's last row. Such a window can receive new updates.
List<AcpSubagentTranscriptEntry> acpSessionSubagents(
  d.AcpSessionState session,
  List<AcpTimelineEntry> entries,
) {
  final agents = acpSubagents(entries).toList();
  final retained = {for (final agent in agents) agent.launchToolCallId};
  late final liveActivity = _subagentToolActivity(session, const []);
  late final runtimeResolver = _SubagentRuntimeResolver(session);
  for (final child in session.childStates.entries) {
    final group = d.acpChildGroup(child.key);
    if (retained.contains(group)) continue;
    final remembered = session.timeline.childLabels[child.key];
    final label = acpSubagentLabel(
      child.value.title ?? remembered?.title,
      child.value.description ?? remembered?.description,
    );
    final runtime = runtimeResolver.resolveForChildId(
      child.key,
      fallbackTitle: label.named ? label.name : null,
    );
    agents.add(
      AcpSubagentTranscriptEntry(
        id: 'subagent-$group',
        launchToolCallId: group,
        sessionId: child.key,
        toolActivity: liveActivity[group],
        agentLabel: runtime.agentLabel,
        agentProviderId: runtime.agentProviderId,
        modelLabel: runtime.modelLabel,
        owner: AcpStatusEntry(
          id: 'retained-$group',
          message: label.name,
          subagentStatus: acpSubagentStateLabel(child.value.status),
          subagentDescription: label.role,
          detail: 'The earlier transcript for this subagent has been trimmed.',
          stop: acpSubagentStop(child.value),
        ),
        entries: const [],
      ),
    );
  }
  return agents;
}

String? _groupId(AcpTimelineEntry entry) => switch (entry) {
  AcpToolCallEntry(:final toolCall) => toolCall.id,
  AcpStatusEntry(:final groupId) => groupId,
  _ => null,
};

const _subagentPromptInputKeys = <String>[
  'prompt',
  'task',
  'instructions',
  'brief',
  'message',
];

const _subagentFollowUpToolNames = <String>{
  'sendmessage',
  'send_message',
  'sendinput',
  'send_input',
  'followuptask',
  'followup_task',
  'task_send',
  'write_agent',
};

bool _hasVisiblePromptParts(List<AcpPromptPart> parts) =>
    parts.any((part) => part is! AcpTextPart || part.text.trim().isNotEmpty);

int? _firstConversationOrder(
  List<AcpTimelineEntry> entries,
  Map<String, int> orderByEntryId,
) {
  for (final entry in entries) {
    final order = switch (entry) {
      AcpUserPromptEntry() ||
      AcpQuestionResponseEntry() ||
      AcpAssistantMessageEntry() ||
      AcpThoughtEntry() ||
      AcpToolCallEntry() ||
      AcpInlineTerminalEntry() => orderByEntryId[entry.id],
      AcpSubagentTranscriptEntry() =>
        (entry.owner == null ? null : orderByEntryId[entry.owner!.id]) ??
            _firstConversationOrder(entry.entries, orderByEntryId),
      AcpPlanEntry() ||
      AcpUsageEntry() ||
      AcpStatusEntry() ||
      AcpModelChangeEntry() => null,
    };
    if (order != null) return order;
  }
  return null;
}

String _promptPlainText(List<AcpPromptPart> parts) => parts
    .whereType<AcpTextPart>()
    .map((part) => part.text.trim())
    .where((text) => text.isNotEmpty)
    .join('\n');

bool _hasDuplicatePrompt(
  List<AcpTimelineEntry> entries,
  AcpUserPromptEntry candidate,
) {
  final candidateText = _promptPlainText(candidate.parts);
  for (final entry in entries) {
    if (entry is! AcpUserPromptEntry) continue;
    if (candidateText.isNotEmpty) {
      if (_promptPlainText(entry.parts) == candidateText) return true;
    } else if (entry.parts.length == candidate.parts.length) {
      var equal = true;
      for (var i = 0; i < entry.parts.length; i++) {
        if (entry.parts[i] != candidate.parts[i]) {
          equal = false;
          break;
        }
      }
      if (equal) return true;
    }
  }
  return false;
}

bool _isDescendantChild(
  String candidate,
  String ancestor,
  Map<String, String?> parentScopeByChild,
) {
  var current = parentScopeByChild[candidate];
  for (var depth = 0; depth <= 16 && current != null; depth++) {
    if (current == ancestor) return true;
    current = parentScopeByChild[current];
  }
  return false;
}

bool _isSubagentFollowUpTool(d.AcpToolCallEntry tool) {
  final name = resolveAcpToolName(tool)?.trim().toLowerCase();
  if (name != null && _subagentFollowUpToolNames.contains(name)) return true;
  final title = tool.title?.trim().toLowerCase();
  return title != null && _subagentFollowUpToolNames.contains(title);
}

String? _extractSubagentPromptFromRawInput(
  Object? rawInput, {
  required bool allowPlainString,
}) {
  final map = asToolJsonMap(rawInput);
  if (map != null && map.isNotEmpty) {
    final lowerToActual = <String, String>{};
    for (final key in map.keys) {
      lowerToActual.putIfAbsent(key.toLowerCase(), () => key);
    }
    for (final key in _subagentPromptInputKeys) {
      final actualKey = map.containsKey(key) ? key : lowerToActual[key];
      if (actualKey == null) continue;
      final value = map[actualKey];
      if (value is String) {
        final trimmed = value.trim();
        if (trimmed.isNotEmpty) return trimmed;
      }
    }
    final itemsKey = map.containsKey('items')
        ? 'items'
        : lowerToActual['items'];
    if (itemsKey != null && map[itemsKey] is List) {
      final buffer = StringBuffer();
      for (final item in map[itemsKey]! as List) {
        final itemMap = asToolJsonMap(item);
        if (itemMap == null) continue;
        final text = itemMap['text'];
        if (text is String && text.trim().isNotEmpty) {
          if (buffer.isNotEmpty) buffer.write('\n');
          buffer.write(text.trim());
        }
      }
      if (buffer.isNotEmpty) return buffer.toString();
    }
    return null;
  }
  if (allowPlainString && rawInput is String) {
    final trimmed = rawInput.trim();
    if (trimmed.isNotEmpty &&
        !((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
            (trimmed.startsWith('[') && trimmed.endsWith(']')))) {
      return trimmed;
    }
  }
  return null;
}

final class _SubagentPromptResolver {
  _SubagentPromptResolver(
    this._domainEntries,
    this._announcedRecords, {
    required String rootSessionId,
  }) : _rootSessionId = rootSessionId;

  final List<d.AcpTimelineEntry> _domainEntries;
  final Map<String, d.AcpActivityRecord> _announcedRecords;
  final String _rootSessionId;

  ({
    Map<String, d.AcpToolCallEntry> toolsById,
    Map<String, List<d.AcpToolCallEntry>> toolsBySessionRef,
    Map<String, List<d.AcpActivityRecord>> messagesByRecipient,
    Map<String, int> orderByEntryId,
  })?
  _index;

  ({
    Map<String, d.AcpToolCallEntry> toolsById,
    Map<String, List<d.AcpToolCallEntry>> toolsBySessionRef,
    Map<String, List<d.AcpActivityRecord>> messagesByRecipient,
    Map<String, int> orderByEntryId,
  })
  _ensureIndex() {
    final existing = _index;
    if (existing != null) return existing;
    final toolsById = <String, d.AcpToolCallEntry>{};
    final toolsBySessionRef = <String, List<d.AcpToolCallEntry>>{};
    final messagesByRecipient = <String, List<d.AcpActivityRecord>>{};
    final orderByEntryId = <String, int>{};
    for (final entry in _domainEntries) {
      orderByEntryId[acpPresentationEntryId(entry)] = entry.order;
      switch (entry) {
        case d.AcpToolCallEntry():
          toolsById[entry.toolCallId] = entry;
          for (final item in entry.content) {
            if (item case d.AcpToolSessionReference(:final sessionId)
                when sessionId.isNotEmpty) {
              toolsBySessionRef.putIfAbsent(sessionId, () => []).add(entry);
            }
          }
        case d.AcpActivityRecord(kind: 'message'):
          final recipient = entry.fields['recipientSessionId'];
          if (recipient is String && recipient.isNotEmpty) {
            messagesByRecipient.putIfAbsent(recipient, () => []).add(entry);
          }
        default:
          break;
      }
    }
    return _index = (
      toolsById: toolsById,
      toolsBySessionRef: toolsBySessionRef,
      messagesByRecipient: messagesByRecipient,
      orderByEntryId: orderByEntryId,
    );
  }

  AcpUserPromptEntry _remember(
    Object source,
    String group,
    AcpUserPromptEntry prompt,
  ) {
    final cache = _sharedFallbackSubagentPrompts[source] ??=
        <String, AcpUserPromptEntry>{};
    return cache[group] = prompt;
  }

  AcpUserPromptEntry _cachedTextPrompt(
    Object source,
    String group,
    String text,
  ) {
    final cached = _sharedFallbackSubagentPrompts[source]?[group];
    if (cached != null) return cached;
    return _remember(
      source,
      group,
      AcpUserPromptEntry(
        id: 'subagent-prompt-$group',
        parentToolCallId: group,
        parts: [AcpTextPart(text)],
      ),
    );
  }

  AcpUserPromptEntry? resolve({
    required String group,
    required String? childSessionId,
    required String? parentSession,
    required AcpTimelineEntry? owner,
    required List<AcpTimelineEntry> entries,
  }) {
    final candidate =
        _resolveLaunchCandidate(
          group: group,
          childSessionId: childSessionId,
          parentSession: parentSession,
          owner: owner,
        ) ??
        _resolveOutgoingMessageCandidate(
          group: group,
          childSessionId: childSessionId,
          parentSession: parentSession,
          entries: entries,
        );
    if (candidate == null || _hasDuplicatePrompt(entries, candidate)) {
      return null;
    }
    return candidate;
  }

  AcpUserPromptEntry? _resolveLaunchCandidate({
    required String group,
    required String? childSessionId,
    required String? parentSession,
    required AcpTimelineEntry? owner,
  }) {
    if (childSessionId != null) {
      final record = _announcedRecords[childSessionId];
      final direct = record?.fields['prompt'];
      if (record != null && direct is String && direct.trim().isNotEmpty) {
        return _cachedTextPrompt(record, group, direct.trim());
      }
    }

    final index = _ensureIndex();

    if (owner is AcpToolCallEntry) {
      final tool = index.toolsById[owner.toolCall.id];
      if (tool != null) {
        final prompt = _extractSubagentPromptFromRawInput(
          tool.rawInput,
          allowPlainString: true,
        );
        if (prompt != null) {
          return _cachedTextPrompt(tool, group, prompt);
        }
      }
    }

    if (childSessionId != null &&
        childSessionId.startsWith(kAcpCopilotTaskSessionPrefix)) {
      final rawToolId = childSessionId.substring(
        kAcpCopilotTaskSessionPrefix.length,
      );
      if (rawToolId.isNotEmpty) {
        final tool =
            (parentSession == null
                ? null
                : index.toolsById[d.acpScopedToolId(
                    parentSession,
                    rawToolId,
                  )]) ??
            index.toolsById[rawToolId];
        if (tool != null) {
          final prompt = _extractSubagentPromptFromRawInput(
            tool.rawInput,
            allowPlainString: true,
          );
          if (prompt != null) {
            return _cachedTextPrompt(tool, group, prompt);
          }
        }
      }
    }

    if (childSessionId != null) {
      final candidates = index.toolsBySessionRef[childSessionId];
      if (candidates != null) {
        for (final tool in candidates) {
          if (d.acpChildSessionId(tool.parentToolCallId) != parentSession) {
            continue;
          }
          if (_isSubagentFollowUpTool(tool)) continue;
          final prompt = _extractSubagentPromptFromRawInput(
            tool.rawInput,
            allowPlainString: false,
          );
          if (prompt != null) {
            return _cachedTextPrompt(tool, group, prompt);
          }
        }
      }
    }

    return null;
  }

  AcpUserPromptEntry? _resolveOutgoingMessageCandidate({
    required String group,
    required String? childSessionId,
    required String? parentSession,
    required List<AcpTimelineEntry> entries,
  }) {
    if (childSessionId == null) return null;
    final index = _ensureIndex();
    final outgoing = index.messagesByRecipient[childSessionId];
    if (outgoing == null) return null;
    final firstConversationOrder = _firstConversationOrder(
      entries,
      index.orderByEntryId,
    );
    final expectedSender = parentSession ?? _rootSessionId;
    for (final record in outgoing) {
      if (firstConversationOrder != null &&
          record.order >= firstConversationOrder) {
        break;
      }
      if (record.scope != parentSession) continue;
      final senderId = record.fields['senderSessionId'];
      if (senderId is String &&
          senderId.isNotEmpty &&
          senderId != expectedSender &&
          senderId != _rootSessionId) {
        continue;
      }
      final cached = _sharedFallbackSubagentPrompts[record]?[group];
      if (cached != null) return cached;
      final parts = _mapPromptParts(record.body.content);
      if (_hasVisiblePromptParts(parts)) {
        return _remember(
          record,
          group,
          AcpUserPromptEntry(
            id: 'subagent-prompt-$group',
            parentToolCallId: group,
            parts: parts,
            startedAt: record.body.startedAt,
          ),
        );
      }
    }
    return null;
  }
}

const _subagentModelInputKeys = <String>[
  'modelName',
  'model_name',
  'model',
  'modelId',
  'model_id',
];

const _subagentInheritedModelValues = <String>{'inherit', 'parent'};

typedef _ResolvedSubagentRuntime = ({
  String? agentLabel,
  String? agentProviderId,
  String? modelLabel,
});

String? _nonBlankText(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _extractSubagentModelFromTool(d.AcpToolCallEntry tool) {
  final map = asToolJsonMap(tool.rawInput);
  if (map != null && map.isNotEmpty) {
    final lowerToActual = <String, String>{};
    for (final key in map.keys) {
      lowerToActual.putIfAbsent(key.toLowerCase(), () => key);
    }
    for (final key in _subagentModelInputKeys) {
      final actual = map.containsKey(key)
          ? key
          : lowerToActual[key.toLowerCase()];
      if (actual == null) continue;
      final value = _nonBlankText(map[actual]);
      if (value != null) return value;
    }
  }
  for (final key in _subagentModelInputKeys) {
    final direct = _nonBlankText(tool.meta[key]);
    if (direct != null) return direct;
  }
  for (final MapEntry(:value) in acpProviderToolMetaNamespaces(tool.meta)) {
    for (final key in _subagentModelInputKeys) {
      final nested = _nonBlankText(value[key]);
      if (nested != null) return nested;
    }
  }
  return null;
}

String? _extractHandoffAgentFromTool(d.AcpToolCallEntry tool) {
  final map = asToolJsonMap(tool.rawInput);
  if (map == null || map.isEmpty) return null;
  final toolName = (resolveAcpToolName(tool) ?? tool.title ?? '')
      .trim()
      .toLowerCase();
  final rawAgent = _nonBlankText(map['agent']);
  if (rawAgent == null) return null;
  if (toolName == 'delegate_task' ||
      toolName.endsWith(':delegate_task') ||
      toolName.endsWith('/delegate_task') ||
      acpSubagentAgentDescriptor(rawAgent) != null) {
    return rawAgent;
  }
  return null;
}

AgentDescriptor? _inferHandoffAgentFromTitle(String? title) {
  final trimmed = title?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final sep = trimmed.indexOf('·');
  if (sep > 0) {
    final prefix = trimmed.substring(0, sep).trim();
    final matched = acpSubagentAgentDescriptor(prefix);
    if (matched != null) return matched;
  }
  return acpSubagentAgentDescriptor(trimmed);
}

bool _isSameAgentRuntime(
  _ResolvedSubagentRuntime parent, {
  String? candidateLabel,
  String? candidateProviderId,
}) {
  final parentTool = acpSubagentAgentTool(
    providerId: parent.agentProviderId,
    agentLabel: parent.agentLabel,
  );
  final candidateTool = acpSubagentAgentTool(
    providerId: candidateProviderId,
    agentLabel: candidateLabel,
  );
  if (parentTool != null && candidateTool != null) {
    return parentTool == candidateTool;
  }
  if (candidateProviderId != null &&
      parent.agentProviderId != null &&
      candidateProviderId.toLowerCase() ==
          parent.agentProviderId!.toLowerCase()) {
    return true;
  }
  if (candidateLabel != null &&
      parent.agentLabel != null &&
      candidateLabel.toLowerCase() == parent.agentLabel!.toLowerCase()) {
    return true;
  }
  return false;
}

final class _SubagentRuntimeResolver {
  _SubagentRuntimeResolver(
    this._state, {
    Map<String, d.AcpActivityRecord> announcedRecords = const {},
    Map<String, String?> announcedParentScope = const {},
  }) : _announcedRecords = announcedRecords,
       _announcedParentScope = announcedParentScope;

  final d.AcpSessionState _state;
  final Map<String, d.AcpActivityRecord> _announcedRecords;
  final Map<String, String?> _announcedParentScope;

  ({
    _ResolvedSubagentRuntime root,
    Map<String, String> modelNamesById,
    Map<String, String> modelNamesByLowerId,
  })?
  _rootInfo;

  ({
    Map<String, d.AcpToolCallEntry> toolsById,
    Map<String, List<d.AcpToolCallEntry>> toolsBySessionRef,
  })?
  _toolIndex;

  final Map<String, _ResolvedSubagentRuntime> _resolvedByChildId =
      <String, _ResolvedSubagentRuntime>{};

  String? get rootUsageModelLabel {
    final model = _state.activeModel;
    final active = _nonBlankText(model?.routedModel?.label ?? model?.label);
    if (active != null) return active;
    final root = _ensureRootInfo().root;
    return root.modelLabel;
  }

  static String? _normalizeProviderModelLabel(
    String? providerId,
    String rawId,
    String? resolved,
  ) => normalizeAcpProviderModelLabel(providerId, rawId, resolved);

  ({
    _ResolvedSubagentRuntime root,
    Map<String, String> modelNamesById,
    Map<String, String> modelNamesByLowerId,
  })
  _ensureRootInfo() {
    final cached = _rootInfo;
    if (cached != null) return cached;

    final byId = <String, String>{};
    final byLowerId = <String, String>{};
    void recordModel(String id, String name) {
      final trimmedId = id.trim();
      if (trimmedId.isEmpty) return;
      final display = name.trim().isEmpty ? trimmedId : name.trim();
      byId.putIfAbsent(trimmedId, () => display);
      byLowerId.putIfAbsent(trimmedId.toLowerCase(), () => display);
    }

    String? currentModelLabel;
    d.AcpSelectConfigOption? modelOption;
    for (final option in _state.configOptions) {
      if (option is! d.AcpSelectConfigOption) continue;
      final category = (option.category ?? '').trim().toLowerCase();
      if (category == 'model') {
        modelOption = option;
        break;
      }
      if (modelOption == null && option.id.trim().toLowerCase() == 'model') {
        modelOption = option;
      }
    }
    if (modelOption != null) {
      for (final item in modelOption.options) {
        recordModel(item.value, item.name);
      }
      for (final group in modelOption.groups) {
        for (final item in group.options) {
          recordModel(item.value, item.name);
        }
      }
      final current = modelOption.currentValue.trim();
      if (current.isNotEmpty) {
        currentModelLabel = _normalizeProviderModelLabel(
          _state.key.providerId,
          current,
          byId[current] ?? byLowerId[current.toLowerCase()] ?? current,
        );
      }
    }

    final legacyModels = _state.modelState;
    if (legacyModels != null) {
      for (final model in legacyModels.availableModels) {
        recordModel(model.id, model.name);
      }
      if (currentModelLabel == null) {
        final current = legacyModels.currentModelId.trim();
        if (current.isNotEmpty) {
          currentModelLabel = _normalizeProviderModelLabel(
            _state.key.providerId,
            current,
            byId[current] ?? byLowerId[current.toLowerCase()] ?? current,
          );
        }
      }
    }

    return _rootInfo = (
      root: (
        agentLabel: _nonBlankText(_state.providerLabel),
        agentProviderId: _nonBlankText(_state.key.providerId),
        modelLabel: currentModelLabel,
      ),
      modelNamesById: byId,
      modelNamesByLowerId: byLowerId,
    );
  }

  ({
    Map<String, d.AcpToolCallEntry> toolsById,
    Map<String, List<d.AcpToolCallEntry>> toolsBySessionRef,
  })
  _ensureToolIndex() {
    final cached = _toolIndex;
    if (cached != null) return cached;
    final toolsById = <String, d.AcpToolCallEntry>{};
    final toolsBySessionRef = <String, List<d.AcpToolCallEntry>>{};
    for (final entry in _state.timeline.entries) {
      if (entry is! d.AcpToolCallEntry) continue;
      toolsById[entry.toolCallId] = entry;
      for (final item in entry.content) {
        if (item case d.AcpToolSessionReference(:final sessionId)
            when sessionId.isNotEmpty) {
          toolsBySessionRef.putIfAbsent(sessionId, () => []).add(entry);
        }
      }
    }
    return _toolIndex = (
      toolsById: toolsById,
      toolsBySessionRef: toolsBySessionRef,
    );
  }

  d.AcpToolCallEntry? _findLaunchingTool({
    required String? childSessionId,
    required String? parentSession,
    required AcpTimelineEntry? owner,
  }) {
    final index = _ensureToolIndex();
    if (owner is AcpToolCallEntry) {
      return index.toolsById[owner.toolCall.id];
    }
    if (childSessionId != null &&
        childSessionId.startsWith(kAcpCopilotTaskSessionPrefix)) {
      final rawToolId = childSessionId.substring(
        kAcpCopilotTaskSessionPrefix.length,
      );
      if (rawToolId.isNotEmpty) {
        return (parentSession == null
                ? null
                : index.toolsById[d.acpScopedToolId(
                    parentSession,
                    rawToolId,
                  )]) ??
            index.toolsById[rawToolId];
      }
    }
    if (childSessionId != null) {
      final candidates = index.toolsBySessionRef[childSessionId];
      if (candidates != null) {
        for (final tool in candidates) {
          if (d.acpChildSessionId(tool.parentToolCallId) != parentSession) {
            continue;
          }
          if (_isSubagentFollowUpTool(tool)) continue;
          return tool;
        }
      }
    }
    return null;
  }

  _ResolvedSubagentRuntime resolve({
    required String? childSessionId,
    required String? parentSession,
    required AcpTimelineEntry? owner,
    _ResolvedSubagentRuntime? parentRuntime,
    String? fallbackTitle,
  }) {
    final rootInfo = _ensureRootInfo();
    final effectiveParent = parentRuntime ?? rootInfo.root;
    final rememberedRuntime = childSessionId == null
        ? null
        : _state.timeline.childRuntimes[childSessionId];
    final announcedFields = childSessionId == null
        ? null
        : _announcedRecords[childSessionId]?.fields;

    final explicitAgent =
        rememberedRuntime?.agent ?? _nonBlankText(announcedFields?['agent']);
    final explicitProviderId =
        rememberedRuntime?.providerId ??
        _nonBlankText(announcedFields?['providerId']);
    final explicitModel =
        rememberedRuntime?.model ?? _nonBlankText(announcedFields?['model']);
    final defaultModel =
        rememberedRuntime?.defaultModel ??
        _nonBlankText(announcedFields?['defaultModel']);

    final launchingTool = _findLaunchingTool(
      childSessionId: childSessionId,
      parentSession: parentSession,
      owner: owner,
    );
    final toolModel = launchingTool == null
        ? null
        : _extractSubagentModelFromTool(launchingTool);
    final toolAgentRaw = launchingTool == null
        ? null
        : _extractHandoffAgentFromTool(launchingTool);
    final toolAgentDescriptor = toolAgentRaw == null
        ? null
        : acpSubagentAgentDescriptor(toolAgentRaw);

    final isHandoff =
        childSessionId != null && childSessionId.startsWith('handoff-');
    AgentDescriptor? inferredHandoffDescriptor;
    if (isHandoff && explicitAgent == null && toolAgentRaw == null) {
      final candidateTitle =
          fallbackTitle ??
          switch (owner) {
            AcpStatusEntry(:final message) => message,
            AcpToolCallEntry(:final toolCall) =>
              toolCall.reason ?? toolCall.title,
            _ => null,
          } ??
          _state.childStates[childSessionId]?.title ??
          _nonBlankText(announcedFields?['title']) ??
          _state.timeline.childLabels[childSessionId]?.title;
      inferredHandoffDescriptor = _inferHandoffAgentFromTitle(candidateTitle);
    }

    final namedAgentLabel =
        explicitAgent ??
        toolAgentDescriptor?.identity.label ??
        toolAgentRaw ??
        inferredHandoffDescriptor?.identity.label;
    final namedProviderId =
        explicitProviderId ??
        toolAgentDescriptor?.identity.acpProviderId ??
        inferredHandoffDescriptor?.identity.acpProviderId;

    final isDifferentAgent =
        isHandoff ||
        ((namedAgentLabel != null || namedProviderId != null) &&
            !_isSameAgentRuntime(
              effectiveParent,
              candidateLabel: namedAgentLabel,
              candidateProviderId: namedProviderId,
            ));

    final agentLabel =
        namedAgentLabel ?? (isHandoff ? null : effectiveParent.agentLabel);
    final agentProviderId =
        namedProviderId ??
        (isDifferentAgent
            ? acpSubagentAgentDescriptor(agentLabel)?.identity.acpProviderId
            : effectiveParent.agentProviderId);

    String? normalizeModelValue(String? value) {
      if (value == null) return null;
      return _subagentInheritedModelValues.contains(value.toLowerCase())
          ? null
          : value;
    }

    final rawModel =
        normalizeModelValue(explicitModel) ??
        normalizeModelValue(toolModel) ??
        normalizeModelValue(defaultModel);

    final String? modelLabel;
    if (rawModel != null) {
      modelLabel = isDifferentAgent
          ? rawModel
          : (rootInfo.modelNamesById[rawModel] ??
                rootInfo.modelNamesByLowerId[rawModel.toLowerCase()] ??
                rawModel);
    } else {
      modelLabel = isDifferentAgent ? null : effectiveParent.modelLabel;
    }

    final resolved = (
      agentLabel: agentLabel,
      agentProviderId: agentProviderId,
      modelLabel: modelLabel,
    );
    if (childSessionId != null) {
      _resolvedByChildId[childSessionId] = resolved;
    }
    return resolved;
  }

  _ResolvedSubagentRuntime resolveForChildId(
    String childSessionId, {
    String? fallbackTitle,
    Set<String>? visited,
  }) {
    final cached = _resolvedByChildId[childSessionId];
    if (cached != null) return cached;
    final seen = visited ?? <String>{};
    if (!seen.add(childSessionId)) {
      return _ensureRootInfo().root;
    }
    final parentScope =
        _announcedParentScope[childSessionId] ??
        _state.timeline.childRuntimes[childSessionId]?.parentSessionId;
    final parentRuntime = parentScope == null
        ? _ensureRootInfo().root
        : resolveForChildId(parentScope, visited: seen);
    return resolve(
      childSessionId: childSessionId,
      parentSession: parentScope,
      owner: null,
      parentRuntime: parentRuntime,
      fallbackTitle: fallbackTitle,
    );
  }
}

List<AcpTimelineEntry> _nestSubagentEntries(
  List<AcpTimelineEntry> source,
  d.AcpSessionState state, {
  required Map<String, d.AcpActivityRecord> announcedRecords,
  required _SubagentRuntimeResolver runtimeResolver,
}) {
  final liveActivity = _subagentToolActivity(state, source);
  final promptResolver = _SubagentPromptResolver(
    state.timeline.entries,
    announcedRecords,
    rootSessionId: state.key.acpSessionId,
  );
  final childrenByParent = <String, List<AcpTimelineEntry>>{};
  final topLevel = <AcpTimelineEntry>[];
  for (final entry in source) {
    final parent = entry.parentToolCallId;
    if (parent == null || parent.isEmpty) {
      topLevel.add(entry);
    } else {
      childrenByParent.putIfAbsent(parent, () => []).add(entry);
    }
  }

  AcpTimelineEntry groupEntry(
    AcpTimelineEntry entry,
    int depth,
    String? parentSession,
    _ResolvedSubagentRuntime? parentRuntime,
  ) {
    final group = _groupId(entry);
    if (group == null) return entry;
    final children = depth > 8 ? null : childrenByParent.remove(group);
    final announced =
        entry is AcpStatusEntry ||
        (entry is AcpToolCallEntry && entry.isSubagent);
    if (!announced && (children == null || children.isEmpty)) return entry;
    final childSessionId = d.acpChildSessionId(group);
    final scope = childSessionId ?? parentSession;
    final runtime = runtimeResolver.resolve(
      childSessionId: childSessionId,
      parentSession: parentSession,
      owner: entry,
      parentRuntime: parentRuntime,
    );
    final nestedEntries = [
      for (final child in children ?? const <AcpTimelineEntry>[])
        groupEntry(child, depth + 1, scope, runtime),
    ];
    final initialPrompt = promptResolver.resolve(
      group: group,
      childSessionId: childSessionId,
      parentSession: parentSession,
      owner: entry,
      entries: nestedEntries,
    );
    return AcpSubagentTranscriptEntry(
      id: 'subagent-$group',
      parentToolCallId: entry.parentToolCallId,
      launchToolCallId: group,
      sessionId: scope,
      toolActivity: liveActivity[group],
      agentLabel: runtime.agentLabel,
      agentProviderId: runtime.agentProviderId,
      modelLabel: runtime.modelLabel,
      owner: entry,
      entries: [?initialPrompt, ...nestedEntries],
    );
  }

  final grouped = [
    for (final entry in topLevel) groupEntry(entry, 0, null, null),
  ];
  if (childrenByParent.isEmpty) return grouped;

  // A nested launch may follow its output when history overlaps live
  // updates. Group from the missing outer launches first, so the nested
  // ones can claim all their output. Only cycles or the depth limit can
  // leave groups for the second pass.
  final nested = <String>{
    for (final children in childrenByParent.values)
      for (final child in children)
        if (_groupId(child) case final id?
            when childrenByParent.containsKey(id))
          id,
  };
  // Map iteration follows the first appearance of each group in source.
  final firstUpdates = {
    for (final (index, group) in childrenByParent.entries.indexed)
      group.key: (index: index, id: group.value.first.id),
  };
  final orphans = <String, AcpSubagentTranscriptEntry>{};
  for (final parent in [
    for (final id in childrenByParent.keys)
      if (!nested.contains(id)) id,
    ...nested,
  ]) {
    final orphaned = childrenByParent.remove(parent);
    if (orphaned != null && orphaned.isNotEmpty) {
      final childId = d.acpChildSessionId(parent);
      final child = state.childStates[childId];
      final remembered = childId == null
          ? null
          : state.timeline.childLabels[childId];
      final label = child == null && remembered == null
          ? null
          : acpSubagentLabel(
              child?.title ?? remembered?.title,
              child?.description ?? remembered?.description,
            );
      final status = acpSubagentStateLabel(child?.status);
      final fallbackTitle = label?.named == true ? label?.name : null;
      final runtime = childId != null
          ? runtimeResolver.resolveForChildId(
              childId,
              fallbackTitle: fallbackTitle,
            )
          : runtimeResolver.resolve(
              childSessionId: null,
              parentSession: null,
              owner: null,
              fallbackTitle: fallbackTitle,
            );
      final nestedEntries = [
        for (final child in orphaned) groupEntry(child, 0, childId, runtime),
      ];
      final initialPrompt = promptResolver.resolve(
        group: parent,
        childSessionId: childId,
        parentSession: null,
        owner: null,
        entries: nestedEntries,
      );
      // A nested tool may be the earliest visible part of this group.
      var first = firstUpdates.remove(parent)!;
      for (final agent in acpSubagents(nestedEntries)) {
        final group = agent.launchToolCallId;
        if (childrenByParent.containsKey(group)) continue;
        final update = firstUpdates.remove(group);
        if (update != null && update.index < first.index) first = update;
      }
      orphans[first.id] = AcpSubagentTranscriptEntry(
        id: 'subagent-orphan-$parent',
        launchToolCallId: parent,
        anchorEntryId: first.id,
        sessionId: childId,
        toolActivity: liveActivity[parent],
        agentLabel: runtime.agentLabel,
        agentProviderId: runtime.agentProviderId,
        modelLabel: runtime.modelLabel,
        owner: label == null
            ? null
            : AcpStatusEntry(
                id: 'retained-$parent',
                message: label.name,
                subagentStatus: status,
                subagentDescription: label.role,
                detail: [status, label.role].nonNulls.join(' · '),
                stop: acpSubagentStop(child),
              ),
        entries: [?initialPrompt, ...nestedEntries],
      );
    }
  }

  // Each missing launch gets one row at its first remaining update,
  // leaving newer replies at the bottom of the conversation.
  var nextRoot = 0;
  return [
    for (final entry in source)
      if (entry.parentToolCallId?.isNotEmpty != true)
        grouped[nextRoot++]
      else
        ?orphans.remove(entry.id),
  ];
}

/// Returns the [d.AcpTimelineEntry.order] of the message that should render as

/// still-streaming, or `null` when nothing is streaming.
int? _streamingTailOrder(
  d.AcpSessionState state,
  List<d.AcpTimelineEntry> entries,
) {
  final active =
      state.promptStatus == d.AcpPromptStatus.streaming ||
      state.promptStatus == d.AcpPromptStatus.sending ||
      state.backgroundWork.agentTurn;
  if (!active) {
    return null;
  }
  for (var i = entries.length - 1; i >= 0; i--) {
    final entry = entries[i];
    if (entry is d.AcpMessageEntry &&
        (entry.role == d.AcpMessageRole.agent ||
            entry.role == d.AcpMessageRole.thought)) {
      return entry.order;
    }
  }
  return null;
}

AcpTimelineEntry? _mapMessage(
  d.AcpMessageEntry entry, {
  required bool streaming,
}) {
  final status = streaming
      ? AcpStreamStatus.streaming
      : AcpStreamStatus.complete;
  switch (entry.role) {
    case d.AcpMessageRole.user:
      if (_mapHandoffMessage(entry) case final reported?) return reported;
      final handoffPrompt = entry.queued
          ? null
          : parseAcpHandoffContextBlocks(entry.content);
      final parts = _mapPromptParts(handoffPrompt?.userBlocks ?? entry.content);
      if (parts.isEmpty) {
        return null;
      }
      return AcpUserPromptEntry(
        id: acpPresentationEntryId(entry),
        parts: parts,
        parentToolCallId: entry.parentToolCallId,
        queued: entry.queued,
        localMessageId: entry.isLocalPrompt ? entry.messageId : null,
        startedAt: entry.startedAt,
      );
    case d.AcpMessageRole.agent:
      final entryId = acpPresentationEntryId(entry);
      final userVisibleBlocks = <d.AcpContentBlock>[
        for (final block in entry.content)
          if (_isForUser(block)) block,
      ];
      final mcpUiAttachments = List<McpUiAttachment>.unmodifiable(
        <McpUiAttachment>[
          for (final attachment in extractMcpUiAttachmentsFromContentBlocks(
            userVisibleBlocks,
            ownerId: entryId,
          ))
            if (attachment.isVisibleToUser) attachment,
        ],
      );
      return AcpAssistantMessageEntry(
        id: entryId,
        markdown: _markdownFromContent(entry.content),
        parentToolCallId: entry.parentToolCallId,
        status: status,
        audio: _audioFromContent(entry.content),
        mcpUiAttachments: mcpUiAttachments,
        startedAt: entry.startedAt,
      );
    case d.AcpMessageRole.thought:
      return AcpThoughtEntry(
        id: acpPresentationEntryId(entry),
        markdown: _markdownFromContent(entry.content),
        parentToolCallId: entry.parentToolCallId,
        status: status,
        startedAt: entry.startedAt,
      );
  }
}

/// A handed-off task's result reaches the agent as a message MonkeyMux
/// wrote. The user did not write it, so it reads as the other agent
/// reporting back, with what it said folded away.
AcpStatusEntry? _mapHandoffMessage(d.AcpMessageEntry entry) {
  if (entry.queued) return null;
  final AcpHandoffMessage? message;
  if (entry.content case [d.AcpTextContent(:final text)]) {
    message = acpHandoffMessage(text);
  } else {
    message = null;
  }
  if (message == null) return null;
  final id = acpPresentationEntryId(entry);
  return AcpStatusEntry(
    id: id,
    parentToolCallId: entry.parentToolCallId,
    message: message.detail == null
        ? message.label
        : '${message.label} · ${message.detail}',
    body: message.body.isEmpty
        ? null
        : AcpAssistantMessageEntry(id: '$id-body', markdown: message.body),
  );
}

List<AcpPromptPart> _mapPromptParts(List<d.AcpContentBlock> content) {
  final parts = <AcpPromptPart>[];
  for (final block in content) {
    if (!_isForUser(block)) continue;
    switch (block) {
      case d.AcpTextContent(:final text):
        if (text.isNotEmpty) {
          parts.add(AcpTextPart(text));
        }
      case d.AcpImageContent():
        final image = _mapImage(block);
        if (image != null) {
          parts.add(AcpImagePart(image));
        }
      case d.AcpResourceContent():
        parts.add(AcpResourcePart(_embeddedResourceRef(block)));
      case d.AcpResourceLinkContent():
        parts.add(AcpResourcePart(_resourceLinkRef(block)));
      case d.AcpAudioContent():
        parts.add(AcpAudioPart(_mapAudio(block)));
      case d.AcpUnknownContent():
        break;
    }
  }
  return parts;
}

/// Maps inline audio without decoding it. Payloads whose estimated decoded
/// size exceeds [kAcpAttachmentAudioMaxBytes] are dropped from the clip so the
/// player shows a placeholder and never allocates them.
AcpAudioClip _mapAudio(d.AcpAudioContent block) {
  final data = block.data;
  final size = data.isEmpty ? null : _base64DecodedLength(data);
  return AcpAudioClip(
    data: size != null && size <= kAcpAttachmentAudioMaxBytes ? data : null,
    mimeType: block.mimeType.isEmpty ? null : block.mimeType,
    sizeBytes: size,
  );
}

List<AcpAudioClip> _audioFromContent(List<d.AcpContentBlock> content) {
  final audio = <AcpAudioClip>[
    for (final block in content)
      if (block is d.AcpAudioContent && _isForUser(block)) _mapAudio(block),
  ];
  return audio.isEmpty ? const [] : List.unmodifiable(audio);
}

/// Maps a domain image once per block object. Re-mapping the same block (every
/// streamed chunk re-maps its message) would otherwise build a fresh multi-MB
/// `data:` URI and defeat the widget's identity-based equality.
AcpImageContent? _mapImage(d.AcpImageContent block) {
  final cached = _sharedMappedImages[block];
  if (cached != null) return cached;
  final uri = block.uri;
  var data = block.data;
  var mimeType = block.mimeType.isEmpty ? null : block.mimeType;
  if (data.startsWith('data:')) {
    final separator = data.indexOf(',');
    final header = separator < 0 ? '' : data.substring(5, separator);
    if (header.toLowerCase().endsWith(';base64')) {
      mimeType ??= header.substring(0, header.length - ';base64'.length);
      data = data.substring(separator + 1);
    }
  }
  AcpImageContent? image;
  if (block.latePicture case final picture?
      when picture.decodedSize <= kAcpAttachmentImageDisplayMaxBytes) {
    // The widget waits for it, so the row stays as it is when it comes.
    return _sharedMappedImages[block] = AcpImageContent(
      latePicture: picture,
      uri: uri,
      mimeType: mimeType,
    );
  }
  // Preflight the decoded size from the base64 length before ever decoding, so
  // an oversized payload can never force an unbounded allocation into memory.
  if (data.isNotEmpty &&
      _base64DecodedLength(data) <= kAcpAttachmentImageDisplayMaxBytes) {
    image = AcpImageContent(
      dataUri: 'data:${mimeType ?? 'application/octet-stream'};base64,$data',
      uri: uri,
      mimeType: mimeType,
    );
  } else if (uri != null && uri.isNotEmpty) {
    image = AcpImageContent(uri: uri, mimeType: mimeType);
  }
  if (image != null) _sharedMappedImages[block] = image;
  return image;
}

/// Estimates the number of bytes a base64 [data] string decodes to, without
/// decoding it. Used to bound image decoding before any allocation.
int _base64DecodedLength(String data) {
  final length = data.length;
  if (length < 4) {
    return length == 0 ? 0 : (length * 3) ~/ 4;
  }
  var padding = 0;
  if (data.endsWith('==')) {
    padding = 2;
  } else if (data.endsWith('=')) {
    padding = 1;
  }
  return (length ~/ 4) * 3 - padding;
}

/// Builds Markdown for a domain image, preferring a remote URI and otherwise
/// embedding a bounded `data:` URI so inline image data is not lost when no URI
/// is present. Returns `null` when neither a URI nor bounded data is available.
String? _imageMarkdown(d.AcpImageContent block) {
  final uri = block.uri;
  if (uri != null && uri.isNotEmpty) {
    return '\n\n![image]($uri)';
  }
  final data = block.data;
  if (data.isNotEmpty &&
      _base64DecodedLength(data) <= kAcpAttachmentImageDisplayMaxBytes) {
    final mime = block.mimeType.isEmpty
        ? 'application/octet-stream'
        : block.mimeType;
    return '\n\n![image](data:$mime;base64,$data)';
  }
  return null;
}

String _markdownFromContent(List<d.AcpContentBlock> content) {
  final buffer = StringBuffer();
  for (final block in content) {
    if (!_isForUser(block)) continue;
    switch (block) {
      case d.AcpTextContent(:final text):
        buffer.write(text);
      case d.AcpImageContent():
        final markdown = _imageMarkdown(block);
        if (markdown != null) {
          buffer.write(markdown);
        }
      case d.AcpResourceLinkContent():
        buffer.write('\n\n[${block.title ?? block.name}](${block.uri})');
      case d.AcpResourceContent(:final resource):
        if (!isMcpUiEmbeddedResource(resource)) {
          buffer.write(_embeddedResourceMarkdown(resource));
        }
      case d.AcpAudioContent():
      case d.AcpUnknownContent():
        break;
    }
  }
  return buffer.toString();
}

/// Renders a resource the agent embedded in its reply: text contents as a
/// labelled code block, binary contents as a link to the resource URI.
String _embeddedResourceMarkdown(d.AcpEmbeddedResource resource) {
  final uri = resource.uri;
  final segments = Uri.tryParse(uri)?.pathSegments.where((s) => s.isNotEmpty);
  final label = segments == null || segments.isEmpty ? uri : segments.last;
  if (resource is! d.AcpTextResource) {
    return '\n\n[${_markdownLinkText(label)}](<${uri.replaceAll('>', '%3E')}>)';
  }
  final text = _bound(resource.text, kAcpMapperMaxResourceTextChars);
  final language = detectLanguageFromFilename(label) ?? '';
  final labelFence = _backtickFence(label, minimum: 1);
  final fence = _backtickFence(text, minimum: 3);
  return '\n\n$labelFence$label$labelFence\n$fence$language\n$text\n$fence\n';
}

/// A backtick run longer than any inside [text], so [text] cannot close it.
String _backtickFence(String text, {required int minimum}) {
  var longest = 0;
  for (final match in RegExp('`+').allMatches(text)) {
    longest = match.end - match.start > longest
        ? match.end - match.start
        : longest;
  }
  return '`' * (longest + 1 > minimum ? longest + 1 : minimum);
}

String _markdownLinkText(String text) =>
    text.replaceAllMapped(RegExp(r'[\\\[\]]'), (m) => '\\${m[0]}');

/// Maps a tool call. [inBackground] marks a command confirmed still running
/// after its call completed, and [liveWatch] marks a live monitor, workflow,
/// or scheduled wait.
AcpToolCallEntry _mapToolCall(
  d.AcpToolCallEntry entry, {
  ({
    String root,
    Map<String, Map<String, Object?>> announced,
    Map<String, d.AcpChildLabel> labels,
    Map<String, d.AcpChildActivity> live,
    _ResolvedSubagentRuntime Function(String childId, {String? fallbackTitle})
    runtimeFor,
  })?
  sessions,
  Map<String, d.AcpDisplayTerminal> terminals = const {},
  bool inBackground = false,
  d.AcpLiveBackgroundWatch? liveWatch,
  String? sessionCwd,
}) {
  final childSessionId = d.acpChildSessionId(entry.parentToolCallId);
  final rawMcpUiAttachments = entry.mcpUiAttachments.isNotEmpty
      ? entry.mcpUiAttachments
      : extractMcpUiAttachmentsFromToolCall(
          toolCallId: entry.toolCallId,
          title: entry.title,
          name: entry.name,
          meta: entry.meta,
          content: entry.content,
          rawInput: entry.rawInput,
          rawOutput: entry.rawOutput,
          isCancelled:
              entry.status == d.AcpToolStatus.cancelled ||
              entry.status == d.AcpToolStatus.failed,
        );
  // A dual-mode tool can reach us as an HTML descriptor in ACP and as a
  // native result from the proxy. Show only the server-backed representation.
  final nativeView = rawMcpUiAttachments
      .where(
        (item) => item.isA2ui && item.serverId != null && item.isVisibleToUser,
      )
      .firstOrNull;
  final mcpUiAttachments = List<McpUiAttachment>.unmodifiable(<McpUiAttachment>[
    if (nativeView != null)
      nativeView
    else
      for (final attachment in rawMcpUiAttachments)
        if (attachment.isVisibleToUser) attachment,
  ]);
  final mcpUiUris = <String>{
    for (final attachment in mcpUiAttachments) attachment.resourceUri.trim(),
  };

  final diffs = <AcpDiff>[];
  final leftOutDiffs = <AcpDiff>[];
  final audio = <AcpAudioClip>[];
  final rawOutputForUser =
      entry.imageResults == d.AcpToolImageResults.restricted
      ? null
      : _withoutA2uiMetadata(entry.rawOutput);
  final (images, outputText, trimmedImages, hiddenRawImage) =
      _extractRawToolOutput(rawOutputForUser);
  final outputBlocks = <String>[];
  final resources = <AcpResourceRef>[];
  final resourceImageLinks = <AcpImageContent>[];
  var hasUnpreviewableResourceLink = false;
  final terminalIds = <String>{};
  final displayTerminalsById = <String, AcpDisplayTerminal>{};
  final omittedTerminalIds = <String>{};
  final sessionLinks = <String, AcpSessionLink>{};
  for (final content in entry.content) {
    switch (content) {
      case d.AcpToolDiff(isLeftOut: true, :final path, :final changes):
        leftOutDiffs.addAll([
          if (changes.isEmpty)
            AcpDiff(path: path, unifiedDiff: _leftOutUnifiedDiff(path)),
          for (final change in changes)
            AcpDiff(
              path: change.path,
              unifiedDiff: _leftOutUnifiedDiff(change.path),
              changes: List.unmodifiable([_mapDiffChange(change)]),
            ),
        ]);
      case d.AcpToolDiff():
        if (content.isV2) {
          diffs.addAll(_mapV2ToolDiff(content));
        } else {
          diffs.add(
            AcpDiff.lazy(
              path: content.path,
              computeUnifiedDiff: () =>
                  _sharedUnifiedDiffs[content] ??= _buildUnifiedDiff(
                    path: content.path,
                    oldText: content.oldText,
                    newText: content.newText,
                  ),
              computeLineCounts: () =>
                  _sharedDiffLineCounts[content] ??= countAcpUnifiedDiffLines(
                    oldText: content.oldText,
                    newText: content.newText,
                  ),
              oldText: content.oldText,
              newText: content.newText,
            ),
          );
        }
      case d.AcpToolContentBlock():
        final inner = content.content;
        if (!_isForUser(inner)) continue;
        if (inner is d.AcpTextContent && inner.text.isNotEmpty) {
          outputBlocks.add(inner.text);
        } else if (inner is d.AcpImageContent) {
          final image = _mapImage(inner);
          final hash = inner.latePicture?.hash;
          if (image != null &&
              !images.contains(image) &&
              (hash == null ||
                  !images.any((other) => other.latePicture?.hash == hash))) {
            images.add(image);
          }
        } else if (inner is d.AcpAudioContent) {
          audio.add(_mapAudio(inner));
        } else if (inner is d.AcpResourceLinkContent) {
          if (!mcpUiUris.contains(inner.uri.trim())) {
            resources.add(_resourceLinkRef(inner));
            final imageUri = _resolveLocalImagePreviewUri(
              inner.uri,
              workingDirectory: sessionCwd,
              mimeType: inner.mimeType,
            );
            if (imageUri == null) {
              hasUnpreviewableResourceLink = true;
            } else if (resourceImageLinks.length < 8) {
              final linkedImage = AcpImageContent(
                uri: imageUri,
                mimeType: _isAllowedRasterImageMimeType(inner.mimeType)
                    ? inner.mimeType!.split(';').first.trim()
                    : null,
              );
              if (!resourceImageLinks.contains(linkedImage)) {
                resourceImageLinks.add(linkedImage);
              }
            }
          }
        } else if (inner is d.AcpResourceContent) {
          if (!isMcpUiEmbeddedResource(inner.resource) &&
              !mcpUiUris.contains(inner.resource.uri.trim())) {
            resources.add(_embeddedResourceRef(inner));
          }
        }
      case d.AcpToolTerminal(:final terminalId):
        if (terminalId.isEmpty ||
            terminalIds.contains(terminalId) ||
            displayTerminalsById.containsKey(terminalId)) {
          continue;
        }
        final displayTerminal = _lookupDisplayTerminal(
          terminals,
          childSessionId: childSessionId,
          terminalId: terminalId,
        );
        if (displayTerminal != null) {
          if (terminalIds.length + displayTerminalsById.length <
              kAcpToolMaxTerminals) {
            displayTerminalsById[terminalId] = _mapDisplayTerminal(
              displayTerminal,
            );
          } else {
            omittedTerminalIds.add(terminalId);
          }
          continue;
        }
        // A terminal the agent announced in `_meta.terminal_info` is a display
        // terminal: the agent runs the command and streams its output into
        // the tool call's `_meta`, which the command presentation shows. Only
        // other terminals are ones this client runs through `terminal/create`.
        if (terminalId == entry.streamedTerminalId) continue;
        if (terminalIds.length + displayTerminalsById.length <
            kAcpToolMaxTerminals) {
          terminalIds.add(terminalId);
        } else {
          omittedTerminalIds.add(terminalId);
        }
      case d.AcpToolSessionReference(:final sessionId):
        if (sessions == null || sessionLinks.length >= _maxSessionLinks) {
          continue;
        }
        sessionLinks.putIfAbsent(sessionId, () {
          if (sessionId == sessions.root) {
            return AcpSessionLink(sessionId: sessionId, title: 'Main agent');
          }
          final live = sessions.live[sessionId];
          final fields = sessions.announced[sessionId];
          final remembered = sessions.labels[sessionId];
          if (fields == null && live == null && remembered == null) {
            return AcpSessionLink(sessionId: sessionId);
          }
          final label = acpSubagentLabel(
            live?.title ?? fields?['title'] ?? remembered?.title,
            live?.description ??
                fields?['description'] ??
                remembered?.description,
          );
          final runtime = sessions.runtimeFor(
            sessionId,
            fallbackTitle: label.named ? label.name : null,
          );
          return AcpSessionLink(
            sessionId: sessionId,
            title: label.named ? label.name : null,
            role: label.role,
            liveState: live?.status,
            isSubagent: true,
            agentLabel: runtime.agentLabel,
            agentProviderId: runtime.agentProviderId,
            modelLabel: runtime.modelLabel,
          );
        });
      case d.AcpUnknownToolContent():
        break;
    }
  }
  if (entry.streamedTerminalId case final streamedId?
      when streamedId.isNotEmpty &&
          !displayTerminalsById.containsKey(streamedId) &&
          terminalIds.length + displayTerminalsById.length <
              kAcpToolMaxTerminals) {
    final displayTerminal = _lookupDisplayTerminal(
      terminals,
      childSessionId: childSessionId,
      terminalId: streamedId,
    );
    if (displayTerminal != null) {
      displayTerminalsById[streamedId] = _mapDisplayTerminal(displayTerminal);
    }
  }

  final rawInput = _formatCached(
    _sharedFormattedInputs,
    entry.rawInput,
    simplifyProgress: false,
  ).text;
  var contentOutputIsStructured = false;
  final visibleOutputBlocks = <String>[];
  final rawVisibleOutputBlocks = <String>[];
  for (final text in outputBlocks) {
    final formatted = formatAcpToolPayload(text);
    contentOutputIsStructured |= formatted.isStructured;
    if (images.isEmpty || !_looksLikeSerializedImagePayload(text)) {
      visibleOutputBlocks.add(formatted.text ?? text);
      rawVisibleOutputBlocks.add(text);
    }
  }
  if (images.isNotEmpty) {
    for (final text in outputText) {
      if (!visibleOutputBlocks.contains(text)) {
        visibleOutputBlocks.add(text);
        rawVisibleOutputBlocks.add(text);
      }
    }
  }
  // ACP content blocks are the adapter's user-facing result stream. Prefer
  // them over rawOutput, which may be a very large provider/Fabric tracing
  // envelope containing duplicated args, call ids, phases, and results.
  final hasInlineMcpUi = rawMcpUiAttachments.any(
    (attachment) => attachment.inlineResource != null,
  );
  final rawOutputForDisplay = hiddenRawImage
      ? null
      : hasInlineMcpUi
      ? _stripMcpUiResourcesFromRawOutput(rawOutputForUser)
      : rawOutputForUser;
  final formattedOutput =
      visibleOutputBlocks.isEmpty && images.isEmpty && audio.isEmpty
      ? (identical(rawOutputForDisplay, entry.rawOutput)
            ? _formatCached(_sharedFormattedOutputs, entry.rawOutput)
            : formatAcpToolPayload(rawOutputForDisplay))
      : null;
  final selectedRawOutput = visibleOutputBlocks.isEmpty
      ? formattedOutput?.text
      : _bound(visibleOutputBlocks.join('\n\n'), kAcpMapperMaxToolTextChars);
  final rawOutputIsStructured = visibleOutputBlocks.isEmpty
      ? formattedOutput?.isStructured ?? false
      : contentOutputIsStructured;

  final mappedKind = _mapToolKind(entry.toolKind);
  final background = d.acpBackgroundCommandFacts(entry);
  final watchStatusLabel = liveWatch == null
      ? null
      : _watchStatusLabel(liveWatch.kind);
  final mappedStatus = inBackground
      ? AcpToolStatus.running
      : liveWatch != null
      ? (liveWatch.kind == d.AcpBackgroundWatchKind.schedule ||
                liveWatch.kind == d.AcpBackgroundWatchKind.cron
            ? AcpToolStatus.pending
            : AcpToolStatus.running)
      : _mapToolStatus(entry.status);
  final resolvedName = resolveAcpToolName(entry);
  final resolvedTitle = (entry.title?.isNotEmpty ?? false)
      ? entry.title!
      : entry.toolCallId;
  final mappedLocations = <AcpToolLocation>[
    for (final location in entry.locations)
      AcpToolLocation(path: location.path, line: location.line),
  ];
  final inputMap = asToolJsonMap(entry.rawInput);
  final rawOutputDecoded = decodeJsonToolPayload(rawOutputForDisplay);
  final rawOutputMap = asToolJsonMap(rawOutputDecoded);
  final hasVisibleOutput =
      rawVisibleOutputBlocks.isNotEmpty ||
      images.isNotEmpty ||
      audio.isNotEmpty;
  final visibleOutputDecoded = rawVisibleOutputBlocks.length == 1
      ? decodeJsonToolPayload(rawVisibleOutputBlocks.single)
      : null;
  final outputDecoded = hasVisibleOutput
      ? visibleOutputDecoded
      : rawOutputDecoded;
  final outputMap = asToolJsonMap(outputDecoded);

  final textualDiffs = diffs.isEmpty && selectedRawOutput != null
      ? extractAcpDiffsFromText(selectedRawOutput)
      : const <AcpDiff>[];
  final coveredPaths = <String>{};
  if (textualDiffs.isNotEmpty) {
    diffs.addAll(textualDiffs);
    // Image extraction can select a complete last text block from an
    // envelope that lost earlier changes to the same file.
    if (leftOutDiffs.isNotEmpty &&
        !entry.contentTruncated &&
        outputMap?['_truncated'] != true &&
        rawOutputMap?['_truncated'] != true &&
        asToolJsonMap(entry.rawOutput)?['_truncated'] != true &&
        _completeTextPatch(selectedRawOutput!, textualDiffs)) {
      coveredPaths.addAll(textualDiffs.map((diff) => diff.path));
    }
  }
  if (diffs.isEmpty) {
    final synthesized = synthesizeAcpDiffsFromRawInput(
      rawInput: entry.rawInput,
      inputMap: inputMap,
      kind: mappedKind,
      toolName: resolvedName,
      locations: mappedLocations,
      buildUnifiedDiff: _buildUnifiedDiff,
    );
    diffs.addAll(synthesized);
    if (leftOutDiffs.isNotEmpty &&
        !entry.contentTruncated &&
        inputMap?['_truncated'] != true) {
      final patch = acpRawInputPatch(inputMap);
      if (patch == null || _completeTextPatch(patch, synthesized)) {
        coveredPaths.addAll(synthesized.map((diff) => diff.path));
      }
    }
  }
  // Keep the notice unless a fallback covers that file.
  diffs.addAll(leftOutDiffs.where((diff) => !coveredPaths.contains(diff.path)));
  if (entry.hasUnlistedDiffs) {
    const label = 'Unlisted changes';
    diffs.add(AcpDiff(path: label, unifiedDiff: _leftOutUnifiedDiff(label)));
  }
  final textBeforeDiffs = textualDiffs.isEmpty
      ? ''
      : textBeforeAcpDiffs(selectedRawOutput!, textualDiffs);
  final rawOutput = textualDiffs.isEmpty ? selectedRawOutput : null;
  final presentationVisibleBlocks = textualDiffs.isEmpty
      ? rawVisibleOutputBlocks
      : const <String>[];
  final terminalIdList = terminalIds.toList();
  final displayTerminalList = displayTerminalsById.values.toList(
    growable: false,
  );
  final subject = extractAcpToolSubject(
    entry,
    inputMap: inputMap,
    diffs: diffs,
    title: resolvedTitle,
    displayTerminals: displayTerminalList,
  );
  final extractedReason = extractAcpToolReason(
    entry,
    inputMap: inputMap,
    kind: mappedKind,
    toolName: resolvedName,
    title: resolvedTitle,
    subject: subject,
  );
  final presentation = buildAcpToolPresentation(
    entry: entry,
    kind: mappedKind,
    status: mappedStatus,
    toolName: resolvedName,
    inputMap: inputMap,
    outputDecoded: outputDecoded,
    outputMap: outputMap,
    rawOutputMap: rawOutputMap,
    visibleOutputBlocks: presentationVisibleBlocks,
    selectedRawOutput: rawOutput,
    rawOutputIsStructured: textualDiffs.isEmpty && rawOutputIsStructured,
    diffs: diffs,
    textBeforeDiffs: textBeforeDiffs,
    locations: mappedLocations,
    terminalIds: terminalIdList,
    displayTerminals: displayTerminalList,
    maxToolTextChars: kAcpMapperMaxToolTextChars,
    promotedReason: extractedReason.reason,
    consumedReasonKey: extractedReason.consumedInputKey,
    background: background,
  );
  final isStreaming =
      mappedStatus == AcpToolStatus.pending ||
      mappedStatus == AcpToolStatus.running;

  return AcpToolCallEntry(
    id: acpPresentationEntryId(entry),
    parentToolCallId: entry.parentToolCallId,
    isSubagent: entry.isSubagent,
    sessionId: childSessionId,
    toolCall: AcpToolCall(
      id: entry.toolCallId,
      title: resolvedTitle,
      kind: mappedKind,
      status: mappedStatus,
      rawInput: rawInput,
      rawOutput: rawOutput,
      rawOutputIsStructured: textualDiffs.isEmpty && rawOutputIsStructured,
      name: resolvedName,
      subject: subject,
      reason: extractedReason.reason,
      startedAt: entry.startedAt,
      updatedAt: entry.updatedAt,
      // A background command's call completes when it detaches; it ends at
      // its terminal exit, the call's last update. Live watches and scheduled
      // waits likewise stay open until they end or expire.
      completedAt: inBackground || liveWatch != null
          ? null
          : (background?.exited ?? false)
          ? entry.updatedAt ?? entry.completedAt
          : entry.completedAt,
      isStreaming: isStreaming,
      backgroundStatusLabel:
          watchStatusLabel ?? (inBackground ? 'in background' : null),
      canCancel: entry.canCancel,
      presentation: presentation,
      resources: resources,
      mcpUiAttachments: mcpUiAttachments,
      terminalIds: terminalIdList,
      displayTerminals: displayTerminalList,
      omittedTerminalCount: omittedTerminalIds.length,
      sessionLinks: sessionLinks.values.toList(growable: false),
      locations: mappedLocations,
      diffs: diffs,
      images: _readImagePreviews(
        entry,
        presentation,
        images,
        trimmedImages,
        toolName: resolvedName,
        resourceImageLinks: resourceImageLinks,
        hasUnpreviewableResourceLink: hasUnpreviewableResourceLink,
        hiddenRawImage: hiddenRawImage,
        sessionCwd: sessionCwd,
      ),
      audio: audio,
    ),
  );
}

final _acpImageSchemePattern = RegExp('^[A-Za-z][A-Za-z0-9+.-]*:');
final _acpWindowsDrivePattern = RegExp(r'^[A-Za-z]:[/\\]');
final _acpSftpWindowsDrivePattern = RegExp(r'^/?[A-Za-z]:[/\\]');

bool _isAllowedRasterImageMimeType(String? mimeType) {
  final normalized = mimeType?.split(';').first.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return false;
  return normalized.startsWith('image/') && normalized != 'image/svg+xml';
}

bool _hasDisallowedNonImageMimeType(String? mimeType) {
  final normalized = mimeType?.split(';').first.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return false;
  return !normalized.startsWith('image/') || normalized == 'image/svg+xml';
}

/// Resolves [rawPath] to a same-host previewable raster image URI suitable for
/// SFTP loading, or `null` when it is not a safe local/remote raster image.
String? _resolveLocalImagePreviewUri(
  String rawPath, {
  String? workingDirectory,
  String? mimeType,
}) {
  if (rawPath.isEmpty ||
      _hasDisallowedNonImageMimeType(mimeType) ||
      rawPath.startsWith('//') ||
      rawPath.startsWith(r'\\')) {
    return null;
  }
  final mimeAllowsImage = _isAllowedRasterImageMimeType(mimeType);
  bool acceptsFileName(String path) =>
      mimeAllowsImage ||
      (isPreviewableImageFileName(path) && !isSvgFileName(path));

  if (rawPath.length >= 5 && rawPath.substring(0, 5).toLowerCase() == 'file:') {
    final parsed = Uri.tryParse(rawPath);
    if (parsed == null || parsed.scheme.toLowerCase() != 'file') {
      return null;
    }
    if (parsed.host.isNotEmpty && parsed.host.toLowerCase() != 'localhost') {
      return null;
    }
    final String decodedPath;
    try {
      decodedPath = Uri.decodeComponent(parsed.path);
    } on FormatException {
      return null;
    }
    if (!decodedPath.startsWith('/') ||
        decodedPath.startsWith('//') ||
        decodedPath == '/' ||
        !acceptsFileName(decodedPath)) {
      return null;
    }
    return rawPath.startsWith('file:') ? rawPath : parsed.toString();
  }

  // POSIX paths from tools are literal: do not decode '%' or strip '#'.
  if (rawPath.startsWith('/')) {
    if (rawPath == '/' || !acceptsFileName(rawPath)) return null;
    return rawPath;
  }

  if (_acpWindowsDrivePattern.hasMatch(rawPath)) {
    final normalized = normalizeSftpAbsolutePath(rawPath);
    if (normalized == null || !acceptsFileName(normalized)) return null;
    return normalized;
  }

  if (_acpImageSchemePattern.hasMatch(rawPath) ||
      rawPath == '~' ||
      rawPath.startsWith('~/') ||
      rawPath.startsWith(r'~\')) {
    return null;
  }

  final cwd = workingDirectory;
  if (cwd == null || cwd.isEmpty) return null;
  final String? resolved;
  if (_acpSftpWindowsDrivePattern.hasMatch(cwd.trimLeft())) {
    resolved = resolveRequestedSftpPath(rawPath, workingDirectory: cwd);
  } else if (cwd.startsWith('/') && !cwd.startsWith('//')) {
    resolved = joinRemotePath(cwd, rawPath);
  } else {
    resolved = null;
  }
  if (resolved == null ||
      resolved == '/' ||
      resolved.startsWith('//') ||
      !acceptsFileName(resolved)) {
    return null;
  }
  return resolved;
}

/// Resolves inline image previews for completed tool calls.
///
/// Covers explicit image `resource_link` results (such as Codex `view_image`
/// and saved `imageGeneration` links), explicit `view_image` read tools, and
/// completed file reads whose embedded image bytes were trimmed by bounded
/// history. Never infers previews for restricted, failed, ambiguous, or
/// non-local results.
List<AcpImageContent> _readImagePreviews(
  d.AcpToolCallEntry entry,
  AcpToolPresentation? presentation,
  List<AcpImageContent> images,
  int trimmedImages, {
  String? toolName,
  List<AcpImageContent> resourceImageLinks = const <AcpImageContent>[],
  bool hasUnpreviewableResourceLink = false,
  bool hiddenRawImage = false,
  String? sessionCwd,
}) {
  const maxImages = 8;
  if (entry.imageResults == d.AcpToolImageResults.restricted ||
      hiddenRawImage) {
    return images;
  }

  if (entry.status == d.AcpToolStatus.completed &&
      resourceImageLinks.isNotEmpty) {
    if (images.isEmpty) {
      return resourceImageLinks;
    }
    if (images.length == 1 &&
        trimmedImages == 0 &&
        resourceImageLinks.length == 1) {
      final image = images.single;
      final source = image.uri;
      if (source == null || source.startsWith('data:')) {
        return [
          AcpImageContent(
            uri: resourceImageLinks.single.uri,
            dataUri: image.dataUri ?? source,
            latePicture: image.latePicture,
            mimeType: image.mimeType ?? resourceImageLinks.single.mimeType,
          ),
        ];
      }
    }
    final merged = <AcpImageContent>[...images];
    final seenUris = <String>{
      for (final image in images)
        if (image.uri case final uri? when !uri.startsWith('data:')) uri,
    };
    for (final link in resourceImageLinks) {
      if (merged.length >= maxImages) break;
      final uri = link.uri;
      if (uri != null && seenUris.contains(uri)) continue;
      if (uri != null) seenUris.add(uri);
      merged.add(link);
    }
    return merged;
  }

  if (hasUnpreviewableResourceLink) {
    return images;
  }

  final isExplicitImageView = isExplicitAcpImageViewTool(entry, toolName);
  if (presentation is! AcpReadToolPresentation ||
      entry.status != d.AcpToolStatus.completed ||
      images.length + trimmedImages > 1 ||
      entry.imageResults == d.AcpToolImageResults.multiple ||
      (!isExplicitImageView &&
          images.isEmpty &&
          trimmedImages == 0 &&
          entry.imageResults != d.AcpToolImageResults.single)) {
    return images;
  }
  // Prefer the link the user can open: the input may be relative even when
  // the agent reports an absolute location for the same file.
  final path = entry.locations.firstOrNull?.path ?? presentation.filePath;
  if (path == null ||
      entry.locations.any((location) => location.path != path)) {
    return images;
  }
  final uri = _resolveLocalImagePreviewUri(path, workingDirectory: sessionCwd);
  if (uri == null) return images;
  final image = images.firstOrNull;
  final source = image?.uri;
  if (source != null &&
      (source.startsWith('/') ||
          source.startsWith('file:') ||
          _acpWindowsDrivePattern.hasMatch(source))) {
    return images;
  }
  final embedded =
      image?.dataUri ??
      (source != null && source.startsWith('data:') ? source : null);
  return [
    AcpImageContent(
      uri: uri,
      dataUri: embedded,
      latePicture: image?.latePicture,
      mimeType: image?.mimeType,
    ),
  ];
}

/// [formatAcpToolPayload] memoised per decoded JSON payload object, which the
/// builder carries unchanged through every later `tool_call_update`.
({String? text, bool isStructured}) _formatCached(
  Expando<({String? text, bool isStructured})> cache,
  Object? payload, {
  bool simplifyProgress = true,
}) {
  if (payload is! Map && payload is! List) {
    return formatAcpToolPayload(payload, simplifyProgress: simplifyProgress);
  }
  final key = payload!;
  return cache[key] ??= formatAcpToolPayload(
    payload,
    simplifyProgress: simplifyProgress,
  );
}

(List<AcpImageContent>, List<String>, int, bool) _extractRawToolOutput(
  Object? rawOutput,
) {
  const maxImages = 8;
  const maxNodes = 256;
  final images = <AcpImageContent>[];
  final output = <String>[];
  var visitedNodes = 0;
  var trimmedImages = 0;
  var hiddenImage = false;

  void visit(Object? value, int depth) {
    if (visitedNodes++ >= maxNodes || value == null || depth > 6) return;
    if (value is Map) {
      final map = value;
      final blockType = map['type']?.toString().toLowerCase();
      if (blockType == 'resource_link') {
        if (map['annotations'] case {'audience': final List audience}
            when audience.isNotEmpty && !audience.contains('user')) {
          hiddenImage = true;
        }
        return;
      }
      if (blockType == 'image') {
        if (map['annotations'] case {'audience': final List audience}
            when audience.isNotEmpty && !audience.contains('user')) {
          hiddenImage = true;
          return;
        }
        if (images.length >= maxImages) return;
        final data = map['data'] is String ? map['data']! as String : '';
        final mimeType = map['mimeType'] is String
            ? map['mimeType']! as String
            : (map['mime_type'] is String ? map['mime_type']! as String : '');
        final uri = map['uri'] is String ? map['uri']! as String : null;
        final image = _mapImage(
          d.AcpImageContent(data: data, mimeType: mimeType, uri: uri),
        );
        if (image != null && !images.contains(image)) {
          images.add(image);
        } else if (image == null && map['_truncated'] == true) {
          trimmedImages++;
        }
        return;
      }
      if (_isRawMcpUiResourceEntry(map)) {
        return;
      }
      final entries = map.entries.iterator;
      while (visitedNodes < maxNodes && entries.moveNext()) {
        final entry = entries.current;
        final key = entry.key.toString().toLowerCase();
        final child = entry.value;
        if (child is String &&
            const {
              'text',
              'message',
              'output',
              'stdout',
              'stderr',
            }.contains(key) &&
            child.trim().isNotEmpty) {
          visitedNodes++;
          final bounded = _bound(child, kAcpMapperMaxToolTextChars);
          if (!output.contains(bounded)) output.add(bounded);
        } else {
          visit(child, depth + 1);
        }
      }
    } else if (value is Iterable) {
      final children = value.iterator;
      while (visitedNodes < maxNodes && children.moveNext()) {
        visit(children.current, depth + 1);
      }
    }
  }

  visit(rawOutput, 0);
  return (images, output, trimmedImages, hiddenImage);
}

bool _isRawMcpUiResourceEntry(Map<Object?, Object?> map) {
  final stringMap = <String, Object?>{
    for (final entry in map.entries)
      if (entry.key is String) entry.key! as String: entry.value,
  };
  if (stringMap['type'] == 'resource') {
    final inner = stringMap['resource'];
    if (inner is Map) {
      final innerMap = <String, Object?>{
        for (final entry in inner.entries)
          if (entry.key is String) entry.key! as String: entry.value,
      };
      return McpUiResourcePayload.tryFromResourceObject(innerMap) != null;
    }
    return false;
  }
  if (stringMap.containsKey('uri') &&
      (stringMap.containsKey('text') || stringMap.containsKey('blob'))) {
    return McpUiResourcePayload.tryFromResourceObject(stringMap) != null;
  }
  return false;
}

// Renderer envelopes are view data, not tool output or text for the transcript.
Object? _withoutA2uiMetadata(Object? raw) {
  if (raw is! Map) return raw;
  final meta = raw['_meta'];
  if (meta is! Map || !meta.containsKey(kA2uiExtensionId)) return raw;
  final rest = Map<Object?, Object?>.of(meta)..remove(kA2uiExtensionId);
  final copy = Map<Object?, Object?>.of(raw)..remove('_meta');
  if (rest.isNotEmpty) copy['_meta'] = rest;
  return copy.isEmpty ? null : copy;
}

Object? _stripMcpUiResourcesFromRawOutput(Object? rawOutput) {
  if (rawOutput is List) {
    final kept = <Object?>[
      for (final item in rawOutput)
        if (item is! Map || !_isRawMcpUiResourceEntry(item)) item,
    ];
    return kept.isEmpty ? null : kept;
  }
  if (rawOutput is Map) {
    if (_isRawMcpUiResourceEntry(rawOutput)) return null;
    final content = rawOutput['content'];
    if (content is List) {
      final keptContent = <Object?>[
        for (final item in content)
          if (item is! Map || !_isRawMcpUiResourceEntry(item)) item,
      ];
      if (keptContent.length == content.length) return rawOutput;
      final copy = <Object?, Object?>{...rawOutput};
      if (keptContent.isEmpty) {
        copy.remove('content');
      } else {
        copy['content'] = keptContent;
      }
      return copy.isEmpty ? null : copy;
    }
  }
  return rawOutput;
}

bool _looksLikeSerializedImagePayload(String text) {
  final trimmed = text.trimLeft();
  if (!(trimmed.startsWith('{') || trimmed.startsWith('['))) {
    return false;
  }
  return text.contains('"type"') &&
      text.contains('"image"') &&
      text.contains('"data"');
}

AcpToolKind _mapToolKind(d.AcpToolKind? kind) => switch (kind?.value) {
  'read' => AcpToolKind.read,
  'edit' => AcpToolKind.edit,
  'delete' => AcpToolKind.delete,
  'move' => AcpToolKind.move,
  'search' => AcpToolKind.search,
  'execute' => AcpToolKind.execute,
  'fetch' => AcpToolKind.fetch,
  'think' => AcpToolKind.think,
  'switch_mode' => AcpToolKind.switchMode,
  _ => AcpToolKind.other,
};

/// Whether [block] is meant for the user to see.
///
/// Content annotated with an audience that excludes `user` (for example
/// `["assistant"]`) is context for the model, not for display.
bool _isForUser(d.AcpContentBlock block) {
  final audience = block.annotations?.audience;
  return audience == null || audience.isEmpty || audience.contains('user');
}

AcpResourceRef _resourceLinkRef(d.AcpResourceLinkContent block) =>
    AcpResourceRef(
      uri: block.uri,
      name: block.title ?? block.name,
      mimeType: block.mimeType,
      sizeBytes: block.size,
      icons: _resourceIcons(block.extensions['icons']),
    );

/// The most characters of a `data:` icon the chat draws.
const _maxResourceIconChars = 64 * 1024;

final _resourceIconPattern = RegExp(
  '^data:image/(png|jpeg|gif|webp);base64,',
  caseSensitive: false,
);

/// Keeps the inline bitmap icons of a resource link.
///
/// An icon can also be an `https:` address. The chat never fetches images from
/// the web by itself, which would tell their host who reads the chat and when,
/// so those links keep the usual icon.
List<AcpResourceIcon> _resourceIcons(Object? icons) {
  if (icons is! List) return const [];
  return [
    for (final icon in icons.take(8))
      if (icon case {'src': final String src}
          when src.length <= _maxResourceIconChars &&
              _resourceIconPattern.hasMatch(src))
        (
          image: AcpImageContent(uri: src),
          dark: switch (icon['theme']) {
            'dark' => true,
            'light' => false,
            _ => null,
          },
        ),
  ];
}

/// Maps an embedded resource, keeping a bounded copy of its text so it can be
/// read in the app even when its URI is not a path the client can open.
AcpResourceRef _embeddedResourceRef(d.AcpResourceContent block) {
  final resource = block.resource;
  final text = resource is d.AcpTextResource ? resource.text : null;
  return AcpResourceRef(
    uri: resource.uri,
    mimeType: resource.mimeType,
    text: text == null ? null : _bound(text, kAcpMapperMaxResourceTextChars),
  );
}

AcpToolStatus _mapToolStatus(d.AcpToolStatus? status) =>
    switch (status?.value) {
      'pending' => AcpToolStatus.pending,
      'in_progress' => AcpToolStatus.running,
      'paused' => AcpToolStatus.paused,
      'completed' => AcpToolStatus.completed,
      'failed' => AcpToolStatus.failed,
      'cancelled' => AcpToolStatus.cancelled,
      _ => AcpToolStatus.pending,
    };

String _watchStatusLabel(d.AcpBackgroundWatchKind kind) => switch (kind) {
  d.AcpBackgroundWatchKind.monitor => 'watching',
  d.AcpBackgroundWatchKind.workflow => 'in background',
  d.AcpBackgroundWatchKind.schedule ||
  d.AcpBackgroundWatchKind.cron => 'scheduled',
  d.AcpBackgroundWatchKind.swarm => 'in swarm',
};

d.AcpDisplayTerminal? _lookupDisplayTerminal(
  Map<String, d.AcpDisplayTerminal> terminals, {
  required String? childSessionId,
  required String terminalId,
}) {
  if (terminals.isEmpty || terminalId.isEmpty) return null;
  if (childSessionId != null) {
    final scoped =
        'term\u0000${childSessionId.length}:$childSessionId$terminalId';
    if (terminals[scoped] case final found?) return found;
  }
  return terminals[terminalId];
}

AcpDisplayTerminal _mapDisplayTerminal(d.AcpDisplayTerminal terminal) =>
    AcpDisplayTerminal(
      terminalId: terminal.terminalId,
      command: terminal.command,
      cwd: terminal.cwd,
      output: terminal.output,
      outputTruncated: terminal.outputTruncated,
      exited: terminal.exitStatus != null,
      exitCode: terminal.exitStatus?.exitCode,
      signal: terminal.exitStatus?.signal,
      canCancel: terminal.canCancel,
    );

AcpPlan? _mapFilePlan(Map<String, Object?> fields) {
  final rawUri = (fields['uri'] as String?)?.trim();
  final uri = (rawUri != null && rawUri.isNotEmpty) ? rawUri : null;
  var path = (fields['path'] as String?)?.trim();
  if (path != null && path.isEmpty) path = null;
  if (path == null && uri != null) {
    final parsed = Uri.tryParse(uri);
    if (parsed != null && parsed.scheme == 'file' && parsed.path.isNotEmpty) {
      try {
        path = Uri.decodeComponent(parsed.path);
      } on FormatException {
        // Not UTF-8, so there is no path to open; the link still shows.
      }
    }
  }
  if (uri == null && path == null) return null;
  return AcpPlan(path: path, uri: uri);
}

AcpDiffChange _mapDiffChange(d.AcpDiffChange change) => AcpDiffChange(
  operation: change.operation,
  path: change.path,
  oldPath: change.oldPath,
  fileType: change.fileType,
  mimeType: change.mimeType,
);

List<AcpDiff> _mapV2ToolDiff(d.AcpToolDiff diff) {
  final changes = List<AcpDiffChange>.unmodifiable(
    diff.changes.map(_mapDiffChange),
  );
  final fallbackPath = diff.path.isNotEmpty
      ? diff.path
      : (changes.isNotEmpty ? changes.first.path : 'changes');
  final rawPatch = diff.patch;
  final patchText = rawPatch?.text.replaceAll('\r\n', '\n').trimRight();
  if (rawPatch == null || patchText == null || patchText.trim().isEmpty) {
    final label = changes.length > 1
        ? '${changes.length} files changed'
        : fallbackPath;
    return <AcpDiff>[AcpDiff(path: label, unifiedDiff: '', changes: changes)];
  }

  final boundedPatch = _bound(patchText, kAcpMapperMaxDiffSourceChars * 2);
  final patchFormat = rawPatch.format;

  // Bare `@@ ` hunk-only patch without `diff --git` or `---`/`+++` headers:
  // synthesize absolute-path headers from `changes[0]` without `a/`/`b/`.
  final hasGitHeader = RegExp(
    r'^diff --git\s+',
    multiLine: true,
  ).hasMatch(boundedPatch);
  final hasFileHeaders =
      RegExp(r'^---\s+', multiLine: true).hasMatch(boundedPatch) &&
      RegExp(r'^\+\+\+\s+', multiLine: true).hasMatch(boundedPatch);
  final hasHunkHeader = RegExp(
    r'^@@\s',
    multiLine: true,
  ).hasMatch(boundedPatch);

  if (!hasGitHeader && !hasFileHeaders && hasHunkHeader) {
    final primary = changes.firstOrNull;
    final targetPath = (primary != null && primary.path.isNotEmpty)
        ? primary.path
        : fallbackPath;
    final oldHeader = switch (primary?.operation) {
      'add' => '/dev/null',
      'move' ||
      'copy' when primary?.oldPath?.isNotEmpty ?? false => primary!.oldPath!,
      _ => targetPath,
    };
    final newHeader = primary?.operation == 'delete' ? '/dev/null' : targetPath;
    final normalized = '--- $oldHeader\n+++ $newHeader\n$boundedPatch';
    return <AcpDiff>[
      AcpDiff(
        path: targetPath,
        unifiedDiff: normalized,
        changes: changes,
        patchFormat: patchFormat,
      ),
    ];
  }

  final sections = _splitV2PatchSections(boundedPatch);
  if (sections.length <= 1) {
    final section = sections.isEmpty ? boundedPatch : sections.single;
    final extractedPath = _extractV2PatchPath(section);
    if (changes.length <= 1) {
      final resolvedPath = changes.isNotEmpty && changes.first.path.isNotEmpty
          ? changes.first.path
          : (extractedPath ?? fallbackPath);
      return <AcpDiff>[
        AcpDiff(
          path: resolvedPath,
          unifiedDiff: section,
          changes: changes,
          patchFormat: patchFormat,
        ),
      ];
    }
    final matched = <AcpDiffChange>[];
    final unmatched = <AcpDiffChange>[];
    for (final change in changes) {
      if (extractedPath != null &&
          _v2ChangeMatchesPath(change, extractedPath)) {
        matched.add(change);
      } else {
        unmatched.add(change);
      }
    }
    final resolvedPath = matched.isNotEmpty && matched.first.path.isNotEmpty
        ? matched.first.path
        : (extractedPath ?? fallbackPath);
    return <AcpDiff>[
      AcpDiff(
        path: resolvedPath,
        unifiedDiff: section,
        changes: List<AcpDiffChange>.unmodifiable(
          matched.isNotEmpty ? matched : changes,
        ),
        patchFormat: patchFormat,
      ),
      if (matched.isNotEmpty && unmatched.isNotEmpty)
        AcpDiff(
          path: unmatched.length == 1
              ? unmatched.first.path
              : '${unmatched.length} files changed',
          unifiedDiff: '',
          changes: List<AcpDiffChange>.unmodifiable(unmatched),
        ),
    ];
  }

  final matchedChangeIndices = <int>{};
  final result = <AcpDiff>[];
  for (final section in sections) {
    final extractedPath = _extractV2PatchPath(section);
    final sectionChanges = <AcpDiffChange>[];
    if (extractedPath != null) {
      for (var i = 0; i < changes.length; i++) {
        if (matchedChangeIndices.contains(i)) continue;
        if (_v2ChangeMatchesPath(changes[i], extractedPath)) {
          matchedChangeIndices.add(i);
          sectionChanges.add(changes[i]);
        }
      }
    }
    final resolvedPath =
        sectionChanges.isNotEmpty && sectionChanges.first.path.isNotEmpty
        ? sectionChanges.first.path
        : (extractedPath ?? fallbackPath);
    result.add(
      AcpDiff(
        path: resolvedPath,
        unifiedDiff: section,
        changes: List<AcpDiffChange>.unmodifiable(sectionChanges),
        patchFormat: patchFormat,
      ),
    );
  }
  final unmatched = <AcpDiffChange>[
    for (var i = 0; i < changes.length; i++)
      if (!matchedChangeIndices.contains(i)) changes[i],
  ];
  if (unmatched.isNotEmpty) {
    result.add(
      AcpDiff(
        path: unmatched.length == 1
            ? unmatched.first.path
            : '${unmatched.length} files changed',
        unifiedDiff: '',
        changes: List<AcpDiffChange>.unmodifiable(unmatched),
      ),
    );
  }
  return result;
}

List<String> _splitV2PatchSections(String patch) {
  final gitStarts = RegExp(
    r'^diff --git\s+',
    multiLine: true,
  ).allMatches(patch).map((m) => m.start).toList(growable: false);
  if (gitStarts.length > 1) {
    return <String>[
      for (var i = 0; i < gitStarts.length; i++)
        patch
            .substring(
              gitStarts[i],
              i + 1 < gitStarts.length ? gitStarts[i + 1] : patch.length,
            )
            .trimRight(),
    ];
  }
  final fileHeaderStarts = RegExp(
    r'^---\s+.+\n\+\+\+\s+.+$',
    multiLine: true,
  ).allMatches(patch).map((m) => m.start).toList(growable: false);
  if (fileHeaderStarts.length > 1) {
    return <String>[
      for (var i = 0; i < fileHeaderStarts.length; i++)
        patch
            .substring(
              fileHeaderStarts[i],
              i + 1 < fileHeaderStarts.length
                  ? fileHeaderStarts[i + 1]
                  : patch.length,
            )
            .trimRight(),
    ];
  }
  return <String>[patch];
}

bool _v2ChangeMatchesPath(AcpDiffChange change, String extractedPath) {
  if (change.path == extractedPath || change.oldPath == extractedPath) {
    return true;
  }
  if (!extractedPath.startsWith('/') &&
      (change.path.endsWith('/$extractedPath') ||
          (change.oldPath?.endsWith('/$extractedPath') ?? false))) {
    return true;
  }
  return false;
}

String _cleanPatchHeaderPath(
  String raw, {
  required bool stripAbPrefix,
  required String abPrefix,
}) {
  var value = raw.trim();
  final tabIndex = value.indexOf('\t');
  if (tabIndex >= 0) {
    value = value.substring(0, tabIndex).trim();
  }
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    value = value.substring(1, value.length - 1);
  }
  if (stripAbPrefix && !value.startsWith('/') && value.startsWith(abPrefix)) {
    value = value.substring(abPrefix.length);
  }
  return value;
}

String? _extractV2PatchPath(String section) {
  final usesAb = RegExp(
    r'^diff --git\s+"?a/.+\s"?b/.+$',
    multiLine: true,
  ).hasMatch(section);

  final newMatch = RegExp(
    r'^\+\+\+\s+(.+)$',
    multiLine: true,
  ).firstMatch(section);
  if (newMatch != null) {
    final path = _cleanPatchHeaderPath(
      newMatch.group(1)!,
      stripAbPrefix: usesAb,
      abPrefix: 'b/',
    );
    if (path.isNotEmpty && path != '/dev/null') return path;
  }

  final oldMatch = RegExp(r'^---\s+(.+)$', multiLine: true).firstMatch(section);
  if (oldMatch != null) {
    final path = _cleanPatchHeaderPath(
      oldMatch.group(1)!,
      stripAbPrefix: usesAb,
      abPrefix: 'a/',
    );
    if (path.isNotEmpty && path != '/dev/null') return path;
  }

  for (final header in const ['rename to ', 'copy to ']) {
    final match = RegExp(
      '^${RegExp.escape(header)}(.+)\$',
      multiLine: true,
    ).firstMatch(section);
    if (match != null) {
      final path = _cleanPatchHeaderPath(
        match.group(1)!,
        stripAbPrefix: false,
        abPrefix: '',
      );
      if (path.isNotEmpty) return path;
    }
  }

  final gitMatch = RegExp(
    r'^diff --git\s+(".*?"|\S+)\s+(".*?"|\S+)',
    multiLine: true,
  ).firstMatch(section);
  if (gitMatch != null) {
    final right = _cleanPatchHeaderPath(
      gitMatch.group(2)!,
      stripAbPrefix: usesAb,
      abPrefix: 'b/',
    );
    if (right.isNotEmpty && right != '/dev/null') return right;
    final left = _cleanPatchHeaderPath(
      gitMatch.group(1)!,
      stripAbPrefix: usesAb,
      abPrefix: 'a/',
    );
    if (left.isNotEmpty && left != '/dev/null') return left;
  }
  return null;
}

/// Formats opaque ACP tool input/output as bounded, YAML-like text and reports
/// whether the payload is structured, including JSON encoded inside a string.
({String? text, bool isStructured}) formatAcpToolPayload(
  Object? payload, {
  bool simplifyProgress = true,
}) {
  var value = payload;
  if (payload is String) {
    final trimmed = payload.trim();
    if (trimmed.length <= 256 * 1024 &&
        ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
            (trimmed.startsWith('[') && trimmed.endsWith(']')))) {
      try {
        value = jsonDecode(trimmed);
      } on FormatException {
        // Plain command output can resemble JSON; preserve it verbatim.
      }
    }
  }
  return (
    text: switch (value) {
      null || '' => null,
      String() => _bound(value, kAcpMapperMaxToolTextChars),
      _ => _YamlLikeToolPayloadWriter(
        kAcpMapperMaxToolTextChars,
      ).format(simplifyProgress ? _simplifyToolProgressPayload(value) : value),
    },
    isStructured: value is Map || value is Iterable,
  );
}

Object? _simplifyToolProgressPayload(Object? payload) {
  Iterable<Object?>? calls;
  if (payload is Map) {
    for (final key in const ['calls', 'audits', 'operations']) {
      final candidate = payload[key];
      if (candidate is Iterable) {
        final values = candidate.cast<Object?>();
        if (values.any(_looksLikeToolProgressCall)) {
          calls = values;
          break;
        }
      }
    }
  } else if (payload is Iterable && payload.any(_looksLikeToolProgressCall)) {
    calls = payload.cast<Object?>();
  }
  if (calls == null) return payload;

  return <String, Object?>{
    'calls': [
      for (final value in calls)
        if (value is Map && _looksLikeToolProgressCall(value))
          _simplifyToolProgressCall(value),
    ],
    if (payload is Map && payload['error'] != null) 'error': payload['error'],
    if (payload is Map && payload['message'] != null)
      'message': payload['message'],
  };
}

bool _looksLikeToolProgressCall(Object? value) {
  if (value is! Map) return false;
  return value.containsKey('toolName') ||
      value.containsKey('label') && value.containsKey('args') ||
      value.containsKey('action') && value.containsKey('outcome') ||
      value.containsKey('tool') && value.containsKey('result');
}

Map<String, Object?> _simplifyToolProgressCall(Map call) {
  Object? first(Iterable<String> keys) {
    for (final key in keys) {
      final value = call[key];
      if (value != null && value.toString().trim().isNotEmpty) return value;
    }
    return null;
  }

  final name = first(const ['toolName', 'label', 'action', 'tool', 'ref']);
  final status =
      first(const ['status', 'outcome']) ??
      (call['success'] is bool
          ? (call['success'] == true ? 'completed' : 'failed')
          : null);
  final result = _toolProgressResult(call);
  final simplified = <String, Object?>{};
  if (name != null) simplified['tool'] = name;
  if (status != null) simplified['status'] = status;
  if (call['args'] case final input?) simplified['input'] = input;
  if (result != null) simplified['result'] = result;
  return simplified;
}

Object? _toolProgressResult(Map call) {
  Object? textFromContent(Object? content) {
    if (content is! Iterable) return null;
    final texts = <String>[];
    for (final block in content) {
      if (block is Map && block['type'] == 'text' && block['text'] is String) {
        final text = (block['text'] as String).trim();
        if (text.isNotEmpty) texts.add(text);
      }
    }
    return texts.isEmpty ? null : texts.join('\n');
  }

  final directContent = textFromContent(call['content']);
  if (directContent != null) return directContent;
  final result = call['result'];
  if (result is Map) {
    final content = textFromContent(result['content']);
    if (content != null) return content;
    for (final key in const ['output', 'stdout', 'stderr', 'message']) {
      final value = result[key];
      if (value is String && value.trim().isNotEmpty) return value;
    }
    if (result['ok'] is bool) return <String, Object?>{'ok': result['ok']};
    return null;
  }
  if (result is String || result is num || result is bool) return result;
  return null;
}

final class _YamlLikeToolPayloadWriter {
  _YamlLikeToolPayloadWriter(this.maxChars);

  final int maxChars;
  final StringBuffer _buffer = StringBuffer();
  var _nodes = 0;
  var _truncated = false;

  String format(Object? value) {
    _writeRoot(value);
    var result = _buffer.toString().trimRight();
    if (_truncated) result = '$result\n…';
    return result;
  }

  void _writeRoot(Object? value) {
    if (value is Map) {
      if (value.isEmpty) {
        _line('{}');
      } else {
        for (final entry in value.entries) {
          _writeEntry(entry.key.toString(), entry.value, 0);
          if (_truncated) break;
        }
      }
      return;
    }
    if (value is Iterable) {
      if (value.isEmpty) {
        _line('[]');
      } else {
        for (final child in value) {
          _writeListItem(child, 0);
          if (_truncated) break;
        }
      }
      return;
    }
    _writeScalar(value, 0, prefix: '');
  }

  void _writeEntry(String key, Object? value, int indent) {
    if (!_visit()) return;
    final prefix = '${' ' * indent}${_key(key)}:';
    if (_isNonEmptyCollection(value)) {
      _line(prefix);
      _writeChildren(value, indent + 2);
    } else if (_isEmptyCollection(value)) {
      _line('$prefix ${value is Map ? '{}' : '[]'}');
    } else {
      _writeScalar(value, indent, prefix: prefix);
    }
  }

  void _writeListItem(Object? value, int indent) {
    if (!_visit()) return;
    final prefix = '${' ' * indent}-';
    if (value is Map && value.isNotEmpty) {
      final entries = value.entries.iterator..moveNext();
      final first = entries.current;
      final firstValue = first.value;
      if (!_isNonEmptyCollection(firstValue) &&
          !_isEmptyCollection(firstValue)) {
        _writeScalar(
          firstValue,
          indent + 2,
          prefix: '$prefix ${_key(first.key.toString())}:',
        );
        while (!_truncated && entries.moveNext()) {
          final entry = entries.current;
          _writeEntry(entry.key.toString(), entry.value, indent + 2);
        }
        return;
      }
    }
    if (_isNonEmptyCollection(value)) {
      _line(prefix);
      _writeChildren(value, indent + 2);
    } else if (_isEmptyCollection(value)) {
      _line('$prefix ${value is Map ? '{}' : '[]'}');
    } else {
      _writeScalar(value, indent, prefix: prefix);
    }
  }

  void _writeChildren(Object? value, int indent) {
    if (indent > 16) {
      _line('${' ' * indent}…');
      return;
    }
    if (value is Map) {
      for (final entry in value.entries) {
        _writeEntry(entry.key.toString(), entry.value, indent);
        if (_truncated) break;
      }
    } else if (value is Iterable) {
      for (final child in value) {
        _writeListItem(child, indent);
        if (_truncated) break;
      }
    }
  }

  void _writeScalar(Object? value, int indent, {required String prefix}) {
    final text = value is String ? value : null;
    final boundedText = text != null && text.length > maxChars
        ? text.substring(0, maxChars)
        : text;
    final clipped = boundedText != text;
    if (boundedText != null && boundedText.contains('\n')) {
      _line('$prefix |');
      for (final line in boundedText.split('\n')) {
        _line('${' ' * (indent + 2)}$line');
        if (_truncated) break;
      }
      if (clipped) _truncated = true;
      return;
    }
    _line('$prefix ${_scalar(boundedText ?? value)}'.trimRight());
    if (clipped) _truncated = true;
  }

  bool _visit() {
    if (_truncated) return false;
    _nodes++;
    if (_nodes <= 512) return true;
    _truncated = true;
    return false;
  }

  void _line(String line) {
    if (_truncated) return;
    final suffix = _buffer.isEmpty ? '' : '\n';
    final remaining = maxChars - 2 - _buffer.length;
    if (remaining <= 0) {
      _truncated = true;
      return;
    }
    final value = '$suffix$line';
    if (value.length <= remaining) {
      _buffer.write(value);
    } else {
      _buffer.write(value.substring(0, remaining));
      _truncated = true;
    }
  }

  static bool _isNonEmptyCollection(Object? value) =>
      (value is Map && value.isNotEmpty) ||
      (value is Iterable && value.isNotEmpty);

  static bool _isEmptyCollection(Object? value) =>
      (value is Map && value.isEmpty) || (value is Iterable && value.isEmpty);

  static String _key(String value) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_.-]*$').hasMatch(value)
      ? value
      : jsonEncode(value);

  static String _scalar(Object? value) {
    if (value == null) return 'null';
    if (value is num || value is bool) return value.toString();
    final text = value.toString();
    if (text.isEmpty ||
        text.trim() != text ||
        RegExp(
          r'^(?:null|true|false|~|[-+]?\d+(?:\.\d+)?)$',
          caseSensitive: false,
        ).hasMatch(text) ||
        RegExp(r'''^[\-?:,\[\]{}#&*!|>'"%@`]''').hasMatch(text) ||
        text.contains(': ') ||
        text.contains(' #')) {
      return jsonEncode(text);
    }
    return text;
  }
}

/// Counts added and removed lines for an edit without constructing unified diff
/// hunks or backtracking the Myers edit script.
({int added, int removed}) countAcpUnifiedDiffLines({
  required String newText,
  String? oldText,
}) {
  final oldSource = oldText ?? '';
  final newSource = newText;
  if (oldSource == newSource) return (added: 0, removed: 0);
  if (oldSource.isEmpty) {
    return (added: _countSplitLines(newSource), removed: 0);
  }
  if (newSource.isEmpty) {
    return (added: 0, removed: _countSplitLines(oldSource));
  }
  debugAcpDiffComparisons++;
  final trimmed = _trimCommonLineAffixes(oldSource, newSource);
  final oldMiddle = trimmed.oldMiddle;
  final newMiddle = trimmed.newMiddle;
  if (oldMiddle == null && newMiddle == null) {
    return (added: 0, removed: 0);
  }
  if (oldMiddle == null) {
    return (added: _countSplitLines(newMiddle!), removed: 0);
  }
  if (newMiddle == null) {
    return (added: 0, removed: _countSplitLines(oldMiddle));
  }
  final oldLines = oldMiddle.split('\n');
  final newLines = newMiddle.split('\n');
  final distance = _myersEditDistance(oldLines, newLines);
  if (distance == null) {
    return (added: newLines.length, removed: oldLines.length);
  }
  final added = (distance + newLines.length - oldLines.length) ~/ 2;
  final removed = (distance + oldLines.length - newLines.length) ~/ 2;
  return (added: added, removed: removed);
}

int _countSplitLines(String source) {
  var count = 1;
  var pos = 0;
  while (true) {
    final nl = source.indexOf('\n', pos);
    if (nl < 0) return count;
    count++;
    pos = nl + 1;
  }
}

/// Trims identical leading and trailing whole lines between non-empty
/// [oldSource] and [newSource] before allocating line arrays for diffing.
///
/// A `null` middle means zero remaining lines on that side; an empty string
/// `''` means one remaining empty line (matching `''.split('\n')`).
({String? oldMiddle, String? newMiddle}) _trimCommonLineAffixes(
  String oldSource,
  String newSource,
) {
  final minLen = oldSource.length < newSource.length
      ? oldSource.length
      : newSource.length;
  var firstDiff = 0;
  var lastPrefixNewline = -1;
  while (firstDiff < minLen &&
      oldSource.codeUnitAt(firstDiff) == newSource.codeUnitAt(firstDiff)) {
    if (oldSource.codeUnitAt(firstDiff) == 0x0A) {
      lastPrefixNewline = firstDiff;
    }
    firstDiff++;
  }

  int oldStart;
  int newStart;
  if (firstDiff == minLen) {
    if (oldSource.length == newSource.length) {
      return (oldMiddle: null, newMiddle: null);
    }
    if (oldSource.length > minLen && oldSource.codeUnitAt(minLen) == 0x0A) {
      return (oldMiddle: oldSource.substring(minLen + 1), newMiddle: null);
    }
    if (newSource.length > minLen && newSource.codeUnitAt(minLen) == 0x0A) {
      return (oldMiddle: null, newMiddle: newSource.substring(minLen + 1));
    }
    oldStart = lastPrefixNewline + 1;
    newStart = lastPrefixNewline + 1;
  } else {
    oldStart = lastPrefixNewline + 1;
    newStart = lastPrefixNewline + 1;
  }

  var oldEnd = oldSource.length;
  var newEnd = newSource.length;
  var firstSuffixNewlineOld = oldEnd;
  var firstSuffixNewlineNew = newEnd;
  while (oldEnd > oldStart &&
      newEnd > newStart &&
      oldSource.codeUnitAt(oldEnd - 1) == newSource.codeUnitAt(newEnd - 1)) {
    oldEnd--;
    newEnd--;
    if (oldSource.codeUnitAt(oldEnd) == 0x0A) {
      firstSuffixNewlineOld = oldEnd;
      firstSuffixNewlineNew = newEnd;
    }
  }

  if (oldEnd == oldStart &&
      newEnd > newStart &&
      newSource.codeUnitAt(newEnd - 1) == 0x0A) {
    return (
      oldMiddle: null,
      newMiddle: newSource.substring(newStart, newEnd - 1),
    );
  }
  if (newEnd == newStart &&
      oldEnd > oldStart &&
      oldSource.codeUnitAt(oldEnd - 1) == 0x0A) {
    return (
      oldMiddle: oldSource.substring(oldStart, oldEnd - 1),
      newMiddle: null,
    );
  }

  return (
    oldMiddle: oldSource.substring(oldStart, firstSuffixNewlineOld),
    newMiddle: newSource.substring(newStart, firstSuffixNewlineNew),
  );
}

int? _myersEditDistance(List<String> oldLines, List<String> newLines) {
  final oldLen = oldLines.length;
  final newLen = newLines.length;
  final maximumDistance = oldLen + newLen;
  final distanceLimit = maximumDistance < _maxMyersEditDistance
      ? maximumDistance
      : _maxMyersEditDistance;
  final offset = distanceLimit + 1;
  final frontier = Int32List(2 * distanceLimit + 3)
    ..fillRange(0, 2 * distanceLimit + 3, -1);
  frontier[offset + 1] = 0;
  var comparisons = 0;

  for (var distance = 0; distance <= distanceLimit; distance++) {
    for (var diagonal = -distance; diagonal <= distance; diagonal += 2) {
      final fromDeletion = frontier[offset + diagonal - 1];
      final fromAddition = frontier[offset + diagonal + 1];
      var oldIndex =
          diagonal == -distance ||
              (diagonal != distance && fromDeletion < fromAddition)
          ? fromAddition
          : fromDeletion + 1;
      if (oldIndex < 0) oldIndex = 0;
      var newIndex = oldIndex - diagonal;
      while (oldIndex < oldLen &&
          newIndex < newLen &&
          oldLines[oldIndex] == newLines[newIndex]) {
        oldIndex++;
        newIndex++;
        comparisons++;
      }
      if (comparisons > _maxLineComparisons) return null;
      frontier[offset + diagonal] = oldIndex;
      if (oldIndex >= oldLen && newIndex >= newLen) {
        return distance;
      }
    }
  }
  return null;
}

// The text parser also accepts partial patches for display. Only a complete
// replacement can stand in for a structured change that did not fit.
bool _completeTextPatch(String source, List<AcpDiff> diffs) {
  final text = source.trim();
  if (text.startsWith('…') || text.endsWith('…') || text.contains('\n…\n')) {
    return false;
  }
  // The display parser skips malformed sections. Count headers in the
  // original source as well, including repeated edits of the same file.
  int count(String pattern) =>
      RegExp(pattern, multiLine: true).allMatches(text).length;
  // Match the paired headers that the display parser uses for splitting.
  // A single "--- comment" can be a deleted SQL comment inside a hunk.
  final fileHeaders = count(r'^---[ \t].*\r?\n\+\+\+[ \t]');
  final gitFiles = count(r'^diff --git[ \t]');
  if (hasAcpCodexPatchHeader(text)) {
    // Codex uses a closing marker instead of counted hunks.
    return fileHeaders == 0 &&
        gitFiles == 0 &&
        count(r'^\*\*\* Begin Patch\r?$') == 1 &&
        count(r'^\*\*\* End Patch\r?$') == 1 &&
        text.endsWith('\n*** End Patch') &&
        count(r'^\*\*\* (?:Update|Add|Delete) File:') == diffs.length;
  }
  return fileHeaders == diffs.length &&
      (gitFiles == 0 || gitFiles == diffs.length) &&
      diffs.every((diff) => _hasCompleteHunks(diff.unifiedDiff));
}

bool _hasCompleteHunks(String patch) {
  final header = RegExp(r'^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@');
  var found = false;
  var oldLeft = 0;
  var newLeft = 0;
  for (final line in const LineSplitter().convert(patch)) {
    if (line.startsWith('@@')) {
      final match = header.firstMatch(line);
      if (match == null || oldLeft != 0 || newLeft != 0) return false;
      found = true;
      oldLeft = int.tryParse(match[1] ?? '1') ?? -1;
      newLeft = int.tryParse(match[2] ?? '1') ?? -1;
    } else if (found) {
      if (line.startsWith(r'\ No newline at end of file')) continue;
      if (line.startsWith(' ')) {
        oldLeft--;
        newLeft--;
      } else if (line.startsWith('-')) {
        oldLeft--;
      } else if (line.startsWith('+')) {
        newLeft--;
      } else {
        return false;
      }
    }
  }
  return found && oldLeft == 0 && newLeft == 0;
}

String _leftOutUnifiedDiff(String path) =>
    '--- a/$path\n+++ b/$path\n$kAcpDiffLeftOutNotice';

String _buildUnifiedDiff({
  required String path,
  required String newText,
  String? oldText,
}) {
  var oldSource = oldText ?? '';
  var newSource = newText;
  if (oldSource.isEmpty || newSource.isEmpty) {
    // Nothing to compare, so what is certain to be cut need not even be split.
    oldSource = _bound(oldSource, kAcpMapperMaxDiffSourceChars + 1);
    newSource = _bound(newSource, kAcpMapperMaxDiffSourceChars + 1);
  }
  final oldLines = oldSource.isEmpty ? const <String>[] : oldSource.split('\n');
  final newLines = newSource.isEmpty ? const <String>[] : newSource.split('\n');
  if (oldLines.length + newLines.length > _maxComparedLines) {
    return _leftOutUnifiedDiff(path);
  }
  final allLines = _buildDiffLines(oldLines, newLines);
  var room = kAcpMapperMaxDiffSourceChars;
  while (true) {
    final (lines, isCut: isCut) = _cutDiffLines(allLines, room);
    final buffer = StringBuffer()
      ..writeln('--- a/$path')
      ..writeln('+++ b/$path');
    for (final hunk in _buildDiffHunks(lines)) {
      buffer.writeln(
        '@@ -${hunk.oldStart},${hunk.oldCount} '
        '+${hunk.newStart},${hunk.newCount} @@',
      );
      for (final line in hunk.lines) {
        buffer
          ..write(line.kind.prefix)
          ..writeln(line.text);
      }
    }
    if (isCut) buffer.writeln(kAcpDiffCutNotice);
    // The view cuts off all that comes after the room for both sides, so the
    // places and the lines around the changes have to fit in there too.
    final over = buffer.length - 2 * kAcpMapperMaxDiffSourceChars;
    if (over <= 0 || room < 1000) return buffer.toString().trimRight();
    room = math.max(room ~/ 2, room - over ~/ 2 - 1);
  }
}

const int _diffContextLines = 3;
const int _maxMyersEditDistance = 256;

/// More lines than this take too long to show, however short they are. Texts
/// longer than [d.AcpTimelineLimits.maxEntryBytes] do not get here.
const int _maxComparedLines = 256 * 1024;

/// Ends the search for a short diff between long texts that repeat themselves,
/// whose lines fit in many places.
const int _maxLineComparisons = 500 * 1000;

/// Ends the search for the long line that a long one replaced, in characters.
const int _maxPairComparisons = 2 * 1000 * 1000;

enum _DiffLineKind {
  context(' '),
  deletion('-'),
  addition('+');

  const _DiffLineKind(this.prefix);

  final String prefix;
}

final class _DiffLine {
  const _DiffLine(this.kind, this.text);

  final _DiffLineKind kind;
  final String text;
}

final class _DiffHunk {
  const _DiffHunk({
    required this.oldStart,
    required this.oldCount,
    required this.newStart,
    required this.newCount,
    required this.lines,
  });

  final int oldStart;
  final int oldCount;
  final int newStart;
  final int newCount;
  final List<_DiffLine> lines;
}

List<_DiffLine> _buildDiffLines(List<String> oldLines, List<String> newLines) {
  debugAcpDiffComparisons++;
  var prefixLength = 0;
  while (prefixLength < oldLines.length &&
      prefixLength < newLines.length &&
      oldLines[prefixLength] == newLines[prefixLength]) {
    prefixLength++;
  }

  var suffixLength = 0;
  while (suffixLength < oldLines.length - prefixLength &&
      suffixLength < newLines.length - prefixLength &&
      oldLines[oldLines.length - suffixLength - 1] ==
          newLines[newLines.length - suffixLength - 1]) {
    suffixLength++;
  }

  final oldMiddle = oldLines.sublist(
    prefixLength,
    oldLines.length - suffixLength,
  );
  final newMiddle = newLines.sublist(
    prefixLength,
    newLines.length - suffixLength,
  );
  final middle =
      _buildMyersDiff(oldMiddle, newMiddle) ??
      <_DiffLine>[
        for (final line in oldMiddle) _DiffLine(_DiffLineKind.deletion, line),
        for (final line in newMiddle) _DiffLine(_DiffLineKind.addition, line),
      ];

  return [
    for (var index = 0; index < prefixLength; index++)
      _DiffLine(_DiffLineKind.context, oldLines[index]),
    ...middle,
    for (
      var index = oldLines.length - suffixLength;
      index < oldLines.length;
      index++
    )
      _DiffLine(_DiffLineKind.context, oldLines[index]),
  ];
}

/// Leaves out what is more than [most] characters on one side of a change that
/// was found in the whole texts, and whatever comes after that.
(List<_DiffLine>, {bool isCut}) _cutDiffLines(List<_DiffLine> lines, int most) {
  // For each kind of line. A text has one line feed less than it has lines.
  final room = List.filled(_DiffLineKind.values.length, most + 1);
  final shown = <_DiffLine>[];
  var isCut = false;
  // The long lines of the change that ends before changeEnd, by their kind, and
  // how many of them the loop has passed.
  final long = [for (final _ in _DiffLineKind.values) <String>[]];
  final done = List.filled(_DiffLineKind.values.length, 0);
  var changeEnd = 0;
  // What it took to look through them, for _mostLike.
  var compared = 0;
  for (final (index, line) in lines.indexed) {
    if (line.kind == _DiffLineKind.context) {
      if (isCut && room.any((left) => left <= 1)) break;
      // It must not take the room of what changed.
      shown.add(
        line.text.length <= most ~/ 8
            ? line
            : _DiffLine(line.kind, _partOfLine(line.text, '', most ~/ 8)),
      );
      continue;
    }
    if (index >= changeEnd) {
      for (final kind in _DiffLineKind.values) {
        long[kind.index].clear();
        done[kind.index] = 0;
      }
      for (
        changeEnd = index;
        changeEnd < lines.length &&
            lines[changeEnd].kind != _DiffLineKind.context;
        changeEnd++
      ) {
        final _DiffLine(:kind, :text) = lines[changeEnd];
        if (text.length >= _longLine) long[kind.index].add(text);
      }
    }
    final left = room[line.kind.index];
    var text = line.text;
    final place = done[line.kind.index];
    if (text.length >= _longLine) done[line.kind.index]++;
    if (text.length >= left) {
      isCut = true;
      if (left <= 1) continue;
      // A short line can be shown from its start.
      var other = '';
      if (text.length >= 2 * _longLine) {
        final others = line.kind == _DiffLineKind.deletion
            ? _DiffLineKind.addition
            : _DiffLineKind.deletion;
        (other, compared) = _mostLike(
          text,
          long[others.index],
          place,
          compared,
        );
      }
      text = _partOfLine(text, other, left - 1);
    }
    shown.add(_DiffLine(line.kind, text));
    room[line.kind.index] = left - text.length - 1;
  }
  return (shown, isCut: isCut);
}

/// A line that is not half as long as another is not taken for its counterpart.
const int _longLine = 500;

/// The one of [others] that has the most in common with [line], or nothing. It
/// looks from [place] outwards, and once it has [compared] too many characters
/// only there. Returns that number too.
(String, int) _mostLike(
  String line,
  List<String> others,
  int place,
  int compared,
) {
  var found = '';
  var most = 0;
  var total = compared;
  final middle = math.min(place, others.length - 1);
  for (var step = 0; step < 2 * others.length; step++) {
    if (step > 0 && total > _maxPairComparisons) break;
    final at = middle + (step.isEven ? step ~/ 2 : -(step + 1) ~/ 2);
    if (at < 0 || at >= others.length) continue;
    final (before, after) = _sameEnds(line, others[at]);
    total += before + after + 1;
    debugAcpPairComparisons += before + after + 1;
    if (before + after > most) {
      most = before + after;
      found = others[at];
    }
  }
  return (found, total);
}

/// How many characters are the same at the beginning and at the end.
(int, int) _sameEnds(String one, String other) {
  final shorter = math.min(one.length, other.length);
  var before = 0;
  while (before < shorter &&
      one.codeUnitAt(before) == other.codeUnitAt(before)) {
    before++;
  }
  var after = 0;
  while (after < shorter - before &&
      one.codeUnitAt(one.length - 1 - after) ==
          other.codeUnitAt(other.length - 1 - after)) {
    after++;
  }
  return (before, after);
}

/// Up to [room] characters of a line that is too long to show: what is not as
/// in [other], and a little around it.
String _partOfLine(String line, String other, int room) {
  final (before, after) = _sameEnds(line, other);
  final around = math.min(200, room ~/ 2);
  // Never between the two halves of one character.
  int whole(int at) =>
      at < line.length && (line.codeUnitAt(at) & 0xFC00) == 0xDC00
      ? at - 1
      : at;
  final start = whole(math.max(0, before - around));
  final end = whole(
    math.min(start + room, math.min(line.length, line.length - after + around)),
  );
  return '${start > 0 ? '…' : ''}${line.substring(start, end)}'
      '${end < line.length ? '…' : ''}';
}

List<_DiffLine>? _buildMyersDiff(List<String> oldLines, List<String> newLines) {
  if (oldLines.isEmpty) {
    return [
      for (final line in newLines) _DiffLine(_DiffLineKind.addition, line),
    ];
  }
  if (newLines.isEmpty) {
    return [
      for (final line in oldLines) _DiffLine(_DiffLineKind.deletion, line),
    ];
  }

  final maximumDistance = oldLines.length + newLines.length;
  final distanceLimit = maximumDistance < _maxMyersEditDistance
      ? maximumDistance
      : _maxMyersEditDistance;
  final offset = distanceLimit + 1;
  final frontier = Int32List(2 * distanceLimit + 3)
    ..fillRange(0, 2 * distanceLimit + 3, -1);
  frontier[offset + 1] = 0;
  var comparisons = 0;
  final trace = <Int32List>[];

  for (var distance = 0; distance <= distanceLimit; distance++) {
    final sliceStart = offset - distance - 1;
    final sliceLen = 2 * distance + 3;
    trace.add(
      Int32List.fromList(
        Int32List.sublistView(frontier, sliceStart, sliceStart + sliceLen),
      ),
    );
    for (var diagonal = -distance; diagonal <= distance; diagonal += 2) {
      final fromDeletion = frontier[offset + diagonal - 1];
      final fromAddition = frontier[offset + diagonal + 1];
      var oldIndex =
          diagonal == -distance ||
              (diagonal != distance && fromDeletion < fromAddition)
          ? fromAddition
          : fromDeletion + 1;
      if (oldIndex < 0) {
        oldIndex = 0;
      }
      var newIndex = oldIndex - diagonal;
      while (oldIndex < oldLines.length &&
          newIndex < newLines.length &&
          oldLines[oldIndex] == newLines[newIndex]) {
        oldIndex++;
        newIndex++;
        comparisons++;
      }
      if (comparisons > _maxLineComparisons) return null;
      frontier[offset + diagonal] = oldIndex;
      if (oldIndex >= oldLines.length && newIndex >= newLines.length) {
        return _backtrackMyersDiff(trace, oldLines, newLines);
      }
    }
  }
  return null;
}

List<_DiffLine> _backtrackMyersDiff(
  List<Int32List> trace,
  List<String> oldLines,
  List<String> newLines,
) {
  var oldIndex = oldLines.length;
  var newIndex = newLines.length;
  final reversed = <_DiffLine>[];

  for (var distance = trace.length - 1; distance >= 0; distance--) {
    final frontier = trace[distance];
    final stepOffset = distance + 1;
    final diagonal = oldIndex - newIndex;
    final fromDeletion = frontier[stepOffset + diagonal - 1];
    final fromAddition = frontier[stepOffset + diagonal + 1];
    final previousDiagonal =
        diagonal == -distance ||
            (diagonal != distance && fromDeletion < fromAddition)
        ? diagonal + 1
        : diagonal - 1;
    final rawPrevious = frontier[stepOffset + previousDiagonal];
    final previousOldIndex = rawPrevious < 0 ? 0 : rawPrevious;
    final previousNewIndex = previousOldIndex - previousDiagonal;

    while (oldIndex > previousOldIndex && newIndex > previousNewIndex) {
      reversed.add(_DiffLine(_DiffLineKind.context, oldLines[oldIndex - 1]));
      oldIndex--;
      newIndex--;
    }
    if (distance == 0) {
      break;
    }
    if (oldIndex == previousOldIndex) {
      reversed.add(_DiffLine(_DiffLineKind.addition, newLines[newIndex - 1]));
      newIndex--;
    } else {
      reversed.add(_DiffLine(_DiffLineKind.deletion, oldLines[oldIndex - 1]));
      oldIndex--;
    }
  }

  return reversed.reversed.toList(growable: false);
}

List<_DiffHunk> _buildDiffHunks(List<_DiffLine> lines) {
  final changedIndices = <int>[
    for (var index = 0; index < lines.length; index++)
      if (lines[index].kind != _DiffLineKind.context) index,
  ];
  if (changedIndices.isEmpty) {
    return const [];
  }

  final oldPositions = List<int>.filled(lines.length + 1, 1);
  final newPositions = List<int>.filled(lines.length + 1, 1);
  final oldConsumed = List<int>.filled(lines.length + 1, 0);
  final newConsumed = List<int>.filled(lines.length + 1, 0);
  for (var index = 0; index < lines.length; index++) {
    final kind = lines[index].kind;
    oldPositions[index + 1] =
        oldPositions[index] + (kind == _DiffLineKind.addition ? 0 : 1);
    newPositions[index + 1] =
        newPositions[index] + (kind == _DiffLineKind.deletion ? 0 : 1);
    oldConsumed[index + 1] =
        oldConsumed[index] + (kind == _DiffLineKind.addition ? 0 : 1);
    newConsumed[index + 1] =
        newConsumed[index] + (kind == _DiffLineKind.deletion ? 0 : 1);
  }

  final hunks = <_DiffHunk>[];
  var groupStart = 0;
  while (groupStart < changedIndices.length) {
    var groupEnd = groupStart;
    while (groupEnd + 1 < changedIndices.length &&
        changedIndices[groupEnd + 1] - changedIndices[groupEnd] - 1 <=
            _diffContextLines * 2) {
      groupEnd++;
    }

    var start = changedIndices[groupStart];
    var leadingContext = 0;
    while (start > 0 &&
        leadingContext < _diffContextLines &&
        lines[start - 1].kind == _DiffLineKind.context) {
      start--;
      leadingContext++;
    }
    var end = changedIndices[groupEnd] + 1;
    var trailingContext = 0;
    while (end < lines.length &&
        trailingContext < _diffContextLines &&
        lines[end].kind == _DiffLineKind.context) {
      end++;
      trailingContext++;
    }

    final oldCount = oldConsumed[end] - oldConsumed[start];
    final newCount = newConsumed[end] - newConsumed[start];
    final oldPosition = oldPositions[start];
    final newPosition = newPositions[start];
    hunks.add(
      _DiffHunk(
        oldStart: oldCount == 0 ? oldPosition - 1 : oldPosition,
        oldCount: oldCount,
        newStart: newCount == 0 ? newPosition - 1 : newPosition,
        newCount: newCount,
        lines: lines.sublist(start, end),
      ),
    );
    groupStart = groupEnd + 1;
  }
  return hunks;
}

AcpPlan? _mapPlan(List<d.AcpPlanEntry> plan) {
  if (plan.isEmpty) {
    return null;
  }
  return AcpPlan(
    items: [
      for (final entry in plan)
        AcpPlanItem(
          title: entry.content,
          status: _mapPlanStatus(entry.status),
          priority: _mapPlanPriority(entry.priority),
        ),
    ],
  );
}

AcpPlanItemStatus _mapPlanStatus(d.AcpPlanStatus status) =>
    switch (status.value) {
      'in_progress' => AcpPlanItemStatus.inProgress,
      'completed' => AcpPlanItemStatus.completed,
      'cancelled' ||
      'canceled' ||
      'skipped' ||
      'failed' => AcpPlanItemStatus.skipped,
      _ => AcpPlanItemStatus.pending,
    };

AcpPlanPriority? _mapPlanPriority(d.AcpPlanPriority priority) =>
    switch (priority.value) {
      'high' => AcpPlanPriority.high,
      'medium' => AcpPlanPriority.medium,
      'low' => AcpPlanPriority.low,
      _ => null,
    };

AcpUsage? _mapUsage(
  d.AcpUsageUpdate? usage, {
  d.AcpTokenUsage? lastTurnUsage,
  String? modelLabel,
}) {
  final window = usage != null && usage.size >= 0 ? usage.size : null;
  final used = usage != null && usage.used >= 0 ? usage.used : null;
  final cost = usage?.extensions['cost'];
  final amount = cost is Map ? cost['amount'] : null;
  final currency = cost is Map ? cost['currency'] : null;
  final validCost =
      amount is num &&
      amount.isFinite &&
      amount >= 0 &&
      currency is String &&
      currency.trim().isNotEmpty;
  final turnTotal = lastTurnUsage != null && lastTurnUsage.totalTokens >= 0
      ? lastTurnUsage.totalTokens
      : null;
  final input = lastTurnUsage != null && lastTurnUsage.inputTokens >= 0
      ? lastTurnUsage.inputTokens
      : null;
  final output = lastTurnUsage != null && lastTurnUsage.outputTokens >= 0
      ? lastTurnUsage.outputTokens
      : null;
  final thought =
      lastTurnUsage?.thoughtTokens != null && lastTurnUsage!.thoughtTokens! >= 0
      ? lastTurnUsage.thoughtTokens
      : null;
  final cachedRead =
      lastTurnUsage?.cachedReadTokens != null &&
          lastTurnUsage!.cachedReadTokens! >= 0
      ? lastTurnUsage.cachedReadTokens
      : null;
  final cachedWrite =
      lastTurnUsage?.cachedWriteTokens != null &&
          lastTurnUsage!.cachedWriteTokens! >= 0
      ? lastTurnUsage.cachedWriteTokens
      : null;
  final trimmedModel = modelLabel?.trim();
  final mapped = AcpUsage(
    contextWindow: window,
    contextUsedTokens: used,
    costAmount: validCost ? amount : null,
    currency: validCost ? currency.trim() : null,
    turnTotalTokens: turnTotal,
    inputTokens: input,
    outputTokens: output,
    thoughtTokens: thought,
    cachedReadTokens: cachedRead,
    cachedWriteTokens: cachedWrite,
    modelLabel: trimmedModel != null && trimmedModel.isNotEmpty
        ? trimmedModel
        : null,
  );
  return mapped.hasData ? mapped : null;
}

AcpStatusEntry? _mapFatalStatus(d.AcpSessionState state) {
  final error = state.error;
  if (error != null) {
    return AcpStatusEntry(
      id: 'status-error',
      message: error.message,
      limit: error.limit,
      severity: _severityForError(error.kind),
    );
  }
  return null;
}

List<AcpStatusEntry> _mapStatuses(d.AcpSessionState state) {
  final fatal = _mapFatalStatus(state);
  if (fatal != null) {
    return <AcpStatusEntry>[fatal];
  }

  final statuses = <AcpStatusEntry>[];
  final warning = state.warning;
  if (warning != null) {
    statuses.add(
      AcpStatusEntry(
        id: 'status-warning',
        message: warning.message,
        severity: AcpStatusSeverity.warning,
      ),
    );
  }

  // A chat another device controls is explained by the banner above the
  // composer; "detached" would contradict it. Only an empty transcript gets
  // a line, saying where its history is.
  final connectionStatus = state.remoteWriter != null
      ? (state.timeline.entries.isEmpty
            ? (
                'Earlier messages load when you take over.',
                AcpStatusSeverity.info,
              )
            : null)
      : _connectionStatusMessage(state);
  if (connectionStatus != null) {
    statuses.add(
      AcpStatusEntry(
        id: 'status-connection',
        message: connectionStatus.$1,
        severity: connectionStatus.$2,
      ),
    );
  }

  if (state.promptStatus == d.AcpPromptStatus.idle) {
    final stop = _stopReasonMessage(state.lastStopReason);
    if (stop != null) {
      statuses.add(
        AcpStatusEntry(id: 'status-stop', message: stop.$1, severity: stop.$2),
      );
    }
  }
  return statuses;
}

AcpStatusSeverity _severityForError(d.AcpSessionErrorKind kind) =>
    switch (kind) {
      d.AcpSessionErrorKind.unsupportedCapability => AcpStatusSeverity.warning,
      _ => AcpStatusSeverity.error,
    };

(String, AcpStatusSeverity)? _connectionStatusMessage(
  d.AcpSessionState state,
) => switch (state.status) {
  // A retry during setup is still the same restore, not a first message
  // that should replace the loading view with an otherwise empty thread.
  d.AcpConnectionStatus.reconnecting when state.restoringSession => null,
  d.AcpConnectionStatus.reconnecting => (
    'Reconnecting to the agent…',
    AcpStatusSeverity.warning,
  ),
  d.AcpConnectionStatus.detached => (
    'Detached from this session.',
    AcpStatusSeverity.info,
  ),
  d.AcpConnectionStatus.authenticationRequired => (
    'This agent requires authentication.',
    AcpStatusSeverity.warning,
  ),
  d.AcpConnectionStatus.bridgeExpired => (
    'The remote bridge has expired.',
    AcpStatusSeverity.error,
  ),
  d.AcpConnectionStatus.providerExited => (
    'The agent process exited.',
    AcpStatusSeverity.error,
  ),
  d.AcpConnectionStatus.failed => (
    'The session failed.',
    AcpStatusSeverity.error,
  ),
  d.AcpConnectionStatus.closed => (
    'The session is closed.',
    AcpStatusSeverity.info,
  ),
  _ => null,
};

(String, AcpStatusSeverity)? _stopReasonMessage(d.AcpStopReason? reason) {
  if (reason == null) {
    return null;
  }
  return switch (reason) {
    d.AcpStopReason.maxTokens => (
      'Response stopped: token limit reached.',
      AcpStatusSeverity.warning,
    ),
    d.AcpStopReason.maxTurnRequests => (
      'Response stopped: request limit reached.',
      AcpStatusSeverity.warning,
    ),
    d.AcpStopReason.refusal => (
      'The agent declined to continue.',
      AcpStatusSeverity.warning,
    ),
    d.AcpStopReason.cancelled => (
      'The turn was cancelled.',
      AcpStatusSeverity.info,
    ),
    _ => null,
  };
}

String _bound(String value, int maxChars) {
  if (value.length <= maxChars) {
    return value;
  }
  return '${value.substring(0, maxChars)}\n…';
}
