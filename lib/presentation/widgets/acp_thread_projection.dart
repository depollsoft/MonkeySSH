// ignore_for_file: public_member_api_docs

import 'dart:math' as math;

import '../models/acp_timeline.dart';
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
    for (final rune in part.text.runes) {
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
        ? '${value.substring(0, maxLength - 1)}…'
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
  return summary.length <= 240 ? summary : '${summary.substring(0, 239)}…';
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

final Expando<List<String>> _assistantMarkdownChunks = Expando<List<String>>(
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
  final cached = _assistantMarkdownChunks[entry];
  if (cached != null) return cached;
  if (markdown.length <= kAcpMarkdownVirtualChunkChars) {
    final single = <String>[markdown];
    _assistantMarkdownChunks[entry] = single;
    return single;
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
  _assistantMarkdownChunks[entry] = next.chunks;
  return next.chunks;
}

final Expando<List<List<AcpPromptPart>>> _userPromptSegments =
    Expando<List<List<AcpPromptPart>>>('ACP virtual user prompt segments');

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
    this.toolGroupEntries,
    this.toolGroupEntryIndices,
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
  final List<AcpToolCallEntry>? toolGroupEntries;
  final List<int>? toolGroupEntryIndices;

  bool get isEntryContinuation =>
      (markdownPartIndex ?? 0) > 0 || (userPartIndex ?? 0) > 0;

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

  AcpTimelineEntry get lastEntry => toolGroupEntries?.last ?? entry;

  int get lastEntryIndex => toolGroupEntryIndices?.last ?? entryIndex;

  String get keyValue {
    if (toolGroupEntries case final group? when group.length >= 2) {
      return 'tool-group-${group.first.id}';
    }
    final markdownPart = markdownPartIndex;
    if (entry is AcpStatusEntry && markdownPart != null) {
      return '${entry.id}-body-part-$markdownPart';
    }
    if (markdownPart != null && markdownPart > 0) {
      return '${entry.id}-markdown-part-$markdownPart';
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
    _addEntryChildren(children, entry, entryIndex, expandedActivities);
    entryIndex += 1;
  }
  return children;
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
      when parts.any(
        (part) =>
            part is AcpTextPart && part.text.length > kAcpTextVirtualChunkChars,
      )) {
    var segments = 0;
    for (final part in parts) {
      if (part case AcpTextPart(:final text)
          when text.length > kAcpTextVirtualChunkChars) {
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
      when parts.any(
        (part) =>
            part is AcpTextPart && part.text.length > kAcpTextVirtualChunkChars,
      )) {
    final segments = _userPromptSegments[entry] ??= <List<AcpPromptPart>>[
      for (final part in parts)
        if (part case AcpTextPart(:final text)
            when text.length > kAcpTextVirtualChunkChars)
          for (final chunk in splitAcpTextForVirtualization(text))
            <AcpPromptPart>[AcpTextPart(chunk)]
        else
          <AcpPromptPart>[part],
    ];
    for (var partIndex = 0; partIndex < segments.length; partIndex++) {
      children.add(
        AcpThreadChild(
          entry: entry,
          entryIndex: entryIndex,
          userParts: segments[partIndex],
          userPartIndex: partIndex,
          userPartCount: segments.length,
        ),
      );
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
}) {
  var startEntryIndex = entries.length;
  var initialVisibleChildren = 0;
  var sourceChars = 0;
  final children = <AcpThreadChild>[];
  entries:
  while (startEntryIndex > 0 &&
      initialVisibleChildren < _maxInitialTailChildren &&
      sourceChars < _maxInitialTailSourceChars) {
    final runStart = acpToolRunStart(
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
          : switch (unitEntry) {
              AcpUserPromptEntry(:final parts) =>
                parts.whereType<AcpTextPart>().fold(
                  0,
                  (length, part) => length + part.text.length,
                ),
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
      if ((last.markdownPartCount ?? last.userPartCount ?? 1) > 1 ||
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
