import 'dart:convert';

import 'package:markdown/markdown.dart' as md;

import 'acp_markdown_data_images.dart';
import 'acp_markdown_source.dart';

/// Target source size for one lazily rendered Markdown segment.
///
/// `MarkdownBody` eagerly parses and lays out its complete source. Keeping each
/// segment small lets the surrounding sliver dispose distant parts of a long
/// response instead of blocking the UI isolate on the whole document.
const int kAcpMarkdownVirtualChunkChars = 8 * 1024;

/// Smaller bound for user prompts, whose long wrapped lines are costly.
const int kAcpTextVirtualChunkChars = 2 * 1024;

/// Minimum character count that collapses a large pasted or user text block.
const int kAcpLargePasteThresholdChars = 2000;

/// Minimum line count that collapses a large pasted or user text block.
const int kAcpLargePasteThresholdLines = 20;

/// Counts logical lines in [text], ignoring a single trailing newline.
int acpUserTextLineCount(String text) {
  if (text.isEmpty) return 0;
  final end = text.codeUnitAt(text.length - 1) == 0x0A
      ? text.length - 1
      : text.length;
  var lines = 1;
  for (var i = 0; i < end; i++) {
    if (text.codeUnitAt(i) == 0x0A) lines++;
  }
  return lines;
}

/// Whether [text] is large enough to collapse into a compact preview block in
/// the composer or transcript.
bool shouldCollapseAcpUserText(String text) =>
    text.length >= kAcpLargePasteThresholdChars ||
    acpUserTextLineCount(text) >= kAcpLargePasteThresholdLines;

/// Returns the exact UTF-8 byte length of [text] without allocating a buffer.
int acpTextUtf8ByteLength(String text) {
  var bytes = 0;
  final length = text.length;
  for (var i = 0; i < length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < length &&
        text.codeUnitAt(i + 1) >= 0xDC00 &&
        text.codeUnitAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

// A cheap filter for plain prompts and diagnostics. Let the Markdown parser
// decide what any possible delimiter, block marker or autolink actually means.
final _promptMarkdownMarker = RegExp(
  r'[`*_~\[<\\&|@]|://|www\.|^(?: {0,3}(?:[\t#>+=-]|\d{1,9}[.)])| {4})',
  multiLine: true,
  caseSensitive: false,
);

/// Whether a prompt or bounded preview may need Markdown parsing.
bool mayContainAcpPromptMarkdown(String text) =>
    _promptMarkdownMarker.hasMatch(text);

/// Extracts a plain preview from the first [maxLines] lines of prompt Markdown.
/// Only the bounded sample is parsed, even for a multi-megabyte paste.
String acpUserTextPreview(String text, {int maxLines = 4, int maxChars = 480}) {
  if (text.isEmpty || maxLines <= 0 || maxChars <= 0) return '';
  final scanLimit = text.length < maxChars * 4 ? text.length : maxChars * 4;
  var start = 0;
  var lineStart = 0;
  while (lineStart < scanLimit) {
    var lineEnd = scanLimit;
    var hasNewline = false;
    var hasNonWhitespace = false;
    for (var i = lineStart; i < scanLimit; i++) {
      final unit = text.codeUnitAt(i);
      if (unit == 0x0A) {
        lineEnd = i;
        hasNewline = true;
        break;
      }
      if (unit != 0x20 && unit != 0x09 && unit != 0x0D) {
        hasNonWhitespace = true;
        break;
      }
    }
    if (hasNonWhitespace) {
      start = lineStart;
      break;
    }
    if (!hasNewline) {
      start = 0;
      break;
    }
    lineStart = lineEnd + 1;
  }
  final endLimit = start + maxChars < text.length
      ? start + maxChars
      : text.length;
  var end = endLimit;
  var lines = 0;
  for (var i = start; i < endLimit; i++) {
    if (text.codeUnitAt(i) == 0x0A) {
      lines++;
      if (lines >= maxLines) {
        end = i;
        break;
      }
    }
  }
  if (end > start &&
      end < text.length &&
      _isHighSurrogate(text.codeUnitAt(end - 1))) {
    end--;
  }
  final sample = text.substring(start, end).trimRight();
  if (!mayContainAcpPromptMarkdown(sample)) return sample;
  final document = md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: false,
    blockSyntaxes: const [md.HorizontalRuleSyntax()],
  );
  // A preview may end in the middle of an image. Close its destination
  // before parsing so only the label appears, never a screen of base64.
  final dataImage = sample.lastIndexOf('](data:image/');
  final clippedImage =
      end < text.length &&
      dataImage >= 0 &&
      !sample.contains(')', dataImage + 2);
  final blocks = document.parse(
    clippedImage ? '${sample.substring(0, dataImage + 2)})' : sample,
  );
  final preview = blocks.map(_promptPreviewText).join('\n').trimRight();
  return preview.isEmpty ? sample : preview;
}

// Keep labels and block boundaries in non-interactive previews. A node's
// textContent alone drops image alt text and runs adjacent list items together.
String _promptPreviewText(md.Node node) {
  if (node is! md.Element) return node.textContent;
  if (node.tag == 'img') {
    final alt = node.attributes['alt'];
    return alt == null || alt.isEmpty ? 'Image' : alt;
  }
  if (node.tag == 'br') return '\n';
  final separator = switch (node.tag) {
    'ul' || 'ol' || 'blockquote' || 'table' || 'thead' || 'tbody' => '\n',
    'tr' => ' ',
    _ => '',
  };
  return node.children?.map(_promptPreviewText).join(separator) ?? '';
}

/// One independently laid out piece of a fenced code block. Only the first
/// piece shows the copy action. Resolve the complete code only on that tap.
typedef AcpMarkdownFencePart = ({
  int sourceStart,
  Object sourceVersion,
  bool first,
  bool last,
  String Function()? fullCode,
});

// A tag such as <span> can open a raw block but cannot interrupt a
// paragraph. Remember where the surrounding block can have started even
// when the tag is the first line after an incremental checkpoint.
typedef _HtmlContext = ({
  AcpHtmlBlock? active,
  int blockStart,
  int? indentStart,
  bool afterInline,
});

_HtmlContext _htmlBoundary(int offset) =>
    (active: null, blockStart: offset, indentStart: null, afterInline: false);

/// Cached segmentation result that supports O(tail) incremental updates when
/// text is appended to a streaming Markdown message.
final class AcpMarkdownVirtualSplitState {
  const AcpMarkdownVirtualSplitState._({
    required this.rawSource,
    required this.targetChars,
    required this.hasDataImage,
    required this.chunks,
    required this.sourceStarts,
    required this.safeChunkCount,
    required this.safeResumeOffset,
    required String? safeFenceMarker,
    required String? safeFenceOpening,
    required String? safeTableHeader,
    required _HtmlContext safeHtmlBlock,
    required Map<int, int> continuations,
    required Object sourceVersion,
  }) : _sourceVersion = sourceVersion,
       _safeFenceMarker = safeFenceMarker,
       _safeFenceOpening = safeFenceOpening,
       _safeTableHeader = safeTableHeader,
       _safeHtmlBlock = safeHtmlBlock,
       _continuations = continuations;

  /// Original unnormalized Markdown source used to produce [chunks].
  final String rawSource;

  /// Target chunk size passed when computing [chunks].
  final int targetChars;

  /// Whether [rawSource] contained a `data:image/` marker.
  final bool hasDataImage;

  /// Unmodifiable list of renderable Markdown segments.
  final List<String> chunks;

  /// Unmodifiable start offset in normalized source for each segment in [chunks].
  final List<int> sourceStarts;

  /// Leading prefix of [chunks] guaranteed immutable under suffix appends.
  final int safeChunkCount;

  /// Character offset in [rawSource] where segment [safeChunkCount] begins.
  final int safeResumeOffset;

  // Keep measurements through appends. Replacing text can remove the widest
  // line even when the entry ID and fence offset do not change.
  final Object _sourceVersion;
  final String? _safeFenceMarker;
  final String? _safeFenceOpening;
  final String? _safeTableHeader;
  final _HtmlContext _safeHtmlBlock;

  // Index of each synthetic reopening -> index of its real opening fence.
  final Map<int, int> _continuations;

  /// The shared fence at [index], or null for ordinary Markdown segments.
  AcpMarkdownFencePart? fencePartAt(int index) {
    final first = _continuations[index] ?? index;
    final last = !_continuations.containsKey(index + 1);
    if (first == index && last) return null;
    return (
      sourceStart: sourceStarts[first],
      sourceVersion: _sourceVersion,
      first: first == index,
      last: last,
      fullCode: first == index ? () => _fullCode(first) : null,
    );
  }

  String _fullCode(int first) {
    var after = first + 1;
    while (_continuations[after] == first) {
      after++;
    }
    // Parse just the original fence, so a split within a line never inserts
    // a newline and indented fences copy exactly as an unsplit block would.
    final source = normalizeAcpMarkdownDataImages(rawSource);
    final fence = source.substring(
      sourceStarts[first],
      after < sourceStarts.length ? sourceStarts[after] : null,
    );
    return _fenceCode(fence);
  }
}

String _fenceCode(String fence) {
  final text = md.Document(encodeHtml: false).parse(fence).first.textContent;
  return text.endsWith('\n') ? text.substring(0, text.length - 1) : text;
}

/// Finds the open fence being scrolled in the last, still unsplit segment.
/// Only called on scroll start, with the last segment's source offset.
int? acpOpenFenceStart(String segment, int offset) {
  String? marker;
  var start = offset;
  var opening = start;
  while (start < segment.length) {
    final end = segment.indexOf('\n', start);
    final line = segment.substring(start, end < 0 ? null : end);
    if (marker == null) opening = start;
    marker = acpMarkdownFenceAfterLine(line, marker);
    if (end < 0) break;
    start = end + 1;
  }
  return marker == null ? null : opening;
}

/// Splits a large Markdown document into independently renderable segments.
///
/// Short documents retain their original identity. Long documents prefer
/// blank-line boundaries and preserve fenced code validity by closing and
/// reopening a fence when a segment boundary falls inside it. Exceptionally
/// long lines are split near whitespace so provider output cannot bypass the
/// rendering bound with one giant paragraph.
///
/// When [sourceStarts] is given, it receives, for each segment, the offset in
/// [normalizeAcpMarkdownDataImages]`(source)` where the segment's own text
/// begins, ignoring synthetic fence delimiters and repeated table headers.
List<String> splitAcpMarkdownForVirtualization(
  String source, {
  int targetChars = kAcpMarkdownVirtualChunkChars,
  List<int>? sourceStarts,
}) {
  final state = splitAcpMarkdownForVirtualizationIncremental(
    source,
    targetChars: targetChars,
  );
  sourceStarts?.addAll(state.sourceStarts);
  return state.chunks;
}

/// Splits [source] into virtual Markdown segments, reusing finalized prefix
/// segments from [previous] when [source] appends to [previous.rawSource].
///
/// Produces bit-for-bit identical segments and offsets to
/// [splitAcpMarkdownForVirtualization], while avoiding O(N) full-document
/// rescans on every streaming update.
AcpMarkdownVirtualSplitState splitAcpMarkdownForVirtualizationIncremental(
  String source, {
  AcpMarkdownVirtualSplitState? previous,
  int targetChars = kAcpMarkdownVirtualChunkChars,
}) {
  assert(targetChars > 0);

  if (previous != null &&
      previous.targetChars == targetChars &&
      source.length == previous.rawSource.length &&
      source == previous.rawSource) {
    return previous;
  }

  const dataImageMarker = 'data:image/';
  final markerOverlapStart =
      previous != null &&
          previous.rawSource.length >= dataImageMarker.length - 1
      ? previous.rawSource.length - (dataImageMarker.length - 1)
      : 0;
  final appending =
      previous != null &&
      previous.targetChars == targetChars &&
      source.length >= previous.rawSource.length &&
      source.startsWith(previous.rawSource);
  final sourceVersion = appending ? previous._sourceVersion : Object();
  final canResume =
      appending &&
      !previous.hasDataImage &&
      previous.safeChunkCount > 0 &&
      previous.safeResumeOffset > 0 &&
      source.indexOf(dataImageMarker, markerOverlapStart) < 0;

  if (!canResume) {
    final hasDataImage = source.contains('data:image/');
    final normalizedSource = hasDataImage
        ? normalizeAcpMarkdownDataImages(source)
        : source;
    if (normalizedSource.length <= targetChars) {
      return AcpMarkdownVirtualSplitState._(
        rawSource: source,
        targetChars: targetChars,
        hasDataImage: hasDataImage,
        chunks: List<String>.unmodifiable(<String>[normalizedSource]),
        sourceStarts: List<int>.unmodifiable(const <int>[0]),
        safeChunkCount: 0,
        safeResumeOffset: 0,
        safeFenceMarker: null,
        safeFenceOpening: null,
        safeTableHeader: null,
        safeHtmlBlock: _htmlBoundary(0),
        sourceVersion: sourceVersion,
        continuations: const {},
      );
    }
    return _splitMarkdownFromOffset(
      rawSource: source,
      normalizedSource: normalizedSource,
      targetChars: targetChars,
      hasDataImage: hasDataImage,
      prefixChunks: const <String>[],
      prefixSourceStarts: const <int>[],
      startOffset: 0,
      initialFenceMarker: null,
      initialFenceOpening: null,
      initialTableHeader: null,
      initialHtmlBlock: _htmlBoundary(0),
      sourceVersion: sourceVersion,
      continuations: {},
    );
  }

  // Since neither the prior source nor the appended suffix contains
  // `data:image/`, normalization is a no-op and `source` is already normalized.
  return _splitMarkdownFromOffset(
    rawSource: source,
    normalizedSource: source,
    targetChars: targetChars,
    hasDataImage: false,
    prefixChunks: previous.chunks.sublist(0, previous.safeChunkCount),
    prefixSourceStarts: previous.sourceStarts.sublist(
      0,
      previous.safeChunkCount,
    ),
    startOffset: previous.safeResumeOffset,
    initialFenceMarker: previous._safeFenceMarker,
    initialFenceOpening: previous._safeFenceOpening,
    initialTableHeader: previous._safeTableHeader,
    initialHtmlBlock: previous._safeHtmlBlock,
    sourceVersion: sourceVersion,
    continuations: {
      for (final entry in previous._continuations.entries)
        if (entry.key <= previous.safeChunkCount) entry.key: entry.value,
    },
  );
}

/// Look ahead as the Markdown table syntax does. Even a heading whose
/// column count is wrong ends the preceding table when a divider follows.
String? _tableDividerAfter(String source, int next) {
  if (next >= source.length) return null;
  final end = source.indexOf('\n', next);
  final divider = source.substring(next, end < 0 ? null : end + 1);
  if (!divider.contains('|') ||
      !divider.contains('-') ||
      !_tableDivider.hasMatch(divider)) {
    return null;
  }
  final parser = md.BlockParser([
    md.Line(''),
    md.Line(divider.trimRight()),
  ], md.Document(extensionSet: md.ExtensionSet.gitHubFlavored));
  return const md.TableSyntax().canParse(parser) ? divider : null;
}

final _tableDivider = RegExp(r'^[ |:\t\r\n-]+$');

/// A logical line can include earlier physical lines of a wrapped link.
/// Only its last physical line can supply the column labels.
String? _tableHeading(String line, String divider) {
  final start = line.lastIndexOf('\n', line.length - 2) + 1;
  final heading = line.substring(start);
  final nodes = md.Document(
    blockSyntaxes: const [md.HorizontalRuleSyntax()],
    extensionSet: md.ExtensionSet.gitHubFlavored,
  ).parseLines([heading.trimRight(), divider.trimRight()]);
  return nodes.length == 1 &&
          nodes.single is md.Element &&
          (nodes.single as md.Element).tag == 'table'
      ? heading
      : null;
}

bool _interruptsBlock(String line) {
  if (line.startsWith('|')) return false;
  final parser = md.BlockParser([
    md.Line(line.trimRight()),
  ], md.Document(extensionSet: md.ExtensionSet.gitHubFlavored));
  return md.BlockSyntax.isAtBlockEnd(parser);
}

bool _startsHtml(
  String source,
  int offset,
  String line, {
  required bool inTable,
  required _HtmlContext context,
}) {
  if (_interruptsBlock(line)) return true;
  if (inTable) return false;
  // Collapse the trailing run of indented lines to a single representative
  // line. It is the block *before* the indentation that decides whether the
  // run is code or part of a paragraph. It can be many chunks behind us.
  final end = context.indentStart ?? offset;
  final blockStart = context.blockStart;
  if (end == blockStart) return !context.afterInline;

  // The last line alone cannot distinguish indented code from a lazy
  // paragraph continuation, or a setext underline from ordinary text.
  // Let the renderer classify the block, without parsing inline content.
  // Bound the lookback to one render budget in long unbroken paragraphs.
  // Treat a truncated first line as prose so it cannot invent a new block.
  final cut = end - kAcpMarkdownVirtualChunkChars;
  final before = cut > blockStart
      ? 'x${source.substring(cut, end)}'
      : source.substring(blockStart, end);
  final blocks = md.BlockParser(
    [
      // After an inline tag we already know a paragraph is open. Keep
      // that context without reparsing every earlier tag on each update.
      if (context.afterInline && cut <= blockStart) md.Line('text'),
      ...const LineSplitter().convert(before).map(md.Line.new),
      if (context.indentStart != null) md.Line('    code'),
      md.Line(line.trimRight()),
    ],
    md.Document(
      blockSyntaxes: const [md.HorizontalRuleSyntax()],
      extensionSet: md.ExtensionSet.gitHubFlavored,
    ),
  ).parseLines();
  return blocks.lastOrNull is md.Text;
}

AcpMarkdownVirtualSplitState _splitMarkdownFromOffset({
  required String rawSource,
  required Object sourceVersion,
  required String normalizedSource,
  required int targetChars,
  required bool hasDataImage,
  required List<String> prefixChunks,
  required List<int> prefixSourceStarts,
  required int startOffset,
  required String? initialFenceMarker,
  required String? initialFenceOpening,
  required String? initialTableHeader,
  required _HtmlContext initialHtmlBlock,
  required Map<int, int> continuations,
}) {
  final chunks = <String>[...prefixChunks];
  final starts = <int>[...prefixSourceStarts];
  var current = StringBuffer();
  var fenceMarker = initialFenceMarker;
  var fenceOpening = initialFenceOpening;
  if (fenceOpening != null) {
    current
      ..write(fenceOpening)
      ..write('\n');
  }
  var hasPayload = false;
  var consumed = startOffset;
  int? currentStart;

  // The final, incomplete line can become a divider or stop being one.
  // Even a flush *before* the preceding row can depend on that choice,
  // so the checkpoint must be strictly earlier than the row's start.
  final lastBreak = normalizedSource.lastIndexOf('\n');
  final lastCompleteLineStart = lastBreak < 1
      ? 0
      : normalizedSource.lastIndexOf('\n', lastBreak - 1) + 1;
  var safeChunkCount = prefixChunks.length;
  var safeResumeOffset = startOffset;
  var safeFenceMarker = initialFenceMarker;
  var safeFenceOpening = initialFenceOpening;
  var fenceStart = startOffset;
  var tableHeader = initialTableHeader;
  var safeTableHeader = initialTableHeader;
  var html = initialHtmlBlock;
  var safeHtmlBlock = initialHtmlBlock;
  var htmlBeforeLine = initialHtmlBlock;
  var pos = startOffset;

  void writeSource(String text) {
    currentStart ??= consumed;
    consumed += text.length;
    current.write(text);
  }

  void flush({bool reopenFence = false, bool recordCheckpoint = true}) {
    if (current.isEmpty) return;
    if (fenceMarker != null) {
      final separator = current.toString().endsWith('\n') ? '' : '\n';
      current
        ..write(separator)
        ..write('$fenceMarker\n');
    }
    chunks.add(current.toString());
    starts.add(currentStart ?? consumed);
    currentStart = null;
    current = StringBuffer();
    hasPayload = false;
    if (reopenFence && fenceOpening != null) {
      final previous = chunks.length - 1;
      continuations[chunks.length] = continuations[previous] ?? previous;
      current
        ..write(fenceOpening)
        ..write('\n');
    }
    // Keep the last budget of lookahead mutable. Appended text can still
    // complete a link across one of those newline boundaries.
    if (recordCheckpoint &&
        !hasDataImage &&
        consumed > 0 &&
        consumed < lastCompleteLineStart &&
        consumed + targetChars <= normalizedSource.length &&
        normalizedSource.codeUnitAt(consumed - 1) == 0x0A) {
      safeChunkCount = chunks.length;
      safeResumeOffset = consumed;
      safeFenceMarker = fenceMarker;
      safeFenceOpening = fenceOpening;
      safeTableHeader = tableHeader;
      // An overflow can flush the previous chunk before this line is written.
      safeHtmlBlock = consumed == pos ? html : htmlBeforeLine;
    }
  }

  while (pos < normalizedSource.length) {
    // Markdown parses a table one physical row at a time. Link-like
    // text cannot join rows or hide the block that ends the table.
    final newline =
        fenceMarker == null && html.active == null && tableHeader == null
        ? _lineBreakOutsideLinks(normalizedSource, pos, targetChars)
        : normalizedSource.indexOf('\n', pos);
    final String originalLine;
    if (newline < 0) {
      originalLine = normalizedSource.substring(pos);
      pos = normalizedSource.length;
    } else {
      originalLine = normalizedSource.substring(pos, newline + 1);
      pos = newline + 1;
    }

    htmlBeforeLine = html;
    var htmlBlock = html.active;
    final content = originalLine.trimRight();
    // A tag can itself be a one-column table heading. Match the
    // renderer's precedence, but never probe inside a raw block or fence.
    final canStartBlock = fenceMarker == null && htmlBlock == null;
    final divider = canStartBlock
        ? _tableDividerAfter(normalizedSource, pos)
        : null;
    // Bound the heading and divider separately. Together with the first
    // complete row this allows a display chunk of at most three budgets.
    final heading =
        divider != null &&
            originalLine.length <= targetChars &&
            divider.length <= targetChars &&
            content.isNotEmpty
        ? _tableHeading(originalLine, divider)
        : null;
    final possibleTag =
        canStartBlock &&
        heading == null &&
        const md.HtmlBlockSyntax().pattern.hasMatch(content);
    if (possibleTag &&
        _startsHtml(
          normalizedSource,
          consumed,
          originalLine,
          inTable: tableHeader != null,
          context: html,
        )) {
      htmlBlock = acpHtmlBlockStart(originalLine);
    }
    final inHtml = htmlBlock != null;
    if (htmlBlock != null) {
      tableHeader = null;
      if (acpEndsHtmlBlock(originalLine, htmlBlock)) htmlBlock = null;
    }
    // Record standalone blocks as we read them. A long heading can
    // otherwise put its own opening marker outside the lookback window.
    final markdown = !inHtml && fenceMarker == null;
    final blockEnded =
        (inHtml && htmlBlock == null) ||
        content.isEmpty ||
        (markdown &&
            (const md.HeaderSyntax().pattern.hasMatch(content) ||
                const md.HorizontalRuleSyntax().pattern.hasMatch(content)));
    final indented =
        markdown &&
        !blockEnded &&
        const md.CodeBlockSyntax().pattern.hasMatch(content);
    final inline = possibleTag && !inHtml && tableHeader == null;
    html = (
      active: htmlBlock,
      blockStart: blockEnded || inline ? pos : html.blockStart,
      afterInline: !blockEnded && (inline || html.afterInline),
      indentStart: indented ? html.indentStart ?? consumed : null,
    );
    final nextFence = inHtml
        ? null
        : acpMarkdownFenceAfterLine(originalLine, fenceMarker);
    if (nextFence != fenceMarker) {
      tableHeader = null;
      // Relocating a fence later uses the raw source, which omits an
      // earlier table's synthetic header. Finish that segment first.
      final syntheticPrefix =
          currentStart != null && current.length > consumed - currentStart!;
      if (nextFence != null &&
          (syntheticPrefix ||
              current.length + originalLine.length > targetChars)) {
        flush();
      }
      if (nextFence != null) {
        fenceStart = consumed;
        hasPayload = false;
      }
      if (nextFence == null) {
        html = _htmlBoundary(pos);
      }
      fenceMarker = nextFence;
      fenceOpening = nextFence == null ? null : originalLine.trimRight();
      // Fence delimiters stay atomic even when the requested budget is tiny.
      writeSource(originalLine);
      // Keep the final slice separate from any following prose or fence.
      if (fenceMarker == null &&
          (current.length >= targetChars ||
              continuations.containsKey(chunks.length))) {
        flush();
      }
      continue;
    }
    var oversizedTableRow = false;
    if (fenceMarker == null && !inHtml) {
      if (divider != null) {
        final wasTable = tableHeader != null;
        tableHeader = null;
        if (wasTable) flush();
        if (heading != null) {
          if (current.length + originalLine.length + divider.length >
              targetChars) {
            flush();
          }
          writeSource(originalLine);
          writeSource(divider);
          pos = consumed;
          tableHeader = '$heading$divider';
          continue;
        }
      }
      final active = tableHeader;
      if (active != null) {
        if (_interruptsBlock(originalLine)) {
          tableHeader = null;
        } else if (originalLine.length <= targetChars) {
          // On a continuation reserve at least half a budget for actual
          // rows. An unusually wide heading must not be copied for every
          // tiny row. Like a fence opener it can add to the display budget.
          final sourceLength = consumed - (currentStart ?? consumed);
          // Keep the first complete row with its heading, even if the
          // heading and divider already fill the display budget.
          if (current.length > active.length &&
              current.length + originalLine.length > targetChars &&
              (current.length == sourceLength ||
                  sourceLength + originalLine.length > targetChars ~/ 2)) {
            flush();
          }
          // The prefix only exists for the renderer. Search positions still
          // refer to the first real row, not to the repeated heading.
          if (current.isEmpty) current.write(active);
          writeSource(originalLine);
          continue;
        } else {
          // Split this one line normally, then resume the table with the
          // next complete row.
          flush();
          oversizedTableRow = true;
        }
      }
    }
    // Keep an offset instead of copying and scanning the whole remaining
    // line for each chunk of a long log entry or minified JSON.
    final line = originalLine;
    var start = 0;
    while (start < line.length) {
      if (start == 0 &&
          fenceMarker == null &&
          line.length > targetChars &&
          containsAcpMarkdownDataImage(line)) {
        // Parsing the data URI once is cheaper and correct; splitting it would
        // turn every later chunk into visible base64 text. AcpInlineImage still
        // enforces encoded-byte and decoded-pixel limits before display.
        flush();
        chunks.add(line);
        starts.add(consumed);
        consumed += line.length;
        break;
      }
      final remaining = targetChars - current.length;
      if (line.length - start > remaining) {
        if (fenceMarker != null &&
            currentStart != null &&
            currentStart! < fenceStart) {
          // Move the opener and its lines together before splitting the code.
          // A short block may now fit. If it still spills, each of its parts
          // contains only that fence, never another block sharing its header.
          chunks.add(normalizedSource.substring(currentStart!, fenceStart));
          starts.add(currentStart!);
          currentStart = fenceStart;
          current = StringBuffer(
            normalizedSource.substring(fenceStart, consumed),
          );
          continue;
        }
        if (current.isNotEmpty && (fenceMarker == null || hasPayload)) {
          // Prefer a line boundary, but never flush just a reopened fence.
          flush(reopenFence: fenceMarker != null);
          continue;
        }
        // A fence can exhaust a tiny budget. Still consume at least one
        // complete code point so every overflow iteration makes progress.
        final splitAt = fenceMarker == null
            ? _inlineSafeSplit(line, start, remaining)
            : _safeLineSplit(line, start, remaining);
        writeSource(line.substring(start, splitAt));
        hasPayload = true;
        start = splitAt;
        if (fenceMarker != null && line.length - start <= 2) {
          final tail = line.substring(start);
          if (tail == '\n' || tail == '\r\n') {
            writeSource(tail);
            break;
          }
        }
        if (start < line.length) flush(reopenFence: fenceMarker != null);
        continue;
      }

      writeSource(line.substring(start));
      hasPayload = true;
      start = line.length;

      if (current.length >= targetChars && fenceMarker == null) {
        flush();
      }
    }
    if (oversizedTableRow) flush();
  }
  flush(recordCheckpoint: false);
  return AcpMarkdownVirtualSplitState._(
    rawSource: rawSource,
    sourceVersion: sourceVersion,
    targetChars: targetChars,
    hasDataImage: hasDataImage,
    chunks: List<String>.unmodifiable(chunks),
    sourceStarts: List<int>.unmodifiable(starts),
    safeChunkCount: safeChunkCount,
    safeResumeOffset: safeResumeOffset,
    safeFenceMarker: safeFenceMarker,
    safeFenceOpening: safeFenceOpening,
    safeTableHeader: safeTableHeader,
    safeHtmlBlock: safeHtmlBlock,
    continuations: continuations,
  );
}

/// Splits expanded prompts at the smaller user-text budget. Fences added
/// for display are excluded from the source offsets used by transcript search.
AcpMarkdownVirtualSplitState splitAcpPromptForVirtualization(
  String source, {
  int targetChars = kAcpTextVirtualChunkChars,
}) => splitAcpMarkdownForVirtualizationIncremental(
  source,
  targetChars: targetChars,
);

// Treat a soft line break inside a link as part of the same logical line.
// The ordinary bounded split below can then move the entire link together.
int _lineBreakOutsideLinks(String source, int start, int budget) {
  var scan = start;
  var newline = source.indexOf('\n', scan);
  while (newline >= 0 && newline + 1 < source.length) {
    final from = (newline - budget).clamp(scan, newline);
    final prefix = source.substring(from, newline);
    final bracket = prefix.lastIndexOf('[');
    if (bracket < 0 || acpMarkdownFenceAfterLine(prefix, null) != null) {
      break;
    }
    final close = prefix.lastIndexOf(']');
    if (close > bracket &&
        (!prefix.startsWith('](', close) || prefix.contains(')', close))) {
      break;
    }
    final probe = source.substring(
      from,
      (newline + budget).clamp(0, source.length),
    );
    if (!probe.contains('](')) break;
    final span = _inlineAt(probe, newline - from, budget);
    if (span == null) break;
    final continuation = probe.substring(newline - from + 1, span.end);
    if (continuation
        .split('\n')
        .any(
          (line) =>
              line.trim().isEmpty ||
              acpMarkdownFenceAfterLine(line, null) != null,
        )) {
      break;
    }
    scan = from + span.end;
    newline = source.indexOf('\n', scan);
  }
  return newline;
}

final _inlineMarkers = RegExp(r'[`*_~!\[]');

// A whitespace break may be inside a link label, emphasis or code span.
// Look ahead by at most one more chunk: a longer span cannot fit in a
// segment anyway. Never add markup or change offsets in the source.
int _inlineSafeSplit(String line, int start, int budget) {
  final split = _safeLineSplit(line, start, budget);
  if (!_inlineMarkers.hasMatch(line.substring(start, split))) return split;

  final probe = line.substring(
    start,
    (split + budget).clamp(start, line.length),
  );
  final span = _inlineAt(probe, split - start, budget);
  if (span == null) return split;
  return start + (span.end <= budget ? span.end : span.start);
}

({int start, int end})? _inlineAt(String probe, int split, int budget) {
  var offset = 0;
  ({int start, int end})? result;
  // Prefer the outermost complete span that fits. A longer passage of
  // emphasis can still contain a short link or code span worth preserving.
  void visit(md.Node node) {
    if (node is! md.Element) {
      offset += node.textContent.length;
      return;
    }
    final start = offset;
    for (final child in node.children!) {
      visit(child);
    }
    if (start < split &&
        split < offset &&
        offset - start <= budget &&
        (node.tag == 'span' || node.tag == 'link' || node.tag == 'code')) {
      result = (start: start, end: offset);
    }
  }

  for (final node in parseAcpMarkdownSourceInlines(probe)) {
    visit(node);
    if (offset >= split) break;
  }
  return result;
}

int _safeLineSplit(String line, int start, int preferred) {
  final limit = preferred.clamp(1, line.length - start);
  final searchStart = (limit ~/ 2).clamp(1, limit);
  for (var index = limit; index >= searchStart; index--) {
    if (_isWhitespace(line.codeUnitAt(start + index - 1))) return start + index;
  }
  // Avoid separating a UTF-16 surrogate pair at an emergency hard boundary.
  if (start + limit < line.length &&
      _isHighSurrogate(line.codeUnitAt(start + limit - 1))) {
    return start + (limit == 1 ? 2 : limit - 1);
  }
  return start + limit;
}

bool _isWhitespace(int codeUnit) =>
    codeUnit == 0x20 ||
    codeUnit == 0x09 ||
    codeUnit == 0x0A ||
    codeUnit == 0x0D;

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;
