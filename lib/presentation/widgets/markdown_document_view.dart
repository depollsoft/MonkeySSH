import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../screens/remote_markdown_targets.dart';
import 'acp_code_block.dart';
import 'acp_diff.dart' show legibleDiffColor;
import 'bounded_image_decode.dart';
import 'cursor_block.dart';
import 'gradual_column.dart';
import 'markdown_document_syntax.dart';
import 'svg_text_scale_normalizer.dart';

/// Widest reading column: about 72 characters of 16px Inter, inside the
/// 65 to 75 character measure DESIGN.md sets for body text.
const markdownDocumentMaxColumnWidth = 640.0;

/// Source length from which a document's text comes one frame after the rest
/// of its screen: reading its headings alone fills the first frame.
const _longDocumentLength = 32 * 1024;

/// Loads the bytes of an image a document references, or null when the
/// image is unavailable.
typedef MarkdownDocumentImageLoader = Future<Uint8List?> Function(
  MarkdownImageSource source,
);

/// An image the reader tapped to see at full size.
@immutable
class MarkdownDocumentOpenedImage {
  /// Creates an opened image.
  const MarkdownDocumentOpenedImage({
    required this.source,
    required this.bytes,
    required this.isSvg,
    this.label,
    this.pixelSize,
  });

  /// Where the image came from.
  final MarkdownImageSource source;

  /// The loaded bytes.
  final Uint8List bytes;

  /// Whether [bytes] hold an SVG document.
  final bool isSvg;

  /// Alt text, when the document gave one.
  final String? label;

  /// Encoded size of a raster image, so a full-size view can bound its
  /// decode. Null for SVG.
  final ImagePixelSize? pixelSize;
}

/// Whether [bytes] look like an SVG document rather than a raster image.
bool looksLikeSvgBytes(Uint8List bytes) {
  final head = utf8
      .decode(
        bytes.sublist(0, math.min(bytes.length, 512)),
        allowMalformed: true,
      )
      .trimLeft()
      .toLowerCase();
  return head.startsWith('<svg') ||
      (head.startsWith('<?xml') && head.contains('<svg')) ||
      (head.startsWith('<!--') && head.contains('<svg'));
}

/// Lets the screen around a [MarkdownDocumentView] read its headings and
/// scroll to one.
class MarkdownDocumentController extends ChangeNotifier {
  _MarkdownDocumentViewState? _state;

  /// Headings of the rendered document, in order.
  List<MarkdownDocumentHeading> get headings =>
      _state?._outline.headings ?? const [];

  /// Scrolls the heading at [index] to the top of the view.
  Future<void> scrollToHeading(int index) async =>
      _state?._scrollToHeading(index);

  /// Index of the heading whose section is at the top of the view.
  int? currentHeadingIndex() => _state?._currentHeadingIndex();

  /// Scrolls to the heading [fragment] names. Returns whether one matched.
  Future<bool> scrollToFragment(String fragment) async =>
      await _state?._scrollToFragment(fragment) ?? false;

  void _detach(_MarkdownDocumentViewState state) {
    if (identical(_state, state)) {
      _state = null;
    }
  }

  void _changed() => notifyListeners();
}

/// Renders a Markdown document as a calm reading column.
///
/// Relative links and images resolve against [documentPath]. In-document
/// `#anchor` links scroll to their heading; every other link goes to
/// [onOpenLink]. Images load through [loadImage].
class MarkdownDocumentView extends StatefulWidget {
  /// Creates a document view.
  const MarkdownDocumentView({
    required this.data,
    required this.documentPath,
    required this.onOpenLink,
    this.loadImage,
    this.onOpenImage,
    this.onMissingAnchor,
    this.controller,
    this.scrollController,
    this.header,
    this.onRefresh,
    this.imageGeneration = 0,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 32),
    super.key,
  });

  /// Markdown source.
  final String data;

  /// Absolute remote path of the document, for resolving relative links.
  final String documentPath;

  /// Follows a link that leaves the current document.
  final ValueChanged<MarkdownLinkTarget> onOpenLink;

  /// Loads referenced images; without one, images show their alt text.
  final MarkdownDocumentImageLoader? loadImage;

  /// Opens a tapped image at full size.
  final ValueChanged<MarkdownDocumentOpenedImage>? onOpenImage;

  /// Called when a `#anchor` link names no heading in this document.
  final ValueChanged<String>? onMissingAnchor;

  /// Exposes headings and scrolling to the surrounding screen.
  final MarkdownDocumentController? controller;

  /// Scroll controller for the reading column.
  final ScrollController? scrollController;

  /// Shown above the document, inside the reading column.
  final Widget? header;

  /// Enables pull to refresh.
  final RefreshCallback? onRefresh;

  /// Changing this reloads every image, such as after a refresh when the
  /// files behind unchanged image links may have changed.
  final int imageGeneration;

  /// Padding around the reading column, inside the safe area.
  final EdgeInsets padding;

  @override
  State<MarkdownDocumentView> createState() => _MarkdownDocumentViewState();
}

class _MarkdownDocumentViewState extends State<MarkdownDocumentView> {
  // Replaced to rebuild the body (and its images) from scratch.
  var _contentKey = GlobalKey();
  final _headingRecognizers = <TapGestureRecognizer>[];
  late MarkdownDocumentOutline _outline;
  // The renderer calls the image builder once per image in document order;
  // this counts those calls so each one finds its outline entry.
  var _imageCursor = 0;
  // A long document gets its blocks over several frames. All of them are
  // built at once when something needs one that may be missing.
  final _blocks = GradualColumnProgress();
  late bool _showsBody = widget.data.length < _longDocumentLength;
  ScrollController? _ownedScrollController;

  ScrollController get _scrollController =>
      widget.scrollController ??
      (_ownedScrollController ??= ScrollController());

  @override
  void initState() {
    super.initState();
    _readOutline();
    widget.controller?._state = this;
    // The screen built before this view parsed the document, so tell it
    // the headings are ready.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        if (!_showsBody) {
          setState(() => _showsBody = true);
        }
        widget.controller?._changed();
      }
    });
  }

  @override
  void didUpdateWidget(covariant MarkdownDocumentView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(this);
      widget.controller?._state = this;
    }
    if (oldWidget.imageGeneration != widget.imageGeneration) {
      _contentKey = GlobalKey();
    }
    if (oldWidget.imageGeneration != widget.imageGeneration ||
        oldWidget.data != widget.data) {
      // The reader may be further down than the first blocks reach.
      unawaited(_blocks.showAll());
    }
    if (oldWidget.data != widget.data) {
      _readOutline();
      // The screen listening to the controller rebuilds itself, which it
      // cannot do while this view is building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.controller?._changed();
        }
      });
    }
  }

  @override
  void dispose() {
    widget.controller?._detach(this);
    _blocks.dispose();
    _disposeHeadingRecognizers();
    _ownedScrollController?.dispose();
    super.dispose();
  }

  void _readOutline() {
    _outline = parseMarkdownDocumentOutline(widget.data);
  }

  void _disposeHeadingRecognizers() {
    for (final recognizer in _headingRecognizers) {
      recognizer.dispose();
    }
    _headingRecognizers.clear();
  }

  Future<void> _scrollToHeading(int index) async {
    if (index < 0 || index >= _outline.headings.length) {
      return;
    }
    if (!_blocks.isComplete) {
      await _blocks.showAll();
      if (!mounted) {
        return;
      }
    }
    final target = _headingElementAt(index);
    if (target == null) {
      return;
    }
    await Scrollable.ensureVisible(
      target,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _scrollToTop() async {
    if (!_scrollController.hasClients) {
      return;
    }
    await _scrollController.animateTo(
      0,
      duration: MediaQuery.disableAnimationsOf(context)
          ? const Duration(milliseconds: 1)
          : const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  Future<bool> _scrollToFragment(String fragment) async {
    final index = _outline.headingIndexForFragment(fragment);
    if (index == null) {
      return false;
    }
    await _scrollToHeading(index);
    return true;
  }

  /// Rendered headings, in document order: the tree is built in the order
  /// the document reads, so it matches the outline's order.
  List<Element> _headingElements() {
    final root = _contentKey.currentContext;
    if (root == null) {
      return const [];
    }
    final found = <Element>[];
    void visit(Element element) {
      if (element.widget is _MarkdownHeadingAnchor) {
        found.add(element);
        return;
      }
      element.visitChildElements(visit);
    }

    (root as Element).visitChildElements(visit);
    return found;
  }

  Element? _headingElementAt(int index) {
    final elements = _headingElements();
    return index >= 0 && index < elements.length ? elements[index] : null;
  }

  /// The heading whose section the reader is in: the last one above the top
  /// third of the view.
  int? _currentHeadingIndex() {
    if (!_scrollController.hasClients) {
      return null;
    }
    final position = _scrollController.position;
    // At the bottom, the last sections can never reach the top third, so
    // the reader is in the last one on screen.
    final atEnd = position.pixels >= position.maxScrollExtent - 1;
    final probe =
        position.pixels + position.viewportDimension * (atEnd ? 0.95 : 0.3);
    int? current;
    for (final (index, element) in _headingElements().indexed) {
      final box = element.renderObject;
      final viewport = box == null || !box.attached
          ? null
          : RenderAbstractViewport.maybeOf(box);
      if (viewport == null) {
        continue;
      }
      if (viewport.getOffsetToReveal(box!, 0).offset > probe) {
        break;
      }
      current = index;
    }
    return current;
  }

  void _handleTapLink(String text, String? href, String title) {
    if (href == null) {
      return;
    }
    final target = resolveMarkdownLinkTarget(
      href,
      documentPath: widget.documentPath,
    );
    // A link to this same file (`README.md#usage` inside README.md) scrolls
    // rather than opening a second copy.
    final fragment = switch (target) {
      MarkdownAnchorTarget(:final fragment) => fragment,
      MarkdownRemotePathTarget(:final path, :final fragment)
          when path == widget.documentPath =>
        fragment ?? '',
      _ => null,
    };
    if (fragment == null) {
      widget.onOpenLink(target);
      return;
    }
    if (fragment.isEmpty) {
      unawaited(_scrollToTop());
      return;
    }
    unawaited(
      _scrollToFragment(fragment).then((matched) {
        if (!matched) {
          widget.onMissingAnchor?.call(fragment);
        }
      }),
    );
  }

  /// The renderer's image builder: it sees only the `src`, so the outline
  /// entry at the cursor says whether this image is a link and what size
  /// its HTML asked for.
  Widget _buildImage(Uri uri, String? title, String? alt) {
    final key = uri.toString();
    final images = _outline.images;
    final index = _imageCursor++;
    final entry =
        index < images.length &&
            markdownImageBuilderKey(images[index].src) == key
        ? images[index]
        : null;
    return _image(
      key,
      title: title,
      alt: alt,
      linked: entry?.linked ?? false,
      declaredSize: entry?.declaredSize,
    );
  }

  /// An image in a block this view lays out itself (a heading or centered
  /// HTML), where the element is at hand.
  Widget _buildImageElement(md.Element element, {required bool linked}) {
    final src = element.attributes['src'];
    final key = src == null ? null : markdownImageBuilderKey(src);
    if (key == null) {
      return const SizedBox.shrink();
    }
    final width = double.tryParse(element.attributes['width'] ?? '');
    final height = double.tryParse(element.attributes['height'] ?? '');
    return _image(
      key,
      title: element.attributes['title'],
      alt: element.attributes['alt'],
      linked: linked,
      declaredSize: width == null && height == null
          ? null
          : (width: width, height: height),
    );
  }

  Widget _image(
    String src, {
    required String? title,
    required String? alt,
    required bool linked,
    required MarkdownDeclaredImageSize? declaredSize,
  }) => _MarkdownDocumentImage(
    source: resolveMarkdownImageSource(src, documentPath: widget.documentPath),
    label: (alt != null && alt.isNotEmpty && alt != 'null')
        ? alt
        : (title?.isNotEmpty ?? false)
        ? title
        : null,
    declaredSize: declaredSize,
    loadImage: widget.loadImage,
    onOpen: linked ? null : widget.onOpenImage,
  );

  MarkdownStyleSheet _styleSheet(ThemeData theme) {
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.color ?? scheme.onSurfaceVariant;
    final hairline = scheme.outline;
    final prose = (theme.textTheme.bodyLarge ?? const TextStyle()).copyWith(
      fontSize: 16,
      height: 1.5,
      color: scheme.onSurface,
    );
    final mono = FluttyTheme.monoStyle.copyWith(color: scheme.onSurface);
    // The accent is tuned for buttons and fills, and can fall under 4.5:1 as
    // link text on a dark ground, so lift it toward the ink until it reads on
    // every ground a link can sit on: the page, and quotes and table heads.
    var linkColor = scheme.primary;
    for (final ground in [
      theme.scaffoldBackgroundColor,
      scheme.surface,
      scheme.surfaceContainerHighest,
    ]) {
      linkColor = legibleDiffColor(
        linkColor,
        background: ground,
        ink: scheme.onSurface,
      );
    }
    TextStyle heading(double size, FontWeight weight, {Color? color}) =>
        FluttyTheme.displayMono(
          fontSize: size,
          fontWeight: weight,
          color: color ?? scheme.onSurface,
          letterSpacing: size >= 20 ? -0.5 : -0.2,
        ).copyWith(height: 1.3);

    return MarkdownStyleSheet.fromTheme(theme).copyWith(
      p: prose,
      a: TextStyle(
        color: linkColor,
        decoration: TextDecoration.underline,
        decorationColor: linkColor.withAlpha(170),
      ),
      code: mono.copyWith(
        fontSize: 14,
        backgroundColor: scheme.surfaceContainerHighest,
      ),
      h1: heading(24, FontWeight.w700),
      h2: heading(20, FontWeight.w700),
      h3: heading(17, FontWeight.w600),
      h4: heading(15, FontWeight.w600),
      h5: heading(14, FontWeight.w600),
      h6: heading(13, FontWeight.w600, color: muted),
      em: prose.copyWith(fontStyle: FontStyle.italic),
      strong: prose.copyWith(fontWeight: FontWeight.w700),
      del: prose.copyWith(decoration: TextDecoration.lineThrough),
      blockquote: prose.copyWith(color: muted),
      blockquoteDecoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: hairline),
      ),
      blockquotePadding: const EdgeInsets.symmetric(
        horizontal: 14,
        vertical: 10,
      ),
      img: prose,
      checkbox: prose.copyWith(color: muted),
      listBullet: prose.copyWith(color: muted),
      listIndent: 24,
      blockSpacing: 12,
      codeblockDecoration: const BoxDecoration(),
      codeblockPadding: EdgeInsets.zero,
      tableHead: mono.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
      tableBody: prose.copyWith(fontSize: 14, height: 1.4),
      tableBorder: TableBorder.all(
        color: hairline,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      ),
      tableHeadCellsDecoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
      ),
      tableCellsPadding: const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: 8,
      ),
      tableColumnWidth: const _ReadableTableColumnWidth(),
      tableScrollbarThumbVisibility: false,
      tableVerticalAlignment: TableCellVerticalAlignment.middle,
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: hairline)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final styleSheet = _styleSheet(theme);
    // The body only re-parses when its data or style changes, and its spans
    // keep the recognizers of that parse, so they live until dispose.
    final syntaxes = createMarkdownDocumentSyntaxes(
      onParseStart: () => _imageCursor = 0,
    );
    final renderer = _MarkdownInlineRenderer(
      styleSheet: styleSheet,
      hairline: theme.colorScheme.outline,
      buildImage: _buildImageElement,
      onTapLink: _handleTapLink,
      recognizers: _headingRecognizers,
    );
    final headingBuilder = _MarkdownHeadingBuilder(renderer);
    final container = _MarkdownContainerBuilder();
    final blocks = _MarkdownDocumentBody(
      key: _contentKey,
      blocks: _blocks,
      data: widget.data,
      styleSheet: styleSheet,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      blockSyntaxes: syntaxes.block,
      inlineSyntaxes: [...syntaxes.inline, md.EmojiSyntax()],
      onTapLink: _handleTapLink,
      imageBuilder: _buildImage,
      builders: {
        'pre': _MarkdownCodeBlockBuilder(),
        for (final tag in markdownHeadingTags) tag: headingBuilder,
        markdownDocumentHtmlBlockTag: container,
        markdownDocumentAlertTitleTag: _MarkdownAlertTitleBuilder(
          theme: theme,
          style: styleSheet.p!,
        ),
        markdownDocumentCenterTag: _MarkdownCenteredBuilder(
          renderer,
          blockSpacing: styleSheet.blockSpacing ?? 12,
        ),
        'section': container,
        'div': container,
      },
    );
    final body = _showsBody ? blocks : const SizedBox.shrink();

    final mediaPadding = MediaQuery.paddingOf(context);
    final content = LayoutBuilder(
      builder: (context, constraints) {
        final horizontal = math.max(
          widget.padding.horizontal / 2,
          (constraints.maxWidth - markdownDocumentMaxColumnWidth) / 2,
        );
        final columnWidth = math.max<double>(
          0,
          constraints.maxWidth - horizontal * 2,
        );
        final scrollView = SingleChildScrollView(
          controller: _scrollController,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            horizontal,
            widget.padding.top,
            horizontal,
            widget.padding.bottom + mediaPadding.bottom,
          ),
          // Without its own layer the whole file is painted again on every
          // scroll step.
          child: RepaintBoundary(
            child: MediaQuery.removePadding(
              context: context,
              removeBottom: true,
              child: _MarkdownColumnWidth(
                width: columnWidth,
                child: SelectionArea(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (widget.header != null) widget.header!,
                      if (widget.data.trim().isEmpty)
                        const _MarkdownEmptyDocument()
                      else
                        body,
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        final onRefresh = widget.onRefresh;
        return onRefresh == null
            ? scrollView
            : RefreshIndicator(onRefresh: onRefresh, child: scrollView);
      },
    );
    return SafeArea(top: false, bottom: false, child: content);
  }
}

/// A [MarkdownBody] that spreads building a long document over several frames.
class _MarkdownDocumentBody extends MarkdownWidget {
  const _MarkdownDocumentBody({
    required this.blocks,
    required super.data,
    required super.styleSheet,
    required super.extensionSet,
    required super.blockSyntaxes,
    required super.inlineSyntaxes,
    required super.onTapLink,
    required super.imageBuilder,
    required super.builders,
    super.key,
  }) : super(styleSheetTheme: null);

  final GradualColumnProgress blocks;

  @override
  Widget build(BuildContext context, List<Widget>? children) => GradualColumn(
    progress: blocks,
    // Blocks span the reading column, so a short quote lines up with the
    // code blocks around it.
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: children!,
  );
}

class _MarkdownEmptyDocument extends StatelessWidget {
  const _MarkdownEmptyDocument();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted =
        theme.textTheme.bodyMedium?.color ?? theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          const CursorBlock(size: 28),
          const SizedBox(height: 12),
          Text(
            'empty file',
            style: FluttyTheme.displayMono(fontSize: 16, color: muted),
          ),
          const SizedBox(height: 4),
          Text(
            'Nothing to render. Edit the file to start writing.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: muted),
          ),
        ],
      ),
    );
  }
}

/// Sizes table columns to their content, letting long cells wrap to fit the
/// reading column while keeping prose columns wide enough to stay readable
/// when a wide table scrolls horizontally.
class _ReadableTableColumnWidth extends IntrinsicColumnWidth {
  const _ReadableTableColumnWidth();

  /// Minimum width a wrapping column keeps before the table scrolls
  /// horizontally instead of squeezing prose into a few characters per line.
  static const _minWrappedWidth = 160.0;

  @override
  double minIntrinsicWidth(Iterable<RenderBox> cells, double containerWidth) {
    final minWidth = super.minIntrinsicWidth(cells, containerWidth);
    final maxWidth = super.maxIntrinsicWidth(cells, containerWidth);
    return math.min(maxWidth, math.max(minWidth, _minWrappedWidth));
  }

  @override
  bool operator ==(Object other) => other is _ReadableTableColumnWidth;

  @override
  int get hashCode => runtimeType.hashCode;
}

/// Width of the reading column, so images never outgrow it even inside a
/// table that sizes its columns to their content.
class _MarkdownColumnWidth extends InheritedWidget {
  const _MarkdownColumnWidth({required this.width, required super.child});

  final double width;

  static double of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_MarkdownColumnWidth>()
          ?.width ??
      markdownDocumentMaxColumnWidth;

  @override
  bool updateShouldNotify(_MarkdownColumnWidth oldWidget) =>
      width != oldWidget.width;
}

/// Marks a rendered heading so `#anchor` links and the contents sheet can
/// find it in the tree.
class _MarkdownHeadingAnchor extends StatelessWidget {
  const _MarkdownHeadingAnchor({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// The title row of a GitHub alert: an icon and a bold label in the alert's
/// status color, so the type reads by shape and word as well as color.
class _MarkdownAlertTitleBuilder extends MarkdownElementBuilder {
  _MarkdownAlertTitleBuilder({required this.theme, required this.style});

  final ThemeData theme;
  final TextStyle style;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final scheme = theme.colorScheme;
    final (icon, tone) = switch (element.attributes['type']) {
      'tip' => (Icons.lightbulb_outline, scheme.onSurface),
      'important' => (Icons.campaign_outlined, scheme.primary),
      'warning' => (Icons.warning_amber_rounded, scheme.tertiary),
      'caution' => (Icons.report_outlined, scheme.error),
      _ => (Icons.info_outline, scheme.onSurface),
    };
    // Alerts sit on the raised quote surface; keep the status hue but make
    // sure the label clears 4.5:1 there.
    final color = legibleDiffColor(
      tone,
      background: scheme.surfaceContainerHighest,
      ink: scheme.onSurface,
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Text(
          element.textContent,
          style: style.copyWith(color: color, fontWeight: FontWeight.w700),
        ),
      ],
    );
  }
}

/// Lays out the blocks one HTML block converted to.
class _MarkdownContainerBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;
}

class _MarkdownCodeBlockBuilder extends MarkdownElementBuilder {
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
    return AcpCodeBlock(code: code, language: language, fadeOverflow: true);
  }
}

typedef _LinkSpec = ({String text, String href, String title});

/// Turns inline Markdown nodes into spans for the blocks this view lays out
/// itself: headings and centered HTML blocks.
class _MarkdownInlineRenderer {
  _MarkdownInlineRenderer({
    required this.styleSheet,
    required this.hairline,
    required this.buildImage,
    required this.onTapLink,
    required this.recognizers,
  });

  final MarkdownStyleSheet styleSheet;
  final Color hairline;
  final Widget Function(md.Element image, {required bool linked}) buildImage;
  final void Function(String text, String? href, String title) onTapLink;
  final List<TapGestureRecognizer> recognizers;

  static const _headingTopSpacing = {
    'h1': 20.0,
    'h2': 16.0,
    'h3': 12.0,
    'h4': 8.0,
    'h5': 8.0,
    'h6': 8.0,
  };

  /// A heading with more room above than below, a hairline under the top
  /// two levels, and the anchor marker `#` links and contents look for.
  Widget heading(md.Element element, {bool centered = false}) {
    final tag = element.tag;
    final style = styleSheet.styles[tag] ?? styleSheet.h3!;
    Widget heading = Text.rich(
      TextSpan(style: style, children: spans(element, style)),
      textAlign: centered ? TextAlign.center : TextAlign.start,
    );
    if (tag == 'h1' || tag == 'h2') {
      heading = DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline)),
        ),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SizedBox(width: double.infinity, child: heading),
        ),
      );
    }
    return _MarkdownHeadingAnchor(
      child: Semantics(
        header: true,
        child: Padding(
          padding: EdgeInsets.only(top: _headingTopSpacing[tag] ?? 8),
          child: heading,
        ),
      ),
    );
  }

  /// A paragraph of [element]'s inline children.
  Widget paragraph(md.Element element, {bool centered = false}) {
    final style = styleSheet.p!;
    return Text.rich(
      TextSpan(style: style, children: spans(element, style)),
      textAlign: centered ? TextAlign.center : TextAlign.start,
    );
  }

  /// The items of [list], one per line, each with its marker before its text.
  Widget centeredList(md.Element list) {
    final style = styleSheet.p!;
    final items = (list.children ?? const <md.Node>[]).whereType<md.Element>();
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          for (final (index, item) in items.indexed) ...[
            if (index > 0) const TextSpan(text: '\n'),
            TextSpan(text: list.tag == 'ol' ? '${index + 1}. ' : '• '),
            ...spans(item, style),
          ],
        ],
      ),
      textAlign: TextAlign.center,
    );
  }

  List<InlineSpan> spans(
    md.Element element,
    TextStyle style, {
    _LinkSpec? link,
  }) => [
    for (final child in element.children ?? const <md.Node>[])
      _span(child, style, link: link),
  ];

  InlineSpan _span(md.Node node, TextStyle style, {required _LinkSpec? link}) {
    TapGestureRecognizer? recognizer() {
      if (link == null) {
        return null;
      }
      final recognizer = TapGestureRecognizer()
        ..onTap = () => onTapLink(link.text, link.href, link.title);
      recognizers.add(recognizer);
      return recognizer;
    }

    if (node is md.Text) {
      return TextSpan(text: node.text, recognizer: recognizer());
    }
    if (node is! md.Element) {
      return const TextSpan();
    }
    switch (node.tag) {
      case 'code':
        return TextSpan(
          text: node.textContent,
          style: styleSheet.code?.copyWith(
            fontSize: (style.fontSize ?? 16) * 0.875,
          ),
          recognizer: recognizer(),
        );
      case 'strong':
        final bold = style.copyWith(fontWeight: FontWeight.w700);
        return TextSpan(
          style: bold,
          children: spans(node, bold, link: link),
        );
      case 'em':
        final italic = style.copyWith(fontStyle: FontStyle.italic);
        return TextSpan(
          style: italic,
          children: spans(node, italic, link: link),
        );
      case 'del':
        final struck = style.copyWith(decoration: TextDecoration.lineThrough);
        return TextSpan(
          style: struck,
          children: spans(node, struck, link: link),
        );
      case 'a':
        final linkStyle = style.merge(styleSheet.a);
        return TextSpan(
          style: linkStyle,
          children: spans(
            node,
            linkStyle,
            link: (
              text: node.textContent,
              href: node.attributes['href'] ?? '',
              title: node.attributes['title'] ?? '',
            ),
          ),
        );
      case 'br':
        return const TextSpan(text: '\n');
      case 'img':
        var image = buildImage(node, linked: link != null);
        if (link != null) {
          image = MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => onTapLink(link.text, link.href, link.title),
              child: image,
            ),
          );
        }
        return WidgetSpan(alignment: PlaceholderAlignment.middle, child: image);
    }
    return TextSpan(children: spans(node, style, link: link));
  }
}

/// Lays headings out through [_MarkdownInlineRenderer.heading].
class _MarkdownHeadingBuilder extends MarkdownElementBuilder {
  _MarkdownHeadingBuilder(this.renderer);

  final _MarkdownInlineRenderer renderer;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) => renderer.heading(element);
}

/// Centers the blocks of an HTML block marked `align="center"`, as GitHub
/// does for the logo, title and badges at the top of most READMEs.
class _MarkdownCenteredBuilder extends MarkdownElementBuilder {
  _MarkdownCenteredBuilder(this.renderer, {required this.blockSpacing});

  final _MarkdownInlineRenderer renderer;
  final double blockSpacing;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final blocks = <Widget>[];
    void add(md.Node node) {
      if (node is! md.Element) {
        return;
      }
      if (node.tag == markdownDocumentCenterTag ||
          node.tag == markdownDocumentHtmlBlockTag ||
          node.tag == 'blockquote') {
        (node.children ?? const <md.Node>[]).forEach(add);
      } else if (node.tag == 'ul' || node.tag == 'ol') {
        blocks.add(renderer.centeredList(node));
      } else if (markdownHeadingTags.contains(node.tag)) {
        blocks.add(renderer.heading(node, centered: true));
      } else if (node.tag == 'hr') {
        blocks.add(
          DecoratedBox(
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: renderer.hairline)),
            ),
            child: const SizedBox(width: double.infinity),
          ),
        );
      } else {
        blocks.add(renderer.paragraph(node, centered: true));
      }
    }

    (element.children ?? const <md.Node>[]).forEach(add);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, block) in blocks.indexed) ...[
          if (index > 0) SizedBox(height: blockSpacing),
          block,
        ],
      ],
    );
  }
}

class _MarkdownDocumentImage extends StatefulWidget {
  const _MarkdownDocumentImage({
    required this.source,
    required this.label,
    required this.declaredSize,
    required this.loadImage,
    required this.onOpen,
  });

  final MarkdownImageSource? source;
  final String? label;
  final MarkdownDeclaredImageSize? declaredSize;
  final MarkdownDocumentImageLoader? loadImage;
  final ValueChanged<MarkdownDocumentOpenedImage>? onOpen;

  @override
  State<_MarkdownDocumentImage> createState() => _MarkdownDocumentImageState();
}

enum _ImageLoadState { loading, loaded, failed }

class _MarkdownDocumentImageState extends State<_MarkdownDocumentImage> {
  _ImageLoadState _state = _ImageLoadState.loading;
  Uint8List? _bytes;
  bool _isSvg = false;
  ImagePixelSize? _pixelSize;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _MarkdownDocumentImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.loadImage != widget.loadImage) {
      _load();
    }
  }

  void _load() {
    final generation = ++_generation;
    final source = widget.source;
    final loadImage = widget.loadImage;
    if (source == null || loadImage == null) {
      _state = _ImageLoadState.failed;
      return;
    }
    _state = _ImageLoadState.loading;
    unawaited(_resolve(loadImage, source, generation));
  }

  Future<void> _resolve(
    MarkdownDocumentImageLoader loadImage,
    MarkdownImageSource source,
    int generation,
  ) async {
    Uint8List? bytes;
    var isSvg = false;
    ImagePixelSize? pixelSize;
    try {
      bytes = await loadImage(source);
      if (bytes != null && bytes.isNotEmpty) {
        isSvg = looksLikeSvgBytes(bytes);
        if (isSvg) {
          bytes = normalizeSvgTextScale(bytes);
        } else {
          // A small file can declare a bitmap too big to decode; read the
          // header first and refuse those.
          pixelSize = await readEncodedImageSize(bytes);
          if (pixelSize == null || boundedImageDecodeSize(pixelSize) == null) {
            bytes = null;
          }
        }
      }
    } on Object {
      bytes = null;
    }
    if (!mounted || generation != _generation) {
      return;
    }
    setState(() {
      _bytes = bytes;
      _isSvg = isSvg;
      _pixelSize = pixelSize;
      _state = bytes == null || bytes.isEmpty
          ? _ImageLoadState.failed
          : _ImageLoadState.loaded;
    });
  }

  void _failed() {
    if (!mounted || _state == _ImageLoadState.failed) {
      return;
    }
    // Decoding failures arrive mid-frame from the image's error builder.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() => _state = _ImageLoadState.failed);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final columnWidth = _MarkdownColumnWidth.of(context);
    final declared = widget.declaredSize;
    final maxWidth = math.min(columnWidth, declared?.width ?? columnWidth);
    switch (_state) {
      case _ImageLoadState.loading:
        return _placeholder(context, maxWidth: maxWidth, failed: false);
      case _ImageLoadState.failed:
        return _placeholder(context, maxWidth: maxWidth, failed: true);
      case _ImageLoadState.loaded:
        break;
    }
    final bytes = _bytes!;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final pixelSize = _pixelSize;
    final decode = pixelSize == null
        ? null
        : boundedImageDecodeSize(pixelSize, maxWidth: maxWidth * dpr);
    final width = declared?.width == null ? null : maxWidth;
    final height = declared?.height == null || declared?.width != null
        ? null
        : declared!.height;
    var image = _isSvg
        ? SvgPicture.memory(
            bytes,
            width: width,
            height: height,
            errorBuilder: (context, error, stackTrace) {
              _failed();
              return const SizedBox.shrink();
            },
          )
        : Image.memory(
            bytes,
            width: width,
            height: height,
            fit: BoxFit.contain,
            cacheWidth: decode?.width ?? math.max(1, (maxWidth * dpr).round()),
            cacheHeight: decode?.height,
            gaplessPlayback: true,
            errorBuilder: (context, error, stackTrace) {
              _failed();
              return const SizedBox.shrink();
            },
          );
    image = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      // Screenshots get the corners code blocks and tables have.
      child: _isSvg
          ? image
          : ClipRRect(borderRadius: BorderRadius.circular(6), child: image),
    );
    final label = widget.label;
    final onOpen = widget.onOpen;
    if (onOpen == null) {
      return Semantics(image: true, label: label, child: image);
    }
    return Semantics(
      image: true,
      button: true,
      label: label ?? 'Image',
      hint: 'Opens the image full screen',
      child: MouseRegion(
        cursor: SystemMouseCursors.zoomIn,
        child: GestureDetector(
          onTap: () => onOpen(
            MarkdownDocumentOpenedImage(
              source: widget.source!,
              bytes: bytes,
              isSvg: _isSvg,
              label: label,
              pixelSize: _pixelSize,
            ),
          ),
          child: image,
        ),
      ),
    );
  }

  Widget _placeholder(
    BuildContext context, {
    required double maxWidth,
    required bool failed,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.color ?? scheme.onSurfaceVariant;
    final declared = widget.declaredSize;
    final label = widget.label;
    if (!failed && declared?.width != null && declared?.height != null) {
      final width = math.min(maxWidth, declared!.width!);
      final height = declared.height! * width / declared.width!;
      return Semantics(
        label: 'Loading image${label == null ? '' : ' $label'}',
        child: Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          ),
        ),
      );
    }
    final text = label ?? _sourceName(widget.source);
    return Semantics(
      label: failed
          ? 'Image could not load${text == null ? '' : ': $text'}'
          : 'Loading image${text == null ? '' : ' $text'}',
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: failed ? null : scheme.surfaceContainerHighest,
            border: Border.all(color: scheme.outline),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                failed ? Icons.broken_image_outlined : Icons.image_outlined,
                size: 16,
                color: muted,
              ),
              if (text != null) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: muted,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static String? _sourceName(MarkdownImageSource? source) => switch (source) {
    MarkdownRemoteImageSource(:final path) => path.split('/').last,
    MarkdownWebImageSource(:final uri) =>
      uri.pathSegments.isEmpty ? uri.host : uri.pathSegments.last,
    MarkdownDataImageSource() => null,
    null => null,
  };
}
