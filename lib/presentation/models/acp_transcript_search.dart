/// Find-in-transcript for a native agent chat.
///
/// Matching runs over each rendered entry's whole text, so a phrase split by
/// a virtual segment boundary is still found, and every match names the exact
/// list child to scroll to. The query and the transcript are user content:
/// nothing here logs or persists either.
library;

import 'package:flutter/foundation.dart';

import '../widgets/acp_markdown_data_images.dart';
import '../widgets/acp_markdown_virtualization.dart';
import '../widgets/acp_thread_projection.dart';
import 'acp_timeline.dart';

/// Most matches one search reports. When there are more, the newest ones are
/// kept, since a chat is read from the bottom.
const int kAcpTranscriptSearchMaxMatches = 999;

/// Characters of context kept before a match in its snippet.
const int _snippetLeadingChars = 32;

/// Characters of context kept after a match in its snippet.
const int _snippetTrailingChars = 96;

/// Inline payloads are not searchable text: a short query would otherwise
/// match random image bytes. A base64 payload wrapped across lines is
/// [acpBase64DataUriPattern].
final RegExp _dataUriPattern = RegExp(r'data:[^,\s)>"]*,[^\s)>"]*');

final RegExp _whitespaceRun = RegExp(r'\s+');

/// Where a transcript search match was found.
enum AcpTranscriptMatchSource {
  /// A prompt the user sent.
  user,

  /// An agent reply.
  agent,

  /// The agent's reasoning, collapsed by default.
  reasoning,

  /// A tool call's title, input, output, diff or locations.
  tool,

  /// A plan item.
  plan,

  /// A status, stop reason or error line.
  status,
}

/// Short context around a match, split so the match itself can be styled.
@immutable
final class AcpTranscriptSnippet {
  /// Creates a snippet.
  const AcpTranscriptSnippet({
    required this.before,
    required this.match,
    required this.after,
  });

  /// Context before the match, with whitespace collapsed.
  final String before;

  /// The matched text as it appears in the transcript.
  final String match;

  /// Context after the match, with whitespace collapsed.
  final String after;
}

/// One occurrence of the query in the loaded transcript.
final class AcpTranscriptMatch {
  AcpTranscriptMatch._({
    required this.entryIndex,
    required _EntryText text,
    required this.start,
    required this.length,
  }) : _text = text,
       childKey = text.childKeyAt(start);

  final _EntryText _text;

  /// Index of the top-level timeline entry containing the match.
  final int entryIndex;

  /// Key of the rendered thread child where the match starts.
  final String childKey;

  /// Offset of the match in its entry's searchable text.
  final int start;

  /// Length of the match in its entry's searchable text.
  final int length;

  /// Where the match was found.
  AcpTranscriptMatchSource get source => _text.source;

  /// Identifier of the entry that renders the match. For a nested subagent
  /// entry this differs from the top-level entry at [entryIndex].
  String get entryId => _text.entryId;

  /// Context around the match, built on first use.
  late final AcpTranscriptSnippet snippet = _buildSnippet(
    _text.text,
    start,
    length,
  );
}

/// Outcome of searching a loaded transcript.
@immutable
final class AcpTranscriptSearchResult {
  /// Creates a search result.
  const AcpTranscriptSearchResult({
    required this.matches,
    required this.capped,
  });

  /// An empty result.
  static const empty = AcpTranscriptSearchResult(
    matches: <AcpTranscriptMatch>[],
    capped: false,
  );

  /// Matches in transcript order: the newest [kAcpTranscriptSearchMaxMatches]
  /// when there are more.
  final List<AcpTranscriptMatch> matches;

  /// Whether older occurrences exist beyond [matches].
  final bool capped;
}

/// Searchable text for a transcript, cached per immutable entry.
///
/// Holds lower-cased copies of searched text while it lives; the search
/// controller drops its index when search closes. Re-searching after new
/// output streams in only re-reads the entries that changed.
final class AcpTranscriptSearchIndex {
  final Expando<List<_EntryText>> _texts = Expando<List<_EntryText>>(
    'ACP transcript search text',
  );
  final Expando<_EntryMatches> _matches = Expando<_EntryMatches>(
    'ACP transcript search matches',
  );

  /// Finds every case-insensitive occurrence of [query] in [entries].
  ///
  /// User prompts, agent replies, reasoning, tool titles, input, output,
  /// diffs and locations, plan items and status lines are searched; inline
  /// image and audio payloads are not. Matches do not overlap and follow the
  /// thread's order, including nested subagent transcripts.
  AcpTranscriptSearchResult search(
    List<AcpTimelineEntry> entries,
    String query, {
    int maxMatches = kAcpTranscriptSearchMaxMatches,
  }) {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty || entries.isEmpty) {
      return AcpTranscriptSearchResult.empty;
    }
    final newestFirst = <AcpTranscriptMatch>[];
    var capped = false;
    outer:
    for (var entryIndex = entries.length - 1; entryIndex >= 0; entryIndex--) {
      final found = _matchesFor(entries, entryIndex, needle, maxMatches);
      for (final (text, foldedStart) in found.newestFirst) {
        if (newestFirst.length >= maxMatches) {
          capped = true;
          break outer;
        }
        final (start, length) = text.originalRange(foldedStart, needle.length);
        newestFirst.add(
          AcpTranscriptMatch._(
            entryIndex: entryIndex,
            text: text,
            start: start,
            length: length,
          ),
        );
      }
      if (found.overflow) {
        capped = true;
        break;
      }
    }
    return AcpTranscriptSearchResult(
      matches: List<AcpTranscriptMatch>.unmodifiable(newestFirst.reversed),
      capped: capped,
    );
  }

  /// The newest occurrences of [needle] in one entry, at most [limit],
  /// scanning backwards so a frequent query never records more than it can
  /// show.
  _EntryMatches _matchesFor(
    List<AcpTimelineEntry> entries,
    int entryIndex,
    String needle,
    int limit,
  ) {
    final entry = entries[entryIndex];
    final cached = _matches[entry];
    if (cached != null && cached.needle == needle && cached.limit == limit) {
      return cached;
    }
    final newestFirst = <(_EntryText, int)>[];
    var overflow = false;
    final texts = _textsFor(entries, entryIndex);
    scan:
    for (var textIndex = texts.length - 1; textIndex >= 0; textIndex--) {
      final text = texts[textIndex];
      var before = text.folded.length - needle.length;
      while (before >= 0) {
        final index = text.folded.lastIndexOf(needle, before);
        if (index < 0) break;
        if (newestFirst.length >= limit) {
          overflow = true;
          break scan;
        }
        newestFirst.add((text, index));
        before = index - needle.length;
      }
    }
    return _matches[entry] = _EntryMatches(
      needle,
      limit,
      newestFirst,
      overflow: overflow,
    );
  }

  List<_EntryText> _textsFor(List<AcpTimelineEntry> entries, int entryIndex) =>
      _textsOf(entries[entryIndex]);

  /// The searchable text of [entry], cached per entry. A subagent transcript
  /// is rebuilt on every mapping while the entries nested in it are not, so
  /// its text is gathered from theirs.
  List<_EntryText> _textsOf(AcpTimelineEntry entry) {
    if (entry case AcpSubagentTranscriptEntry(allEntries: final nested)) {
      return [for (final child in nested) ..._textsOf(child)];
    }
    return _texts[entry] ??= _buildTexts(entry);
  }

  List<_EntryText> _buildTexts(AcpTimelineEntry entry) {
    debugEntryTextBuilds++;
    return _buildEntryTexts(
      buildAcpThreadChildren(
        [entry],
        startEntryIndex: 0,
        endEntryIndex: 1,
        expandedActivities: null,
      ),
    );
  }

  /// How many entries' searchable text this index has built.
  @visibleForTesting
  int debugEntryTextBuilds = 0;
}

/// Finds every case-insensitive occurrence of [query] in [entries] without
/// keeping a cache; see [AcpTranscriptSearchIndex.search].
AcpTranscriptSearchResult searchAcpTranscript(
  List<AcpTimelineEntry> entries,
  String query, {
  int maxMatches = kAcpTranscriptSearchMaxMatches,
}) => AcpTranscriptSearchIndex().search(entries, query, maxMatches: maxMatches);

final class _EntryMatches {
  const _EntryMatches(
    this.needle,
    this.limit,
    this.newestFirst, {
    required this.overflow,
  });

  final String needle;
  final int limit;

  /// Occurrences, newest first, at most [limit].
  final List<(_EntryText, int)> newestFirst;

  /// Whether older occurrences exist beyond [newestFirst].
  final bool overflow;
}

/// The whole searchable text of one rendered entry, which the thread may
/// split across several virtual segments.
final class _EntryText {
  factory _EntryText({
    required String entryId,
    required AcpTranscriptMatchSource source,
    required String text,
    required List<int> segmentStarts,
    required List<String> segmentKeys,
  }) {
    final (folded, toOriginal) = _fold(text);
    return _EntryText._(
      entryId: entryId,
      source: source,
      text: text,
      folded: folded,
      toOriginal: toOriginal,
      segmentStarts: segmentStarts,
      segmentKeys: segmentKeys,
    );
  }

  _EntryText._({
    required this.entryId,
    required this.source,
    required this.text,
    required this.folded,
    required this.toOriginal,
    required this.segmentStarts,
    required this.segmentKeys,
  });

  final String entryId;
  final AcpTranscriptMatchSource source;
  final String text;

  /// [text] lower-cased for matching.
  final String folded;

  /// Maps each offset in [folded] (and its end) to [text], when lower-casing
  /// changed lengths; `null` when the offsets already line up.
  final List<int>? toOriginal;

  final List<int> segmentStarts;
  final List<String> segmentKeys;

  /// The original-text range of a match found at [foldedStart] in [folded].
  /// A match that ends inside a character that lower-cased to several code
  /// units covers that whole character.
  (int, int) originalRange(int foldedStart, int foldedLength) {
    final map = toOriginal;
    if (map == null) return (foldedStart, foldedLength);
    final start = map[foldedStart];
    var endIndex = foldedStart + foldedLength;
    while (endIndex < map.length - 1 && map[endIndex] == map[endIndex - 1]) {
      endIndex++;
    }
    return (start, map[endIndex] - start);
  }

  /// The key of the segment holding [offset].
  String childKeyAt(int offset) {
    var segment = 0;
    while (segment + 1 < segmentStarts.length &&
        segmentStarts[segment + 1] <= offset) {
      segment++;
    }
    return segmentKeys[segment];
  }
}

List<_EntryText> _buildEntryTexts(List<AcpThreadChild> children) {
  final texts = <_EntryText>[];
  var index = 0;
  while (index < children.length) {
    final entry = children[index].entry;
    final buffer = StringBuffer();
    var starts = <int>[];
    final keys = <String>[];
    final first = index;
    while (index < children.length && identical(children[index].entry, entry)) {
      // A prompt can mix attachments and several independently split parts.
      // Index each split part once, without the extra fences used for display.
      final child = children[index];
      if (entry is AcpUserPromptEntry && child.userTextChunkIndex == 0) {
        final part = entry.parts[child.userPartSourceIndex!] as AcpTextPart;
        final split = acpUserTextPartSplit(part);
        for (final start in split.sourceStarts) {
          starts.add(buffer.length + start);
          keys.add(children[index++].keyValue);
        }
        buffer.write(
          _withoutDataUris(normalizeAcpMarkdownDataImages(part.text)),
        );
        continue;
      }
      starts.add(buffer.length);
      keys.add(child.keyValue);
      // A wrapped image is joined as the thread joins it to render, so its
      // payload is masked whole. Every segment starts at its own offset in
      // the buffer, so the shorter text still maps to the right child.
      buffer.write(
        _withoutDataUris(normalizeAcpMarkdownDataImages(_segmentText(child))),
      );
      index++;
    }
    var text = buffer.toString();
    // A long reply's segments repeat fence lines to stay valid on their own.
    // Match its own text instead and place matches by where each segment
    // starts in it.
    final markdown = acpThreadMarkdown(entry);
    if (markdown != null && keys.length > 1) {
      final sourceStarts = <int>[];
      splitAcpMarkdownForVirtualization(markdown, sourceStarts: sourceStarts);
      final hasHeader = entry is AcpStatusEntry;
      if (sourceStarts.length + (hasHeader ? 1 : 0) == keys.length) {
        final prefix = hasHeader ? '${_segmentText(children[first])}\n' : '';
        text =
            prefix + _withoutDataUris(normalizeAcpMarkdownDataImages(markdown));
        starts = [
          if (hasHeader) 0,
          for (final start in sourceStarts) prefix.length + start,
        ];
      }
    }
    final source = _sourceOf(entry);
    if (source == null || text.isEmpty) continue;
    texts.add(
      _EntryText(
        entryId: entry.id,
        source: source,
        text: text,
        segmentStarts: starts,
        segmentKeys: keys,
      ),
    );
  }
  return texts;
}

AcpTranscriptMatchSource? _sourceOf(AcpTimelineEntry entry) => switch (entry) {
  AcpQuestionResponseEntry() ||
  AcpUserPromptEntry() => AcpTranscriptMatchSource.user,
  AcpAssistantMessageEntry() => AcpTranscriptMatchSource.agent,
  AcpThoughtEntry() => AcpTranscriptMatchSource.reasoning,
  AcpToolCallEntry() => AcpTranscriptMatchSource.tool,
  AcpPlanEntry() => AcpTranscriptMatchSource.plan,
  AcpStatusEntry() => AcpTranscriptMatchSource.status,
  AcpModelChangeEntry() => AcpTranscriptMatchSource.status,
  AcpInlineTerminalEntry() => AcpTranscriptMatchSource.tool,
  // A subagent transcript's own row is only its header; its descendants are
  // separate children and are searched individually.
  AcpSubagentTranscriptEntry() || AcpUsageEntry() => null,
};

/// Lower-cases [text] for matching against a lower-cased query.
///
/// A few characters (such as `İ`) lower-case to more than one code unit.
/// Then a map from every folded offset back to [text] comes with it, so a
/// match still points at the original characters.
(String, List<int>?) _fold(String text) {
  final lower = text.toLowerCase();
  if (lower.length == text.length) return (lower, null);
  final folded = StringBuffer();
  final toOriginal = <int>[];
  var offset = 0;
  for (final rune in text.runes) {
    final original = String.fromCharCode(rune);
    final lowered = original.toLowerCase();
    for (var unit = 0; unit < lowered.length; unit++) {
      toOriginal.add(offset);
    }
    folded.write(lowered);
    offset += original.length;
  }
  toOriginal.add(offset);
  return (folded.toString(), toOriginal);
}

/// The text one rendered segment contributes. Segments of a split entry
/// concatenate back to the entry's text, so phrases across a split match.
String _segmentText(AcpThreadChild child) {
  final segment = child.userParts;
  if (segment != null) return _promptText(segment);
  final markdown = child.markdown;
  if (markdown != null) return markdown;
  return switch (child.entry) {
    AcpUserPromptEntry(:final parts) => _promptText(parts),
    AcpAssistantMessageEntry(:final markdown) => markdown,
    AcpThoughtEntry(:final title, :final markdown) => _joinNonEmpty([
      title,
      markdown,
    ]),
    AcpToolCallEntry(:final toolCall) => _toolText(toolCall),
    AcpPlanEntry(:final plan) => _joinNonEmpty([
      plan.markdown,
      for (final item in plan.items) item.title,
    ]),
    AcpStatusEntry(:final message, :final detail) => _joinNonEmpty([
      message,
      detail,
    ]),
    AcpQuestionResponseEntry(:final displayText) ||
    AcpModelChangeEntry(:final displayText) => displayText,
    AcpInlineTerminalEntry(
      :final prefix,
      :final command,
      :final cwd,
      :final output,
    ) =>
      _joinNonEmpty(['$prefix$command', cwd, output]),
    AcpSubagentTranscriptEntry() || AcpUsageEntry() => '',
  };
}

String _promptText(List<AcpPromptPart> parts) => [
  for (final part in parts)
    switch (part) {
      AcpTextPart(:final text) => text,
      AcpImagePart(:final image) => '\n${image.label ?? ''}\n',
      AcpAudioPart(:final clip) => '\n${clip.label ?? ''}\n',
      AcpResourcePart(:final resource) => '\n${resource.displayName}\n',
    },
].join();

String _toolText(AcpToolCall call) {
  final presentation = call.presentation;
  final parts = <String>[];
  final seen = <String>{};
  void addUnique(String? value) {
    if (value == null || value.isEmpty) return;
    final key = value.trim();
    if (key.isEmpty || !seen.add(key)) return;
    parts.add(value);
  }

  addUnique(call.title);
  addUnique(call.name);
  addUnique(call.subject);
  addUnique(call.reason);
  addUnique(call.rawInput);
  addUnique(call.rawOutput);
  if (presentation is AcpCommandToolPresentation) {
    addUnique(presentation.command);
    addUnique(presentation.streamedOutput);
    addUnique(presentation.stdout);
    addUnique(presentation.stderr);
  }
  if (presentation is AcpEditToolPresentation) {
    addUnique(presentation.textBeforeDiffs);
  }
  for (final location in call.locations) {
    addUnique(location.path);
  }
  for (final diff in call.diffs) {
    addUnique(diff.path);
    addUnique(diff.unifiedDiff);
  }
  for (final resource in call.resources) {
    addUnique(resource.displayName);
    addUnique(resource.text);
  }
  return parts.join('\n');
}

/// Masks inline payloads, including the rest of a base64 payload wrapped
/// onto following lines, with spaces of the same length, so offsets into the
/// text still line up with the rendered segments.
String _withoutDataUris(String text) {
  if (!text.toLowerCase().contains('data:')) return text;
  String mask(Match match) => 'data:${' ' * (match[0]!.length - 5)}';
  return text
      .replaceAllMapped(acpBase64DataUriPattern, mask)
      .replaceAllMapped(_dataUriPattern, mask);
}

String _joinNonEmpty(Iterable<String?> values) =>
    values.whereType<String>().where((value) => value.isNotEmpty).join('\n');

AcpTranscriptSnippet _buildSnippet(String text, int start, int length) {
  final safeStart = start.clamp(0, text.length);
  final safeEnd = (start + length).clamp(safeStart, text.length);
  final beforeStart = (safeStart - _snippetLeadingChars).clamp(0, safeStart);
  final afterEnd = (safeEnd + _snippetTrailingChars).clamp(
    safeEnd,
    text.length,
  );
  var before = _collapse(text.substring(beforeStart, safeStart));
  var after = _collapse(text.substring(safeEnd, afterEnd));
  if (beforeStart > 0) before = '…${before.trimLeft()}';
  if (afterEnd < text.length) after = '${after.trimRight()}…';
  return AcpTranscriptSnippet(
    before: before.trimLeft(),
    match: _collapse(text.substring(safeStart, safeEnd)),
    after: after.trimRight(),
  );
}

String _collapse(String value) => value.replaceAll(_whitespaceRun, ' ');
