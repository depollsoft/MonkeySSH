import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/a2ui.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';

const _create = {
  'version': '1.0',
  'createSurface': {
    'surfaceId': 'item',
    'catalogId': a2uiBasicCatalog,
    'components': [
      {
        'id': 'root',
        'component': 'Text',
        'text': {'@path': '/items/0/a~1b~0'},
      },
    ],
  },
};

Map<String, Object?> _update(Object? value) => {
  'version': '1.0',
  'updateDataModel': {
    'surfaceId': 'item',
    'path': '/items/0/a~1b~0',
    'value': value,
  },
};

void main() {
  test('orders metadata and visible inline updates after the template', () {
    final doc = A2uiDocument().apply(
      templates: [
        jsonEncode([_create]),
      ],
      result: {
        '_meta': {
          kA2uiExtensionId: {
            'messages': [_update('initial')],
          },
        },
        'content': [
          for (final text in ['visible', 'hidden'])
            {
              'type': 'resource',
              if (text == 'hidden')
                'annotations': {
                  'audience': ['assistant'],
                },
              'resource': {
                'uri': 'a2ui://data',
                'mimeType': kA2uiMimeType,
                'text': jsonEncode([_update(text)]),
              },
            },
        ],
      },
    );
    final surface = doc.surfaces.single;
    expect(surface.resolve(surface.component('root')['text']), 'visible');
  });

  test('bound array paths are isolated by document and support JSON Pointer escapes', () {
    final doc = A2uiDocument().apply(
      templates: [
        jsonEncode([_create]),
      ],
      result: const {
        'structuredContent': {
          'items': [
            {'a/b~': 'before'},
          ],
        },
      },
    );
    final old = doc.surfaces.single;
    final path = old.component('root')['text'];
    final newer = doc.apply(inline: jsonEncode([_update('after')]));
    expect(old.resolve(path), 'before');
    expect(newer.surfaces.single.resolve(path), 'after');
    final removed = newer.apply(inline: jsonEncode([_update(null)]));
    expect(removed.surfaces.single.resolve(path), isNull);
    final deleted = newer.apply(
      inline: jsonEncode([
        {
          'version': '1.0',
          'deleteSurface': {'surfaceId': 'item'},
        },
      ]),
    );
    expect(deleted.surfaces, isEmpty);
  });

  test('malformed or oversized responses leave the original form intact', () {
    final doc = A2uiDocument().apply(
      inline: jsonEncode([_create, _update('saved')]),
    );
    for (final value in [
      '[{"version":"1.0","updateDataModel":{"surfaceId":"item","value":1e999}}]',
      jsonEncode([_update('discard'), _create]),
      jsonEncode([_update('x' * 262144)]),
      jsonEncode(List.filled(129, _update(null))),
      jsonEncode([
        {
          'version': '1.0',
          'updateComponents': {
            'surfaceId': 'item',
            'components': [
              {
                'id': 'root',
                'component': 'Image',
                'url': 'https://example.org',
              },
            ],
          },
        },
      ]),
      jsonEncode([
        {
          'version': '1.0',
          'callRendererFunction': {'name': 'submit'},
        },
      ]),
      jsonEncode([
        {
          'version': '1.0',
          'updateDataModel': {'surfaceId': 'item', 'value': 'bad', 'path': []},
        },
      ]),
    ]) {
      expect(() => doc.apply(inline: value), throwsFormatException);
    }
    expect(doc.surfaces.single.resolve({'@path': '/items/0/a~1b~0'}), 'saved');
  });

  test('requires the A2UI scheme and JSON MIME type together', () {
    for (final uri in ['a2ui://', 'a2ui://a b', 'ui://view', 'file:///view']) {
      expect(
        McpUiResourcePayload.tryFromResourceObject({
          'uri': uri,
          'mimeType': kA2uiMimeType,
          'text': '[]',
        }),
        isNull,
      );
    }
    expect(
      McpUiResourcePayload.tryFromResourceObject({
        'uri': 'a2ui://view',
        'mimeType': kMcpUiHtmlMimeType,
        'text': '<script></script>',
      }),
      isNull,
    );
  });
}
