// ignore_for_file: public_member_api_docs

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable, listEquals;

import '../../domain/models/utf16_prefix.dart';
import '../models/acp_timeline.dart';
import 'acp_markdown_data_images.dart';
import 'acp_markdown_virtualization.dart';

final Expando<String> _userPromptSummaryCache = Expando<String>(
  'ACP user prompt summary',
);

/// Builds the compact context shown when a user prompt is above the viewport.
String acpUserPromptSummary(AcpUserPromptEntry entry) {
  final cached = _userPromptSummaryCache[entry];
  if (cached != null) return cached;
  final summary = _buildAcpUserPromptSummary(entry);
  _userPromptSummaryCache[entry] = summary;
  return summary;
}

String _buildAcpUserPromptSummary(AcpUserPromptEntry entry) {
  const maxLength = 240;
  final text = StringBuffer();
  var pendingSpace = false;
  var truncated = false;
  outer:
  for (final part in entry.parts.whereType<AcpTextPart>()) {
    final preview = acpUserTextPreview(part.text, maxLines: maxLength);
    for (final rune in preview.runes) {
      if (_isPromptSummaryWhitespace(rune)) {
        pendingSpace = text.isNotEmpty;
        continue;
      }
      if (pendingSpace && text.length < maxLength) text.write(' ');
      pendingSpace = false;
      if (text.length >= maxLength) {
        truncated = true;
        break outer;
      }
      text.writeCharCode(rune);
    }
    pendingSpace = text.isNotEmpty;
  }
  if (text.isNotEmpty) {
    final value = text.toString();
    return truncated && value.length >= maxLength
        ? '${utf16Prefix(value, maxLength - 1)}…'
        : value;
  }

  final attachments = <String>[
    for (final part in entry.parts)
      switch (part) {
        AcpImagePart(:final image) =>
          (image.label?.trim().isNotEmpty ?? false)
              ? image.label!.trim()
              : 'Image',
        AcpResourcePart(:final resource) => resource.displayName,
        AcpAudioPart(:final clip) =>
          (clip.label?.trim().isNotEmpty ?? false)
              ? clip.label!.trim()
              : 'Audio clip',
        AcpTextPart() => '',
      },
  ]..removeWhere((label) => label.isEmpty);
  if (attachments.isEmpty) return 'Your message';
  final summary = attachments.join(' · ');
  return summary.length <= 240 ? summary : '${utf16Prefix(summary, 239)}…';
}

bool _isPromptSummaryWhitespace(int rune) =>
    rune <= 0x20 ||
    const <int>{
      0x0085,
      0x00A0,
      0x1680,
      0x2000,
      0x2001,
      0x2002,
      0x2003,
      0x2004,
      0x2005,
      0x2006,
      0x2007,
      0x2008,
      0x2009,
      0x200A,
      0x2028,
      0x2029,
      0x202F,
      0x205F,
      0x3000,
    }.contains(rune);

/// Markdown whose segments are independently laid out by the transcript.
String? acpThreadMarkdown(AcpTimelineEntry entry) => switch (entry) {
  AcpAssistantMessageEntry(:final markdown) => markdown,
  AcpPlanEntry(:final plan) => plan.markdown,
  AcpStatusEntry(:final body) => body?.markdown,
  _ => null,
};

final _assistantMarkdownSplits = Expando<AcpMarkdownVirtualSplitState>(
  'ACP virtual Markdown segments',
);

// Bounded LRU of incremental Markdown split states keyed by entry ID so
// streaming assistant updates reuse finalized prefix segments instead of
// rescanning the full reply on every published delta.
const int _maxMarkdownSplitStates = 32;
final Map<String, AcpMarkdownVirtualSplitState> _markdownSplitStatesByEntryId =
    <String, AcpMarkdownVirtualSplitState>{};

List<String> _resolveAssistantMarkdownChunks(
  AcpTimelineEntry entry,
  String markdown,
) {
  final cached = _assistantMarkdownSplits[entry];
  if (cached != null) return cached.chunks;
  if (markdown.length <= kAcpMarkdownVirtualChunkChars) {
    return [markdown];
  }
  final previous = _markdownSplitStatesByEntryId.remove(entry.id);
  final next = splitAcpMarkdownForVirtualizationIncremental(
    markdown,
    previous: previous,
  );
  _markdownSplitStatesByEntryId[entry.id] = next;
  while (_markdownSplitStatesByEntryId.length > _maxMarkdownSplitStates) {
    _markdownSplitStatesByEntryId.remove(
      _markdownSplitStatesByEntryId.keys.first,
    );
  }
  _assistantMarkdownSplits[entry] = next;
  return next.chunks;
}

final _userTextPartSplits = Expando<AcpMarkdownVirtualSplitState>(
  'ACP virtual prompt segments',
);

/// Shares the display chunks and their source offsets with transcript search.
AcpMarkdownVirtualSplitState acpUserTextPartSplit(AcpTextPart part) =>
    _userTextPartSplits[part] ??= splitAcpPromptForVirtualization(part.text);

/// Expansion key for a collapsible text part at [partIndex] inside [entryId].
String acpUserPromptPartExpansionKey(String entryId, int partIndex) =>
    '$entryId#part-$partIndex';

/// Whether the part at [partIndex] of [entry] is expanded under
/// [expandedActivities]. A `null` set treats every collapsible part as
/// expanded (used by transcript search).
bool isAcpUserPromptPartExpanded(
  AcpUserPromptEntry entry,
  int partIndex,
  Set<String>? expandedActivities,
) =>
    expandedActivities == null ||
    expandedActivities.contains(
      acpUserPromptPartExpansionKey(entry.id, partIndex),
    );

/// Returns the child key for virtual segment ([sourcePartIndex], [chunkIndex])
/// of user prompt [entryId].
String acpUserPromptSegmentKey(
  String entryId, {
  required int sourcePartIndex,
  required int chunkIndex,
}) {
  if (sourcePartIndex == 0 && chunkIndex == 0) return entryId;
  if (sourcePartIndex == 0) return '$entryId-user-part-$chunkIndex';
  if (chunkIndex == 0) return '$entryId-user-p$sourcePartIndex';
  return '$entryId-user-p$sourcePartIndex-$chunkIndex';
}

/// Returns the expansion keys in [entry] that must be opened so [childKey] is
/// visible in the thread.
Iterable<String> acpUserPromptExpansionKeysForChildKey(
  AcpUserPromptEntry entry,
  String childKey,
) sync* {
  final sourceIndex = acpUserPromptSourceIndexForChildKey(entry.id, childKey);
  if (sourceIndex == null ||
      sourceIndex < 0 ||
      sourceIndex >= entry.parts.length) {
    return;
  }
  if (entry.parts[sourceIndex] case AcpTextPart(:final text)
      when shouldCollapseAcpUserText(text)) {
    yield acpUserPromptPartExpansionKey(entry.id, sourceIndex);
  }
}

/// Returns the source index in [AcpUserPromptEntry.parts] addressed by
/// [childKey] for [entryId], or `null` if [childKey] does not address a part
/// of [entryId].
int? acpUserPromptSourceIndexForChildKey(String entryId, String childKey) {
  if (childKey == entryId || childKey.startsWith('$entryId-user-part-')) {
    return 0;
  }
  final prefix = '$entryId-user-p';
  if (!childKey.startsWith(prefix)) return null;
  final rest = childKey.substring(prefix.length);
  final dash = rest.indexOf('-');
  return int.tryParse(dash < 0 ? rest : rest.substring(0, dash));
}

/// Whether [entry] emits per-part segments so search and display address the
/// same stable child keys regardless of which collapsible parts are open.
bool _userPromptUsesPartSegments(AcpUserPromptEntry entry) {
  var hasCollapsible = false;
  for (final part in entry.parts) {
    if (part is! AcpTextPart) continue;
    if (part.text.length > kAcpTextVirtualChunkChars) return true;
    if (shouldCollapseAcpUserText(part.text)) hasCollapsible = true;
  }
  return hasCollapsible && entry.parts.length > 1;
}

const int _maxInitialTailChildren = 48;
const int _maxInitialTailSourceChars = 16 * 1024;

/// Whether [entry] can be coalesced with adjacent tool calls into a compact
/// summary row.
bool isGroupableAcpToolCall(AcpToolCallEntry entry) =>
    !entry.isSubagent &&
    entry.toolCall.images.isEmpty &&
    entry.toolCall.audio.isEmpty &&
    entry.toolCall.mcpUiAttachments.isEmpty;

/// Returns the index where the contiguous groupable tool-call run containing
/// [entryIndex] begins, stopping at [splitBeforeEntryIndex] when provided.
int acpToolRunStart(
  List<AcpTimelineEntry> entries,
  int entryIndex, {
  int? splitBeforeEntryIndex,
}) {
  if (entryIndex < 0 || entryIndex >= entries.length) return entryIndex;
  final target = entries[entryIndex];
  if (target is! AcpToolCallEntry || !isGroupableAcpToolCall(target)) {
    return entryIndex;
  }
  var start = entryIndex;
  while (start > 0 &&
      (splitBeforeEntryIndex == null || start != splitBeforeEntryIndex)) {
    final previous = entries[start - 1];
    if (previous is! AcpToolCallEntry || !isGroupableAcpToolCall(previous)) {
      break;
    }
    start -= 1;
  }
  return start;
}

/// Whether [entry] is a queued user prompt coalesced into a queued stack row.
bool isQueuedAcpPrompt(AcpTimelineEntry entry) =>
    entry is AcpUserPromptEntry && entry.queued;

/// Whether [entry] has at least one expanded text part longer than
/// [kAcpTextVirtualChunkChars] that requires sliver-level chunk virtualization.
bool hasExpandedVirtualAcpUserText(
  AcpUserPromptEntry entry,
  Set<String>? expandedActivities,
) {
  for (var i = 0; i < entry.parts.length; i++) {
    if (entry.parts[i] case AcpTextPart(:final text)
        when text.length > kAcpTextVirtualChunkChars &&
            isAcpUserPromptPartExpanded(entry, i, expandedActivities)) {
      return true;
    }
  }
  return false;
}

enum AcpQueuedStackSegmentKind { header, item }

@immutable
final class AcpQueuedStackSegment {
  const AcpQueuedStackSegment({
    required this.kind,
    required this.groupEntries,
    required this.groupEntryIndices,
    required this.itemIndex,
    required this.paintTop,
    required this.paintBottom,
    this.isFirstSegmentOfItem = true,
    this.isLastSegmentOfItem = true,
  });

  final AcpQueuedStackSegmentKind kind;
  final List<AcpUserPromptEntry> groupEntries;
  final List<int> groupEntryIndices;
  final int itemIndex;
  final bool paintTop;
  final bool paintBottom;
  final bool isFirstSegmentOfItem;
  final bool isLastSegmentOfItem;

  AcpQueuedStackSegment copyWith({
    bool? paintBottom,
    bool? isFirstSegmentOfItem,
    bool? isLastSegmentOfItem,
  }) => AcpQueuedStackSegment(
    kind: kind,
    groupEntries: groupEntries,
    groupEntryIndices: groupEntryIndices,
    itemIndex: itemIndex,
    paintTop: paintTop,
    paintBottom: paintBottom ?? this.paintBottom,
    isFirstSegmentOfItem: isFirstSegmentOfItem ?? this.isFirstSegmentOfItem,
    isLastSegmentOfItem: isLastSegmentOfItem ?? this.isLastSegmentOfItem,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpQueuedStackSegment &&
          kind == other.kind &&
          itemIndex == other.itemIndex &&
          paintTop == other.paintTop &&
          paintBottom == other.paintBottom &&
          isFirstSegmentOfItem == other.isFirstSegmentOfItem &&
          isLastSegmentOfItem == other.isLastSegmentOfItem &&
          listEquals(groupEntries, other.groupEntries) &&
          listEquals(groupEntryIndices, other.groupEntryIndices);

  @override
  int get hashCode => Object.hash(
    kind,
    itemIndex,
    paintTop,
    paintBottom,
    isFirstSegmentOfItem,
    isLastSegmentOfItem,
    Object.hashAll(groupEntries),
    Object.hashAll(groupEntryIndices),
  );
}

/// Returns the index where the contiguous grouped run (either groupable tool
/// calls or queued user prompts) containing [entryIndex] begins, stopping at
/// [splitBeforeEntryIndex] when provided.
int acpGroupedRunStart(
  List<AcpTimelineEntry> entries,
  int entryIndex, {
  int? splitBeforeEntryIndex,
}) {
  if (entryIndex < 0 || entryIndex >= entries.length) return entryIndex;
  final target = entries[entryIndex];
  if (isQueuedAcpPrompt(target)) {
    var start = entryIndex;
    while (start > 0 &&
        (splitBeforeEntryIndex == null || start != splitBeforeEntryIndex)) {
      if (!isQueuedAcpPrompt(entries[start - 1])) break;
      start -= 1;
    }
    return start;
  }
  return acpToolRunStart(
    entries,
    entryIndex,
    splitBeforeEntryIndex: splitBeforeEntryIndex,
  );
}

final class AcpThreadChild {
  const AcpThreadChild({
    required this.entry,
    required this.entryIndex,
    this.markdown,
    this.markdownPartIndex,
    this.markdownPartCount,
    this.userParts,
    this.userPartIndex,
    this.userPartCount,
    this.userPartSourceIndex,
    this.userTextChunkIndex,
    this.userTextChunkCount,
    this.userContinuesPreviousText = false,
    this.userContinuesIntoNextText = false,
    this.toolGroupEntries,
    this.toolGroupEntryIndices,
    this.queuedGroupEntries,
    this.queuedGroupEntryIndices,
    this.queuedStackSegment,
  });

  /// The entry this child renders in the current conversation window.
  final AcpTimelineEntry entry;

  /// Index of the top-level entry this child belongs to.
  final int entryIndex;

  final String? markdown;
  final int? markdownPartIndex;
  final int? markdownPartCount;
  final List<AcpPromptPart>? userParts;
  final int? userPartIndex;
  final int? userPartCount;
  final int? userPartSourceIndex;
  final int? userTextChunkIndex;
  final int? userTextChunkCount;
  final bool userContinuesPreviousText;
  final bool userContinuesIntoNextText;
  final List<AcpToolCallEntry>? toolGroupEntries;
  final List<int>? toolGroupEntryIndices;
  final List<AcpUserPromptEntry>? queuedGroupEntries;
  final List<int>? queuedGroupEntryIndices;
  final AcpQueuedStackSegment? queuedStackSegment;

  AcpThreadChild withUserPartCount(int count) => AcpThreadChild(
    entry: entry,
    entryIndex: entryIndex,
    markdown: markdown,
    markdownPartIndex: markdownPartIndex,
    markdownPartCount: markdownPartCount,
    userParts: userParts,
    userPartIndex: userPartIndex,
    userPartCount: count,
    userPartSourceIndex: userPartSourceIndex,
    userTextChunkIndex: userTextChunkIndex,
    userTextChunkCount: userTextChunkCount,
    userContinuesPreviousText: userContinuesPreviousText,
    userContinuesIntoNextText: userContinuesIntoNextText,
    toolGroupEntries: toolGroupEntries,
    toolGroupEntryIndices: toolGroupEntryIndices,
    queuedGroupEntries: queuedGroupEntries,
    queuedGroupEntryIndices: queuedGroupEntryIndices,
    queuedStackSegment: queuedStackSegment,
  );

  AcpThreadChild withQueuedStackSegment(AcpQueuedStackSegment segment) =>
      AcpThreadChild(
        entry: entry,
        entryIndex: entryIndex,
        markdown: markdown,
        markdownPartIndex: markdownPartIndex,
        markdownPartCount: markdownPartCount,
        userParts: userParts,
        userPartIndex: userPartIndex,
        userPartCount: userPartCount,
        userPartSourceIndex: userPartSourceIndex,
        userTextChunkIndex: userTextChunkIndex,
        userTextChunkCount: userTextChunkCount,
        userContinuesPreviousText: userContinuesPreviousText,
        userContinuesIntoNextText: userContinuesIntoNextText,
        toolGroupEntries: toolGroupEntries,
        toolGroupEntryIndices: toolGroupEntryIndices,
        queuedGroupEntries: queuedGroupEntries,
        queuedGroupEntryIndices: queuedGroupEntryIndices,
        queuedStackSegment: segment,
      );

  /// Only a virtual segment consisting of one piece of a larger fence
  /// shares its frame, scroll position and copy action with sibling rows.
  AcpMarkdownFencePart? get fencePart {
    if (markdownPartIndex case final index?) {
      return _assistantMarkdownSplits[entry]?.fencePartAt(index);
    }
    if (userTextChunkIndex case final index?) {
      final part = (entry as AcpUserPromptEntry).parts[userPartSourceIndex!];
      return acpUserTextPartSplit(part as AcpTextPart).fencePartAt(index);
    }
    return null;
  }

  /// The source offset stays fixed even if the opener moves to a new row
  /// as more of a streaming reply arrives.
  int? openFenceStart() {
    final message = entry;
    if (message is! AcpAssistantMessageEntry ||
        (markdownPartIndex ?? 0) != (markdownPartCount ?? 1) - 1) {
      return null;
    }
    // The renderable segment can have a synthetic closing marker. Inspect
    // the original tail to tell whether the agent is still writing code.
    final split = _assistantMarkdownSplits[message];
    final source = split?.hasDataImage == false
        ? message.markdown
        : normalizeAcpMarkdownDataImages(message.markdown);
    return acpOpenFenceStart(source, split?.sourceStarts.last ?? 0);
  }

  bool get isEntryContinuation =>
      (markdownPartIndex ?? 0) > 0 ||
      (userPartIndex ?? 0) > 0 ||
      (queuedStackSegment != null && !queuedStackSegment!.paintTop);

  /// Whether this child is the first row emitted for [entry].
  bool get isFirstChildOfEntry =>
      !isEntryContinuation &&
      !(entry is AcpStatusEntry && markdownPartIndex != null);

  /// Whether this child is the last row emitted for [entry] under
  /// [expandedActivities].
  bool isLastChildOfEntry(Set<String> expandedActivities) {
    if (userPartIndex != null && userPartCount != null) {
      return userPartIndex == userPartCount! - 1;
    }
    if (markdownPartIndex != null && markdownPartCount != null) {
      return markdownPartIndex == markdownPartCount! - 1;
    }
    if (entry is AcpStatusEntry && (entry as AcpStatusEntry).body != null) {
      return !expandedActivities.contains(entry.id);
    }
    return true;
  }

  bool get isToolGroup => (toolGroupEntries?.length ?? 0) >= 2;

  bool get isQueuedGroup =>
      queuedGroupEntries != null && queuedGroupEntries!.isNotEmpty;

  bool get isQueuedStackSegment => queuedStackSegment != null;

  AcpTimelineEntry get lastEntry =>
      toolGroupEntries?.last ?? queuedGroupEntries?.last ?? entry;

  int get lastEntryIndex =>
      toolGroupEntryIndices?.last ??
      queuedGroupEntryIndices?.last ??
      entryIndex;

  String get keyValue {
    if (toolGroupEntries case final group? when group.length >= 2) {
      return 'tool-group-${group.first.id}';
    }
    if (queuedGroupEntries case final group? when group.isNotEmpty) {
      return 'queued-group-${group.first.id}';
    }
    if (queuedStackSegment case final segment?
        when segment.kind == AcpQueuedStackSegmentKind.header) {
      return 'queued-stack-header-${segment.groupEntries.first.id}';
    }
    final markdownPart = markdownPartIndex;
    if (entry is AcpStatusEntry && markdownPart != null) {
      return '${entry.id}-body-part-$markdownPart';
    }
    if (markdownPart != null && markdownPart > 0) {
      return '${entry.id}-markdown-part-$markdownPart';
    }
    final userSourcePart = userPartSourceIndex;
    if (userSourcePart != null) {
      return acpUserPromptSegmentKey(
        entry.id,
        sourcePartIndex: userSourcePart,
        chunkIndex: userTextChunkIndex ?? 0,
      );
    }
    final userPart = userPartIndex;
    if (userPart != null && userPart > 0) {
      return '${entry.id}-user-part-$userPart';
    }
    return entry.id;
  }
}

List<AcpThreadChild> buildAcpThreadChildren(
  List<AcpTimelineEntry> entries, {
  required int startEntryIndex,
  int? endEntryIndex,
  int? splitBeforeEntryIndex,
  Set<String>? expandedActivities = const {},
  bool queuedStackExpanded = false,
}) {
  final children = <AcpThreadChild>[];
  final end = endEntryIndex ?? entries.length;
  var entryIndex = startEntryIndex;
  while (entryIndex < end) {
    final entry = entries[entryIndex];
    if (entry is AcpToolCallEntry && isGroupableAcpToolCall(entry)) {
      final run = <AcpToolCallEntry>[entry];
      final runIndices = <int>[entryIndex];
      entryIndex += 1;
      while (entryIndex < end &&
          (splitBeforeEntryIndex == null ||
              entryIndex != splitBeforeEntryIndex)) {
        final next = entries[entryIndex];
        if (next is! AcpToolCallEntry || !isGroupableAcpToolCall(next)) {
          break;
        }
        run.add(next);
        runIndices.add(entryIndex);
        entryIndex += 1;
      }
      children.add(
        AcpThreadChild(
          entry: entry,
          entryIndex: runIndices.first,
          toolGroupEntries: run.length > 1 ? List.unmodifiable(run) : null,
          toolGroupEntryIndices: run.length > 1
              ? List.unmodifiable(runIndices)
              : null,
        ),
      );
      continue;
    }
    // Transcript search passes `expandedActivities == null` and needs
    // part- and chunk-specific child keys for every queued prompt rather than
    // a single collapsed group key.
    if (entry is AcpUserPromptEntry &&
        entry.queued &&
        expandedActivities != null) {
      final run = <AcpUserPromptEntry>[entry];
      final runIndices = <int>[entryIndex];
      entryIndex += 1;
      while (entryIndex < end &&
          (splitBeforeEntryIndex == null ||
              entryIndex != splitBeforeEntryIndex)) {
        final next = entries[entryIndex];
        if (next is! AcpUserPromptEntry || !next.queued) break;
        run.add(next);
        runIndices.add(entryIndex);
        entryIndex += 1;
      }
      if (queuedStackExpanded &&
          run.any(
            (queuedEntry) =>
                hasExpandedVirtualAcpUserText(queuedEntry, expandedActivities),
          )) {
        _addQueuedStackSegments(children, run, runIndices, expandedActivities);
      } else {
        children.add(
          AcpThreadChild(
            entry: entry,
            entryIndex: runIndices.first,
            queuedGroupEntries: List.unmodifiable(run),
            queuedGroupEntryIndices: List.unmodifiable(runIndices),
          ),
        );
      }
      continue;
    }
    _addEntryChildren(children, entry, entryIndex, expandedActivities);
    entryIndex += 1;
  }
  return children;
}

void _addQueuedStackSegments(
  List<AcpThreadChild> children,
  List<AcpUserPromptEntry> run,
  List<int> runIndices,
  Set<String> expandedActivities,
) {
  final groupEntries = List<AcpUserPromptEntry>.unmodifiable(run);
  final groupEntryIndices = List<int>.unmodifiable(runIndices);
  children.add(
    AcpThreadChild(
      entry: groupEntries.first,
      entryIndex: groupEntryIndices.first,
      queuedStackSegment: AcpQueuedStackSegment(
        kind: AcpQueuedStackSegmentKind.header,
        groupEntries: groupEntries,
        groupEntryIndices: groupEntryIndices,
        itemIndex: 0,
        paintTop: true,
        paintBottom: false,
      ),
    ),
  );
  for (var itemIndex = 0; itemIndex < groupEntries.length; itemIndex++) {
    final item = groupEntries[itemIndex];
    final itemEntryIndex = groupEntryIndices[itemIndex];
    final isLastItem = itemIndex == groupEntries.length - 1;
    final itemChildren = <AcpThreadChild>[];
    _addEntryChildren(itemChildren, item, itemEntryIndex, expandedActivities);
    for (var segIndex = 0; segIndex < itemChildren.length; segIndex++) {
      final isFirst = segIndex == 0;
      final isLast = segIndex == itemChildren.length - 1;
      children.add(
        itemChildren[segIndex].withQueuedStackSegment(
          AcpQueuedStackSegment(
            kind: AcpQueuedStackSegmentKind.item,
            groupEntries: groupEntries,
            groupEntryIndices: groupEntryIndices,
            itemIndex: itemIndex,
            paintTop: false,
            paintBottom: isLastItem && isLast,
            isFirstSegmentOfItem: isFirst,
            isLastSegmentOfItem: isLast,
          ),
        ),
      );
    }
  }
}

/// Estimates how many [AcpThreadChild] rows entries in
/// `[startEntryIndex, endEntryIndex)` will produce without splitting Markdown
/// or text payloads.
int estimateAcpThreadChildCount(
  List<AcpTimelineEntry> entries, {
  required int startEntryIndex,
  int? endEntryIndex,
  int? splitBeforeEntryIndex,
  Set<String>? expandedActivities = const {},
  bool queuedStackExpanded = false,
}) {
  final end = endEntryIndex ?? entries.length;
  var count = 0;
  var entryIndex = startEntryIndex;
  while (entryIndex < end) {
    final entry = entries[entryIndex];
    if (entry is AcpToolCallEntry && isGroupableAcpToolCall(entry)) {
      entryIndex += 1;
      while (entryIndex < end &&
          (splitBeforeEntryIndex == null ||
              entryIndex != splitBeforeEntryIndex)) {
        final next = entries[entryIndex];
        if (next is! AcpToolCallEntry || !isGroupableAcpToolCall(next)) {
          break;
        }
        entryIndex += 1;
      }
      count += 1;
      continue;
    }
    if (entry is AcpUserPromptEntry &&
        entry.queued &&
        expandedActivities != null) {
      final run = <AcpUserPromptEntry>[entry];
      entryIndex += 1;
      while (entryIndex < end &&
          (splitBeforeEntryIndex == null ||
              entryIndex != splitBeforeEntryIndex)) {
        final next = entries[entryIndex];
        if (next is! AcpUserPromptEntry || !next.queued) break;
        run.add(next);
        entryIndex += 1;
      }
      if (queuedStackExpanded &&
          run.any(
            (queuedEntry) =>
                hasExpandedVirtualAcpUserText(queuedEntry, expandedActivities),
          )) {
        count += 1;
        for (final queuedEntry in run) {
          count += _estimateEntryChildCount(queuedEntry, expandedActivities);
        }
      } else {
        count += 1;
      }
      continue;
    }
    count += _estimateEntryChildCount(entry, expandedActivities);
    entryIndex += 1;
  }
  return count;
}

int _estimateEntryChildCount(
  AcpTimelineEntry entry,
  Set<String>? expandedActivities,
) {
  if (entry case AcpUserPromptEntry(:final parts)
      when _userPromptUsesPartSegments(entry)) {
    var segments = 0;
    for (var i = 0; i < parts.length; i++) {
      if (parts[i] case AcpTextPart(:final text)
          when text.length > kAcpTextVirtualChunkChars &&
              isAcpUserPromptPartExpanded(entry, i, expandedActivities)) {
        segments += (text.length / kAcpTextVirtualChunkChars).ceil();
      } else {
        segments += 1;
      }
    }
    return segments;
  }
  final activity = entry is AcpStatusEntry && entry.body != null;
  if (activity) {
    if (expandedActivities != null && !expandedActivities.contains(entry.id)) {
      return 1;
    }
    final markdown = entry.body!.markdown;
    final bodyChunks = markdown.length > kAcpMarkdownVirtualChunkChars
        ? (markdown.length / kAcpMarkdownVirtualChunkChars).ceil()
        : 1;
    return 1 + bodyChunks;
  }
  final markdown = acpThreadMarkdown(entry);
  if (markdown != null && markdown.length > kAcpMarkdownVirtualChunkChars) {
    return (markdown.length / kAcpMarkdownVirtualChunkChars).ceil();
  }
  return 1;
}

void _addEntryChildren(
  List<AcpThreadChild> children,
  AcpTimelineEntry entry,
  int entryIndex,
  Set<String>? expandedActivities,
) {
  if (entry case AcpUserPromptEntry(:final parts)
      when _userPromptUsesPartSegments(entry)) {
    final built = <AcpThreadChild>[];
    for (var sourceIndex = 0; sourceIndex < parts.length; sourceIndex++) {
      final part = parts[sourceIndex];
      if (part case AcpTextPart(:final text)
          when text.length > kAcpTextVirtualChunkChars &&
              isAcpUserPromptPartExpanded(
                entry,
                sourceIndex,
                expandedActivities,
              )) {
        final chunks = acpUserTextPartSplit(part).chunks;
        for (var chunkIndex = 0; chunkIndex < chunks.length; chunkIndex++) {
          built.add(
            AcpThreadChild(
              entry: entry,
              entryIndex: entryIndex,
              userParts: <AcpPromptPart>[AcpTextPart(chunks[chunkIndex])],
              userPartIndex: built.length,
              userPartSourceIndex: sourceIndex,
              userTextChunkIndex: chunkIndex,
              userTextChunkCount: chunks.length,
              userContinuesPreviousText: chunkIndex > 0,
              userContinuesIntoNextText: chunkIndex < chunks.length - 1,
            ),
          );
        }
      } else {
        built.add(
          AcpThreadChild(
            entry: entry,
            entryIndex: entryIndex,
            userParts: <AcpPromptPart>[part],
            userPartIndex: built.length,
            userPartSourceIndex: sourceIndex,
          ),
        );
      }
    }
    final total = built.length;
    for (final child in built) {
      children.add(child.withUserPartCount(total));
    }
    return;
  }
  final activity = entry is AcpStatusEntry && entry.body != null;
  if (activity) {
    children.add(AcpThreadChild(entry: entry, entryIndex: entryIndex));
    if (expandedActivities != null && !expandedActivities.contains(entry.id)) {
      return;
    }
  }
  final markdown = acpThreadMarkdown(entry);
  if (markdown != null &&
      (activity || markdown.length > kAcpMarkdownVirtualChunkChars)) {
    final chunks = _resolveAssistantMarkdownChunks(entry, markdown);
    for (var partIndex = 0; partIndex < chunks.length; partIndex++) {
      children.add(
        AcpThreadChild(
          entry: entry,
          entryIndex: entryIndex,
          markdown: chunks[partIndex],
          markdownPartIndex: partIndex,
          markdownPartCount: chunks.length,
        ),
      );
    }
    return;
  }
  children.add(AcpThreadChild(entry: entry, entryIndex: entryIndex));
}

({
  int startEntryIndex,
  List<AcpThreadChild> children,
  int initialVisibleChildren,
})
projectAcpThreadWindow(
  List<AcpTimelineEntry> entries, {
  int? splitBeforeEntryIndex,
  Set<String>? expandedActivities = const {},
  bool queuedStackExpanded = false,
}) {
  var startEntryIndex = entries.length;
  var initialVisibleChildren = 0;
  var sourceChars = 0;
  final children = <AcpThreadChild>[];
  entries:
  while (startEntryIndex > 0 &&
      initialVisibleChildren < _maxInitialTailChildren &&
      sourceChars < _maxInitialTailSourceChars) {
    final runStart = acpGroupedRunStart(
      entries,
      startEntryIndex - 1,
      splitBeforeEntryIndex: splitBeforeEntryIndex,
    );
    final entryChildren = buildAcpThreadChildren(
      entries,
      startEntryIndex: runStart,
      endEntryIndex: startEntryIndex,
      splitBeforeEntryIndex: splitBeforeEntryIndex,
      expandedActivities: expandedActivities,
      queuedStackExpanded: queuedStackExpanded,
    );
    startEntryIndex = runStart;
    children.insertAll(0, entryChildren);
    // Budget each rendered entry newest first.
    var unitEnd = entryChildren.length;
    while (unitEnd > 0) {
      final unitChild = entryChildren[unitEnd - 1];
      final unitEntry = unitChild.entry;
      var unitStart = unitEnd - 1;
      while (unitStart > 0 &&
          identical(entryChildren[unitStart - 1].entry, unitEntry)) {
        unitStart -= 1;
      }
      final unitSourceChars = unitChild.isToolGroup
          ? math.min(1024, 128 * unitChild.toolGroupEntries!.length)
          : unitChild.isQueuedGroup
          ? math.min(1024, 128 * unitChild.queuedGroupEntries!.length)
          : switch (unitEntry) {
              AcpUserPromptEntry(:final parts) => () {
                var total = 0;
                for (var i = 0; i < parts.length; i++) {
                  if (parts[i] case AcpTextPart(:final text)) {
                    total +=
                        shouldCollapseAcpUserText(text) &&
                            !isAcpUserPromptPartExpanded(
                              unitEntry,
                              i,
                              expandedActivities,
                            )
                        ? 256
                        : text.length;
                  }
                }
                return total;
              }(),
              AcpThoughtEntry(:final markdown) => markdown.length,
              AcpPlanEntry(:final plan) => plan.markdown?.length ?? 128,
              AcpAssistantMessageEntry(:final markdown) => markdown.length,
              AcpStatusEntry(:final body?)
                  when expandedActivities == null ||
                      expandedActivities.contains(unitEntry.id) =>
                body.markdown.length,
              _ => 128,
            };
      final last = entryChildren[unitEnd - 1];
      var unitHasVirtualChunks = (last.markdownPartCount ?? 1) > 1;
      if (!unitHasVirtualChunks) {
        for (var i = unitStart; i < unitEnd; i++) {
          if ((entryChildren[i].userTextChunkCount ?? 1) > 1) {
            unitHasVirtualChunks = true;
            break;
          }
        }
      }
      if (unitHasVirtualChunks ||
          unitSourceChars > _maxInitialTailSourceChars) {
        // For oversized content, mount only its final virtual segment plus any
        // already-selected lightweight rows after it. This is the critical
        // bottom-first path: no older Markdown participates in initial layout.
        initialVisibleChildren += 1;
        break entries;
      }
      initialVisibleChildren += unitEnd - unitStart;
      sourceChars += unitSourceChars;
      unitEnd = unitStart;
      if (initialVisibleChildren >= _maxInitialTailChildren ||
          sourceChars >= _maxInitialTailSourceChars) {
        break entries;
      }
    }
  }
  return (
    startEntryIndex: startEntryIndex,
    children: children,
    initialVisibleChildren: children.isEmpty
        ? 0
        : initialVisibleChildren.clamp(1, children.length),
  );
}
