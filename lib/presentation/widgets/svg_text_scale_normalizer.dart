import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml.dart';

/// SVGs larger than this are passed through untouched.
const _maxNormalizedSvgBytes = 256 * 1024;

final _scaleTransform = RegExp(r'^\s*scale\(\s*([0-9]*\.?[0-9]+)\s*\)\s*$');
final _number = RegExp(r'^\s*(-?[0-9]*\.?[0-9]+)\s*(px)?\s*$');

const _textTags = {'text', 'tspan'};
const _scaledTextAttributes = ['x', 'y', 'dx', 'dy', 'textLength'];

/// Rewrites what flutter_svg draws wrong in common SVG badges and logos.
///
/// flutter_svg moves text with a group's `transform="scale(k)"` but keeps its
/// font size, so shields.io badges (which set `font-size="110"` and scale the
/// text group by 0.1) draw glyphs ten times too large. A scale group that
/// holds only text is baked into the text's own position and size instead.
/// It also has no filter support, so a text copy drawn through a filter (a
/// blurred shadow) would show as a hard duplicate; those copies are dropped.
///
/// Returns [bytes] unchanged when there is nothing to rewrite or the SVG
/// cannot be parsed.
Uint8List normalizeSvgTextScale(Uint8List bytes) {
  if (bytes.length > _maxNormalizedSvgBytes) {
    return bytes;
  }
  final String source;
  try {
    source = utf8.decode(bytes);
  } on FormatException {
    return bytes;
  }
  if (!source.contains('scale(') && !source.contains('filter=')) {
    return bytes;
  }
  final XmlDocument document;
  try {
    document = XmlDocument.parse(source);
  } on XmlException {
    return bytes;
  }
  var changed = false;
  for (final text in document.descendantElements.toList()) {
    if (_textTags.contains(text.localName) &&
        text.getAttribute('filter') != null) {
      text.remove();
      changed = true;
    }
  }
  // Innermost groups first: once an inner scale is baked in, the group
  // around it holds plain text again and can take its own scale.
  for (final group in document.descendantElements.toList().reversed) {
    if (group.localName != 'g') {
      continue;
    }
    final match = _scaleTransform.firstMatch(
      group.getAttribute('transform') ?? '',
    );
    if (match == null) {
      continue;
    }
    final scale = double.tryParse(match[1]!);
    final descendants = group.descendantElements.toList();
    if (scale == null ||
        scale <= 0 ||
        descendants.isEmpty ||
        descendants.any(
          (element) =>
              (element.localName != 'g' &&
                  !_textTags.contains(element.localName)) ||
              // A nested transform would need the scale folded into it too.
              element.getAttribute('transform') != null ||
              !_rewritable(element),
        )) {
      continue;
    }
    for (final text in descendants) {
      if (!_textTags.contains(text.localName)) {
        continue;
      }
      for (final name in _scaledTextAttributes) {
        final value = _parse(text.getAttribute(name));
        if (value != null) {
          text.setAttribute(name, _format(value * scale));
        }
      }
      // A `<text>` takes the size it inherits, scaled; a `<tspan>` inherits
      // that scaled size unless it sets its own.
      final fontSize = text.localName == 'text'
          ? _inheritedFontSize(text)
          : _parse(text.getAttribute('font-size'));
      if (fontSize != null) {
        text.setAttribute('font-size', _format(fontSize * scale));
      }
    }
    group.removeAttribute('transform');
    changed = true;
  }
  return changed
      ? Uint8List.fromList(utf8.encode(document.toXmlString()))
      : bytes;
}

/// Whether every coordinate and size on [element] is a plain number, and a
/// `<text>` has a font size to scale: lists (`x="10 20"`), percentages and
/// `em` sizes cannot be scaled here, so their group keeps its transform.
bool _rewritable(XmlElement element) {
  if (!_textTags.contains(element.localName)) {
    return true;
  }
  for (final name in [..._scaledTextAttributes, 'font-size']) {
    final value = element.getAttribute(name);
    if (value != null && _parse(value) == null) {
      return false;
    }
  }
  return element.localName != 'text' || _inheritedFontSize(element) != null;
}

/// The font size [element] inherits, or null when there is none or the
/// nearest one is not a plain number.
double? _inheritedFontSize(XmlElement element) {
  for (XmlNode? node = element; node is XmlElement; node = node.parent) {
    final value = node.getAttribute('font-size');
    if (value != null) {
      return _parse(value);
    }
  }
  return null;
}

double? _parse(String? value) {
  if (value == null) {
    return null;
  }
  final match = _number.firstMatch(value);
  return match == null ? null : double.tryParse(match[1]!);
}

String _format(double value) {
  final rounded = (value * 1000).round() / 1000;
  return rounded == rounded.roundToDouble()
      ? rounded.toInt().toString()
      : rounded.toString();
}
