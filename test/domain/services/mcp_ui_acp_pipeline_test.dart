import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

final class _FakeMcpUiTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>(sync: true);
  final List<Map<String, Object?>> sentMessages = <Map<String, Object?>>[];
  final Map<String, Object> pendingPromptIds = <String, Object>{};
  Map<String, Object?>? readResourceResponse;
  Map<String, Object?>? callToolResponse;
  bool holdPrompts = false;
  int _forkCounter = 0;
  bool _closed = false;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) return;
    final line = utf8.decode(bytes).trim();
    final msg = jsonDecode(line) as Map<String, Object?>;
    sentMessages.add(msg);
    final id = msg['id'];
    final method = msg['method'];
    if (id == null || method is! String) return;
    switch (method) {
      case 'initialize':
        emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': 1,
            'agentCapabilities': {
              'loadSession': true,
              'sessionCapabilities': {'fork': const <String, Object?>{}},
            },
          },
        });
      case 'session/new':
        emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result': {'sessionId': 'acp-session-1'},
        });
      case 'session/fork':
        _forkCounter++;
        emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result': {'sessionId': 'acp-session-fork-$_forkCounter'},
        });
      case 'session/prompt':
        final params = msg['params']! as Map<String, Object?>;
        final sessionId = params['sessionId']! as String;
        if (holdPrompts) {
          pendingPromptIds[sessionId] = id;
        } else {
          emit(<String, Object?>{
            'jsonrpc': '2.0',
            'id': id,
            'result': {'stopReason': 'end_turn'},
          });
        }
      case kMcpUiResourcesReadMethod:
        emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result':
              readResourceResponse ??
              <String, Object?>{
                'contents': [
                  {
                    'uri': (msg['params']! as Map)['uri'],
                    'mimeType': kMcpUiHtmlMimeType,
                    'text': '<html><body>Weather App</body></html>',
                    '_meta': {
                      'ui': {
                        'csp': {
                          'connectDomains': ['https://api.example.com'],
                        },
                      },
                    },
                  },
                ],
              },
        });
      case kMcpUiToolsCallMethod:
        emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'result':
              callToolResponse ??
              <String, Object?>{
                'content': [
                  {'type': 'text', 'text': 'refreshed'},
                ],
                'structuredContent': {'tempF': 72},
              },
        });
    }
  }

  void emit(Map<String, Object?> message) {
    if (_closed) return;
    _incoming.add(Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _incoming.close();
  }
}

final class _FakeBridgeConnector implements AcpBridgeConnector {
  _FakeBridgeConnector(this.transport);

  final _FakeMcpUiTransport transport;
  final _states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
  final _errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async => const MonkeyMuxAcpBridgeStartResult(
    bridgeId: '0123456789abcdef0123456789abcdef',
  );

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => const <MonkeyMuxAcpBridgeMetadata>[];

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => MonkeyMuxAcpBridgeMetadata(
    id: bridgeId,
    providerId: AcpBuiltinProviderIds.copilotCli,
    provider: 'Copilot CLI',
    commandHash: 'a' * 64,
    state: MonkeyMuxAcpProviderState.running,
    clientCount: 1,
    pendingRequestCount: 0,
    inFlightTurnCount: 0,
    lastActivity: DateTime.utc(2026),
    startedAt: DateTime.utc(2026),
    nextSequence: 1,
  );

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {}

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final connection = AcpJsonRpcConnection(transport: transport);
    final client = AcpClient(connection);
    return AcpBridgeSession(
      readStatus: () => bridgeStatus(hostId, bridgeId),
      client: client,
      transportStates: _states.stream,
      transportErrors: _errors.stream,
      onClose: () async {
        await client.close();
        await _states.close();
        await _errors.close();
      },
    );
  }

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;
}

void main() {
  group('ACP client & capability MCP UI wiring', () {
    test('AcpClientCapabilityService advertises MCP Apps and native A2UI', () {
      final service = AcpClientCapabilityService(
        fileSystem: null,
        terminalExecutor: null,
        allowedRoots: const <String>[],
        registry: AcpPendingRequestRegistry(),
      );
      expect(
        service.capabilities.meta[kA2uiExtensionId],
        const <String, Object?>{},
      );
      expect(
        service.capabilities.meta[kMcpUiExtensionId],
        const <String, Object?>{
          'mimeTypes': <String>[kMcpUiHtmlMimeType],
        },
      );
    });

    test('AcpClient streams mcpUiToolEvents and proxies resources_read & tools_call', () async {
      final transport = _FakeMcpUiTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);

      final events = <McpUiToolEvent>[];
      final sub = client.mcpUiToolEvents.listen(events.add);
      addTearDown(sub.cancel);

      transport.emit(const {
        'jsonrpc': '2.0',
        'method': kMcpUiToolEventMethod,
        'params': {
          'eventId': 'evt-1',
          'serverId': 'srv-1',
          'serverName': 'Weather',
          'toolName': 'get_weather',
          'phase': 'input',
          'resourceUri': 'ui://weather/card',
          'arguments': {'city': 'Seattle'},
          'timestampMs': 1000,
        },
      });
      await Future<void>.delayed(Duration.zero);

      expect(events, hasLength(1));
      expect(events.single.eventId, 'evt-1');
      expect(events.single.resourceUri, 'ui://weather/card');

      final payload = await client.readMcpUiResource(
        serverId: 'srv-1',
        uri: 'ui://weather/card',
      );
      expect(payload.uri, 'ui://weather/card');
      expect(payload.html, '<html><body>Weather App</body></html>');
      expect(payload.meta.csp.connectDomains, ['https://api.example.com']);

      final toolResult = await client.callMcpUiTool(
        serverId: 'srv-1',
        name: 'refresh_weather',
        arguments: const {'city': 'Seattle'},
      );
      expect(toolResult['structuredContent'], const {'tempF': 72});

      expect(
        () => client.readMcpUiResource(
          serverId: 'srv-1',
          uri: 'https://not-ui.example.com',
        ),
        throwsArgumentError,
      );
    });
  });

  group('AcpTimelineBuilder MCP UI correlation and bounds', () {
    test('preserves _meta on AcpToolCallEntry and correlates tool events onto existing tool calls', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-1',
            isInitial: true,
            title: 'mcp__weather__get_weather',
            name: 'mcp__weather__get_weather',
            status: AcpToolStatus.inProgress,
            rawInput: {'city': 'Seattle'},
            meta: {
              'claudeCode': {'toolName': 'mcp__weather__get_weather'},
              'ui': {'resourceUri': 'ui://weather/card'},
            },
          ),
        );

      final initialTool = builder.snapshot().entries.single as AcpToolCallEntry;
      expect(initialTool.meta['ui'], const {
        'resourceUri': 'ui://weather/card',
      });
      expect(initialTool.mcpUiAttachments, hasLength(1));
      expect(initialTool.mcpUiAttachments.single.serverId, isNull);

      // Proxy input event enriches the existing tool call in place.
      builder.applyMcpUiToolEvent(
        McpUiToolEvent(
          eventId: 'evt-42',
          serverId: 'srv-weather',
          serverName: 'Weather',
          toolName: 'get_weather',
          phase: McpUiToolEventPhase.input,
          resourceUri: 'ui://weather/card',
          arguments: const {'city': 'Seattle'},
        ),
      );
      final afterInput = builder.snapshot().entries.single as AcpToolCallEntry;
      expect(afterInput.toolCallId, 'tc-1');
      expect(afterInput.mcpUiAttachments, hasLength(1));
      expect(afterInput.mcpUiAttachments.single.id, 'evt-42');
      expect(afterInput.mcpUiAttachments.single.serverId, 'srv-weather');

      // Proxy result event updates the same attachment in place.
      builder.applyMcpUiToolEvent(
        McpUiToolEvent(
          eventId: 'evt-42',
          serverId: 'srv-weather',
          serverName: 'Weather',
          toolName: 'get_weather',
          phase: McpUiToolEventPhase.result,
          resourceUri: 'ui://weather/card',
          result: const {
            'content': [
              {'type': 'text', 'text': '65F'},
            ],
            'structuredContent': {'tempF': 65},
          },
        ),
      );
      final afterResult = builder.snapshot().entries.single as AcpToolCallEntry;
      expect(afterResult.mcpUiAttachments, hasLength(1));
      expect(
        afterResult.mcpUiAttachments.single.toolResult?['structuredContent'],
        const {'tempF': 65},
      );
    });

    test('synthesizes mcp-ui-<eventId> entry when uncorrelated and absorbs it if real tool_call arrives later', () {
      final builder = AcpTimelineBuilder()
        ..applyMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'evt-early',
            serverId: 'srv-1',
            serverName: 'Charts',
            toolName: 'render_chart',
            phase: McpUiToolEventPhase.input,
            resourceUri: 'ui://charts/bar',
            arguments: const {'metric': 'cpu'},
          ),
        );

      expect(builder.snapshot().entries, hasLength(1));
      final synthetic = builder.snapshot().entries.single as AcpToolCallEntry;
      expect(synthetic.toolCallId, 'mcp-ui-evt-early');
      expect(synthetic.isSyntheticMcpUi, isTrue);
      expect(synthetic.status, AcpToolStatus.inProgress);
      expect(synthetic.mcpUiAttachments.single.serverId, 'srv-1');

      // Real ACP tool_call arrives right after with matching name/args ->
      // absorbs synthetic entry cleanly with zero duplicate!
      builder.apply(
        const AcpToolCallUpdate(
          toolCallId: 'real-call-9',
          isInitial: true,
          name: 'charts__render_chart',
          title: 'charts__render_chart',
          status: AcpToolStatus.inProgress,
          rawInput: {'metric': 'cpu'},
        ),
      );

      expect(builder.snapshot().entries, hasLength(1));
      final absorbed = builder.snapshot().entries.single as AcpToolCallEntry;
      expect(absorbed.toolCallId, 'real-call-9');
      expect(absorbed.isSyntheticMcpUi, isFalse);
      expect(absorbed.mcpUiAttachments, hasLength(1));
      expect(absorbed.mcpUiAttachments.single.id, 'evt-early');
      expect(absorbed.mcpUiAttachments.single.serverId, 'srv-1');
    });

    test('retains 1 MiB MCP UI HTML resources intact while still truncating oversized non-UI payloads', () {
      final builder = AcpTimelineBuilder();
      final largeHtml = '<html><body>${'x' * (900 * 1024)}</body></html>';
      final oversizedPlainBytes =
          const AcpTimelineLimits().maxEntryBytes + (256 * 1024);

      builder
        ..apply(
          AcpToolCallUpdate(
            toolCallId: 'ui-large',
            isInitial: true,
            title: 'Dashboard',
            content: [
              AcpToolContentBlock(
                content: AcpResourceContent(
                  resource: AcpTextResource(
                    uri: 'ui://dash/large',
                    mimeType: kMcpUiHtmlMimeType,
                    text: largeHtml,
                  ),
                ),
              ),
            ],
          ),
        )
        ..apply(
          AcpToolCallUpdate(
            toolCallId: 'plain-large',
            isInitial: true,
            title: 'Huge Dump',
            rawOutput: {'blob': 'y' * oversizedPlainBytes},
          ),
        );

      final entries = builder.snapshot().entries;
      final uiTool = entries[0] as AcpToolCallEntry;
      final plainTool = entries[1] as AcpToolCallEntry;

      expect(uiTool.mcpUiAttachments, hasLength(1));
      expect(uiTool.mcpUiAttachments.single.inlineResource?.html, largeHtml);
      final plainOutput = plainTool.rawOutput! as Map<String, Object?>;
      expect(plainOutput['_truncated'], isTrue);
      expect(
        (plainOutput['blob']! as String).length,
        lessThan(oversizedPlainBytes),
      );
      expect(
        approximateTimelineEntryBytes(plainTool),
        lessThanOrEqualTo(const AcpTimelineLimits().maxEntryBytes),
      );
    });

    test('retains 1 MiB inline MCP UI HTML inside assistant messages', () {
      final builder = AcpTimelineBuilder();
      final largeHtml = '<html><body>${'z' * (900 * 1024)}</body></html>';
      builder.apply(
        AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          content: AcpResourceContent(
            resource: AcpTextResource(
              uri: 'ui://msg/large',
              mimeType: kMcpUiHtmlMimeType,
              text: largeHtml,
            ),
          ),
        ),
      );

      final msg = builder.snapshot().entries.single as AcpMessageEntry;
      expect(msg.content.single, isA<AcpResourceContent>());
      final resource =
          (msg.content.single as AcpResourceContent).resource
              as AcpTextResource;
      expect(resource.text, largeHtml);
    });
  });

  group('AcpSessionManager MCP UI integration', () {
    test('wires tool events, resource reads, tool calls, and bounded model contexts', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final recentSessions = AcpRecentSessionsService(SettingsService(db));
      final transport = _FakeMcpUiTransport();
      final connector = _FakeBridgeConnector(transport);
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recentSessions,
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final launch = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/workspace',
      );
      expect(launch, isA<AcpSessionLaunchStarted>());
      final key = (launch as AcpSessionLaunchStarted).key;

      // Verify initialize advertised io.modelcontextprotocol/ui.
      final initReq = transport.sentMessages.firstWhere(
        (m) => m['method'] == 'initialize',
      );
      final clientCaps =
          (initReq['params']! as Map)['clientCapabilities']! as Map;
      expect(
        (clientCaps['_meta']! as Map)[kMcpUiExtensionId],
        const <String, Object?>{
          'mimeTypes': <String>[kMcpUiHtmlMimeType],
        },
      );

      // Push a monkeyssh/mcp_ui/tool_event notification -> reflected in timeline.
      transport.emit(const {
        'jsonrpc': '2.0',
        'method': kMcpUiToolEventMethod,
        'params': {
          'eventId': 'evt-mgr-1',
          'serverId': 'srv-weather',
          'serverName': 'Weather',
          'toolName': 'weather_card',
          'phase': 'result',
          'resourceUri': 'ui://weather/card',
          'result': {
            'content': [
              {'type': 'text', 'text': 'Sunny'},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);

      final sessionState = manager.state.byKeyValue(key.value)!;
      expect(sessionState.timeline.entries, hasLength(1));
      final entry = sessionState.timeline.entries.single as AcpToolCallEntry;
      expect(entry.mcpUiAttachments.single.resourceUri, 'ui://weather/card');

      // Proxy resources_read & tools_call through AcpSessionManager.
      final resource = await manager.readMcpUiResource(
        key,
        serverId: 'srv-weather',
        uri: 'ui://weather/card',
      );
      expect(resource.html, '<html><body>Weather App</body></html>');

      final callResult = await manager.callMcpUiTool(
        key,
        serverId: 'srv-weather',
        name: 'refresh',
        arguments: const {'unit': 'F'},
      );
      expect(callResult['structuredContent'], const {'tempF': 72});

      // Bounded per-app model context storage.
      manager.updateMcpUiModelContext(key, 'app-1', const [
        AcpTextContent('selectedRow=3'),
      ], title: 'Data Grid');
      expect(manager.mcpUiModelContexts(key), hasLength(1));
      expect(
        manager.state.byKeyValue(key.value)!.mcpUiModelContexts,
        hasLength(1),
      );
      final promptBlocks = manager.mcpUiModelContextPromptBlocks(key);
      expect(promptBlocks, hasLength(1));
      expect(promptBlocks.single.annotations?.audience, const ['assistant']);

      // Direct MCP App prompts via promptWithMcpUiModelContext must prepend
      // the session's active assistant-only model context blocks.
      await manager.promptWithMcpUiModelContext(key, const [
        AcpTextContent('Explain selection'),
      ]);
      final promptReq = transport.sentMessages.lastWhere(
        (msg) => msg['method'] == 'session/prompt',
      );
      final sentPrompt =
          (promptReq['params']! as Map<String, Object?>)['prompt']!
              as List<Object?>;
      expect(sentPrompt, hasLength(2));
      final firstBlock = sentPrompt[0]! as Map<String, Object?>;
      final secondBlock = sentPrompt[1]! as Map<String, Object?>;
      expect(firstBlock['text'], 'selectedRow=3');
      expect(
        (firstBlock['annotations']! as Map<String, Object?>)['audience'],
        const ['assistant'],
      );
      expect(secondBlock['text'], 'Explain selection');

      manager.clearMcpUiModelContext(key, 'app-1');
      expect(manager.mcpUiModelContexts(key), isEmpty);
      expect(manager.state.byKeyValue(key.value)!.mcpUiModelContexts, isEmpty);
    });

    test('preserves proxy structuredContent and _meta across all ACP completion merge branches', () {
      const proxyResult = <String, Object?>{
        'content': [
          {'type': 'text', 'text': 'Proxy summary'},
        ],
        'structuredContent': {'tempF': 72, 'unit': 'F'},
        '_meta': {'appOnlyToken': 'secret-view-data'},
      };

      // Branch 1: incoming ACP completion has no attachments (incoming.isEmpty).
      final builderEmptyIncoming = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-1',
            isInitial: true,
            title: 'Weather',
            name: 'weather_card',
            status: AcpToolStatus.inProgress,
          ),
        )
        ..applyMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'evt-b1',
            serverId: 'srv-1',
            serverName: 'Weather',
            toolName: 'weather_card',
            phase: McpUiToolEventPhase.result,
            resourceUri: 'ui://weather/card',
            result: proxyResult,
          ),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-1',
            status: AcpToolStatus.completed,
            content: [
              AcpToolContentBlock(
                content: AcpTextContent('ACP text-only summary'),
              ),
            ],
          ),
        );
      final entry1 =
          builderEmptyIncoming.snapshot().entries.single as AcpToolCallEntry;
      expect(entry1.mcpUiAttachments.single.toolResult, proxyResult);

      // Branch 2: incoming ACP completion carries a matching resourceUri.
      final builderMatched = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-2',
            isInitial: true,
            title: 'Weather',
            name: 'weather_card',
            status: AcpToolStatus.inProgress,
            meta: {
              'ui': {'resourceUri': 'ui://weather/card'},
            },
          ),
        )
        ..applyMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'evt-b2',
            serverId: 'srv-1',
            serverName: 'Weather',
            toolName: 'weather_card',
            phase: McpUiToolEventPhase.result,
            resourceUri: 'ui://weather/card',
            result: proxyResult,
          ),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-2',
            status: AcpToolStatus.completed,
            meta: {
              'ui': {'resourceUri': 'ui://weather/card'},
            },
            content: [
              AcpToolContentBlock(
                content: AcpTextContent('ACP text-only summary'),
              ),
            ],
          ),
        );
      final entry2 =
          builderMatched.snapshot().entries.single as AcpToolCallEntry;
      expect(entry2.mcpUiAttachments.single.toolResult, proxyResult);

      // Branch 3: incoming ACP completion carries a different resourceUri
      // while existing server-backed attachment is preserved.
      final builderUnmatched = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-3',
            isInitial: true,
            title: 'Weather',
            name: 'weather_card',
            status: AcpToolStatus.inProgress,
          ),
        )
        ..applyMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'evt-b3',
            serverId: 'srv-1',
            serverName: 'Weather',
            toolName: 'weather_card',
            phase: McpUiToolEventPhase.result,
            resourceUri: 'ui://weather/card',
            result: proxyResult,
          ),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'tc-branch-3',
            status: AcpToolStatus.completed,
            meta: {
              'ui': {'resourceUri': 'ui://weather/other'},
            },
            content: [
              AcpToolContentBlock(
                content: AcpTextContent('ACP text-only summary'),
              ),
            ],
          ),
        );
      final entry3 =
          builderUnmatched.snapshot().entries.single as AcpToolCallEntry;
      final serverBacked = entry3.mcpUiAttachments.firstWhere(
        (item) => item.resourceUri == 'ui://weather/card',
      );
      expect(serverBacked.toolResult, proxyResult);

      // Subsequent proxy result event DOES replace the earlier proxy result.
      const updatedProxyResult = <String, Object?>{
        'content': [
          {'type': 'text', 'text': 'Updated proxy summary'},
        ],
        'structuredContent': {'tempF': 75},
      };
      builderMatched.applyMcpUiToolEvent(
        McpUiToolEvent(
          eventId: 'evt-b2',
          serverId: 'srv-1',
          serverName: 'Weather',
          toolName: 'weather_card',
          phase: McpUiToolEventPhase.result,
          resourceUri: 'ui://weather/card',
          result: updatedProxyResult,
        ),
      );
      final entry2Updated =
          builderMatched.snapshot().entries.single as AcpToolCallEntry;
      expect(
        entry2Updated.mcpUiAttachments.single.toolResult,
        updatedProxyResult,
      );
    });

    test('routes MCP UI events to originating forked session across overlapping prompts and delayed results', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final recentSessions = AcpRecentSessionsService(settings);
      final transport = _FakeMcpUiTransport()..holdPrompts = true;
      final connector = _FakeBridgeConnector(transport);

      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recentSessions,
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);

      final parentLaunch = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/workspace',
      );
      final parentKey = (parentLaunch as AcpSessionLaunchStarted).key;

      final forkLaunch = await manager.forkSession(parentKey);
      expect(forkLaunch, isA<AcpSessionLaunchStarted>());
      final forkKey = (forkLaunch as AcpSessionLaunchStarted).key;

      // Start overlapping prompts on BOTH parent and forked sessions.
      final parentPromptFuture = manager.prompt(parentKey, const [
        AcpTextContent('parent prompt'),
      ]);
      final forkPromptFuture = manager.prompt(forkKey, const [
        AcpTextContent('fork prompt'),
      ]);
      await Future<void>.delayed(Duration.zero);

      // Emit events carrying explicit sessionId for both overlapping prompts.
      transport
        ..emit(const {
          'jsonrpc': '2.0',
          'method': kMcpUiToolEventMethod,
          'params': {
            'eventId': 'evt-fork-overlap',
            'sessionId': 'acp-session-fork-1',
            'serverId': 'srv-fork',
            'serverName': 'ForkServer',
            'toolName': 'fork_tool',
            'phase': 'input',
            'resourceUri': 'ui://fork/view',
            'arguments': {'owner': 'fork'},
          },
        })
        ..emit(const {
          'jsonrpc': '2.0',
          'method': kMcpUiToolEventMethod,
          'params': {
            'eventId': 'evt-parent-overlap',
            'sessionId': 'acp-session-1',
            'serverId': 'srv-parent',
            'serverName': 'ParentServer',
            'toolName': 'parent_tool',
            'phase': 'input',
            'resourceUri': 'ui://parent/view',
            'arguments': {'owner': 'parent'},
          },
        });
      await Future<void>.delayed(Duration.zero);

      final parentEntries = manager.state
          .byKeyValue(parentKey.value)!
          .timeline
          .entries
          .whereType<AcpToolCallEntry>()
          .toList();
      final forkEntries = manager.state
          .byKeyValue(forkKey.value)!
          .timeline
          .entries
          .whereType<AcpToolCallEntry>()
          .toList();
      expect(parentEntries, hasLength(1));
      expect(
        parentEntries.single.mcpUiAttachments.single.resourceUri,
        'ui://parent/view',
      );
      expect(forkEntries, hasLength(1));
      expect(
        forkEntries.single.mcpUiAttachments.single.resourceUri,
        'ui://fork/view',
      );

      // Finish both prompts so both sessions become idle.
      for (final entry in transport.pendingPromptIds.entries) {
        transport.emit(<String, Object?>{
          'jsonrpc': '2.0',
          'id': entry.value,
          'result': const {'stopReason': 'end_turn'},
        });
      }
      await Future.wait([parentPromptFuture, forkPromptFuture]);

      // Select parent session, emit a legacy event WITHOUT sessionId whose
      // input binds to parent, then switch selection to fork BEFORE the
      // delayed result arrives: result must stay pinned to parent!
      await manager.selectSession(parentKey);
      transport.emit(const {
        'jsonrpc': '2.0',
        'method': kMcpUiToolEventMethod,
        'params': {
          'eventId': 'evt-delayed-legacy',
          'serverId': 'srv-parent',
          'serverName': 'ParentServer',
          'toolName': 'delayed_tool',
          'phase': 'input',
          'resourceUri': 'ui://parent/delayed',
          'arguments': {'step': 1},
        },
      });
      await Future<void>.delayed(Duration.zero);

      await manager.selectSession(forkKey);
      transport.emit(const {
        'jsonrpc': '2.0',
        'method': kMcpUiToolEventMethod,
        'params': {
          'eventId': 'evt-delayed-legacy',
          'serverId': 'srv-parent',
          'serverName': 'ParentServer',
          'toolName': 'delayed_tool',
          'phase': 'result',
          'resourceUri': 'ui://parent/delayed',
          'result': {
            'content': [
              {'type': 'text', 'text': 'Delayed done'},
            ],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);

      final parentAfter = manager.state
          .byKeyValue(parentKey.value)!
          .timeline
          .entries
          .whereType<AcpToolCallEntry>()
          .toList();
      final forkAfter = manager.state
          .byKeyValue(forkKey.value)!
          .timeline
          .entries
          .whereType<AcpToolCallEntry>()
          .toList();
      expect(parentAfter, hasLength(2));
      final delayedEntry = parentAfter.firstWhere(
        (e) => e.mcpUiAttachments.any(
          (a) => a.resourceUri == 'ui://parent/delayed',
        ),
      );
      expect(delayedEntry.status, AcpToolStatus.completed);
      expect(delayedEntry.mcpUiAttachments.single.toolResult, isNotNull);
      // Fork did NOT steal the delayed result.
      expect(forkAfter, hasLength(1));
    });
  });
}
