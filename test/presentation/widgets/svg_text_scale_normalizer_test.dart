// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/svg_text_scale_normalizer.dart';
import 'package:xml/xml.dart';

const _svgOpen =
    '<svg xmlns="http://www.w3.org/2000/svg" width="62" height="20">';

Uint8List _bytes(String svg) => Uint8List.fromList(utf8.encode(svg));

XmlDocument _normalize(String svg) =>
    XmlDocument.parse(utf8.decode(normalizeSvgTextScale(_bytes(svg))));

List<XmlElement> _elements(XmlDocument document, String name) => document
    .descendantElements
    .where((element) => element.localName == name)
    .toList();

Map<String, String> _attributes(XmlElement element) => {
  for (final attribute in element.attributes)
    attribute.name.local: attribute.value,
};

/// Wraps [parts] in an `<svg>` root.
String _svg(List<String> parts) => [_svgOpen, ...parts, '</svg>'].join();

/// The badge shields.io serves for `build: passing`, text groups and all.
final _shieldsBadge = [
  '<svg xmlns="http://www.w3.org/2000/svg" width="88" height="20" ',
  'role="img" aria-label="build: passing"><title>build: passing</title>',
  '<filter id="blur"><feGaussianBlur stdDeviation="16"/></filter>',
  '<linearGradient id="s" x2="0" y2="100%"><stop offset="0" ',
  'stop-color="#bbb" stop-opacity=".1"/><stop offset="1" ',
  'stop-opacity=".1"/></linearGradient><clipPath id="r"><rect width="88" ',
  'height="20" rx="3"/></clipPath><g clip-path="url(#r)"><rect width="37" ',
  'height="20" fill="#555"/><rect x="37" width="51" height="20" ',
  'fill="#4b0"/><rect width="88" height="20" fill="url(#s)"/></g>',
  '<g fill="#fff" text-anchor="middle" ',
  'font-family="Verdana,Geneva,DejaVu Sans,sans-serif" ',
  'text-rendering="geometricPrecision" font-size="110">',
  '<g transform="scale(.1)"><g aria-hidden="true" fill="#010101">',
  '<text x="195" y="150" fill-opacity=".8" filter="url(#blur)" ',
  'textLength="270">build</text><text x="195" y="150" fill-opacity=".3" ',
  'textLength="270">build</text></g><text x="195" y="140" ',
  'textLength="270">build</text></g>',
  '<g transform="scale(.1)"><g aria-hidden="true" fill="#010101">',
  '<text x="615" y="150" fill-opacity=".8" filter="url(#blur)" ',
  'textLength="410">passing</text><text x="615" y="150" ',
  'fill-opacity=".3" textLength="410">passing</text></g><text x="615" ',
  'y="140" textLength="410">passing</text></g></g></svg>',
].join();

void main() {
  group('normalizeSvgTextScale', () {
    test('bakes a badge text scale into the text', () {
      final document = _normalize(
        _svg([
          '<g font-size="110"><g transform="scale(.1)">',
          '<text x="195" y="140" textLength="270">build</text></g></g>',
        ]),
      );

      final groups = _elements(document, 'g');
      expect(groups, hasLength(2));
      expect(groups.last.getAttribute('transform'), isNull);
      expect(groups.first.getAttribute('font-size'), '110');
      expect(_attributes(_elements(document, 'text').single), {
        'x': '19.5',
        'y': '14',
        'textLength': '27',
        'font-size': '11',
      });
      expect(_elements(document, 'text').single.innerText, 'build');
    });

    test('scales dx, dy and a font size the text sets itself', () {
      final text = _elements(
        _normalize(
          _svg([
            '<g transform="scale(0.5)">',
            '<text x="10" dx="4" dy="-2" font-size="30px">a</text></g>',
          ]),
        ),
        'text',
      ).single;

      expect(_attributes(text), {
        'x': '5',
        'dx': '2',
        'dy': '-1',
        'font-size': '15',
      });
    });

    test('combines nested scale groups', () {
      final text = _elements(
        _normalize(
          _svg([
            '<g transform="scale(.5)"><g transform="scale(.2)">',
            '<text x="100" font-size="100">a</text></g></g>',
          ]),
        ),
        'text',
      ).single;

      expect(text.getAttribute('x'), '10');
      expect(text.getAttribute('font-size'), '10');
    });

    for (final (label, text) in [
      ('a coordinate list', '<text x="10 20" font-size="100">a</text>'),
      ('a percentage', '<text x="50%" font-size="100">a</text>'),
      ('an em font size', '<text x="10" font-size="1em">a</text>'),
      ('no font size', '<text x="10">a</text>'),
    ]) {
      test('leaves a scale alone over text with $label', () {
        final document = _normalize(
          _svg(['<g transform="scale(.1)">', text, '</g>']),
        );
        expect(
          _elements(document, 'g').single.getAttribute('transform'),
          'scale(.1)',
        );
      });
    }

    test('leaves a scale alone when a nested group translates', () {
      final document = _normalize(
        _svg([
          '<g transform="scale(.1)"><g transform="translate(100)">',
          '<text x="0" font-size="100">a</text></g></g>',
        ]),
      );

      final groups = _elements(document, 'g');
      expect(groups.map((group) => group.getAttribute('transform')), [
        'scale(.1)',
        'translate(100)',
      ]);
      final text = _elements(document, 'text').single;
      expect(text.getAttribute('x'), '0');
      expect(text.getAttribute('font-size'), '100');
    });

    test('removes text copies drawn through a filter', () {
      final document = _normalize(
        _svg([
          '<filter id="blur"><feGaussianBlur stdDeviation="16"/></filter>',
          '<text x="1" filter="url(#blur)">shadow</text>',
          '<text x="1">label</text>',
        ]),
      );

      final texts = _elements(document, 'text');
      expect(texts.map((text) => text.innerText), ['label']);
      expect(texts.single.getAttribute('x'), '1');
    });

    test('normalizes a real shields.io badge', () {
      final document = _normalize(_shieldsBadge);

      final texts = _elements(document, 'text');
      expect(
        texts.where((text) => text.getAttribute('filter') != null),
        isEmpty,
      );
      expect(texts.map((text) => text.innerText), [
        'build',
        'build',
        'passing',
        'passing',
      ]);
      expect(
        texts.map((text) => (text.getAttribute('x'), text.getAttribute('y'))),
        [('19.5', '15'), ('19.5', '14'), ('61.5', '15'), ('61.5', '14')],
      );
      expect(texts.map((text) => text.getAttribute('font-size')), [
        '11',
        '11',
        '11',
        '11',
      ]);
      expect(
        _elements(
          document,
          'g',
        ).where((group) => group.getAttribute('transform') != null),
        isEmpty,
      );
      // The background is untouched.
      expect(_elements(document, 'rect'), hasLength(4));
      expect(_elements(document, 'filter'), hasLength(1));
    });

    test('leaves a scale group that holds a shape alone', () {
      final input = _bytes(
        _svg([
          '<g font-size="110"><g transform="scale(.1)">',
          '<rect width="10" height="10"/><text x="195" y="140">a</text>',
          '</g></g>',
        ]),
      );

      expect(normalizeSvgTextScale(input), same(input));
    });

    test('a shape group keeps its scale when a filter copy is dropped', () {
      final document = _normalize(
        _svg([
          '<g transform="scale(.1)"><rect width="10" height="10"/>',
          '<text x="195" font-size="110">a</text></g>',
          '<text filter="url(#blur)">shadow</text>',
        ]),
      );

      final group = _elements(document, 'g').single;
      expect(group.getAttribute('transform'), 'scale(.1)');
      expect(_elements(document, 'text').single.getAttribute('x'), '195');
      expect(
        _elements(document, 'text').single.getAttribute('font-size'),
        '110',
      );
    });

    test('scales the positions and sizes of tspans in a scaled group', () {
      final tspan = _elements(
        _normalize(
          _svg([
            '<g transform="scale(.1)" font-size="110">',
            '<text x="100"><tspan dx="50" font-size="90">a</tspan></text>',
            '</g>',
          ]),
        ),
        'tspan',
      ).single;

      expect(tspan.getAttribute('dx'), '5');
      expect(tspan.getAttribute('font-size'), '9');
    });

    for (final (label, transform) in [
      ('a two-axis scale', 'scale(.1, .1)'),
      ('a zero scale', 'scale(0)'),
      ('a translate', 'translate(10) scale(.1)'),
    ]) {
      test('leaves $label alone', () {
        final input = _bytes(
          _svg([
            '<g transform="$transform" font-size="110">',
            '<text x="195">a</text></g>',
          ]),
        );

        expect(normalizeSvgTextScale(input), same(input));
      });
    }

    group('returns the identical bytes', () {
      test('for an SVG with no scale or filter', () {
        final input = _bytes(
          _svg(['<g font-size="11"><text x="19.5">build</text></g>']),
        );

        expect(normalizeSvgTextScale(input), same(input));
      });

      test('for bytes that are not UTF-8', () {
        final input = Uint8List.fromList([
          ...utf8.encode('$_svgOpen<g transform="scale(.1)">'),
          0xff,
          0xfe,
          ...utf8.encode('<text x="1">a</text></g></svg>'),
        ]);

        expect(normalizeSvgTextScale(input), same(input));
      });

      test('for malformed XML', () {
        final input = _bytes(
          _svg(['<g transform="scale(.1)"><text x="195">a</g>']),
        );

        expect(normalizeSvgTextScale(input), same(input));
      });

      test('for an SVG too large to rewrite', () {
        final input = _bytes(
          _svg([
            '<!-- ${'x' * (256 * 1024)} -->',
            '<g transform="scale(.1)"><text x="195">a</text></g>',
          ]),
        );

        expect(normalizeSvgTextScale(input), same(input));
      });

      test('for a raster image', () {
        final input = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=',
        );

        expect(normalizeSvgTextScale(input), same(input));
      });
    });
  });
}
