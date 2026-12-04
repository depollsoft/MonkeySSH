import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_mcp_over_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/acp_v2_terminal_decoder.dart';

final class _MockAcpTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  final sentMessages = <Map<String, Object?>>[];
  FutureOr<Map<String, Object?>?> Function(Map<String, Object?> message)?
  onWrite;
  bool closed = false;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  void push(Map<String, Object?> message) {
    if (!closed) {
      _incoming.add(utf8.encode('${jsonEncode(message)}\n'));
    }
  }

  @override
  Future<void> write(List<int> bytes) async {
    final decoded = jsonDecode(utf8.decode(bytes).trim()) as Map;
    final message = decoded.map((k, v) => MapEntry(k as String, v));
    sentMessages.add(message);
    final reply = await onWrite?.call(message);
    if (reply != null) {
      push(reply);
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _incoming.close();
  }
}

void main() {
  group('ACP v2 dual-stack negotiation and wire translations', () {
    test('negotiates v2 via info map and translates v2 wire methods', () async {
      final transport = _MockAcpTransport()
        ..onWrite = (msg) {
          final id = msg['id'];
          if (id == null) return null;
          return switch (msg['method']) {
            'initialize' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'protocolVersion': 2,
                'info': {'name': 'agent-v2', 'version': '2.0.0'},
                'capabilities': {
                  'session': {
                    'prompt': {'image': <String, Object?>{}},
                    'mcp': {
                      'stdio': <String, Object?>{},
                      'http': <String, Object?>{},
                      'acp': <String, Object?>{},
                    },
                    'fork': <String, Object?>{},
                    'options': <String, Object?>{},
                  },
                },
                'authMethods': [
                  {'type': 'agent', 'methodId': 'oauth', 'name': 'OAuth'},
                ],
              },
            },
            'session/new' || 'session/resume' || 'session/fork' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'sessionId': 'sess-v2',
                'availableCommands': [
                  {
                    'type': 'command',
                    'name': 'review',
                    'description': 'Review diff',
                    'input': {'type': 'text', 'hint': 'branch'},
                  },
                ],
                'configOptions': [
                  {
                    'configId': 'model',
                    'name': 'Model',
                    'type': 'select',
                    'currentValue': 'fast',
                    'options': [
                      {'value': 'fast', 'name': 'Fast'},
                    ],
                  },
                ],
              },
            },
            'session/prompt' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {'messageId': 'msg-42'},
            },
            'session/set_config_option' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {'configOptions': <Object?>[]},
            },
            _ => {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}},
          };
        };

      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);

      final init = await client.initialize();
      expect(init.isV2, isTrue);
      expect(client.isV2, isTrue);
      expect(client.negotiatedProtocolVersion, 2);

      // Hybrid initialize request carried both v2 and v1 fields.
      final initParams = transport.sentMessages.first['params']! as Map;
      expect(initParams['protocolVersion'], 2);
      expect(initParams['info'], isA<Map<Object?, Object?>>());
      expect(initParams['capabilities'], isA<Map<Object?, Object?>>());
      expect(initParams['clientInfo'], isA<Map<Object?, Object?>>());
      expect(initParams['clientCapabilities'], isA<Map<Object?, Object?>>());

      // auth/login and auth/logout in v2.
      await client.authenticate('oauth');
      await client.logout();
      expect(transport.sentMessages[1]['method'], 'auth/login');
      expect(transport.sentMessages[2]['method'], 'auth/logout');

      // newSession encodes mcpServers (explicit stdio, omits sse, preserves acp)
      // and merges extraMeta.
      final created = await client.newSession(
        cwd: '/repo',
        initialConfigOptions: const {'model': 'fast', 'verbose': true},
        mcpServers: const [
          {'name': 'local', 'command': '/bin/mcp', 'args': <String>[]},
          {'type': 'sse', 'name': 'legacy-sse', 'url': 'https://example.com'},
          {'type': 'acp', 'name': 'bridge', 'serverId': 'srv-1'},
        ],
        meta: const {'caller': 'test'},
        extraMeta: const {
          'antigravity': {
            'systemPrompt': {'append': 'Be concise'},
          },
        },
      );
      expect(created.sessionId, 'sess-v2');
      expect(created.availableCommands?.single.name, 'review');
      final newParams = transport.sentMessages[3]['params']! as Map;
      expect(newParams['mcpServers'], [
        {
          'type': 'stdio',
          'name': 'local',
          'command': '/bin/mcp',
          'args': <String>[],
        },
        {'type': 'acp', 'name': 'bridge', 'serverId': 'srv-1'},
      ]);
      expect(newParams['configOptions'], [
        {'configId': 'model', 'type': 'id', 'value': 'fast'},
        {'configId': 'verbose', 'type': 'boolean', 'value': true},
      ]);
      expect(newParams['_meta'], {
        'caller': 'test',
        'antigravity': {
          'systemPrompt': {'append': 'Be concise'},
        },
      });

      // loadSession translates to session/resume with replayFrom: {type: start}.
      await client.loadSession(sessionId: 'sess-v2', cwd: '/repo');
      final loadReq = transport.sentMessages[4];
      expect(loadReq['method'], 'session/resume');
      expect((loadReq['params']! as Map)['replayFrom'], {'type': 'start'});

      // resumeSession omits replayFrom unless explicitly passed.
      await client.resumeSession(sessionId: 'sess-v2', cwd: '/repo');
      final resumeReq = transport.sentMessages[5];
      expect(resumeReq['method'], 'session/resume');
      expect((resumeReq['params']! as Map).containsKey('replayFrom'), isFalse);

      // prompt returns async ack with messageId and forwards idempotencyKey.
      final ack = await client.prompt(
        sessionId: 'sess-v2',
        content: const [AcpTextContent('Hello')],
        idempotencyKey: 'idem-1',
      );
      expect(ack.isAsyncAck, isTrue);
      expect(ack.messageId, 'msg-42');
      expect(ack.stopReason, AcpStopReason.pending);
      expect(
        (transport.sentMessages[6]['params']! as Map)['idempotencyKey'],
        'idem-1',
      );

      // setConfigOption sends type: 'id' for strings and 'boolean' for bools.
      await client.setConfigOption(
        sessionId: 'sess-v2',
        configId: 'model',
        value: 'pro',
      );
      await client.setConfigOption(
        sessionId: 'sess-v2',
        configId: 'verbose',
        value: false,
      );
      expect(transport.sentMessages[7]['params'], {
        'sessionId': 'sess-v2',
        'configId': 'model',
        'type': 'id',
        'value': 'pro',
      });
      expect(transport.sentMessages[8]['params'], {
        'sessionId': 'sess-v2',
        'configId': 'verbose',
        'type': 'boolean',
        'value': false,
      });

      // cancelToolCall and cancelTerminal send v2 cancel methods.
      await client.cancelToolCall(sessionId: 'sess-v2', toolCallId: 'call-9');
      await client.cancelTerminal(sessionId: 'sess-v2', terminalId: 'term-9');
      expect(transport.sentMessages[9]['method'], 'tool_call/cancel');
      expect(transport.sentMessages[9]['params'], {
        'sessionId': 'sess-v2',
        'toolCallId': 'call-9',
      });
      expect(transport.sentMessages[10]['method'], 'terminal/cancel');
      expect(transport.sentMessages[10]['params'], {
        'sessionId': 'sess-v2',
        'terminalId': 'term-9',
      });
    });

    test('accepts alpha.3 empty prompt ack in v2', () async {
      final transport = _MockAcpTransport()
        ..onWrite = (msg) {
          final id = msg['id'];
          if (id == null) return null;
          if (msg['method'] == 'initialize') {
            return {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'protocolVersion': 2,
                'info': {'name': 'alpha-v2', 'version': '2.0.0-alpha.3'},
                'capabilities': {'session': <String, Object?>{}},
              },
            };
          }
          return {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}};
        };
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);
      await client.initialize();
      final ack = await client.prompt(
        sessionId: 's1',
        content: const [AcpTextContent('Hi')],
      );
      expect(ack.isAsyncAck, isTrue);
      expect(ack.messageId, isNull);
    });

    test('auto-falls back to protocolVersion 1 on -32022 unsupported version error', () async {
      final transport = _MockAcpTransport()
        ..onWrite = (msg) {
          final id = msg['id'];
          if (id == null) return null;
          if (msg['method'] == 'initialize') {
            final params = msg['params']! as Map;
            if (params['protocolVersion'] == 2) {
              return {
                'jsonrpc': '2.0',
                'id': id,
                'error': {
                  'code': acpUnsupportedProtocolVersionErrorCode,
                  'message': 'Unsupported protocol version',
                  'data': {
                    'requested': 2,
                    'supported': [1],
                  },
                },
              };
            }
            return {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'protocolVersion': 1,
                'agentCapabilities': {'loadSession': true},
              },
            };
          }
          return {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}};
        };

      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);
      final init = await client.initialize();
      expect(init.protocolVersion, 1);
      expect(init.isV2, isFalse);
      expect(client.isV2, isFalse);
      expect(transport.sentMessages, hasLength(2));
      expect(
        (transport.sentMessages.first['params']! as Map)['protocolVersion'],
        2,
      );
      final retryParams = transport.sentMessages.last['params']! as Map;
      expect(retryParams['protocolVersion'], 1);
      expect(retryParams.containsKey('info'), isFalse);
      expect(retryParams.containsKey('capabilities'), isFalse);
    });

    test('treats Antigravity protocolVersion 2 without info as v1 and parses v1 prompt usage', () async {
      final transport = _MockAcpTransport()
        ..onWrite = (msg) {
          final id = msg['id'];
          if (id == null) return null;
          return switch (msg['method']) {
            'initialize' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'protocolVersion': 2,
                'agentInfo': {'name': 'antigravity', 'version': '1.2.0'},
                'agentCapabilities': {'loadSession': true},
              },
            },
            'session/prompt' => {
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'stopReason': 'end_turn',
                'usage': {
                  'totalTokens': 150,
                  'inputTokens': 100,
                  'outputTokens': 50,
                  'thoughtTokens': 10,
                  'cachedReadTokens': 40,
                },
              },
            },
            _ => {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}},
          };
        };

      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);
      final init = await client.initialize();
      expect(init.protocolVersion, 2);
      expect(init.isV2, isFalse);
      expect(client.isV2, isFalse);
      expect(client.negotiatedProtocolVersion, 2);

      // v1 loadSession still calls session/load (not session/resume).
      await client.loadSession(sessionId: 's1', cwd: '/repo');
      expect(transport.sentMessages[1]['method'], 'session/load');

      // v1 setConfigOption omits type for strings.
      await client.setConfigOption(
        sessionId: 's1',
        configId: 'model',
        value: 'gemini',
      );
      expect(transport.sentMessages[2]['params'], {
        'sessionId': 's1',
        'configId': 'model',
        'value': 'gemini',
      });

      // v1 blocking prompt parses usage.
      final promptResult = await client.prompt(
        sessionId: 's1',
        content: const [AcpTextContent('Hi')],
      );
      expect(promptResult.isAsyncAck, isFalse);
      expect(promptResult.stopReason, AcpStopReason.endTurn);
      expect(promptResult.usage?.totalTokens, 150);
      expect(promptResult.usage?.thoughtTokens, 10);
      expect(promptResult.usage?.cachedReadTokens, 40);
    });

    test('emits unknown and extension notifications on extensionNotifications stream', () async {
      final transport = _MockAcpTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);

      final received = <AcpExtensionNotification>[];
      final sub = client.extensionNotifications.listen(received.add);
      addTearDown(sub.cancel);

      transport
        ..push({
          'jsonrpc': '2.0',
          'method': 'github.com/copilot/sessionEvent',
          'params': {
            'sessionId': 's1',
            'type': 'subagent.started',
            'agentId': 'a1',
            'data': {'toolCallId': 'tc1'},
          },
        })
        ..push({
          'jsonrpc': '2.0',
          'method': '_session/retrying',
          'params': {
            'sessionId': 's1',
            'category': 'rate_limited',
            'detail': '429',
          },
        });
      await Future<void>.delayed(Duration.zero);

      expect(received.map((e) => e.method), [
        'github.com/copilot/sessionEvent',
        '_session/retrying',
      ]);
      expect((received.first.params! as Map)['type'], 'subagent.started');
      expect((received.last.params! as Map)['category'], 'rate_limited');
    });
  });

  group('AcpMcpOverAcpBridge (Revision 1 stateless + Revision 2 stateful)', () {
    test('Revision 1 stateless: success carrier, inner error carrier, validation, duplicate guard, and outbound notifications', () async {
      final outbound = <AcpJsonMap>[];
      final bridge = AcpMcpOverAcpBridge(
        sendNotification: (params) async => outbound.add(params),
      );
      final holdCompleter = Completer<void>();

      bridge.registerServer(
        'monkeyssh:1',
        AcpMcpFunctionServerHandler(
          onRequest: (request) async {
            if (request.method == 'tools/call' &&
                request.params?['name'] == 'progress') {
              await request.sendNotification?.call(
                'notifications/progress',
                params: const {'progress': 1, 'total': 2},
              );
              return AcpMcpMessageResult({
                'content': [
                  {
                    'type': 'text',
                    'text': '${request.sessionId}:${request.toolCallId}',
                  },
                ],
              });
            }
            if (request.method == 'tools/call' &&
                request.params?['name'] == 'missing') {
              return const AcpMcpMessageError(
                AcpMcpRpcError(
                  code: -32602,
                  message: 'Unknown tool',
                  data: {'name': 'missing'},
                ),
              );
            }
            if (request.method == 'tools/slow') {
              await holdCompleter.future;
              return const AcpMcpMessageResult(null);
            }
            if (request.method == 'tools/crash') {
              throw StateError('sensitive internal error');
            }
            return const AcpMcpMessageResult({'ok': true});
          },
        ),
      );

      // Success outcome carrier + outbound notification.
      final ok = await bridge.handleRequest(kAcpMcpMessageMethod, {
        'serverId': 'monkeyssh:1',
        'requestId': 'req-1',
        'sessionId': 'sess-1',
        'toolCallId': 'call-1',
        'method': 'tools/call',
        'params': {'name': 'progress'},
      });
      expect(ok, {
        'result': {
          'content': [
            {'type': 'text', 'text': 'sess-1:call-1'},
          ],
        },
      });
      expect(outbound, [
        {
          'serverId': 'monkeyssh:1',
          'requestId': 'req-1',
          'method': 'notifications/progress',
          'params': {'progress': 1, 'total': 2},
        },
      ]);

      // Inner MCP error returned as outcome carrier (NOT outer exception).
      final innerErr = await bridge.handleRequest(kAcpMcpMessageMethod, {
        'serverId': 'monkeyssh:1',
        'requestId': 'req-2',
        'method': 'tools/call',
        'params': {'name': 'missing'},
      });
      expect(innerErr, {
        'error': {
          'code': -32602,
          'message': 'Unknown tool',
          'data': {'name': 'missing'},
        },
      });

      // toolCallId without sessionId rejected with -32602.
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'serverId': 'monkeyssh:1',
          'requestId': 'req-3',
          'toolCallId': 'call-only',
          'method': 'tools/list',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpInvalidParamsErrorCode,
          ),
        ),
      );

      // Unknown serverId rejected with -33001.
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'serverId': 'unknown',
          'requestId': 'req-4',
          'method': 'tools/list',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpServerUnavailableErrorCode,
          ),
        ),
      );

      // Duplicate active (serverId, requestId) rejected with -32602.
      final slowFuture = bridge.handleRequest(kAcpMcpMessageMethod, {
        'serverId': 'monkeyssh:1',
        'requestId': 'req-dup',
        'method': 'tools/slow',
      });
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'serverId': 'monkeyssh:1',
          'requestId': 'req-dup',
          'method': 'tools/slow',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpInvalidParamsErrorCode,
          ),
        ),
      );
      holdCompleter.complete();
      expect(await slowFuture, {'result': null});

      // Backend crash returns sanitized -33002 without leaking details.
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'serverId': 'monkeyssh:1',
          'requestId': 'req-crash',
          'method': 'tools/crash',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>()
              .having((e) => e.code, 'code', kAcpMcpBackendErrorCode)
              .having(
                (e) => e.message,
                'message',
                isNot(contains('sensitive')),
              ),
        ),
      );
    });

    test('Revision 2 stateful: mcp/connect, raw mcp/message, bidirectional notifications, and mcp/disconnect', () async {
      final outbound = <AcpJsonMap>[];
      final inboundNotifications = <AcpMcpIncomingNotification>[];
      final lifecycle = <String>[];
      var nextConn = 1;
      final bridge =
          AcpMcpOverAcpBridge(
            sendNotification: (params) async => outbound.add(params),
            connectionIdFactory: () => 'conn-${nextConn++}',
          )..registerServer(
            'legacy:1',
            AcpMcpFunctionServerHandler(
              onConnect: (id) async => lifecycle.add('connect:$id'),
              onDisconnect: (id) async => lifecycle.add('disconnect:$id'),
              onNotification: (n) async => inboundNotifications.add(n),
              onRequest: (request) async {
                if (request.method == 'tools/fail') {
                  return const AcpMcpMessageError(
                    AcpMcpRpcError(code: -32603, message: 'Tool failed'),
                  );
                }
                await request.sendNotification?.call(
                  'notifications/tools/list_changed',
                );
                return const AcpMcpMessageResult({
                  'tools': [
                    {'name': 'ping'},
                  ],
                });
              },
            ),
          );

      // Connect.
      final connected =
          (await bridge.handleRequest(kAcpMcpConnectMethod, {
                'serverId': 'legacy:1',
              }))!
              as Map;
      expect(connected, {'connectionId': 'conn-1'});
      expect(lifecycle, ['connect:conn-1']);

      // Raw inner result returned directly (NOT wrapped in {result}).
      final tools = await bridge.handleRequest(kAcpMcpMessageMethod, {
        'connectionId': 'conn-1',
        'method': 'tools/list',
      });
      expect(tools, {
        'tools': [
          {'name': 'ping'},
        ],
      });
      expect(outbound, [
        {
          'connectionId': 'conn-1',
          'method': 'notifications/tools/list_changed',
        },
      ]);

      // Inner error becomes outer RPC exception in Revision 2.
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'connectionId': 'conn-1',
          'method': 'tools/fail',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having((e) => e.code, 'code', -32603),
        ),
      );

      // Inbound notification routed by connectionId.
      await bridge.handleNotification(kAcpMcpMessageMethod, {
        'connectionId': 'conn-1',
        'method': 'notifications/cancelled',
        'params': {'reason': 'done'},
      });
      expect(inboundNotifications.single.serverId, 'legacy:1');
      expect(inboundNotifications.single.method, 'notifications/cancelled');

      // Disconnect closes connection and rejects subsequent calls.
      final disconnected = await bridge.handleRequest(kAcpMcpDisconnectMethod, {
        'connectionId': 'conn-1',
      });
      expect(disconnected, isEmpty);
      expect(lifecycle, ['connect:conn-1', 'disconnect:conn-1']);
      await expectLater(
        bridge.handleRequest(kAcpMcpMessageMethod, {
          'connectionId': 'conn-1',
          'method': 'tools/list',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpInvalidParamsErrorCode,
          ),
        ),
      );
    });

    test('routes full wire round-trip over AcpClient.serverRequests and sendMcpNotification', () async {
      final transport = _MockAcpTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);

      final bridge =
          AcpMcpOverAcpBridge(sendNotification: client.sendMcpNotification)
            ..registerServer(
              'srv-wire',
              AcpMcpFunctionServerHandler(
                onRequest: (req) async {
                  await req.sendNotification?.call(
                    'notifications/progress',
                    params: const {'progress': 1},
                  );
                  return const AcpMcpMessageResult({'echo': 'pong'});
                },
              ),
            );

      final reqSub = client.serverRequests.listen((request) {
        if (AcpMcpOverAcpBridge.isMcpMethod(request.method)) {
          unawaited(bridge.handleServerRequest(request));
        }
      });
      addTearDown(reqSub.cancel);

      transport.push({
        'jsonrpc': '2.0',
        'id': 77,
        'method': 'mcp/message',
        'params': {
          'serverId': 'srv-wire',
          'requestId': 'r-77',
          'method': 'ping',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(transport.sentMessages, [
        {
          'jsonrpc': '2.0',
          'method': 'mcp/message',
          'params': {
            'serverId': 'srv-wire',
            'requestId': 'r-77',
            'method': 'notifications/progress',
            'params': {'progress': 1},
          },
        },
        {
          'jsonrpc': '2.0',
          'id': 77,
          'result': {
            'result': {'echo': 'pong'},
          },
        },
      ]);
    });
  });

  group('AcpV2TerminalDecoder', () {
    test(
      'decodes multi-byte UTF-8 split across base64 chunks and bounds output',
      () {
        final decoder = AcpV2TerminalDecoder(maxChars: 16);
        final bytes = utf8.encode('🚀日本語');
        for (var i = 0; i < bytes.length; i += 2) {
          final end = i + 2 > bytes.length ? bytes.length : i + 2;
          decoder.addBase64Chunk(base64Encode(bytes.sublist(i, end)));
        }
        expect(decoder.output, '🚀日本語');
        expect(decoder.truncated, isFalse);

        // Malformed base64 is safely ignored.
        decoder.addBase64Chunk('!!!not-valid-base64!!!');
        expect(decoder.output, '🚀日本語');

        // Snapshot replaces all prior state.
        decoder.replaceBase64Snapshot(
          base64Encode(utf8.encode('0123456789abcdefghij')),
        );
        expect(decoder.truncated, isTrue);
        expect(decoder.output.length, lessThanOrEqualTo(16));
        expect(decoder.output, '456789abcdefghij');

        // Clearing snapshot resets output and truncated flag.
        decoder.replaceBase64Snapshot(null);
        expect(decoder.output, isEmpty);
        expect(decoder.truncated, isFalse);
      },
    );
  });
}
