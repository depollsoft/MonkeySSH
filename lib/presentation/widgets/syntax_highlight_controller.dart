import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:highlight/highlight.dart' show highlight;

import 'highlight_nodes.dart';

/// Maximum text length (in characters) for which syntax highlighting is
/// applied.
///
/// Files larger than this threshold are rendered as plain text to avoid
/// frame-rate drops caused by the highlighting pass inside [buildTextSpan].
///
/// The SFTP screen gates on the raw byte length before creating the
/// controller; this character-based guard is a secondary safety net inside
/// [SyntaxHighlightController.buildTextSpan].
const syntaxHighlightSizeLimit = 100 * 1024; // 100 K characters

/// Text length above which rapid keystrokes coalesce syntax re-highlighting
/// behind a short trailing debounce so typing stays smooth on large files.
const _largeFileHighlightThrottleChars = 8 * 1024;
const _largeFileHighlightThrottle = Duration(milliseconds: 120);

/// A [TextEditingController] that produces syntax-highlighted [TextSpan]s.
///
/// Uses the `highlight` package to tokenize the controller text and maps
/// highlight.js CSS class names to [TextStyle]s via the supplied [theme] map.
///
/// Highlighting is automatically skipped when the text exceeds
/// [syntaxHighlightSizeLimit] characters or when [language] is `null`/empty
/// (auto-detection would run every registered grammar on the UI isolate).
class SyntaxHighlightController extends TextEditingController {
  /// Creates a [SyntaxHighlightController].
  ///
  /// [theme] maps highlight.js class names (e.g. `'keyword'`, `'string'`) to
  /// [TextStyle]s.  The special `'root'` key provides the base text style.
  ///
  /// [language] is the highlight.js language identifier (e.g. `'dart'`).
  /// When `null` or empty, the text is rendered plain without auto-detection.
  SyntaxHighlightController({required this.theme, super.text, this.language});

  /// The highlight.js language name, or `null` for plain text.
  final String? language;

  /// Highlight.js theme map (class name → [TextStyle]).
  final Map<String, TextStyle> theme;

  // Cached highlight children keyed on the raw text value so base styles can
  // change without re-tokenizing unchanged text.
  String? _cachedText;
  List<TextSpan>? _cachedChildren;
  Timer? _throttleTimer;
  bool _hasPendingHighlight = false;
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _hasPendingHighlight = false;
    super.dispose();
  }

  void _onThrottleExpired() {
    _throttleTimer = null;
    if (_disposed || !_hasPendingHighlight) {
      return;
    }
    _hasPendingHighlight = false;
    if (text != _cachedText) {
      notifyListeners();
    }
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    // ignore: always_put_required_named_parameters_first
    required bool withComposing,
  }) {
    final source = text;
    final resolvedLanguage = language;

    // During active IME composing, fall back to the default controller so
    // the composing underline decoration is preserved.
    if (withComposing &&
        value.composing.isValid &&
        !value.composing.isCollapsed) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    // Skip highlighting for empty, untyped, or oversized text.
    if (source.isEmpty ||
        resolvedLanguage == null ||
        resolvedLanguage.isEmpty ||
        source.length > syntaxHighlightSizeLimit) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    // Return cached result when the text has not changed.
    final cachedChildren = _cachedChildren;
    if (source == _cachedText && cachedChildren != null) {
      return TextSpan(style: style, children: cachedChildren);
    }

    // Coalesce rapid edits on large files behind a Timer-based leading+trailing
    // throttle so individual keystrokes don't block the UI isolate on a full
    // regex re-parse.
    final isLargeFile = source.length > _largeFileHighlightThrottleChars;
    if (isLargeFile) {
      if (_throttleTimer != null) {
        _hasPendingHighlight = true;
        return TextSpan(style: style, text: source);
      }
    } else {
      _throttleTimer?.cancel();
      _throttleTimer = null;
      _hasPendingHighlight = false;
    }

    try {
      final result = highlight.parse(source, language: resolvedLanguage);
      final nodes = result.nodes;
      if (nodes == null || nodes.isEmpty) {
        return super.buildTextSpan(
          context: context,
          style: style,
          withComposing: withComposing,
        );
      }

      final highlightedChildren = convertHighlightNodes(nodes, theme);
      final highlighted = TextSpan(style: style, children: highlightedChildren);

      _cachedText = source;
      _cachedChildren = highlightedChildren;
      if (isLargeFile && !_disposed) {
        _hasPendingHighlight = false;
        _throttleTimer = Timer(_largeFileHighlightThrottle, _onThrottleExpired);
      }
      return highlighted;
    } on Object {
      // If the highlighter fails for any reason, fall through to plain text.
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
  }
}
