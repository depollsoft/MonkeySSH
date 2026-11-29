import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';

void main() {
  group('McpUiToolMeta', () {
    test('parses standard SEP-1865 _meta.ui with default visibility', () {
      final meta = McpUiToolMeta.tryFromMeta(const {
        'ui': {'resourceUri': 'ui://weather/card'},
      });
      expect(meta, isNotNull);
      expect(meta!.resourceUri, 'ui://weather/card');
      expect(meta.visibility, const ['model', 'app']);
      expect(meta.isVisibleToModel, isTrue);
      expect(meta.isVisibleToApp, isTrue);
    });

    test(
      'respects explicit visibility arrays including app-only and empty',
      () {
        final appOnly = McpUiToolMeta.tryFromMeta(const {
          'ui': {
            'resourceUri': 'ui://weather/refresh',
            'visibility': ['app'],
          },
        });
        expect(appOnly!.isVisibleToModel, isFalse);
        expect(appOnly.isVisibleToApp, isTrue);

        final modelOnly = McpUiToolMeta.tryFromMeta(const {
          'ui': {
            'visibility': ['model'],
          },
        });
        expect(modelOnly!.resourceUri, isNull);
        expect(modelOnly.isVisibleToModel, isTrue);
        expect(modelOnly.isVisibleToApp, isFalse);

        final hidden = McpUiToolMeta.tryFromMeta(const {
          'ui': {'visibility': <Object?>[]},
        });
        expect(hidden!.isVisibleToModel, isFalse);
        expect(hidden.isVisibleToApp, isFalse);
      },
    );

    test('parses legacy _meta["ui/resourceUri"]', () {
      final meta = McpUiToolMeta.tryFromMeta(const {
        'ui/resourceUri': 'ui://legacy/widget',
        'ui/visibility': ['app'],
      });
      expect(meta, isNotNull);
      expect(meta!.resourceUri, 'ui://legacy/widget');
      expect(meta.isVisibleToModel, isFalse);
      expect(meta.isVisibleToApp, isTrue);
    });

    test('returns null when no UI metadata is present', () {
      expect(McpUiToolMeta.tryFromMeta(const {'other': true}), isNull);
      expect(
        McpUiToolMeta.tryFromMeta(const {'ui': <String, Object?>{}}),
        isNull,
      );
    });
  });

  group('McpUiResourceMeta and McpUiHostContext', () {
    test('parses CSP, permissions, domain, and prefersBorder', () {
      final meta = McpUiResourceMeta.fromResourceMetaMap(const {
        'ui': {
          'csp': {
            'connectDomains': ['https://api.example.com'],
            'resourceDomains': ['https://cdn.example.com'],
            'frameDomains': ['https://embed.example.com'],
            'baseUriDomains': ['https://app.example.com'],
          },
          'permissions': {
            'camera': <String, Object?>{},
            'clipboardWrite': true,
          },
          'domain': 'abc123.example.com',
          'prefersBorder': true,
        },
      });
      expect(meta.csp.connectDomains, ['https://api.example.com']);
      expect(meta.csp.resourceDomains, ['https://cdn.example.com']);
      expect(meta.csp.frameDomains, ['https://embed.example.com']);
      expect(meta.csp.baseUriDomains, ['https://app.example.com']);
      expect(meta.permissions.camera, isTrue);
      expect(meta.permissions.clipboardWrite, isTrue);
      expect(meta.permissions.microphone, isFalse);
      expect(meta.permissions.geolocation, isFalse);
      expect(meta.domain, 'abc123.example.com');
      expect(meta.prefersBorder, isTrue);
    });

    test('serializes McpUiHostContext to SEP-1865 wire JSON', () {
      final context = McpUiHostContext(
        theme: 'light',
        styleVariables: const {'--color-background-primary': '#ffffff'},
        displayMode: McpUiDisplayMode.fullscreen,
        availableDisplayModes: const [
          McpUiDisplayMode.inline,
          McpUiDisplayMode.fullscreen,
          McpUiDisplayMode.pip,
        ],
        containerDimensions: const McpUiContainerDimensions(
          width: 400,
          maxHeight: 800,
        ),
        safeAreaInsets: const McpUiSafeAreaInsets(top: 44, bottom: 34),
        locale: 'en-US',
        timeZone: 'America/Los_Angeles',
        deviceCapabilities: const McpUiDeviceCapabilities(touch: true),
        toolInfo: const {'name': 'weather_card'},
      );
      final json = context.toJson();
      expect(json['theme'], 'light');
      expect(json['styles'], {
        'variables': {'--color-background-primary': '#ffffff'},
      });
      expect(json['displayMode'], 'fullscreen');
      expect(json['availableDisplayModes'], ['inline', 'fullscreen', 'pip']);
      expect(json['containerDimensions'], {'width': 400.0, 'maxHeight': 800.0});
      expect(json['safeAreaInsets'], {
        'top': 44.0,
        'right': 0.0,
        'bottom': 34.0,
        'left': 0.0,
      });
      expect(json['locale'], 'en-US');
      expect(json['timeZone'], 'America/Los_Angeles');
      expect(json['platform'], 'mobile');
      expect(json['deviceCapabilities'], {'touch': true, 'hover': false});
      expect(json['toolInfo'], {'name': 'weather_card'});
    });
  });

  group('McpUiResourcePayload', () {
    test('parses SEP-1865 text/html;profile=mcp-app from text and blob', () {
      final fromText = McpUiResourcePayload.tryFromReadResult(const {
        'contents': [
          {
            'uri': 'ui://demo/app',
            'mimeType': 'text/html;profile=mcp-app',
            'text': '<html><body>Hi</body></html>',
            '_meta': {
              'ui': {'prefersBorder': false},
            },
          },
        ],
      });
      expect(fromText, isNotNull);
      expect(fromText!.kind, McpUiResourceKind.html);
      expect(fromText.html, '<html><body>Hi</body></html>');
      expect(fromText.isLegacyUiResource, isFalse);
      expect(fromText.meta.prefersBorder, isFalse);

      final encoded = base64Encode(utf8.encode('<h1>Blob</h1>'));
      final fromBlob = McpUiResourcePayload.tryFromEmbeddedResource(
        AcpBlobResource(
          uri: 'ui://demo/blob',
          mimeType: 'text/html; charset=utf-8; profile=mcp-app',
          blob: encoded,
        ),
      );
      expect(fromBlob, isNotNull);
      expect(fromBlob!.html, '<h1>Blob</h1>');
      expect(fromBlob.isLegacyUiResource, isFalse);
    });

    test('parses legacy text/html only on ui:// URIs', () {
      final uiHtml = McpUiResourcePayload.tryFromEmbeddedResource(
        const AcpTextResource(
          uri: 'ui://legacy/panel',
          mimeType: 'text/html',
          text: '<div>Legacy</div>',
        ),
      );
      expect(uiHtml, isNotNull);
      expect(uiHtml!.isLegacyUiResource, isTrue);
      expect(uiHtml.kind, McpUiResourceKind.html);

      final nonUiHtml = McpUiResourcePayload.tryFromEmbeddedResource(
        const AcpTextResource(
          uri: 'file:///tmp/index.html',
          mimeType: 'text/html',
          text: '<div>Normal file</div>',
        ),
      );
      expect(nonUiHtml, isNull);
    });

    test('parses text/uri-list on ui:// with strict http/https validation', () {
      final valid = McpUiResourcePayload.tryFromEmbeddedResource(
        const AcpTextResource(
          uri: 'ui://legacy/link',
          mimeType: 'text/uri-list',
          text: '# comment\n\nhttps://example.com/dashboard?a=1\n',
        ),
      );
      expect(valid, isNotNull);
      expect(valid!.kind, McpUiResourceKind.externalUrl);
      expect(valid.externalUrl, Uri.parse('https://example.com/dashboard?a=1'));
      expect(valid.isLegacyUiResource, isTrue);

      for (final badUrl in const [
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:text/html,<script>alert(1)</script>',
        'ssh://root@127.0.0.1',
        'https://example.com/foo bar',
      ]) {
        final rejected = McpUiResourcePayload.tryFromEmbeddedResource(
          AcpTextResource(
            uri: 'ui://legacy/bad',
            mimeType: 'text/uri-list',
            text: badUrl,
          ),
        );
        expect(rejected, isNull, reason: 'Should reject $badUrl');
      }
    });

    test('rejects resources exceeding maxBytes', () {
      final oversized = McpUiResourcePayload.tryFromEmbeddedResource(
        AcpTextResource(
          uri: 'ui://demo/huge',
          mimeType: kMcpUiHtmlMimeType,
          text: 'a' * 1024,
        ),
        maxBytes: 100,
      );
      expect(oversized, isNull);
    });
  });

  group('Extraction helpers', () {
    test(
      'extracts inline EmbeddedResource from tool content and rawOutput',
      () {
        final attachments = extractMcpUiAttachmentsFromToolCall(
          toolCallId: 'call-1',
          title: 'Show Chart',
          name: 'show_chart',
          meta: const {
            'ui': {
              'resourceUri': 'ui://charts/sales',
              'visibility': ['model', 'app'],
            },
          },
          content: const [
            AcpToolContentBlock(
              content: AcpResourceContent(
                resource: AcpTextResource(
                  uri: 'ui://charts/sales',
                  mimeType: kMcpUiHtmlMimeType,
                  text: '<svg></svg>',
                ),
              ),
            ),
          ],
          rawInput: const {'quarter': 'Q4'},
          rawOutput: const {
            'content': [
              {'type': 'text', 'text': 'Sales chart'},
              {
                'type': 'resource',
                'resource': {
                  'uri': 'ui://charts/secondary',
                  'mimeType': 'text/html',
                  'text': '<p>Extra</p>',
                },
              },
            ],
            'structuredContent': {'total': 42},
          },
        );

        // Primary URI deduplicated against _meta.ui.resourceUri, plus secondary
        // inline resource from rawOutput.content.
        expect(attachments, hasLength(2));
        expect(attachments[0].resourceUri, 'ui://charts/sales');
        expect(attachments[0].inlineResource?.html, '<svg></svg>');
        expect(attachments[0].isLegacyUiResource, isFalse);
        expect(attachments[0].toolInput, const {'quarter': 'Q4'});
        expect(attachments[0].toolResult?['structuredContent'], const {
          'total': 42,
        });

        expect(attachments[1].resourceUri, 'ui://charts/secondary');
        expect(attachments[1].inlineResource?.html, '<p>Extra</p>');
        expect(attachments[1].isLegacyUiResource, isTrue);
      },
    );

    test('extracts inline MCP UI resources from assistant content blocks', () {
      final attachments = extractMcpUiAttachmentsFromContentBlocks(const [
        AcpTextContent('Here is your dashboard:'),
        AcpResourceContent(
          resource: AcpTextResource(
            uri: 'ui://dash/main',
            mimeType: kMcpUiHtmlMimeType,
            text: '<div>Dashboard</div>',
          ),
        ),
        AcpResourceContent(
          resource: AcpTextResource(
            uri: 'file:///README.md',
            mimeType: 'text/markdown',
            text: '# Not MCP UI',
          ),
        ),
      ], ownerId: 'msg-1');
      expect(attachments, hasLength(1));
      expect(attachments.single.resourceUri, 'ui://dash/main');
      expect(attachments.single.inlineResource?.html, '<div>Dashboard</div>');
    });

    test('stamps assistant audience on McpUiModelContext prompt blocks', () {
      final context = McpUiModelContext(
        appId: 'app-1',
        title: 'Filter Panel',
        content: const [AcpTextContent('selectedRange=7d')],
        updatedAt: DateTime.utc(2026),
      );
      final blocks = context.toPromptBlocks();
      expect(blocks, hasLength(1));
      expect(blocks.single.annotations?.audience, const ['assistant']);
      expect((blocks.single as AcpTextContent).text, 'selectedRange=7d');
    });

    test('parses McpUiToolEvent and converts to attachment', () {
      final event = McpUiToolEvent.tryFromJson(const {
        'eventId': 'evt-1',
        'serverId': 'srv-1',
        'serverName': 'Weather',
        'toolName': 'get_forecast',
        'phase': 'result',
        'resourceUri': 'ui://weather/forecast',
        'visibility': ['model', 'app'],
        'arguments': {'city': 'Seattle'},
        'result': {
          'content': [
            {'type': 'text', 'text': 'Rainy'},
          ],
        },
        'timestampMs': 1700000000000,
      });
      expect(event, isNotNull);
      final attachment = attachmentFromMcpUiToolEvent(event!);
      expect(attachment, isNotNull);
      expect(attachment!.id, 'evt-1');
      expect(attachment.serverId, 'srv-1');
      expect(attachment.serverName, 'Weather');
      expect(attachment.canFetchRemoteResource, isTrue);
      expect(attachment.canCallTools, isTrue);
      expect(attachment.toolInput, const {'city': 'Seattle'});
      expect(attachment.isCancelled, isFalse);
    });
  });
}
