import 'dart:async';
import 'dart:convert';
import 'dart:math';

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

    test(
      'completes v2 session/prompt synchronously when stopReason is returned',
      () async {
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
                  'info': {'name': 'sync-v2', 'version': '2.0.0'},
                  'capabilities': {'session': <String, Object?>{}},
                },
              };
            }
            if (msg['method'] == 'session/prompt') {
              return {
                'jsonrpc': '2.0',
                'id': id,
                'result': {'stopReason': 'end_turn', 'messageId': 'msg-sync'},
              };
            }
            return {'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}};
          };
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        addTearDown(client.close);
        await client.initialize();
        final result = await client.prompt(
          sessionId: 's1',
          content: const [AcpTextContent('Hello')],
        );
        expect(result.isAsyncAck, isFalse);
        expect(result.stopReason, AcpStopReason.endTurn);
        expect(result.messageId, 'msg-sync');
      },
    );

    test('tracks loadingSessionId for v1 session/load and v2 replaying session/resume only', () async {
      expect(
        isAcpReplayingLoadMethod('session/load', const {'sessionId': 's1'}),
        isTrue,
      );
      expect(
        isAcpReplayingLoadMethod('session/resume', const {
          'sessionId': 's2',
          'replayFrom': {'type': 'start'},
        }),
        isTrue,
      );
      expect(
        isAcpReplayingLoadMethod('session/resume', const {'sessionId': 's3'}),
        isFalse,
      );
      expect(
        isAcpReplayingLoadMethod('session/resume', const {
          'sessionId': 's3',
          'replayFrom': null,
        }),
        isFalse,
      );
      expect(
        isAcpReplayingLoadMethod('session/new', const {'cwd': '/repo'}),
        isFalse,
      );

      final pendingResponses = <Object, Completer<Map<String, Object?>>>{};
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
                'info': {'name': 'v2-replay', 'version': '2.0.0'},
                'capabilities': {'session': <String, Object?>{}},
              },
            };
          }
          final completer = Completer<Map<String, Object?>>();
          pendingResponses[id] = completer;
          return completer.future;
        };
      final connection = AcpJsonRpcConnection(transport: transport);
      final client = AcpClient(connection);
      addTearDown(client.close);
      await client.initialize();

      // 1. v2 loadSession sends session/resume with replayFrom -> tracked as loading.
      final loadFuture = client.loadSession(
        sessionId: 'sess-load',
        cwd: '/repo',
      );
      expect(connection.isLoadingSession('sess-load'), isTrue);
      final loadReqId = connection.loadRequestId('sess-load');
      expect(loadReqId, isNotNull);
      await Future<void>.delayed(Duration.zero);
      pendingResponses.remove(loadReqId)!.complete({
        'jsonrpc': '2.0',
        'id': loadReqId,
        'result': {'sessionId': 'sess-load'},
      });
      await loadFuture;
      expect(connection.isLoadingSession('sess-load'), isFalse);
      expect(connection.loadRequestId('sess-load'), isNull);

      // 2. v2 resumeSession WITHOUT replayFrom -> NOT tracked as loading.
      final resumeFuture = client.resumeSession(
        sessionId: 'sess-plain',
        cwd: '/repo',
      );
      expect(connection.isLoadingSession('sess-plain'), isFalse);
      expect(connection.loadRequestId('sess-plain'), isNull);
      await Future<void>.delayed(Duration.zero);
      final plainReqId = pendingResponses.keys.single;
      pendingResponses.remove(plainReqId)!.complete({
        'jsonrpc': '2.0',
        'id': plainReqId,
        'result': {'sessionId': 'sess-plain'},
      });
      await resumeFuture;

      // 3. v2 resumeSession WITH explicit replayFrom cursor -> tracked as loading.
      final cursorResumeFuture = client.resumeSession(
        sessionId: 'sess-cursor',
        cwd: '/repo',
        replayFrom: const {'type': 'cursor', 'cursor': 'cur-9'},
      );
      expect(connection.isLoadingSession('sess-cursor'), isTrue);
      final cursorReqId = connection.loadRequestId('sess-cursor');
      expect(cursorReqId, isNotNull);
      await Future<void>.delayed(Duration.zero);
      pendingResponses.remove(cursorReqId)!.complete({
        'jsonrpc': '2.0',
        'id': cursorReqId,
        'result': {'sessionId': 'sess-cursor'},
      });
      await cursorResumeFuture;
      expect(connection.isLoadingSession('sess-cursor'), isFalse);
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

    test('stateless cancellation signals handler, frees slot immediately, and silences stale emitters across ID reuse', () async {
      final transport = _MockAcpTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);

      final firstGate = Completer<void>();
      var cancelNotified = false;
      AcpMcpRequestNotificationEmitter? staleEmitter;
      AcpMcpRequestNotificationEmitter? completedEmitter;
      var callCount = 0;

      final bridge =
          AcpMcpOverAcpBridge(sendNotification: client.sendMcpNotification)
            ..registerServer(
              'srv-cancel',
              AcpMcpFunctionServerHandler(
                onRequest: (req) async {
                  callCount++;
                  if (callCount == 1) {
                    staleEmitter = req.sendNotification;
                    req.cancellation?.onCancel(() => cancelNotified = true);
                    await firstGate.future;
                    return const AcpMcpMessageResult({'stale': true});
                  }
                  completedEmitter = req.sendNotification;
                  await req.sendNotification?.call(
                    'notifications/progress',
                    params: const {'attempt': 2},
                  );
                  return const AcpMcpMessageResult({'attempt': 2});
                },
              ),
            );

      final reqSub = client.serverRequests.listen((request) {
        if (AcpMcpOverAcpBridge.isMcpMethod(request.method)) {
          unawaited(bridge.handleServerRequest(request));
        }
      });
      addTearDown(reqSub.cancel);

      // Start first request with logical requestId "r-1".
      transport.push({
        'jsonrpc': '2.0',
        'id': 101,
        'method': 'mcp/message',
        'params': {
          'serverId': 'srv-cancel',
          'requestId': 'r-1',
          'method': 'tools/slow',
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(callCount, 1);
      expect(cancelNotified, isFalse);

      // Peer cancels outer JSON-RPC request 101 while handler is still stuck.
      transport.push({
        'jsonrpc': '2.0',
        'method': r'$/cancel_request',
        'params': {'requestId': 101},
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(cancelNotified, isTrue);

      // Logical (srv-cancel, r-1) slot is immediately reusable even though
      // firstGate has NOT completed yet.
      transport.push({
        'jsonrpc': '2.0',
        'id': 102,
        'method': 'mcp/message',
        'params': {
          'serverId': 'srv-cancel',
          'requestId': 'r-1',
          'method': 'tools/fast',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(callCount, 2);

      // Stale emitter from cancelled op 1 and completed emitter from op 2 must
      // both be silent no-ops and NEVER emit onto the transport.
      final countBeforeStaleEmit = transport.sentMessages.length;
      await staleEmitter?.call('notifications/stale');
      await completedEmitter?.call('notifications/after_complete');
      firstGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(transport.sentMessages.length, countBeforeStaleEmit);

      // Verify op 2 succeeded with its own notification and response.
      expect(
        transport.sentMessages.where((m) => m['method'] == 'mcp/message'),
        [
          {
            'jsonrpc': '2.0',
            'method': 'mcp/message',
            'params': {
              'serverId': 'srv-cancel',
              'requestId': 'r-1',
              'method': 'notifications/progress',
              'params': {'attempt': 2},
            },
          },
        ],
      );
      expect(
        transport.sentMessages.firstWhere((m) => m['id'] == 102)['result'],
        {
          'result': {'attempt': 2},
        },
      );
    });

    test('unregisterServer cancels in-flight stateless operation and silences emitter', () async {
      final outbound = <AcpJsonMap>[];
      final bridge = AcpMcpOverAcpBridge(
        sendNotification: (params) async => outbound.add(params),
      );
      final gate = Completer<void>();
      var cancelled = false;
      AcpMcpRequestNotificationEmitter? emitter;

      bridge.registerServer(
        'srv-unreg',
        AcpMcpFunctionServerHandler(
          onRequest: (req) async {
            emitter = req.sendNotification;
            req.cancellation?.onCancel(() => cancelled = true);
            await gate.future;
            return const AcpMcpMessageResult({'ok': true});
          },
        ),
      );

      final inFlight = bridge.handleRequest(kAcpMcpMessageMethod, {
        'serverId': 'srv-unreg',
        'requestId': 'r-unreg',
        'method': 'tools/slow',
      });
      await Future<void>.delayed(Duration.zero);

      bridge.unregisterServer('srv-unreg');
      await expectLater(
        inFlight,
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpServerUnavailableErrorCode,
          ),
        ),
      );
      expect(cancelled, isTrue);
      await emitter?.call('notifications/late');
      expect(outbound, isEmpty);
      gate.complete();
    });

    test('replacing a serverId registration isolates and disconnects old stateful handler instead of redirecting to new handler', () async {
      final events = <String>[];
      var nextConn = 1;
      final bridge =
          AcpMcpOverAcpBridge(connectionIdFactory: () => 'conn-${nextConn++}')
            ..registerServer(
              'srv-replace',
              AcpMcpFunctionServerHandler(
                onConnect: (id) async => events.add('h1:connect:$id'),
                onDisconnect: (id) async => events.add('h1:disconnect:$id'),
                onNotification: (n) async =>
                    events.add('h1:notif:${n.connectionId}'),
                onRequest: (req) async {
                  events.add('h1:req:${req.connectionId}');
                  return const AcpMcpMessageResult({'handler': 1});
                },
              ),
            );

      final first =
          (await bridge.handleRequest(kAcpMcpConnectMethod, {
                'serverId': 'srv-replace',
              }))!
              as Map;
      expect(first, {'connectionId': 'conn-1'});

      // Replace registration under the same serverId.
      bridge.registerServer(
        'srv-replace',
        AcpMcpFunctionServerHandler(
          onConnect: (id) async => events.add('h2:connect:$id'),
          onDisconnect: (id) async => events.add('h2:disconnect:$id'),
          onNotification: (n) async => events.add('h2:notif:${n.connectionId}'),
          onRequest: (req) async {
            events.add('h2:req:${req.connectionId}');
            return const AcpMcpMessageResult({'handler': 2});
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // Original handler received onDisconnect; new handler NEVER got conn-1.
      expect(events, ['h1:connect:conn-1', 'h1:disconnect:conn-1']);
      expect(bridge.activeConnectionIds, isEmpty);

      // Subsequent message, notification, and disconnect on conn-1 are rejected
      // / ignored and never touch handler 2.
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
      await bridge.handleNotification(kAcpMcpMessageMethod, {
        'connectionId': 'conn-1',
        'method': 'notifications/cancelled',
      });
      await expectLater(
        bridge.handleRequest(kAcpMcpDisconnectMethod, {
          'connectionId': 'conn-1',
        }),
        throwsA(
          isA<AcpMcpOuterRpcException>().having(
            (e) => e.code,
            'code',
            kAcpMcpInvalidParamsErrorCode,
          ),
        ),
      );
      expect(events, ['h1:connect:conn-1', 'h1:disconnect:conn-1']);

      // Fresh mcp/connect binds cleanly to handler 2.
      final second =
          (await bridge.handleRequest(kAcpMcpConnectMethod, {
                'serverId': 'srv-replace',
              }))!
              as Map;
      expect(second, {'connectionId': 'conn-2'});
      final resp = await bridge.handleRequest(kAcpMcpMessageMethod, {
        'connectionId': 'conn-2',
        'method': 'tools/list',
      });
      expect(resp, {'handler': 2});
      expect(events, [
        'h1:connect:conn-1',
        'h1:disconnect:conn-1',
        'h2:connect:conn-2',
        'h2:req:conn-2',
      ]);
    });
  });

  group('AcpV2TerminalDecoder', () {
    test('goes on from what an earlier decoder had, wherever it stopped', () {
      final random = Random(7);
      const bytes = [
        0x41,
        0x80,
        0x98,
        0x9F,
        0xA4,
        0xC3,
        0xE0,
        0xE6,
        0xF0,
        0xF4,
      ];
      for (var round = 0; round < 300; round++) {
        final stream = round == 0
            ? utf8.encode('\u{1F680}日本é')
            : [for (var i = 0; i < 8; i++) bytes[random.nextInt(bytes.length)]];
        final whole = AcpV2TerminalDecoder()
          ..addBase64Chunk(base64Encode(stream))
          ..flush();
        for (var cut = 0; cut <= stream.length; cut++) {
          final earlier = AcpV2TerminalDecoder();
          for (final byte in stream.take(cut)) {
            earlier.addBase64Chunk(base64Encode([byte]));
          }
          final later = AcpV2TerminalDecoder()
            ..restore(
              earlier.output,
              truncated: false,
              strayBytes: earlier.strayBytes,
              pendingBytes: earlier.pendingBytes,
            )
            ..addBase64Chunk(base64Encode(stream.sublist(cut)))
            ..flush();
          expect(later.output, whole.output, reason: '$stream cut at $cut');
          expect(
            later.strayBytes,
            stream.takeWhile((byte) => byte & 0xC0 == 0x80).take(3),
            reason: '$stream cut at $cut',
          );
        }
      }
    });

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

        // Those of a start that was dropped are gone with it.
        final long = AcpV2TerminalDecoder(maxChars: 16)
          ..addBase64Chunk(base64Encode([0x98, 0x80, 0x41]));
        expect(long.strayBytes, [0x98, 0x80]);
        long.addBase64Chunk(base64Encode(utf8.encode('b' * 14)));
        expect(long.strayBytes, isEmpty);
        long
          ..replaceBase64Snapshot(base64Encode([0x80]))
          ..replaceBase64Snapshot(base64Encode([0x41]));
        expect(long.strayBytes, isEmpty);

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
