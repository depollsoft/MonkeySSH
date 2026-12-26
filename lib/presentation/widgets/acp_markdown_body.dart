import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';

/// A [MarkdownBody] for a reply that grows while it is on screen.
///
/// [MarkdownBody] replaces every text it shows each time its source changes.
/// This keeps both the parsed Markdown blocks and their widgets for finalized
/// top-level prefixes, so a word that streams in only parses the trailing open
/// block instead of re-parsing the full message. Within that block, it keeps
/// the widgets of the list items and table rows that did not change.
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
    @visibleForTesting this.debugOnParse,
  });

  /// All that the blocks depend on besides [data] and [styleSheet]. Every
  /// block is built again when it changes.
  final Object blockInputs;

  /// Test hook invoked with each Markdown slice handed to the parser.
  @visibleForTesting
  final ValueChanged<String>? debugOnParse;

  /// Whether [context] is inside the last block of this Markdown body.
  /// Check on scroll start so identical code blocks can be distinguished
  /// without wrapping or rebuilding a block when another follows it.
  static bool isLastBlock(BuildContext context) {
    final body = context.findAncestorStateOfType<_AcpMarkdownBodyState>();
    if (body == null || body._children.isEmpty) return false;
    final last = body._children.last;
    var found = false;
    context.visitAncestorElements((ancestor) {
      found = identical(ancestor.widget, last);
      return !found && ancestor != body.context;
    });
    return found;
  }

  @override
  State<MarkdownWidget> createState() => _AcpMarkdownBodyState();

  Widget _arrange(BuildContext context, List<Widget> children) =>
      build(context, children);
}

// Conservatively catches top-level, blockquote/list-nested, escaped-bracket,
// and multiline link/footnote reference definitions before splitting or reusing
// cached blocks.
bool _mayContainReferenceDefinition(String text) => text.contains(']:');
final _openingFencePattern = RegExp(r'^[ ]{0,3}(`{3,}|~{3,})(.*)$');
final _listMarkerPattern = RegExp(r'^(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$)');
final _partialOrderedListMarkerPattern = RegExp(r'^[ ]{0,3}\d{1,9}$');
final _htmlType1StartPattern = RegExp(
  r'^<(?:pre|script|style|textarea)(?:\s|>|$)',
  caseSensitive: false,
);
final _htmlType1EndPattern = RegExp(
  '</(?:pre|script|style|textarea)>',
  caseSensitive: false,
);
final _htmlDeclarationStartPattern = RegExp('^<![A-Za-z]');
final _htmlCdataStartPattern = RegExp(r'^<!\[CDATA\[', caseSensitive: false);

enum _HtmlBlockKind {
  type1,
  comment,
  processingInstruction,
  declaration,
  cdata,
  blankLineTerminated,
}

(String, int)? _matchOpeningFence(String line) {
  final match = _openingFencePattern.firstMatch(line);
  if (match == null) return null;
  final marker = match.group(1)!;
  final info = match.group(2)!;
  final fenceChar = marker[0];
  // CommonMark forbids backticks in the info string of a backtick fence.
  if (fenceChar == '`' && info.contains('`')) return null;
  return (fenceChar, marker.length);
}

bool _isClosingFence(String line, String fenceChar, int minLength) {
  var index = 0;
  var spaces = 0;
  while (index < line.length && line.codeUnitAt(index) == 0x20 && spaces < 3) {
    index++;
    spaces++;
  }
  final target = fenceChar.codeUnitAt(0);
  var count = 0;
  while (index < line.length && line.codeUnitAt(index) == target) {
    index++;
    count++;
  }
  if (count < minLength) return false;
  while (index < line.length) {
    final unit = line.codeUnitAt(index);
    if (unit != 0x20 && unit != 0x09) return false;
    index++;
  }
  return true;
}

_HtmlBlockKind? _matchHtmlBlockStart(String line) {
  var index = 0;
  var spaces = 0;
  while (index < line.length && line.codeUnitAt(index) == 0x20 && spaces < 3) {
    index++;
    spaces++;
  }
  if (index >= line.length || line.codeUnitAt(index) != 0x3C) return null;
  final rest = index == 0 ? line : line.substring(index);
  if (rest.startsWith('<!--')) return _HtmlBlockKind.comment;
  if (rest.startsWith('<?')) return _HtmlBlockKind.processingInstruction;
  if (_htmlCdataStartPattern.hasMatch(rest)) return _HtmlBlockKind.cdata;
  if (_htmlDeclarationStartPattern.hasMatch(rest)) {
    return _HtmlBlockKind.declaration;
  }
  if (_htmlType1StartPattern.hasMatch(rest)) return _HtmlBlockKind.type1;
  return _HtmlBlockKind.blankLineTerminated;
}

bool _endsHtmlBlock(String line, _HtmlBlockKind kind) => switch (kind) {
  _HtmlBlockKind.type1 => _htmlType1EndPattern.hasMatch(line),
  _HtmlBlockKind.comment => line.contains('-->'),
  _HtmlBlockKind.processingInstruction => line.contains('?>'),
  _HtmlBlockKind.declaration => line.contains('>'),
  _HtmlBlockKind.cdata => line.contains(']]>'),
  _HtmlBlockKind.blankLineTerminated => line.trim().isEmpty,
};

/// Whether [line] begins an independent top-level block that cannot continue a
/// preceding loose list, blockquote, indented code block, or HTML block.
bool _startsIndependentTopLevelBlock(
  String line, {
  bool isIncompleteTrailingLine = false,
}) {
  if (line.isEmpty) return false;
  final first = line.codeUnitAt(0);
  // Leading whitespace could continue a loose list item or indented code block.
  if (first == 0x20 || first == 0x09) return false;
  // Blockquote continuation or HTML block.
  if (first == 0x3E || first == 0x3C) return false;
  // List marker could continue a preceding loose list.
  if (_listMarkerPattern.hasMatch(line)) return false;
  // An incomplete trailing numeric prefix (e.g. `2`) can still become an
  // ordered-list marker (`2. item`) when subsequent chunks arrive.
  if (isIncompleteTrailingLine &&
      _partialOrderedListMarkerPattern.hasMatch(line)) {
    return false;
  }
  return true;
}

/// Finds the code-unit length of the longest blank-line and fence-safe prefix
/// in [data] whose top-level blocks cannot change when more text is appended.
///
/// Returns `0` when no safe boundary exists or when [data] contains link or
/// footnote reference definitions that may affect earlier or later blocks.
@visibleForTesting
int findFinalizedMarkdownPrefixLength(String data) {
  if (data.isEmpty || _mayContainReferenceDefinition(data)) {
    return 0;
  }

  final endsWithNewline = data.endsWith('\n');
  final lineContents = <String>[];
  final lineEndOffsets = <int>[];
  var offset = 0;
  final length = data.length;
  while (offset < length) {
    final newline = data.indexOf('\n', offset);
    if (newline == -1) {
      var contentEnd = length;
      if (contentEnd > offset && data.codeUnitAt(contentEnd - 1) == 0x0D) {
        contentEnd -= 1;
      }
      lineContents.add(data.substring(offset, contentEnd));
      lineEndOffsets.add(length);
      break;
    }
    var contentEnd = newline;
    if (contentEnd > offset && data.codeUnitAt(contentEnd - 1) == 0x0D) {
      contentEnd -= 1;
    }
    lineContents.add(data.substring(offset, contentEnd));
    lineEndOffsets.add(newline + 1);
    offset = newline + 1;
  }

  if (lineContents.length < 3) return 0;

  String? fenceChar;
  var fenceLength = 0;
  _HtmlBlockKind? htmlBlock;
  var sawNonBlankBefore = false;
  var lastBlankEndOffset = 0;
  var lastSafeSplitOffset = 0;

  for (var i = 0; i < lineContents.length; i++) {
    final line = lineContents[i];
    final trimmed = line.trim();

    if (fenceChar != null) {
      if (_isClosingFence(line, fenceChar, fenceLength)) {
        fenceChar = null;
        fenceLength = 0;
      }
      sawNonBlankBefore = true;
      continue;
    }

    if (htmlBlock != null) {
      if (htmlBlock == _HtmlBlockKind.blankLineTerminated) {
        if (trimmed.isEmpty) {
          htmlBlock = null;
          if (sawNonBlankBefore) {
            lastBlankEndOffset = lineEndOffsets[i];
          }
        } else {
          sawNonBlankBefore = true;
        }
        continue;
      }
      if (_endsHtmlBlock(line, htmlBlock)) {
        htmlBlock = null;
      }
      sawNonBlankBefore = true;
      continue;
    }

    if (trimmed.isEmpty) {
      if (sawNonBlankBefore) {
        lastBlankEndOffset = lineEndOffsets[i];
      }
      continue;
    }

    if (lastBlankEndOffset > 0) {
      final isIncompleteTrailingLine =
          i == lineContents.length - 1 && !endsWithNewline;
      if (_startsIndependentTopLevelBlock(
        line,
        isIncompleteTrailingLine: isIncompleteTrailingLine,
      )) {
        lastSafeSplitOffset = lastBlankEndOffset;
      }
      lastBlankEndOffset = 0;
    }

    final openingFence = _matchOpeningFence(line);
    if (openingFence != null) {
      fenceChar = openingFence.$1;
      fenceLength = openingFence.$2;
      sawNonBlankBefore = true;
      continue;
    }

    final htmlStart = _matchHtmlBlockStart(line);
    if (htmlStart != null &&
        (htmlStart == _HtmlBlockKind.blankLineTerminated ||
            !_endsHtmlBlock(line, htmlStart))) {
      htmlBlock = htmlStart;
    }
    sawNonBlankBefore = true;
  }

  return lastSafeSplitOffset;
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
  String _finalizedPrefix = '';
  final _finalizedBlocks = <_Block>[];
  final _trailingBlocks = <_Block>[];

  /// Holds the widgets of every block that is kept, so a new one replaces them
  /// all.
  late MarkdownBuilder _builder;
  late Widget _spacer;
  List<Widget> _children = const [];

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
      // A late reference can change the layout of an earlier table. Reusing
      // widgets below it can leave link focus rectangles at their old offsets.
      final referencesInTable =
          widget.data.contains('|') &&
          (_mayContainReferenceDefinition(widget.data) ||
              _mayContainReferenceDefinition(oldWidget.data));
      _update(keepsBlocks: keepsBlocks && !referencesInTable);
    }
  }

  @override
  void dispose() {
    _dropAllBlocks();
    super.dispose();
  }

  void _dropAllBlocks() {
    for (final block in [..._finalizedBlocks, ..._trailingBlocks]) {
      for (final recognizer in block.recognizers) {
        recognizer.dispose();
      }
    }
    _finalizedBlocks.clear();
    _trailingBlocks.clear();
    _finalizedPrefix = '';
  }

  List<List<md.Node>> _parseTopLevelBlocks(String slice) {
    if (slice.isEmpty) return const <List<md.Node>>[];
    widget.debugOnParse?.call(slice);
    final nodes = md.Document(
      blockSyntaxes: widget.blockSyntaxes,
      inlineSyntaxes: widget.inlineSyntaxes,
      extensionSet: widget.extensionSet ?? md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parseLines(const LineSplitter().convert(slice));
    final blocks = <List<md.Node>>[];
    for (final node in nodes) {
      if (node is md.Element || blocks.isEmpty) {
        blocks.add([node]);
      } else {
        blocks.last.add(node);
      }
    }
    return blocks;
  }

  MarkdownBuilder _createBuilder(MarkdownStyleSheet styleSheet) =>
      MarkdownBuilder(
        delegate: this,
        selectable: widget.selectable,
        styleSheet: styleSheet,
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
        reusesBlocks: true,
      );

  void _update({required bool keepsBlocks}) {
    if (!keepsBlocks) {
      final styleSheet = MarkdownStyleSheet.fromTheme(Theme.of(context))
          .copyWith(textScaler: MediaQuery.textScalerOf(context))
          .merge(widget.styleSheet);
      _dropAllBlocks();
      _builder = _createBuilder(styleSheet);
      _spacer = SizedBox(height: styleSheet.blockSpacing);
    }

    final data = widget.data;
    final canReuseFinalizedPrefix =
        keepsBlocks &&
        _finalizedPrefix.isNotEmpty &&
        data.startsWith(_finalizedPrefix) &&
        !_mayContainReferenceDefinition(
          data.substring(_finalizedPrefix.length),
        );

    if (!canReuseFinalizedPrefix && _finalizedPrefix.isNotEmpty) {
      _dropAllBlocks();
    }

    final suffix = _finalizedPrefix.isEmpty
        ? data
        : data.substring(_finalizedPrefix.length);
    final newlyFinalizedLength = findFinalizedMarkdownPrefixLength(suffix);
    final finalized = _parseTopLevelBlocks(
      suffix.substring(0, newlyFinalizedLength),
    );
    final trailing = _parseTopLevelBlocks(
      suffix.substring(newlyFinalizedLength),
    );
    if (newlyFinalizedLength > 0) {
      _finalizedPrefix = data.substring(
        0,
        _finalizedPrefix.length + newlyFinalizedLength,
      );
    }

    final keepsParts = !_isTextJoined(
      [..._finalizedBlocks, ..._trailingBlocks].expand((block) => block.nodes),
      _finalizedBlocks
          .expand((block) => block.nodes)
          .followedBy(finalized.followedBy(trailing).expand((nodes) => nodes)),
    );
    final old = [..._trailingBlocks];
    _trailingBlocks.clear();
    final usedRecognizers = Set<GestureRecognizer>.identity();
    for (final (index, nodes) in finalized.followedBy(trailing).indexed) {
      final _Block block;
      if (index < old.length &&
          _reuseNodes(old[index].nodes, nodes, keepsParts: keepsParts)) {
        block = old[index];
      } else {
        final children = _builder.build(nodes);
        block = (nodes: nodes, children: children, recognizers: _builder.links);
      }
      (index < finalized.length ? _finalizedBlocks : _trailingBlocks).add(
        block,
      );
      usedRecognizers.addAll(block.recognizers);
    }
    // The items that a block keeps bring their links along from the block that
    // it replaces.
    for (final block in old) {
      for (final recognizer in block.recognizers) {
        if (!usedRecognizers.contains(recognizer)) recognizer.dispose();
      }
    }

    _children = [];
    for (final block in _finalizedBlocks) {
      if (block.children.isEmpty) continue;
      if (_children.isNotEmpty) _children.add(_spacer);
      _children.addAll(block.children);
    }
    for (final block in _trailingBlocks) {
      if (block.children.isEmpty) continue;
      if (_children.isNotEmpty) _children.add(_spacer);
      _children.addAll(block.children);
    }
  }

  @override
  GestureRecognizer createLink(String text, String? href, String title) =>
      TapGestureRecognizer()
        ..onTap = () => widget.onTapLink?.call(text, href, title);

  @override
  TextSpan formatText(MarkdownStyleSheet styleSheet, String code) => TextSpan(
    style: styleSheet.code,
    text: code.endsWith('\n') ? code.substring(0, code.length - 1) : code,
  );

  @override
  Widget build(BuildContext context) => widget._arrange(context, _children);
}

/// Whether [next] shows the same as [old].
///
/// If [keepsParts], puts each node of [old] that [next] repeats in the same
/// place back into [next], because [MarkdownBuilder] finds the widgets of an
/// element by its identity.
bool _reuseNodes(
  List<md.Node>? old,
  List<md.Node>? next, {
  required bool keepsParts,
}) {
  if (old == null || next == null) return old == next;
  var same = old.length == next.length;
  for (var i = 0; i < old.length && i < next.length; i++) {
    if (_reuseNode(old[i], next[i], keepsParts: keepsParts)) {
      if (keepsParts) next[i] = old[i];
    } else {
      same = false;
    }
  }
  return same;
}

bool _reuseNode(md.Node old, md.Node next, {required bool keepsParts}) {
  if (old is md.Element && next is md.Element) {
    return old.tag == next.tag &&
        mapEquals(old.attributes, next.attributes) &&
        _reuseNodes(old.children, next.children, keepsParts: keepsParts);
  }
  return old is md.Text && next is md.Text && old.text == next.text;
}

/// Whether [next] is the first to have a second text next to the one of [old].
///
/// A screen reader finds the only text of a reply as part of the reply, and
/// each of several texts by itself. Flutter 3.50.1 moves a text with a link to
/// the wrong place when that changes, unless its widget is new.
bool _isTextJoined(Iterable<md.Node> old, Iterable<md.Node> next) =>
    _countTexts(old, countsCode: false) < 2 &&
    _countTexts(next, countsCode: true) > _countTexts(old, countsCode: true);

/// The number of texts in [nodes], without those in tables, whose cells a
/// screen reader always finds by themselves.
int _countTexts(Iterable<md.Node> nodes, {required bool countsCode}) {
  var count = 0;
  var hasInlineText = false;
  for (final node in nodes) {
    switch (node) {
      case md.Element(tag: 'table'):
        break;
      case md.Element(tag: 'pre'):
        if (countsCode) count++;
      case md.Element(
        tag: 'ul' || 'ol' || 'li' || 'blockquote' || 'section',
        :final children,
      ):
        count += _countTexts(children ?? const [], countsCode: countsCode);
      case md.Element(tag: 'p' || 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6'):
        // A heading is empty until the text after its # arrives.
        if (node.textContent.trim().isNotEmpty) count++;
      default:
        hasInlineText = hasInlineText || node.textContent.trim().isNotEmpty;
    }
  }
  return hasInlineText ? count + 1 : count;
}
