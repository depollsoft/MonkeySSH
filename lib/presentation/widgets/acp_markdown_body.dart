import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

/// A [MarkdownBody] for a reply that grows while it is on screen.
///
/// [MarkdownBody] replaces every text it shows each time its source changes.
/// This keeps the widgets of the blocks above the first change, so a word that
/// streams in only costs its own paragraph.
class AcpMarkdownBody extends MarkdownBody {
  /// Creates a Markdown body.
  const AcpMarkdownBody({
    required super.data,
    required super.styleSheet,
    required this.blockInputs,
    super.key,
    super.selectable,
    super.softLineBreak,
    super.blockSyntaxes,
    super.inlineSyntaxes,
    super.onTapLink,
    super.imageBuilder,
    super.builders,
  });

  /// All that the blocks depend on besides [data] and [styleSheet]. Every
  /// block is built again when it changes.
  final Object blockInputs;

  @override
  State<MarkdownWidget> createState() => _AcpMarkdownBodyState();

  Widget _arrange(BuildContext context, List<Widget> children) =>
      build(context, children);
}

/// The widgets of one top-level Markdown element and of the raw HTML after it,
/// which [MarkdownBuilder] joins into one text.
typedef _Block = ({
  List<md.Node> nodes,
  List<Widget> children,
  List<GestureRecognizer> recognizers,
});

class _AcpMarkdownBodyState extends State<AcpMarkdownBody>
    implements MarkdownBuilderDelegate {
  final _blocks = <_Block>[];
  late MarkdownStyleSheet _styleSheet;
  late Widget _spacer;
  List<Widget> _children = const [];

  /// Collects the recognizers of the block that is being built.
  var _recognizers = <GestureRecognizer>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _update(keepsBlocks: false);
  }

  @override
  void didUpdateWidget(AcpMarkdownBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final keepsBlocks =
        widget.styleSheet == oldWidget.styleSheet &&
        widget.blockInputs == oldWidget.blockInputs;
    if (!keepsBlocks || widget.data != oldWidget.data) {
      _update(keepsBlocks: keepsBlocks);
    }
  }

  @override
  void dispose() {
    _dropBlocksFrom(0);
    super.dispose();
  }

  void _dropBlocksFrom(int start) {
    for (final block in _blocks.skip(start)) {
      for (final recognizer in block.recognizers) {
        recognizer.dispose();
      }
    }
    _blocks.length = start;
  }

  void _update({required bool keepsBlocks}) {
    if (!keepsBlocks) {
      _styleSheet = MarkdownStyleSheet.fromTheme(Theme.of(context))
          .copyWith(textScaler: MediaQuery.textScalerOf(context))
          .merge(widget.styleSheet);
      _spacer = SizedBox(height: _styleSheet.blockSpacing);
    }
    final nodes = md.Document(
      blockSyntaxes: widget.blockSyntaxes,
      inlineSyntaxes: widget.inlineSyntaxes,
      extensionSet: widget.extensionSet ?? md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parseLines(const LineSplitter().convert(widget.data));
    final blocks = <List<md.Node>>[];
    for (final node in nodes) {
      if (node is md.Element || blocks.isEmpty) {
        blocks.add([node]);
      } else {
        blocks.last.add(node);
      }
    }

    var kept = 0;
    if (keepsBlocks) {
      while (kept < _blocks.length &&
          kept < blocks.length &&
          _areSameNodes(_blocks[kept].nodes, blocks[kept])) {
        kept++;
      }
    }
    _dropBlocksFrom(kept);

    final builder = MarkdownBuilder(
      delegate: this,
      selectable: widget.selectable,
      styleSheet: _styleSheet,
      imageDirectory: widget.imageDirectory,
      imageBuilder: widget.imageBuilder,
      checkboxBuilder: widget.checkboxBuilder,
      bulletBuilder: widget.bulletBuilder,
      builders: widget.builders,
      paddingBuilders: widget.paddingBuilders,
      fitContent: widget.fitContent,
      listItemCrossAxisAlignment: widget.listItemCrossAxisAlignment,
      onSelectionChanged: widget.onSelectionChanged,
      onTapText: widget.onTapText,
      contextMenuBuilder: widget.contextMenuBuilder,
      softLineBreak: widget.softLineBreak,
    );
    for (final nodes in blocks.skip(kept)) {
      _recognizers = [];
      final children = builder.build(nodes);
      _blocks.add((
        nodes: nodes,
        children: children,
        recognizers: _recognizers,
      ));
    }

    _children = [];
    for (final block in _blocks) {
      if (block.children.isEmpty) continue;
      if (_children.isNotEmpty) _children.add(_spacer);
      _children.addAll(block.children);
    }
  }

  @override
  GestureRecognizer createLink(String text, String? href, String title) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () => widget.onTapLink?.call(text, href, title);
    _recognizers.add(recognizer);
    return recognizer;
  }

  @override
  TextSpan formatText(MarkdownStyleSheet styleSheet, String code) => TextSpan(
    style: styleSheet.code,
    text: code.endsWith('\n') ? code.substring(0, code.length - 1) : code,
  );

  @override
  Widget build(BuildContext context) => widget._arrange(context, _children);
}

bool _isSameNode(md.Node a, md.Node b) {
  if (identical(a, b)) return true;
  if (a is md.Element && b is md.Element) {
    return a.tag == b.tag &&
        mapEquals(a.attributes, b.attributes) &&
        _areSameNodes(a.children, b.children);
  }
  return a is md.Text && b is md.Text && a.text == b.text;
}

/// Whether [nodes] show nothing. [MarkdownBuilder] adds an empty text to an
/// empty table cell or list item.
bool _isBlank(List<md.Node>? nodes) =>
    nodes == null ||
    nodes.every((node) => node is md.Text && node.text.isEmpty);

bool _areSameNodes(List<md.Node>? a, List<md.Node>? b) {
  if (_isBlank(a) && _isBlank(b)) return true;
  if (a == null || b == null || a.length != b.length) return a == b;
  for (var i = 0; i < a.length; i++) {
    if (!_isSameNode(a[i], b[i])) return false;
  }
  return true;
}
