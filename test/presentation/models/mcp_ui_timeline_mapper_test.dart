import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

List<p.AcpTimelineEntry> _map(List<AcpTimelineEntry> entries) {
  final now = DateTime(2026);
  return mapAcpSessionTimeline(
    AcpSessionState(
      key: AcpSessionKey.of(
        hostId: 1,
        providerId: 'copilot',
        bridgeId: 'bridge',
        acpSessionId: 'session',
      ),
      providerLabel: 'Copilot',
      cwd: '/home',
      status: AcpConnectionStatus.ready,
      createdAt: now,
      lastActivityAt: now,
      timeline: AcpTimeline(entries: entries),
    ),
  );
}

void main() {
  group('MCP UI timeline mapper', () {
    test(
      'A2UI wins over HTML for a dual-mode tool in either arrival order',
      () {
        for (final proxyFirst in [false, true]) {
          const update = AcpToolCallUpdate(
            toolCallId: 'tc',
            isInitial: true,
            name: 'report',
            title: 'report',
            meta: {
              'ui': {'resourceUri': 'ui://html'},
            },
            status: AcpToolStatus.completed,
          );
          final event = McpUiToolEvent(
            eventId: 'evt',
            serverId: 'server',
            serverName: 'Builds',
            toolName: 'report',
            phase: McpUiToolEventPhase.result,
            result: const {
              '_meta': {
                kA2uiExtensionId: {
                  'messages': [
                    {
                      'version': '1.0',
                      'createSurface': {'surfaceId': 'builds'},
                    },
                  ],
                },
              },
              'content': [
                {'type': 'text', 'text': 'Report'},
              ],
            },
          );
          final builder = AcpTimelineBuilder();
          if (proxyFirst) {
            builder.applyMcpUiToolEvent(event);
          }
          builder.apply(update);
          if (!proxyFirst) {
            builder.applyMcpUiToolEvent(event);
          }
          final tool =
              (_map(builder.snapshot().entries).single as p.AcpToolCallEntry)
                  .toolCall;
          expect(tool.mcpUiAttachments.single.isA2ui, isTrue);
          expect(tool.mcpUiAttachments.single.serverId, 'server');
        }
      },
    );
    test('native metadata stays out of display text and assistant-only content stays hidden', () {
      final entry = AcpToolCallEntry(toolCallId: 'tc', order: 0).merge(
        const AcpToolCallUpdate(
          toolCallId: 'tc',
          isInitial: true,
          status: AcpToolStatus.completed,
          rawOutput: {
            '_meta': {
              kA2uiExtensionId: {
                'messages': [
                  {
                    'version': '1.0',
                    'createSurface': {'surfaceId': 'internal'},
                  },
                ],
              },
            },
            'content': [
              {'type': 'text', 'text': 'Summary'},
            ],
          },
        ),
      );
      final tool = (_map([entry]).single as p.AcpToolCallEntry).toolCall;
      expect(tool.mcpUiAttachments.single.isA2ui, isTrue);
      expect(tool.rawOutput ?? '', isNot(contains('internal')));
      final hidden = attachmentFromMcpUiToolEvent(
        McpUiToolEvent(
          eventId: 'event',
          serverId: 's',
          serverName: 'Server',
          toolName: 'show',
          phase: McpUiToolEventPhase.result,
          result: const {
            'content': [
              {
                'type': 'resource',
                'annotations': {
                  'audience': ['assistant'],
                },
                'resource': {
                  'uri': 'a2ui://inline',
                  'mimeType': kA2uiMimeType,
                  'text': '[]',
                },
              },
            ],
          },
        ),
      );
      expect(hidden!.isVisibleToUser, isFalse);
    });

    test(
      'surfaces SEP-1865 tool-call _meta.ui attachment with input/result',
      () {
        final entry = AcpToolCallEntry(toolCallId: 'tc-1', order: 0).merge(
          AcpToolCallUpdate.fromJson(<String, Object?>{
            'toolCallId': 'tc-1',
            'title': 'Show Chart',
            'name': 'render_chart',
            'status': 'completed',
            'rawInput': <String, Object?>{'metric': 'cpu'},
            'rawOutput': <String, Object?>{
              'content': <Object?>[
                <String, Object?>{'type': 'text', 'text': 'Chart ready'},
              ],
              'structuredContent': <String, Object?>{'peak': 87},
            },
            '_meta': <String, Object?>{
              'ui': <String, Object?>{
                'resourceUri': 'ui://charts/cpu',
                'visibility': <String>['model', 'app'],
              },
            },
          }),
        );

        final mapped = _map([entry]).single as p.AcpToolCallEntry;
        final toolCall = mapped.toolCall;
        expect(toolCall.mcpUiAttachments, hasLength(1));
        final attachment = toolCall.mcpUiAttachments.single;
        expect(attachment.resourceUri, 'ui://charts/cpu');
        expect(attachment.title, 'Show Chart');
        expect(attachment.toolName, 'render_chart');
        expect(attachment.toolInput, <String, Object?>{'metric': 'cpu'});
        expect(attachment.toolResult?['structuredContent'], <String, Object?>{
          'peak': 87,
        });
      },
    );

    test(
      'surfaces proxy-correlated McpUiToolEvent attachment on tool call',
      () {
        final builder = AcpTimelineBuilder()
          ..applyMcpUiToolEvent(
            McpUiToolEvent(
              eventId: 'evt-1',
              serverId: 'srv-analytics',
              serverName: 'Analytics',
              toolName: 'dashboard',
              phase: McpUiToolEventPhase.result,
              resourceUri: 'ui://analytics/overview',
              arguments: const <String, Object?>{'range': '7d'},
              result: const <String, Object?>{
                'content': <Object?>[
                  <String, Object?>{'type': 'text', 'text': 'Overview'},
                ],
              },
            ),
          );

        final mapped =
            _map(builder.snapshot().entries).single as p.AcpToolCallEntry;
        final attachment = mapped.toolCall.mcpUiAttachments.single;
        expect(attachment.serverId, 'srv-analytics');
        expect(attachment.serverName, 'Analytics');
        expect(attachment.resourceUri, 'ui://analytics/overview');
        expect(attachment.canFetchRemoteResource, isTrue);
        expect(attachment.canCallTools, isTrue);
      },
    );

    test('extracts inline ui:// tool resource without redundant chip or raw HTML output', () {
      const html = '<!doctype html><html><body><h1>Live App</h1></body></html>';
      final entry = AcpToolCallEntry(toolCallId: 'tc-inline', order: 0).merge(
        AcpToolCallUpdate.fromJson(<String, Object?>{
          'toolCallId': 'tc-inline',
          'title': 'Inline Dashboard',
          'status': 'completed',
          'content': <Object?>[
            <String, Object?>{
              'type': 'content',
              'content': <String, Object?>{
                'type': 'resource',
                'resource': <String, Object?>{
                  'uri': 'ui://dash/main',
                  'mimeType': kMcpUiHtmlMimeType,
                  'text': html,
                },
              },
            },
            <String, Object?>{
              'type': 'content',
              'content': <String, Object?>{
                'type': 'resource',
                'resource': <String, Object?>{
                  'uri': 'file:///tmp/notes.txt',
                  'mimeType': 'text/plain',
                  'text': 'regular note',
                },
              },
            },
          ],
          'rawOutput': <String, Object?>{
            'content': <Object?>[
              <String, Object?>{
                'type': 'resource',
                'resource': <String, Object?>{
                  'uri': 'ui://dash/main',
                  'mimeType': kMcpUiHtmlMimeType,
                  'text': html,
                },
              },
            ],
          },
        }),
      );

      final mapped = _map([entry]).single as p.AcpToolCallEntry;
      final toolCall = mapped.toolCall;
      expect(toolCall.mcpUiAttachments, hasLength(1));
      expect(toolCall.mcpUiAttachments.single.inlineResource?.html, html);
      // Non-UI resource chip stays; MCP UI resource is NOT duplicated.
      expect(toolCall.resources, hasLength(1));
      expect(toolCall.resources.single.uri, 'file:///tmp/notes.txt');
      // Raw HTML is not dumped into rawOutput.
      expect(toolCall.rawOutput, isNull);
    });

    test('extracts inline MCP UI resources onto assistant messages without fenced HTML', () {
      const html =
          '<!doctype html><html><body><p>Interactive</p></body></html>';
      final message = AcpMessageEntry(
        role: AcpMessageRole.agent,
        order: 0,
        content: const <AcpContentBlock>[
          AcpTextContent('Here is your dashboard:'),
          AcpResourceContent(
            resource: AcpTextResource(
              uri: 'ui://assistant/widget',
              mimeType: kMcpUiHtmlMimeType,
              text: html,
            ),
          ),
          AcpResourceContent(
            resource: AcpTextResource(
              uri: 'file:///workspace/readme.txt',
              mimeType: 'text/plain',
              text: 'hello file',
            ),
          ),
        ],
      );

      final mapped = _map([message]).single as p.AcpAssistantMessageEntry;
      expect(mapped.mcpUiAttachments, hasLength(1));
      expect(
        mapped.mcpUiAttachments.single.resourceUri,
        'ui://assistant/widget',
      );
      expect(mapped.mcpUiAttachments.single.inlineResource?.html, html);
      // No duplicate fenced raw HTML block for the MCP UI resource.
      expect(mapped.markdown, contains('Here is your dashboard:'));
      expect(mapped.markdown, isNot(contains('<!doctype html>')));
      expect(mapped.markdown, isNot(contains('ui://assistant/widget')));
      // Regular embedded text resource still renders in markdown.
      expect(mapped.markdown, contains('hello file'));

      final preview = buildAcpConversationPreview([mapped]);
      expect(preview, contains('Here is your dashboard:'));
      expect(preview, contains('[assistant]'));
    });

    test(
      'hides assistant-audience MCP UI blocks from user-visible attachments',
      () {
        final message = AcpMessageEntry(
          role: AcpMessageRole.agent,
          order: 0,
          content: const <AcpContentBlock>[
            AcpTextContent('Summary'),
            AcpResourceContent(
              resource: AcpTextResource(
                uri: 'ui://internal/hidden',
                mimeType: kMcpUiHtmlMimeType,
                text: '<html><body>hidden</body></html>',
              ),
              annotations: AcpAnnotations(audience: <String>['assistant']),
            ),
          ],
        );

        final mapped = _map([message]).single as p.AcpAssistantMessageEntry;
        expect(mapped.mcpUiAttachments, isEmpty);
        expect(mapped.markdown, 'Summary');
      },
    );

    test('preserves inline MCP UI HTML larger than 64 KiB up to 2 MiB without clipping', () {
      final largeBody =
          '<div>${'A' * (kAcpMapperMaxResourceTextChars + 32000)}</div>';
      final largeHtml = '<!doctype html><html><body>$largeBody</body></html>';
      expect(largeHtml.length, greaterThan(kAcpMapperMaxResourceTextChars));
      expect(largeHtml.length, lessThan(kMcpUiMaxResourceBytes));

      final assistantMsg = AcpMessageEntry(
        role: AcpMessageRole.agent,
        order: 0,
        content: <AcpContentBlock>[
          AcpResourceContent(
            resource: AcpTextResource(
              uri: 'ui://large/assistant',
              mimeType: kMcpUiHtmlMimeType,
              text: largeHtml,
            ),
          ),
        ],
      );

      final toolEntry = AcpToolCallEntry(toolCallId: 'tc-large', order: 1)
          .merge(
            AcpToolCallUpdate.fromJson(<String, Object?>{
              'toolCallId': 'tc-large',
              'title': 'Large App',
              'status': 'completed',
              'content': <Object?>[
                <String, Object?>{
                  'type': 'content',
                  'content': <String, Object?>{
                    'type': 'resource',
                    'resource': <String, Object?>{
                      'uri': 'ui://large/tool',
                      'mimeType': kMcpUiHtmlMimeType,
                      'text': largeHtml,
                    },
                  },
                },
              ],
            }),
          );

      final mapped = _map([assistantMsg, toolEntry]);
      final mappedMsg = mapped[0] as p.AcpAssistantMessageEntry;
      final mappedTool = mapped[1] as p.AcpToolCallEntry;

      expect(mappedMsg.mcpUiAttachments.single.inlineResource?.html, largeHtml);
      expect(mappedMsg.markdown, isEmpty);

      expect(
        mappedTool.toolCall.mcpUiAttachments.single.inlineResource?.html,
        largeHtml,
      );
      expect(mappedTool.toolCall.resources, isEmpty);
    });
  });
}
