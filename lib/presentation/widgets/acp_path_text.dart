import 'package:flutter/gestures.dart';

import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;

import 'acp_markdown_paths.dart';

/// Selectable literal text with underlined remote paths, without Markdown parsing.
///
/// Optional highlight spans retain their syntax styles outside paths. Detection
/// runs on the complete text so paths can cross highlight-token boundaries.
class AcpPathText extends StatefulWidget {
  /// Creates literal native-chat text with optional remote path actions.
  const AcpPathText({
    required this.text,
    super.key,
    this.style,
    this.spans,
    this.onTapPath,
    this.deferPathDetection = false,
    this.inSelectionArea = false,
  });

  /// Literal text to display and copy through text selection.
  final String text;

  /// Base text style.
  final TextStyle? style;

  /// Optional syntax-highlighted spans representing [text].
  final List<TextSpan>? spans;

  /// Opens a detected remote path. Null leaves paths undecorated and inert.
  final ValueChanged<String>? onTapPath;

  /// Skips path detection while content is actively streaming; detection runs
  /// as soon as this flips back to `false`.
  final bool deferPathDetection;

  /// Whether a [SelectionArea] around this text selects it, together with
  /// what else it holds. Otherwise the text is selectable on its own.
  final bool inSelectionArea;

  /// Space after text that a [SelectionArea] selects.
  static const double selectionAreaEndInset = 3;

  @override
  State<AcpPathText> createState() => _AcpPathTextState();
}

class _AcpPathTextState extends State<AcpPathText> {
  List<({String path, int start, int end})> _paths = [];
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void initState() {
    super.initState();
    _syncPaths();
  }

  @override
  void didUpdateWidget(AcpPathText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.deferPathDetection != widget.deferPathDetection ||
        (!widget.deferPathDetection &&
            (oldWidget.text != widget.text ||
                (oldWidget.onTapPath == null) != (widget.onTapPath == null)))) {
      _syncPaths();
    }
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  void _syncPaths() {
    _disposeRecognizers();
    _paths = widget.onTapPath == null || widget.deferPathDetection
        ? const []
        : detectAcpFilePaths(widget.text);
    for (final path in _paths) {
      _recognizers.add(
        TapGestureRecognizer()..onTap = () => widget.onTapPath?.call(path.path),
      );
    }
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final spans = widget.spans ?? [TextSpan(text: widget.text)];
    if (_paths.isEmpty) {
      if (widget.spans == null && !widget.inSelectionArea) {
        return SelectableText(widget.text, style: widget.style);
      }
      return _buildText(TextSpan(style: widget.style, children: spans));
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final linkSurface = theme.brightness == Brightness.dark
        ? Color.alphaBlend(
            scheme.outlineVariant,
            scheme.surfaceContainerHighest,
          )
        : scheme.surface;
    final color = legibleColor(scheme.primary, background: linkSurface);
    final linked = <TextSpan>[];
    var offset = 0;
    var pathIndex = 0;

    void append(TextSpan span, TextStyle parentStyle) {
      final style = parentStyle.merge(span.style);
      final text = span.text;
      if (text != null) {
        var start = 0;
        while (start < text.length) {
          while (pathIndex < _paths.length &&
              _paths[pathIndex].end <= offset + start) {
            pathIndex++;
          }
          final path = pathIndex < _paths.length ? _paths[pathIndex] : null;
          final isLink = path != null && path.start <= offset + start;
          final boundary = path == null
              ? text.length
              : (isLink ? path.end : path.start) - offset;
          final end = boundary.clamp(start + 1, text.length);
          linked.add(
            TextSpan(
              text: text.substring(start, end),
              style: isLink
                  ? style.copyWith(
                      color: color,
                      decoration: TextDecoration.combine([
                        if (style.decoration != null) style.decoration!,
                        TextDecoration.underline,
                      ]),
                      decorationColor: color,
                    )
                  : style,
              recognizer: isLink ? _recognizers[pathIndex] : null,
              mouseCursor: isLink ? SystemMouseCursors.click : null,
            ),
          );
          start = end;
        }
        offset += text.length;
      }
      for (final child in span.children ?? const <InlineSpan>[]) {
        if (child is TextSpan) append(child, style);
      }
    }

    for (final span in spans) {
      append(span, widget.style ?? const TextStyle());
    }
    return _buildText(TextSpan(children: linked));
  }

  Widget _buildText(TextSpan span) {
    if (!widget.inSelectionArea) return SelectableText.rich(span);
    // Lines are as high, and wrap at the same width, as in SelectableText,
    // which keeps room for a cursor at the end. The area selects a RichText
    // itself, while a Text would first add a selection container of its own.
    final selection = DefaultSelectionStyle.of(context);
    var style = DefaultTextStyle.of(context).style.merge(widget.style);
    if (MediaQuery.boldTextOf(context)) {
      style = style.copyWith(fontWeight: FontWeight.bold);
    }
    return Padding(
      padding: const EdgeInsetsDirectional.only(
        end: AcpPathText.selectionAreaEndInset,
      ),
      child: MouseRegion(
        cursor: selection.mouseCursor ?? SystemMouseCursors.text,
        child: RichText(
          text: TextSpan(style: style, children: [span]),
          textScaler: MediaQuery.textScalerOf(context),
          strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
          selectionRegistrar: SelectionContainer.maybeOf(context),
          selectionColor:
              selection.selectionColor ?? DefaultSelectionStyle.defaultColor,
        ),
      ),
    );
  }
}
