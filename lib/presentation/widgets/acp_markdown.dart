import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_code_block.dart';
import 'acp_inline_image.dart';
import 'acp_markdown_body.dart';
import 'acp_markdown_data_images.dart';
import 'acp_markdown_paths.dart';

/// URL schemes that [AcpMarkdown] will open by default.
const _allowedLinkSchemes = {'http', 'https', 'mailto', 'tel'};

/// Safely opens [href] if it uses an allowed scheme.
///
/// Unsupported or malformed links are ignored rather than launched, so tapping
/// a link can never trigger an arbitrary intent.
Future<void> launchAcpLink(String? href) async {
  if (href == null || href.isEmpty) {
    return;
  }
  final uri = Uri.tryParse(href);
  if (uri == null || !_allowedLinkSchemes.contains(uri.scheme.toLowerCase())) {
    return;
  }
  try {
    // Without a canLaunchUrl check: Android package visibility can fail it
    // even when an app can open the link.
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on PlatformException {
    // No app on this device opens the link.
  }
}

/// Renders chat Markdown with selectable text, safe links, tables, lists,
/// blockquotes, inline images, and syntax-highlighted code blocks that expose a
/// copy action.
///
/// All colors are derived from the resolved [Theme] so the content follows the
/// active (including terminal-driven) palette. Code blocks reuse the shared
/// highlight utilities via [AcpCodeBlock]. Links are opened through
/// [launchAcpLink] unless a custom [onTapLink] is supplied.
class AcpMarkdown extends StatefulWidget {
  /// Creates a Markdown renderer.
  const AcpMarkdown({
    required this.data,
    super.key,
    this.proseStyle,
    this.onTapLink,
    this.imageResolver,
    this.onTapImage,
    this.onCopyCode,
    this.machineContent = false,
    this.isStreaming = false,
  });

  /// The Markdown source to render.
  final String data;

  /// Optional body style for prompt bubbles and compact queued messages.
  final TextStyle? proseStyle;

  /// Custom link tap handler; defaults to [launchAcpLink].
  final MarkdownTapLinkCallback? onTapLink;

  /// Resolver for non-inline images embedded in the Markdown.
  final AcpImageResolver? imageResolver;

  /// Called when an inline image is tapped.
  final ValueChanged<AcpImageContent>? onTapImage;

  /// Called after a code block's contents are copied.
  final ValueChanged<String>? onCopyCode;

  /// Keeps prose in the terminal monospace face for literal tool output.
  ///
  /// Assistant explanations default to the proportional UI body face while
  /// code, headings, paths, and explicitly machine-authored content stay mono.
  final bool machineContent;

  /// Whether this Markdown content is actively streaming tokens.
  final bool isStreaming;

  @override
  State<AcpMarkdown> createState() => _AcpMarkdownState();
}

class _AcpMarkdownState extends State<AcpMarkdown> {
  late String _normalizedData;
  late Widget _body;
  final _pathSyntax = AcpMarkdownPathSyntax();
  ({
    ThemeData theme,
    TextStyle monoStyle,
    TextStyle? proseStyle,
    bool machineContent,
    MarkdownStyleSheet sheet,
  })?
  _cachedStyleSheet;

  @override
  void initState() {
    super.initState();
    _normalizedData = normalizeAcpMarkdownDataImages(widget.data);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _body = _buildMarkdownBody(context);
  }

  @override
  void didUpdateWidget(AcpMarkdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      _normalizedData = normalizeAcpMarkdownDataImages(widget.data);
    }
    // `AcpMarkdownBody` captures its builders and image widgets, so
    // callbacks are read through this State when invoked and only their
    // presence (which decides path detection and image wiring) re-parses.
    if (oldWidget.data != widget.data ||
        oldWidget.machineContent != widget.machineContent ||
        oldWidget.proseStyle != widget.proseStyle ||
        (oldWidget.onTapLink == null) != (widget.onTapLink == null) ||
        (oldWidget.imageResolver == null) != (widget.imageResolver == null) ||
        (oldWidget.onTapImage == null) != (widget.onTapImage == null)) {
      _body = _buildMarkdownBody(context);
    }
  }

  MarkdownStyleSheet _resolveStyleSheet(BuildContext context) {
    final machineContent = widget.machineContent;
    final theme = Theme.of(context);
    final baseMono = AcpChatTypography.monoStyleOf(context);
    final cached = _cachedStyleSheet;
    if (cached != null &&
        cached.theme == theme &&
        cached.monoStyle == baseMono &&
        cached.proseStyle == widget.proseStyle &&
        cached.machineContent == machineContent) {
      return cached.sheet;
    }
    final scheme = theme.colorScheme;
    final base = MarkdownStyleSheet.fromTheme(theme);
    TextStyle mono({
      double fontSize = 13,
      FontWeight fontWeight = FontWeight.w400,
    }) => baseMono.copyWith(
      fontSize: fontSize,
      fontWeight: fontWeight,
      color: scheme.onSurface,
      height: 1.4,
    );
    final prose =
        widget.proseStyle ??
        (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
          fontSize: 15,
          color: scheme.onSurface,
          height: 1.45,
        );
    final body = machineContent ? mono() : prose;
    // Links inherit the surrounding prose/code face and lift to WCAG AA
    // against dark cards and inline-code fills while keeping underline cues.
    final linkSurface = theme.brightness == Brightness.dark
        ? Color.alphaBlend(
            scheme.outlineVariant,
            scheme.surfaceContainerHighest,
          )
        : scheme.surface;
    final linkColor = legibleColor(scheme.primary, background: linkSurface);
    final link = TextStyle(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor,
    );
    final styleSheet = base.copyWith(
      blockSpacing: FluttyTheme.spacingSm,
      p: body,
      a: link,
      code: mono().copyWith(
        inherit: true,
        color: scheme.onSurface,
        // Unbordered on the page as well as on cards: the card color would
        // vanish against a light page, so use the tone that reads on both.
        backgroundColor: scheme.outlineVariant,
      ),
      h1: mono(fontSize: 20, fontWeight: FontWeight.w700),
      h2: mono(fontSize: 18, fontWeight: FontWeight.w700),
      h3: mono(fontSize: 16, fontWeight: FontWeight.w600),
      h4: mono(fontWeight: FontWeight.w600),
      h5: mono(fontWeight: FontWeight.w600),
      h6: mono(fontWeight: FontWeight.w600),
      em: body.copyWith(fontStyle: FontStyle.italic),
      strong: body.copyWith(fontWeight: FontWeight.w700),
      del: body.copyWith(decoration: TextDecoration.lineThrough),
      blockquote: body.copyWith(color: scheme.onSurfaceVariant),
      img: body,
      checkbox: body.copyWith(color: scheme.primary),
      blockquoteDecoration: BoxDecoration(
        color: scheme.outlineVariant,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      ),
      blockquotePadding: const EdgeInsets.all(FluttyTheme.spacingSm),
      // The markdown builder wraps every `pre` block in a container painted
      // with this decoration, even when a custom builder renders it. The
      // `AcpCodeBlock` draws its own rounded box, so the wrapper must stay
      // invisible or its square card-colored fill shows around that box.
      codeblockDecoration: const BoxDecoration(),
      codeblockPadding: EdgeInsets.zero,
      listBullet: body,
      tableBorder: TableBorder.all(color: scheme.outline),
      tableHead: mono(fontWeight: FontWeight.w600),
      tableBody: machineContent ? mono() : prose.copyWith(fontSize: 14),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: scheme.outline)),
      ),
    );
    _cachedStyleSheet = (
      theme: theme,
      monoStyle: baseMono,
      proseStyle: widget.proseStyle,
      machineContent: machineContent,
      sheet: styleSheet,
    );
    return styleSheet;
  }

  Widget _buildMarkdownBody(BuildContext context) {
    final styleSheet = _resolveStyleSheet(context);

    return AcpMarkdownBody(
      data: _normalizedData,
      selectable: true,
      styleSheet: styleSheet,
      blockInputs: (
        widget.onTapLink == null,
        widget.imageResolver == null,
        widget.onTapImage == null,
      ),
      softLineBreak: true,
      // CommonMark makes a paragraph followed by `---` a setext heading, so
      // agent prose that closes a section with a divider rendered as a large
      // bold heading. Agents mean a divider there; custom syntaxes run before
      // the stock ones, so the rule ends the paragraph before the setext rule
      // sees the line. `===` headings are unchanged.
      blockSyntaxes: const [md.HorizontalRuleSyntax()],
      inlineSyntaxes: [if (widget.onTapLink != null) _pathSyntax],
      onTapLink: _onTapLink,
      imageBuilder: _buildImage,
      builders: {
        'pre': _AcpCodeBlockBuilder(
          onCopy: _copyCode,
          onTapPath: widget.onTapLink == null ? null : _tapPath,
        ),
      },
    );
  }

  @override
  Widget build(BuildContext context) =>
      _AcpMarkdownStreamingScope(isStreaming: widget.isStreaming, child: _body);

  void _onTapLink(String text, String? href, String title) {
    final onTapLink = widget.onTapLink;
    if (onTapLink == null) {
      unawaited(launchAcpLink(href));
    } else {
      onTapLink(text, href, title);
    }
  }

  void _tapPath(String path) => acpPathTapHandler(widget.onTapLink)?.call(path);

  void _copyCode(String code) => widget.onCopyCode?.call(code);

  Future<Uint8List?> _resolveImage(AcpImageContent image) =>
      widget.imageResolver!(image);

  void _tapImage(AcpImageContent image) => widget.onTapImage!(image);

  Widget _buildImage(Uri uri, String? title, String? alt) => Padding(
    padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
    child: AcpInlineImage(
      image: AcpImageContent(uri: uri.toString(), label: alt ?? title),
      resolver: widget.imageResolver == null ? null : _resolveImage,
      onTap: widget.onTapImage == null ? null : _tapImage,
    ),
  );
}

class _AcpMarkdownStreamingScope extends InheritedWidget {
  const _AcpMarkdownStreamingScope({
    required this.isStreaming,
    required super.child,
  });

  final bool isStreaming;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_AcpMarkdownStreamingScope>()
          ?.isStreaming ??
      false;

  @override
  bool updateShouldNotify(_AcpMarkdownStreamingScope oldWidget) =>
      oldWidget.isStreaming != isStreaming;
}

class _AcpStreamingCodeBlock extends StatelessWidget {
  const _AcpStreamingCodeBlock({
    required this.code,
    required this.onCopy,
    this.language,
    this.onTapPath,
  });

  final String code;
  final String? language;
  final ValueChanged<String> onCopy;
  final ValueChanged<String>? onTapPath;

  @override
  Widget build(BuildContext context) {
    final part = AcpCodeBlockSlice.maybeOf(context)?.part;
    return Padding(
      padding: EdgeInsets.only(
        top: (part?.first ?? true) ? FluttyTheme.spacingSm : 0,
        bottom: (part?.last ?? true) ? FluttyTheme.spacingSm : 0,
      ),
      child: AcpCodeBlock(
        code: code,
        language: language,
        onCopy: onCopy,
        onTapPath: onTapPath,
        isStreaming: _AcpMarkdownStreamingScope.of(context),
      ),
    );
  }
}

class _AcpCodeBlockBuilder extends MarkdownElementBuilder {
  _AcpCodeBlockBuilder({required this.onCopy, required this.onTapPath});

  final ValueChanged<String> onCopy;
  final ValueChanged<String>? onTapPath;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    String? language;
    final children = element.children;
    if (children != null && children.isNotEmpty) {
      final first = children.first;
      if (first is md.Element) {
        final className = first.attributes['class'];
        if (className != null && className.startsWith('language-')) {
          language = className.substring('language-'.length);
        }
      }
    }
    var code = element.textContent;
    if (code.endsWith('\n')) {
      code = code.substring(0, code.length - 1);
    }
    return _AcpStreamingCodeBlock(
      code: code,
      language: language,
      onCopy: onCopy,
      onTapPath: onTapPath,
    );
  }
}
