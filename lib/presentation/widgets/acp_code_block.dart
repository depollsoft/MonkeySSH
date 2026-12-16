import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:highlight/highlight.dart' show highlight;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'acp_chat_typography.dart';
import 'acp_path_text.dart';
import 'highlight_nodes.dart';
import 'syntax_highlight_controller.dart' show syntaxHighlightSizeLimit;
import 'syntax_highlight_theme.dart';

/// Called whenever [buildAcpHighlightSpans] invokes `highlight.parse`.
@visibleForTesting
VoidCallback? debugOnAcpCodeBlockHighlightParse;

typedef _HighlightCacheKey = ({
  String code,
  String language,
  Brightness brightness,
});

const int _highlightSpanCacheLimit = 64;
const Duration _streamingHighlightThrottle = Duration(milliseconds: 250);

final LinkedHashMap<_HighlightCacheKey, List<TextSpan>> _highlightSpanCache =
    LinkedHashMap<_HighlightCacheKey, List<TextSpan>>();

/// Clears the shared code-block syntax highlight LRU cache (for tests).
@visibleForTesting
void clearAcpHighlightSpanCache() => _highlightSpanCache.clear();

void _putHighlightSpanCache(_HighlightCacheKey key, List<TextSpan> spans) {
  _highlightSpanCache.remove(key);
  if (_highlightSpanCache.length >= _highlightSpanCacheLimit) {
    _highlightSpanCache.remove(_highlightSpanCache.keys.first);
  }
  _highlightSpanCache[key] = spans;
}

List<TextSpan> _cachedHighlightSpans(
  String code, {
  required Brightness brightness,
  String? language,
  bool writeToCache = true,
}) {
  if (language == null ||
      language.isEmpty ||
      code.length > syntaxHighlightSizeLimit) {
    return [TextSpan(text: code)];
  }
  final key = (code: code, language: language, brightness: brightness);
  final cached = _highlightSpanCache.remove(key);
  if (cached != null) {
    _highlightSpanCache[key] = cached;
    return cached;
  }
  final spans = buildAcpHighlightSpans(
    code,
    theme: defaultAcpSyntaxTheme(brightness),
    language: language,
  );
  if (writeToCache) {
    _putHighlightSpanCache(key, spans);
  }
  return spans;
}

/// Builds syntax-highlighted [TextSpan]s for a block of [code].
///
/// [language] is a highlight.js language identifier (e.g. `dart`). When it is
/// `null` or empty the code is rendered as plain text: auto-detection would run
/// every registered grammar over the text on the UI isolate. Code longer than
/// [syntaxHighlightSizeLimit] is also left plain. [theme] maps highlight.js
/// class names to [TextStyle]s. On any failure the whole [code] is returned as
/// a single unstyled span so rendering never throws.
List<TextSpan> buildAcpHighlightSpans(
  String code, {
  required Map<String, TextStyle> theme,
  String? language,
}) {
  if (language == null ||
      language.isEmpty ||
      code.length > syntaxHighlightSizeLimit) {
    return [TextSpan(text: code)];
  }
  try {
    debugOnAcpCodeBlockHighlightParse?.call();
    final nodes = highlight.parse(code, language: language).nodes;
    if (nodes == null || nodes.isEmpty) {
      return [TextSpan(text: code)];
    }
    return convertHighlightNodes(nodes, theme);
  } on Object {
    return [TextSpan(text: code)];
  }
}

/// Resolves a sensible default syntax theme for the current [brightness].
Map<String, TextStyle> defaultAcpSyntaxTheme(Brightness brightness) =>
    brightness == Brightness.dark
    ? defaultDarkSyntaxTheme
    : defaultLightSyntaxTheme;

/// A read-only, syntax-highlighted, horizontally scrollable code block with a
/// copy action.
///
/// Colors follow the resolved app theme; syntax colors come from a
/// brightness-appropriate default so the block stays legible under
/// terminal-driven themes. The block never logs its content.
class AcpCodeBlock extends StatefulWidget {
  /// Creates a code block.
  const AcpCodeBlock({
    required this.code,
    super.key,
    this.language,
    this.onCopy,
    this.onTapPath,
    this.fadeOverflow = false,
    this.isStreaming = false,
  });

  /// The code to display.
  final String code;

  /// The highlight.js language identifier, or `null` for plain text.
  final String? language;

  /// Optional callback invoked (with the copied code) after a successful copy.
  final ValueChanged<String>? onCopy;

  /// Opens detected remote paths within the literal block text.
  final ValueChanged<String>? onTapPath;

  /// Fades the edge a long line runs off, so a clipped line reads as
  /// "scroll for more".
  final bool fadeOverflow;

  /// Whether the surrounding assistant message is actively streaming tokens.
  ///
  /// When true, syntax re-tokenisation is throttled and path linkification is
  /// deferred until streaming settles so fast chunks stay smooth.
  final bool isStreaming;

  @override
  State<AcpCodeBlock> createState() => _AcpCodeBlockState();
}

class _AcpCodeBlockState extends State<AcpCodeBlock> {
  bool _copied = false;
  // Highlighting is tokenised once per (code, language, brightness) so the
  // copied badge, theme refreshes and unrelated ancestor rebuilds cost nothing.
  Brightness? _brightness;
  List<TextSpan> _highlightedSpans = const [];
  String _highlightedCode = '';
  String? _highlightedLanguage;
  late List<TextSpan> _spans;
  Timer? _streamHighlightTimer;
  bool _hasPendingStreamHighlight = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (brightness != _brightness) {
      _brightness = brightness;
      _highlightNow(brightness);
      if (widget.isStreaming) {
        _startStreamThrottleCooldown();
      }
    }
  }

  @override
  void didUpdateWidget(AcpCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    final codeOrLangChanged =
        oldWidget.code != widget.code || oldWidget.language != widget.language;
    final finishedStreaming = oldWidget.isStreaming && !widget.isStreaming;
    if (finishedStreaming) {
      _cancelStreamThrottle();
      final brightness = _brightness!;
      if (_highlightedCode != widget.code ||
          _highlightedLanguage != widget.language) {
        _highlightNow(brightness);
      } else {
        _spans = _highlightedSpans;
        _cacheCompletedSpans(brightness);
      }
      return;
    }
    if (!codeOrLangChanged) {
      return;
    }
    final brightness = _brightness!;
    if (!widget.isStreaming) {
      _cancelStreamThrottle();
      _highlightNow(brightness);
      return;
    }
    // Check LRU cache first so completed blocks in the same virtual segment
    // never re-parse or throttle.
    final language = widget.language;
    if (language != null &&
        language.isNotEmpty &&
        _highlightSpanCache.containsKey((
          code: widget.code,
          language: language,
          brightness: brightness,
        ))) {
      _cancelStreamThrottle();
      _highlightNow(brightness);
      return;
    }
    if (_streamHighlightTimer == null) {
      _highlightNow(brightness);
      _startStreamThrottleCooldown();
      return;
    }
    // Reuse already-highlighted prefix spans and append the newly streamed tail
    // until the trailing throttle tick refreshes syntax colours.
    if (_highlightedLanguage == widget.language &&
        _highlightedCode.isNotEmpty &&
        widget.code.startsWith(_highlightedCode)) {
      final suffix = widget.code.substring(_highlightedCode.length);
      _spans = suffix.isEmpty
          ? _highlightedSpans
          : [..._highlightedSpans, TextSpan(text: suffix)];
    } else {
      _spans = [TextSpan(text: widget.code)];
    }
    _hasPendingStreamHighlight = true;
  }

  void _startStreamThrottleCooldown() {
    _streamHighlightTimer?.cancel();
    _hasPendingStreamHighlight = false;
    _streamHighlightTimer = Timer(
      _streamingHighlightThrottle,
      _onStreamThrottleExpired,
    );
  }

  void _cancelStreamThrottle() {
    _streamHighlightTimer?.cancel();
    _streamHighlightTimer = null;
    _hasPendingStreamHighlight = false;
  }

  void _cacheCompletedSpans(Brightness brightness) {
    final language = widget.language;
    if (language == null ||
        language.isEmpty ||
        widget.code.length > syntaxHighlightSizeLimit) {
      return;
    }
    _putHighlightSpanCache((
      code: widget.code,
      language: language,
      brightness: brightness,
    ), _highlightedSpans);
  }

  void _highlightNow(Brightness brightness) {
    final spans = _cachedHighlightSpans(
      widget.code,
      brightness: brightness,
      language: widget.language,
      writeToCache: !widget.isStreaming,
    );
    _highlightedSpans = spans;
    _highlightedCode = widget.code;
    _highlightedLanguage = widget.language;
    _spans = spans;
  }

  void _onStreamThrottleExpired() {
    _streamHighlightTimer = null;
    if (!mounted || _brightness == null || !_hasPendingStreamHighlight) {
      return;
    }
    _hasPendingStreamHighlight = false;
    if (_highlightedCode == widget.code &&
        _highlightedLanguage == widget.language) {
      if (!identical(_spans, _highlightedSpans)) {
        setState(() => _spans = _highlightedSpans);
      }
      return;
    }
    setState(() => _highlightNow(_brightness!));
    if (widget.isStreaming) {
      _startStreamThrottleCooldown();
    }
  }

  @override
  void dispose() {
    _cancelStreamThrottle();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    widget.onCopy?.call(widget.code);
    if (!mounted) {
      return;
    }
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) {
      setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final baseStyle = AcpChatTypography.monoStyleOf(context)
        .copyWith(color: scheme.onSurface, height: 1.4);
    final language = widget.language;

    return Semantics(
      label: language != null && language.isNotEmpty
          ? 'Code block, $language'
          : 'Code block',
      container: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          border: Border.all(color: scheme.outline),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _CodeBlockHeader(
              language: language,
              copied: _copied,
              onCopy: _copy,
            ),
            Divider(height: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                FluttyTheme.spacingMd,
                12,
                FluttyTheme.spacingMd,
                FluttyTheme.spacingMd,
              ),
              child: _HorizontalOverflowFade(
                enabled: widget.fadeOverflow,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: AcpPathText(
                    text: widget.code,
                    style: baseStyle,
                    spans: _spans,
                    onTapPath: widget.onTapPath,
                    deferPathDetection: widget.isStreaming,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Fades whichever edge of a horizontal scroll view has more content past it.
class _HorizontalOverflowFade extends StatefulWidget {
  const _HorizontalOverflowFade({required this.enabled, required this.child});

  final bool enabled;
  final Widget child;

  @override
  State<_HorizontalOverflowFade> createState() =>
      _HorizontalOverflowFadeState();
}

class _HorizontalOverflowFadeState extends State<_HorizontalOverflowFade> {
  static const _fadeWidth = 24.0;

  bool _before = false;
  bool _after = false;

  bool _update(ScrollMetrics metrics) {
    if (metrics.axis != Axis.horizontal) {
      return false;
    }
    final before = metrics.extentBefore > 0.5;
    final after = metrics.extentAfter > 0.5;
    if (before != _before || after != _after) {
      setState(() {
        _before = before;
        _after = after;
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return widget.child;
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) => _update(notification.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) => _update(notification.metrics),
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) {
            final width = bounds.width <= 0 ? 1.0 : bounds.width;
            final stop = (_fadeWidth / width).clamp(0.0, 0.5);
            return LinearGradient(
              colors: [
                if (_before) Colors.transparent else Colors.black,
                Colors.black,
                Colors.black,
                if (_after) Colors.transparent else Colors.black,
              ],
              stops: [0, stop, 1 - stop, 1],
            ).createShader(bounds);
          },
          child: widget.child,
        ),
      ),
    );
  }
}

class _CodeBlockHeader extends StatelessWidget {
  const _CodeBlockHeader({
    required this.language,
    required this.copied,
    required this.onCopy,
  });

  final String? language;
  final bool copied;
  final Future<void> Function() onCopy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsetsDirectional.only(
        start: FluttyTheme.spacingMd,
        end: 4,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              language != null && language!.isNotEmpty ? language! : 'text',
              style: AcpChatTypography.monoStyleOf(context).copyWith(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Tooltip(
            message: copied ? 'Copied' : 'Copy code',
            child: InkWell(
              onTap: onCopy,
              borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
              child: SizedBox.square(
                dimension: 48,
                child: Icon(
                  copied ? Icons.check : Icons.copy_rounded,
                  size: 18,
                  color: copied
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                  semanticLabel: copied ? 'Copied' : 'Copy code',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
