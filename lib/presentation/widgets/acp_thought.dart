import 'dart:convert' show LineSplitter;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_inline_image.dart';
import 'acp_markdown.dart';
import 'acp_markdown_data_images.dart';
import 'acp_tool_chrome.dart'
    show AcpCardFrame, AcpCardLeading, AcpCardMetrics, AcpToolSurfaces;

const int _streamingSentenceSplitThreshold = 60;
const int _minStreamingSentenceLength = 8;
const int _maxThoughtSummaryChars = 240;

final RegExp _fencePattern = RegExp(r'^\s{0,3}(`{3,}|~{3,})(.*)$');
final RegExp _horizontalRulePattern = RegExp(
  r'^\s{0,3}(?:(?:\*\s*){3,}|(?:-\s*){3,}|(?:_\s*){3,})$',
);
final RegExp _tableSeparatorPattern = RegExp(
  r'^\s*\|?[\s:-]+(?:\|[\s:-]+)+\|?\s*$',
);
final RegExp _blockPrefixPattern = RegExp(
  r'^(?:\s*(?:>+\s*|#{1,6}\s+|(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?))+',
);
final RegExp _htmlCommentPattern = RegExp('<!--.*?-->');
final RegExp _imagePattern = RegExp(r'!\[([^\]]*)\]\([^)]*\)?');
final RegExp _linkPattern = RegExp(r'\[([^\]]+)\]\([^)]*\)?');
final RegExp _unclosedWrappedDataImagePattern = RegExp(
  r'(!\[[^\]]*\]\()data:image/[a-z0-9.+-]+(?:;[a-z0-9.+_=-]+)*;base64,'
  r'[a-z0-9+/=_-]*(?:[ \t]*\r?\n[ \t]*[a-z0-9+/=_-]+)+(?=[ \t]*(?:\r?\n|\r?$))',
  caseSensitive: false,
);
final RegExp _boldUnderscorePattern = RegExp(
  '(?<![A-Za-z0-9])__(.+?)__(?![A-Za-z0-9])',
);
final RegExp _italicUnderscorePattern = RegExp(
  '(?<![A-Za-z0-9])_(.+?)_(?![A-Za-z0-9])',
);
final RegExp _italicAsteriskPattern = RegExp(r'\*(?=\S)(.+?)(?<=\S)\*');
final RegExp _inlineDelimitersPattern = RegExp(r'\*{2,}|~{2,}');
final RegExp _trailingHeadingHashesPattern = RegExp(r'\s+#+$');
final RegExp _whitespaceRunPattern = RegExp(r'\s+');
final RegExp _readableCharPattern = RegExp(r'[\p{L}\p{N}]', unicode: true);
final RegExp _sentenceBoundaryPattern = RegExp(
  r'(?<=[.!?…])\s+(?=["'
  "'"
  r'(\[]?[\p{Lu}\p{Lo}\p{N}])',
  unicode: true,
);
final RegExp _terminalSentencePunctuationPattern = RegExp(r'[.!?…]$');

/// Extracts a concise single-line summary from a thought entry's [markdown].
///
/// While [streaming] is true, returns the latest meaningful line (or latest
/// sentence when a single paragraph grows long) so the collapsed header
/// reflects live progress. Once complete, returns the first meaningful line so
/// the collapsed entry summarizes what the thought covered rather than ending
/// on a closing remark.
///
/// Returns `null` when [markdown] contains no readable text.
String? acpThoughtSummary(String markdown, {bool streaming = false}) {
  if (markdown.trim().isEmpty) return null;

  final normalized = _normalizeThoughtDataImages(markdown);

  var inFence = false;
  var fenceChar = '';
  var fenceLength = 0;

  String? firstProse;
  String? lastProse;
  String? firstCode;
  String? lastCode;

  for (final rawLine in LineSplitter.split(normalized)) {
    final fenceMatch = _fencePattern.firstMatch(rawLine);
    if (fenceMatch != null) {
      final marker = fenceMatch.group(1)!;
      final rest = fenceMatch.group(2)!;
      if (!inFence) {
        if (!(marker.startsWith('`') && rest.contains('`'))) {
          inFence = true;
          fenceChar = marker[0];
          fenceLength = marker.length;
          continue;
        }
      } else if (marker[0] == fenceChar &&
          marker.length >= fenceLength &&
          rest.trim().isEmpty) {
        inFence = false;
        continue;
      }
    }

    final cleaned = _cleanThoughtLine(rawLine, inCodeBlock: inFence);
    if (cleaned == null) continue;

    if (!inFence) {
      firstProse ??= cleaned;
      lastProse = cleaned;
      if (!streaming) {
        return _capSummaryLength(firstProse);
      }
    } else {
      firstCode ??= cleaned;
      lastCode = cleaned;
    }
  }

  final candidate = streaming
      ? (lastProse ?? lastCode)
      : (firstProse ?? firstCode);
  if (candidate == null) return null;

  final summary = streaming ? _selectStreamingSentence(candidate) : candidate;
  return _capSummaryLength(summary);
}

String _normalizeThoughtDataImages(String markdown) {
  var result = normalizeAcpMarkdownDataImages(markdown);
  if (result.contains('data:')) {
    result = result.replaceAllMapped(
      _unclosedWrappedDataImagePattern,
      (match) => match.group(1)!,
    );
    result = result.replaceAll(acpBase64DataUriPattern, '');
  }
  return result;
}

String? _cleanThoughtLine(String rawLine, {required bool inCodeBlock}) {
  final trimmed = rawLine.trim();
  if (trimmed.isEmpty) return null;

  var text = trimmed;
  if (!inCodeBlock) {
    if (_horizontalRulePattern.hasMatch(text) ||
        _tableSeparatorPattern.hasMatch(text)) {
      return null;
    }
    text = text
        .replaceAll(_htmlCommentPattern, ' ')
        .replaceFirst(_blockPrefixPattern, '');

    final (:masked, :spans, :openSentinel, :closeSentinel) = _maskCodeSpans(
      text,
    );
    text = masked
        .replaceAllMapped(_imagePattern, (m) => m.group(1) ?? '')
        .replaceAllMapped(_linkPattern, (m) => m.group(1) ?? '')
        .replaceAll(_inlineDelimitersPattern, '')
        .replaceAllMapped(_boldUnderscorePattern, (m) => m.group(1) ?? '')
        .replaceAllMapped(_italicUnderscorePattern, (m) => m.group(1) ?? '')
        .replaceAllMapped(_italicAsteriskPattern, (m) => m.group(1) ?? '')
        .replaceFirst(_trailingHeadingHashesPattern, '');

    if (spans.isNotEmpty) {
      for (var i = 0; i < spans.length; i++) {
        text = text.replaceAll('$openSentinel$i$closeSentinel', spans[i]);
      }
    }
  }

  text = text.replaceAll(_whitespaceRunPattern, ' ').trim();
  if (text.isEmpty || !_readableCharPattern.hasMatch(text)) {
    return null;
  }
  return text;
}

({String masked, List<String> spans, String openSentinel, String closeSentinel})
_maskCodeSpans(String input) {
  if (!input.contains('`')) {
    return (
      masked: input,
      spans: const [],
      openSentinel: '',
      closeSentinel: '',
    );
  }

  var sentinelWidth = 1;
  while (input.contains('\uE000' * sentinelWidth) ||
      input.contains('\uE001' * sentinelWidth)) {
    sentinelWidth++;
  }
  final openSentinel = '\uE000' * sentinelWidth;
  final closeSentinel = '\uE001' * sentinelWidth;

  final spans = <String>[];
  final buffer = StringBuffer();
  var index = 0;
  while (index < input.length) {
    final tickStart = input.indexOf('`', index);
    if (tickStart < 0) {
      buffer.write(input.substring(index));
      break;
    }
    buffer.write(input.substring(index, tickStart));

    var tickEnd = tickStart;
    while (tickEnd < input.length && input.codeUnitAt(tickEnd) == 0x60) {
      tickEnd++;
    }
    final tickCount = tickEnd - tickStart;

    var search = tickEnd;
    var closeStart = -1;
    while (search < input.length) {
      final candidate = input.indexOf('`', search);
      if (candidate < 0) break;
      var candidateEnd = candidate;
      while (candidateEnd < input.length &&
          input.codeUnitAt(candidateEnd) == 0x60) {
        candidateEnd++;
      }
      if (candidateEnd - candidate == tickCount) {
        closeStart = candidate;
        break;
      }
      search = candidateEnd;
    }

    String content;
    if (closeStart >= 0) {
      content = input.substring(tickEnd, closeStart);
      if (content.length >= 2 &&
          content.startsWith(' ') &&
          content.endsWith(' ') &&
          content.trim().isNotEmpty) {
        content = content.substring(1, content.length - 1);
      }
      index = closeStart + tickCount;
    } else {
      // Streaming chunk with an unclosed inline code span: keep the literal
      // contents intact through end-of-line.
      content = input.substring(tickEnd);
      index = input.length;
    }

    final slot = spans.length;
    spans.add(content);
    buffer
      ..write(openSentinel)
      ..write(slot)
      ..write(closeSentinel);
  }

  return (
    masked: buffer.toString(),
    spans: spans,
    openSentinel: openSentinel,
    closeSentinel: closeSentinel,
  );
}

String _selectStreamingSentence(String line) {
  if (line.length <= _streamingSentenceSplitThreshold) {
    return line;
  }
  final sentences = line.split(_sentenceBoundaryPattern);
  if (sentences.length <= 1) {
    return line;
  }
  final last = sentences.last.trim();
  if (last.length >= _minStreamingSentenceLength ||
      _terminalSentencePunctuationPattern.hasMatch(last)) {
    return last;
  }
  return sentences[sentences.length - 2].trim();
}

String _capSummaryLength(String text) {
  if (text.length <= _maxThoughtSummaryChars) return text;
  var cut = _maxThoughtSummaryChars - 1;
  if (cut > 0 && _isHighSurrogate(text.codeUnitAt(cut - 1))) {
    cut -= 1;
  }
  return '${text.substring(0, cut).trimRight()}…';
}

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

/// Renders an assistant thought / reasoning group, collapsed by default.
///
/// The header shows a brain icon beside a single-line, lower-contrast italic
/// summary of the reasoning (updating live while streaming and falling back to
/// `Thinking…` or `Thought` when no readable text is present yet) and a
/// disclosure control. The header shimmers only while streaming. Both the
/// shimmer and the expansion animation respect the platform reduced-motion
/// setting.
class AcpThoughtView extends StatefulWidget {
  /// Creates a thought view.
  const AcpThoughtView({
    required this.entry,
    super.key,
    this.initiallyExpanded = false,
    this.revealToken,
    this.onTapLink,
    this.imageResolver,
    this.trailing,
    this.trailingActions,
  });

  /// The thought entry to render.
  final AcpThoughtEntry entry;

  /// Whether the thought is expanded initially. Defaults to collapsed.
  final bool initiallyExpanded;

  /// Expands the thought whenever it changes to a new non-null value.
  /// Transcript search uses it to reveal a match inside the reasoning.
  final Object? revealToken;

  /// Optional custom link handler forwarded to the inner Markdown.
  final void Function(String text, String? href, String title)? onTapLink;

  /// Optional image resolver forwarded to the inner Markdown.
  final AcpImageResolver? imageResolver;

  /// Shown at the end of the header, before the chevron: the thought's
  /// time, which opens its actions. The header stays one line.
  final Widget? trailing;

  /// The thought's actions, shown before [trailing] while it is open.
  final Widget? trailingActions;

  @override
  State<AcpThoughtView> createState() => _AcpThoughtViewState();
}

class _AcpThoughtViewState extends State<AcpThoughtView> {
  late bool _expanded = widget.initiallyExpanded || widget.revealToken != null;
  late String? _summary = _computeSummary(widget.entry);

  static String? _computeSummary(AcpThoughtEntry entry) => acpThoughtSummary(
    entry.markdown,
    streaming: entry.status == AcpStreamStatus.streaming,
  );

  @override
  void didUpdateWidget(covariant AcpThoughtView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.revealToken != null &&
        widget.revealToken != oldWidget.revealToken) {
      _expanded = true;
    }
    if (widget.entry.markdown != oldWidget.entry.markdown ||
        widget.entry.status != oldWidget.entry.status) {
      _summary = _computeSummary(widget.entry);
    }
  }

  String get _headerLabel {
    if (widget.entry.status == AcpStreamStatus.streaming) {
      return _expanded ? 'Thinking…' : (_summary ?? 'Thinking…');
    }
    final title = widget.entry.title?.trim();
    if (title != null && title.isNotEmpty) {
      return title;
    }
    if (_expanded) {
      return 'Thinking';
    }
    return _summary ?? 'Thought';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final streaming = widget.entry.status == AcpStreamStatus.streaming;
    final background = scheme.surfaceContainerHighest;
    final mutedForeground = legibleColor(
      Color.lerp(
        Color.alphaBlend(scheme.onSurfaceVariant, background),
        background,
        0.38,
      )!,
      background: background,
    );
    final headerLabel = _headerLabel;
    final headerText = Text(
      headerLabel,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: (theme.textTheme.labelMedium ?? const TextStyle(fontSize: 12))
          .copyWith(
            color: mutedForeground,
            fontStyle: FontStyle.italic,
            fontWeight: FontWeight.w400,
          ),
    );
    final semanticsLabel = streaming
        ? (!_expanded && _summary != null
              ? 'Thinking, $headerLabel'
              : 'Thinking')
        : 'Reasoning, $headerLabel';

    return Semantics(
      container: true,
      label: semanticsLabel,
      // The same outline as the tool cards around it, in their quieter
      // divider tone, so the transcript's cards share one silhouette.
      child: AcpCardFrame(
        color: background,
        borderColor: AcpToolSurfaces.of(context).divider,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AcpCardMetrics.minRowHeight,
                ),
                child: Padding(
                  // The actions' 32 px targets plus this padding make the
                  // same 44 px row as a header without them.
                  padding: const EdgeInsets.symmetric(
                    horizontal: AcpCardMetrics.inset,
                    vertical: AcpCardMetrics.rowVerticalPadding,
                  ),
                  child: LayoutBuilder(
                    builder: (context, header) => Row(
                      children: [
                        AcpCardLeading(
                          child: Icon(
                            Icons.psychology_outlined,
                            size: AcpCardMetrics.leadingExtent,
                            color: mutedForeground,
                          ),
                        ),
                        const SizedBox(width: AcpCardMetrics.leadingGap),
                        Expanded(
                          child: streaming && !reduceMotion
                              ? _ThoughtShimmer(
                                  ink: mutedForeground,
                                  highlight: Color.alphaBlend(
                                    scheme.onSurface,
                                    background,
                                  ),
                                  child: headerText,
                                )
                              : headerText,
                        ),
                        if (widget.trailing case final trailing?)
                          // At most a share of the header, so a long time at a
                          // large text size shortens instead of overflowing.
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: header.maxWidth * .6,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ?widget.trailingActions,
                                Flexible(child: trailing),
                              ],
                            ),
                          ),
                        const SizedBox(width: FluttyTheme.spacingXs),
                        Icon(
                          _expanded ? Icons.expand_less : Icons.expand_more,
                          size: AcpCardMetrics.disclosureSize,
                          color: mutedForeground,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            _ThoughtBody(
              reduceMotion: reduceMotion,
              child: _expanded
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AcpCardMetrics.inset,
                        0,
                        AcpCardMetrics.inset,
                        AcpCardMetrics.inset,
                      ),
                      child: DefaultTextStyle.merge(
                        style: TextStyle(color: mutedForeground),
                        child: AcpMarkdown(
                          data: widget.entry.markdown,
                          onTapLink: widget.onTapLink,
                          imageResolver: widget.imageResolver,
                        ),
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThoughtShimmer extends StatelessWidget {
  const _ThoughtShimmer({
    required this.ink,
    required this.highlight,
    required this.child,
  });

  final Color ink;
  final Color highlight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final gradient = LinearGradient(colors: [ink, highlight, ink]);
    // Fit the sweep to the label, not the empty space after a short "Thinking…".
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: RepaintBoundary(
        child: RepeatingAnimationBuilder<double>(
          animatable: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 1800),
          builder: (context, phase, child) => ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) {
              final band = (bounds.width * 0.45).clamp(36.0, 100.0);
              final travel = (bounds.width + band) * (rtl ? 1 - phase : phase);
              return gradient.createShader(
                Rect.fromLTWH(travel - band, 0, band, bounds.height),
              );
            },
            child: child,
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Reveals thought content, animating the size change only when the platform
/// allows motion (an [AnimatedSize] with a zero duration is invalid).
class _ThoughtBody extends StatelessWidget {
  const _ThoughtBody({required this.reduceMotion, required this.child});

  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) {
      return child;
    }
    return AnimatedSize(
      duration: const Duration(milliseconds: 150),
      alignment: Alignment.topCenter,
      curve: Curves.easeOut,
      child: child,
    );
  }
}
