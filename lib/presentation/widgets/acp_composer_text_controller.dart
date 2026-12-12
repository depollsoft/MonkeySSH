import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

import '../../domain/models/terminal_theme.dart' show legibleColor;
import 'acp_chat_typography.dart';
import 'acp_floating_surface.dart';
import 'acp_markdown_virtualization.dart';

/// Shows Markdown hints in the editable prompt. Every delimiter stays in the
/// field so selection, keyboard composition and the sent text share offsets.
class AcpComposerTextController extends TextEditingController {
  /// Creates the field controller for a native chat composer.
  AcpComposerTextController({required this.isShellCommand, super.text});

  /// Whether the current draft runs directly in a shell.
  final bool Function() isShellCommand;

  String? _source;
  List<md.Node> _nodes = const [];

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    required bool withComposing,
    TextStyle? style,
  }) {
    // Large pastes normally become chips. Restored or manually typed drafts
    // can still grow too large to parse on each keystroke.
    if (isShellCommand() ||
        text.length > kAcpMarkdownVirtualChunkChars ||
        !mayContainAcpPromptMarkdown(text)) {
      _source = null;
      _nodes = const [];
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    // Cursor movement and IME updates don't change the Markdown.
    if (text != _source) {
      _nodes = _parseDraft(text);
      _source = text;
    }
    final scheme = Theme.of(context).colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final surface = resolveAcpFloatingSurfaceColor(scheme);
    final styles = {
      'strong': const TextStyle(fontWeight: FontWeight.bold),
      'em': const TextStyle(fontStyle: FontStyle.italic),
      'del': const TextStyle(decoration: TextDecoration.lineThrough),
      'marker': TextStyle(color: scheme.onSurfaceVariant),
      'link': TextStyle(
        color: legibleColor(scheme.primary, background: surface),
      ),
      'code': TextStyle(
        fontFamily: mono.fontFamily,
        fontFamilyFallback: mono.fontFamilyFallback,
        backgroundColor: Color.alphaBlend(
          scheme.onSurface.withValues(alpha: 0.08),
          surface,
        ),
      ),
    };
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    final spans = <TextSpan>[];
    var offset = 0;
    void append(md.Node node, TextStyle current) {
      if (node is md.Element) {
        final nested = current.merge(styles[node.tag]);
        for (final child in node.children!) {
          append(child, nested);
        }
        return;
      }
      final end = offset + node.textContent.length;
      // The keyboard's composing range can cross any number of styled runs.
      void emit(int until, TextStyle runStyle) {
        if (until <= offset) return;
        spans.add(
          TextSpan(text: text.substring(offset, until), style: runStyle),
        );
        offset = until;
      }

      if (!composing.isCollapsed &&
          composing.start < end &&
          composing.end > offset) {
        emit(composing.start, current);
        emit(
          composing.end.clamp(offset, end),
          current.copyWith(
            decoration: TextDecoration.combine([
              ?current.decoration,
              TextDecoration.underline,
            ]),
          ),
        );
      }
      emit(end, current);
    }

    for (final node in _nodes) {
      append(node, const TextStyle());
    }
    return TextSpan(style: style, children: spans);
  }
}

final _heading = RegExp(r'^ {0,3}#{1,6}(?:[ \t]+|$)');

// Only enable inline rules that preserve every source character. In
// particular, escapes and HTML entities must never be unescaped in a draft.
final _inline = md.Document(
  encodeHtml: false,
  withDefaultInlineSyntaxes: false,
  inlineSyntaxes: [
    md.TextSyntax(r'[^\\`*~_\[\]]+'),
    md.TextSyntax(r'\\.'),
    _DraftCode(),
    _DraftLink(),
    _DraftEmphasis('*'),
    _DraftEmphasis('_'),
    _DraftEmphasis('~'),
  ],
);

List<md.Node> _parseDraft(String source) {
  final nodes = <md.Node>[];
  String? fence;
  for (final (index, line) in source.split('\n').indexed) {
    if (index > 0) nodes.add(md.Text('\n'));
    final nextFence = acpMarkdownFenceAfterLine(line, fence);
    if (fence != null || nextFence != null) {
      nodes.add(md.Element.text('code', line));
      fence = nextFence;
      continue;
    }
    final heading = _heading.hasMatch(line);
    final inline = _inline.parseInline(line);
    if (heading) {
      nodes.add(md.Element('strong', inline));
    } else {
      nodes.addAll(inline);
    }
  }
  return nodes;
}

class _DraftCode extends md.CodeSyntax {
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('code', match[0]!));
    return true;
  }
}

class _DraftLink extends md.InlineSyntax {
  _DraftLink() : super(r'\[[^\[\]]+\]\([^)]+\)');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('link', match[0]!));
    return true;
  }
}

// Use the Markdown parser's delimiter pairing so nested emphasis works and
// underscores in identifiers stay literal. Put the markers back in the tree.
class _DraftEmphasis extends md.DelimiterSyntax {
  _DraftEmphasis(String marker)
    : super(
        '${RegExp.escape(marker)}+',
        startCharacter: marker.codeUnitAt(0),
        requiresDelimiterRun: true,
        allowIntraWord: marker != '_',
        tags: marker == '~'
            ? [md.DelimiterTag('del', 2)]
            : [md.DelimiterTag('em', 1), md.DelimiterTag('strong', 2)],
      );

  @override
  Iterable<md.Node> close(
    md.InlineParser parser,
    md.Delimiter opener,
    md.Delimiter closer, {
    required String tag,
    required List<md.Node> Function() getChildren,
  }) {
    final marker = md.Element.text(
      'marker',
      String.fromCharCode(opener.char) * (tag == 'em' ? 1 : 2),
    );
    return [
      md.Element('span', [marker, md.Element(tag, getChildren()), marker]),
    ];
  }
}
