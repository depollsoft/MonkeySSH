import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';

final class _ServerTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  final requests = <Map<String, Object?>>[];
  bool closed = false;
  bool advertiseLoad = false;
  bool advertiseLogout = false;
  bool holdLoad = false;
  Object? heldLoadRequestId;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  void send(Map<String, Object?> message) {
    _incoming.add(utf8.encode('${jsonEncode(message)}\n'));
  }

  @override
  Future<void> write(List<int> bytes) async {
    final decoded = jsonDecode(utf8.decode(bytes).trim());
    final request = (decoded as Map).map(
      (key, value) => MapEntry(key as String, value),
    );
    requests.add(request);
    final id = request['id'];
    if (id == null) return;
    switch (request['method']) {
      case 'initialize':
        final params = request['params'] as Map;
        final clientInfo = params['clientInfo'] as Map?;
        if (clientInfo?['version'] is! String) {
          send({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': -32602, 'message': 'Invalid params'},
          });
          return;
        }
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': 1,
            'agentCapabilities': {
              'loadSession': advertiseLoad,
              if (advertiseLogout) 'auth': {'logout': <String, Object?>{}},
              'sessionCapabilities': {
                'list': <String, Object?>{},
                'fork': <String, Object?>{},
                'resume': <String, Object?>{},
                'close': <String, Object?>{},
                'delete': <String, Object?>{},
              },
            },
          },
        });
      case 'session/load':
        if (holdLoad) {
          heldLoadRequestId = id;
          return;
        }
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'sessionId': 'session-1'},
        });
      case 'session/list':
        final params = request['params'] as Map;
        final cursor = params['cursor'];
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': cursor == null
              ? {
                  'sessions': [
                    {
                      'sessionId': 'session-1',
                      'cwd': '/repo',
                      'title': 'First',
                    },
                  ],
                  'nextCursor': 'page-2',
                }
              : {
                  'sessions': [
                    {
                      'sessionId': 'session-2',
                      'cwd': '/repo',
                      'title': 'Second',
                    },
                  ],
                },
        });
      default:
        send({'jsonrpc': '2.0', 'id': id, 'result': <String, Object?>{}});
    }
  }

  void completeHeldLoad() {
    send({
      'jsonrpc': '2.0',
      'id': heldLoadRequestId,
      'result': {'sessionId': 'session-1'},
    });
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _incoming.close();
  }
}

void registerAcpClientTests() {
  group('acp_client', () {
    test('initializes and follows session list pagination', () async {
      final transport = _ServerTransport();
      var nextId = 0;
      final client = AcpClient(
        AcpJsonRpcConnection(
          transport: transport,
          requestIdFactory: () => 'request-${nextId++}',
        ),
      );

      final initialization = await client.initialize();
      final firstPage = await client.listSessions(cwd: '/repo');
      final secondPage = await client.listSessions(
        cwd: '/repo',
        cursor: firstPage.nextCursor,
      );
      final sessions = [...firstPage.sessions, ...secondPage.sessions];
      expect(secondPage.nextCursor, isNull);

      final initializeRequest = transport.requests.firstWhere(
        (request) => request['method'] == 'initialize',
      );
      final initializeParams =
          initializeRequest['params']! as Map<String, Object?>;
      expect(initializeParams['clientInfo'], {
        'name': 'monkeyssh',
        'title': 'MonkeySSH',
        'version': '1',
      });
      expect(
        ((initializeParams['clientCapabilities'] as Map?)?['_meta']
            as Map?)?['subagent-transcript'],
        isTrue,
      );
      expect(
        ((initializeParams['clientCapabilities'] as Map?)?['_meta']
            as Map?)?['terminal_output'],
        isTrue,
      );
      expect(initialization.agentCapabilities.session.list, isTrue);
      expect(sessions.map((session) => session.sessionId), [
        'session-1',
        'session-2',
      ]);
      final listRequests = transport.requests
          .where((request) => request['method'] == 'session/list')
          .toList();
      expect(listRequests, hasLength(2));
      expect((listRequests.last['params'] as Map?)?['cursor'], 'page-2');
      await client.close();
    });

    test('exposes typed updates and permission server requests', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final updateFuture = client.updates.first;
      final requestFuture = client.serverRequests.first;

      transport
        ..send({
          'jsonrpc': '2.0',
          'method': 'session/update',
          'params': {
            'sessionId': 'session-1',
            'update': {'sessionUpdate': 'usage_update', 'used': 5, 'size': 100},
          },
        })
        ..send({
          'jsonrpc': '2.0',
          'id': 'permission-1',
          'method': 'session/request_permission',
          'params': {
            'sessionId': 'session-1',
            'toolCall': {
              'toolCallId': 'tool-1',
              'title': 'Write file',
              'kind': 'edit',
            },
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          },
        });

      final update = await updateFuture;
      expect(update.update, isA<AcpUsageUpdate>());
      final request = await requestFuture;
      expect(request.method, 'session/request_permission');
      await request.respond({
        'outcome': const AcpSelectedPermissionOutcome('allow').toJson(),
      });
      expect(transport.requests.last['id'], 'permission-1');
      expect(transport.requests.last['result'], {
        'outcome': {'outcome': 'selected', 'optionId': 'allow'},
      });
      await client.close();
    });

    test('setup defers workspace requests while elicitation and cancellation remain live', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport))
        ..holdRoutingForSessionSetup();
      addTearDown(client.close);
      final seen = <Object>[];
      final subscription = client.serverRequests.listen((request) {
        seen.add(request.id);
        unawaited(request.respond());
      });
      addTearDown(subscription.cancel);
      void send(int id, String method) => transport.send({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': {'sessionId': 'child'},
      });
      for (var i = 0; i < 201; i++) {
        send(i, 'terminal/create');
      }
      await Future<void>.delayed(Duration.zero);
      expect(transport.requests.single['id'], 200);
      expect(transport.requests.single['error'], isNotNull);
      transport.send({
        'jsonrpc': '2.0',
        'method': r'$/cancel_request',
        'params': {'requestId': 0},
      });
      send(201, 'fs/read_text_file');
      send(202, 'elicitation/create');
      await Future<void>.delayed(Duration.zero);
      expect(seen, [202]);
      client.finishSessionRoutingSetup();
      await Future<void>.delayed(Duration.zero);
      expect(seen, [202, for (var i = 1; i < 200; i++) i, 201]);
    });

    test(
      'buffers a provider request until the capability router attaches',
      () async {
        final transport = _ServerTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));

        transport.send({
          'jsonrpc': '2.0',
          'id': 'early-permission',
          'method': 'session/request_permission',
          'params': {
            'sessionId': 'session-1',
            'toolCall': {'toolCallId': 'tool-1', 'title': 'Write file'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          },
        });
        await Future<void>.delayed(Duration.zero);

        final request = await client.serverRequests.first;
        expect(request.method, 'session/request_permission');
        expect(request.id, 'early-permission');
        await client.close();
      },
    );

    test(
      'load replay is not limited by the connection default timeout',
      () async {
        final transport = _ServerTransport()..advertiseLoad = true;
        final connection = AcpJsonRpcConnection(
          transport: transport,
          defaultRequestTimeout: const Duration(milliseconds: 5),
        );
        final client = AcpClient(connection);
        await client.initialize();
        transport.holdLoad = true;

        var completed = false;
        final load = client
            .loadSession(sessionId: 'session-1', cwd: '/repo')
            .then((value) {
              completed = true;
              return value;
            });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(completed, isFalse);

        transport.completeHeldLoad();
        expect((await load).sessionId, 'session-1');
        await client.close();
      },
    );

    test('sends logout only when the agent advertises it', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      await client.initialize();
      await expectLater(
        client.logout(),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      expect(
        transport.requests.map((request) => request['method']),
        isNot(contains('logout')),
      );
      await client.close();

      final advertising = _ServerTransport()..advertiseLogout = true;
      final signedIn = AcpClient(AcpJsonRpcConnection(transport: advertising));
      await signedIn.initialize();
      await signedIn.authenticate('agent-login');
      await signedIn.logout();
      final methods = advertising.requests.map((request) => request['method']);
      expect(methods, containsAllInOrder(['authenticate', 'logout']));
      expect(
        advertising.requests.firstWhere(
          (request) => request['method'] == 'authenticate',
        )['params'],
        {'methodId': 'agent-login'},
      );
      await signedIn.close();
    });

    test('a reattached client adopts the retained initialization', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport))
        ..restoreInitialization(
          const AcpInitializeResult(
            protocolVersion: 1,
            agentCapabilities: AcpAgentCapabilities(
              auth: AcpAuthCapabilities(logout: true),
            ),
          ),
        );
      await client.logout();
      expect(transport.requests.map((request) => request['method']), [
        'logout',
      ]);
      await client.close();
    });

    test('advertises terminal auth in client capabilities', () {
      expect(const AcpClientCapabilities(terminalAuth: true).toJson()['auth'], {
        'terminal': true,
      });
      expect(
        const AcpClientCapabilities().toJson().containsKey('auth'),
        isFalse,
      );
    });

    test(
      'rejects session operations absent from initialized capabilities',
      () async {
        final transport = _ServerTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        await client.initialize();

        expect(
          () => client.loadSession(sessionId: 'session-1', cwd: '/repo'),
          throwsA(isA<AcpUnsupportedCapabilityException>()),
        );
        await client.close();
      },
    );
  });
}
