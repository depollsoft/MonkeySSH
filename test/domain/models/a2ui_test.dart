import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/a2ui.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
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

AcpToolContentBlock _nativeBlock(Object message) => AcpToolContentBlock(
  content: AcpResourceContent(
    resource: AcpTextResource(
      uri: 'a2ui://report',
      mimeType: kA2uiMimeType,
      text: jsonEncode([message]),
    ),
  ),
);

void main() {
  test('both the block and the embedded resource must allow display', () {
    for (final hideInner in [true, false]) {
      final data = <String, Object?>{
        'type': 'resource',
        'annotations': {
          'audience': [if (hideInner) 'user' else 'assistant'],
        },
        'resource': {
          'uri': 'a2ui://updates',
          'mimeType': kA2uiMimeType,
          'text': jsonEncode([_update('hidden')]),
          'annotations': {
            'audience': [if (hideInner) 'assistant' else 'user'],
          },
        },
      };
      final block = AcpContentBlock.fromJson(data);
      expect(
        extractMcpUiAttachmentsFromContentBlocks([
          block,
        ], ownerId: 'msg').single.isVisibleToUser,
        isFalse,
      );
      expect(
        extractMcpUiAttachmentsFromToolCall(
          toolCallId: 'tc',
          content: [AcpToolContentBlock(content: block)],
        ).single.isVisibleToUser,
        isFalse,
      );
      for (final raw in [
        data,
        {
          'content': [data],
        },
      ]) {
        expect(a2uiInlineUpdates(raw), isEmpty);
        expect(
          extractMcpUiAttachmentsFromToolCall(
            toolCallId: 'tc',
            rawOutput: raw,
          ).single.isVisibleToUser,
          isFalse,
        );
      }
    }
  });

  test('metadata-only intermediate results cannot render a completed view', () {
    final result = extractMcpCallToolResult(
      rawOutput: {
        'resultType': 'input_required',
        '_meta': {
          kA2uiExtensionId: {
            'messages': [_create],
          },
        },
      },
    );
    expect(result?['resultType'], 'input_required');
    expect(() => A2uiDocument().apply(result: result), throwsFormatException);
  });

  test('text summaries preserve the whole ordered ACP resource stream', () {
    final parts = [_nativeBlock(_create), _nativeBlock(_update('current'))];
    final last = parts.last.content.toJson();
    const hidden = {
      'audience': ['assistant'],
    };
    for (final raw in <Object?>[
      'Summary',
      {
        'content': [
          {...last, 'annotations': hidden},
        ],
      },
      {
        'content': [
          {
            ...last,
            'annotations': {
              'audience': ['user'],
            },
            'resource': {...last['resource']! as Map, 'annotations': hidden},
          },
        ],
      },
      {
        'content': [parts.first.content.toJson()],
      },
      {
        'content': [parts.last.content.toJson()],
      },
      {
        'content': [for (final p in parts) p.content.toJson()],
      },
      null,
    ]) {
      final view = extractMcpUiAttachmentsFromToolCall(
        toolCallId: 'tc',
        content: parts,
        rawOutput: raw,
      ).single;
      final doc = A2uiDocument().apply(
        inline: view.inlineResource?.a2uiJson,
        result: view.toolResult,
      );
      expect(
        doc.surfaces.single.resolve({'@path': '/items/0/a~1b~0'}),
        'current',
      );
      expect(a2uiInlineUpdates(view.toolResult), hasLength(2));
    }
  });

  test('identical array deletions run once per occurrence across partial and full echoes', () {
    final create = _nativeBlock({
      'version': '1.0',
      'createSurface': {
        ..._create['createSurface']! as Map,
        'dataModel': {
          'items': ['first', 'second', 'third'],
        },
      },
    });
    final remove = _nativeBlock({
      'version': '1.0',
      'updateDataModel': {
        'surfaceId': 'item',
        'path': '/items/0',
        'value': null,
      },
    });
    final parts = [create, remove, remove];
    for (final echoes in [
      parts,
      [remove, remove],
      [create, remove],
      [remove],
    ]) {
      final view = extractMcpUiAttachmentsFromToolCall(
        toolCallId: 'tc',
        content: parts,
        rawOutput: {
          'content': [for (final p in echoes) p.content.toJson()],
        },
      ).single;
      final doc = A2uiDocument().apply(result: view.toolResult);
      expect(doc.surfaces.single.resolve({'@path': '/items'}), ['third']);
      expect(a2uiInlineUpdates(view.toolResult), hasLength(3));
    }
  });

  test('nonfinite numbers in decoded metadata produce a format error', () {
    expect(
      () => A2uiDocument().apply(
        result: {
          '_meta': {
            kA2uiExtensionId: {
              'messages': [_create, _update(double.infinity)],
            },
          },
        },
      ),
      throwsFormatException,
    );
  });

  test(
    'per-call data takes precedence over both kinds of template default',
    () {
      final template = jsonEncode([
        {
          'version': '1.0',
          'createSurface': {
            ..._create['createSurface']! as Map,
            'dataModel': {'name': 'initial'},
          },
        },
        {
          'version': '1.0',
          'updateDataModel': {
            'surfaceId': 'item',
            'value': {'name': 'placeholder'},
          },
        },
      ]);
      for (final explicit in [false, true]) {
        final document = A2uiDocument().apply(
          templates: [template],
          result: {
            'structuredContent': {'name': 'structured'},
            if (explicit)
              '_meta': {
                kA2uiExtensionId: {
                  'messages': [
                    {
                      'version': '1.0',
                      'updateDataModel': {
                        'surfaceId': 'item',
                        'path': '/name',
                        'value': 'explicit',
                      },
                    },
                  ],
                },
              },
          },
        );
        expect(
          document.surfaces.single.resolve({'@path': '/name'}),
          explicit ? 'explicit' : 'structured',
        );
      }
    },
  );

  test(
    'action replies bind only to an explicitly identified existing surface',
    () {
      final original = A2uiDocument().apply(
        inline: jsonEncode([
          _create,
          {
            'version': '1.0',
            'createSurface': {
              ..._create['createSurface']! as Map,
              'surfaceId': 'other',
            },
          },
        ]),
      );
      final next = original.apply(
        result: const {
          'structuredContent': {'name': 'updated'},
          '_meta': {
            kA2uiExtensionId: {'structuredContentSurfaceId': 'other'},
          },
        },
      );
      expect(next.surfaces.map((s) => s.resolve({'@path': '/name'})), [
        null,
        'updated',
      ]);
      expect(original.surfaces.last.resolve({'@path': '/name'}), isNull);
    },
  );

  test(
    'hidden native blocks cannot suppress user layouts, HTML or metadata',
    () {
      for (final fallback in ['native', 'html', 'messages']) {
        final result = <String, Object?>{
          'content': [
            {
              'type': 'resource',
              'annotations': {
                'audience': ['assistant'],
              },
              'resource': {
                'uri': 'a2ui://private',
                'mimeType': kA2uiMimeType,
                'text': '[]',
              },
            },
            if (fallback == 'native')
              {
                'type': 'resource',
                'resource': {
                  'uri': 'a2ui://visible',
                  'mimeType': kA2uiMimeType,
                  'text': jsonEncode([_create]),
                },
              },
            if (fallback == 'html')
              {
                'type': 'resource',
                'resource': {
                  'uri': 'ui://visible',
                  'mimeType': kMcpUiHtmlMimeType,
                  'text': '<html/>',
                },
              },
          ],
          if (fallback == 'messages')
            '_meta': {
              kA2uiExtensionId: {
                'messages': [_create],
              },
            },
        };
        final acp = extractMcpUiAttachmentsFromToolCall(
          toolCallId: 'tc',
          rawOutput: result,
        );
        final proxy = attachmentFromMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'event',
            serverId: 'server',
            serverName: 'Reports',
            toolName: 'build',
            phase: McpUiToolEventPhase.result,
            result: result,
          ),
        )!;
        final expected = switch (fallback) {
          'native' => 'a2ui://visible',
          'html' => 'ui://visible',
          _ => 'a2ui:messages',
        };
        expect(acp.where((a) => a.isVisibleToUser).map((a) => a.resourceUri), [
          expected,
        ]);
        expect(proxy.isVisibleToUser, isTrue);
        expect(proxy.resourceUri, expected);
        if (fallback == 'messages') expect(proxy.inlineResource, isNull);
      }
    },
  );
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
