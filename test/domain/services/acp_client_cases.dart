import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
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
  bool advertiseExtras = false;
  bool advertiseArchive = false;
  bool advertiseSystemPrompt = false;
  bool advertiseSystemPromptOverride = false;
  bool holdLoad = false;
  Object? heldLoadRequestId;
  Map<String, Object?>? promptResult;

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
              if (advertiseLogout || advertiseExtras)
                'auth': {
                  if (advertiseLogout) 'logout': <String, Object?>{},
                  if (advertiseExtras) 'status': <String, Object?>{},
                },
              if (advertiseExtras) 'providers': <String, Object?>{},
              'sessionCapabilities': {
                'list': <String, Object?>{},
                'fork': <String, Object?>{},
                'resume': <String, Object?>{},
                'close': <String, Object?>{},
                'delete': <String, Object?>{},
                if (advertiseArchive) 'archive': <String, Object?>{},
                if (advertiseSystemPrompt || advertiseSystemPromptOverride)
                  'systemPrompt': advertiseSystemPromptOverride
                      ? <String, Object?>{
                          'mode': <String, Object?>{
                            'override': <String, Object?>{},
                          },
                        }
                      : <String, Object?>{},
                if (advertiseExtras) ...{
                  'title': <String, Object?>{},
                  'options': <String, Object?>{},
                  'status': <String, Object?>{},
                },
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
      case 'session/set_title':
        final title = ((request['params'] as Map)['title'] as String).trim();
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'title': title},
        });
      case 'session/status':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'status': 'evicted_later'},
        });
      case 'session/options':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'configOptions': [
              {
                'id': 'model',
                'name': 'Model',
                'type': 'select',
                'currentValue': 'm1',
                'options': [
                  {'value': 'm1', 'name': 'M1'},
                ],
              },
            ],
          },
        });
      case 'auth/status':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'state': 'authenticated',
            'accounts': [
              {'label': 'Claude', 'active': true, 'email': 'a@example.com'},
              {'label': ''},
            ],
          },
        });
      case 'providers/list':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'providers': [
              {
                'providerId': 'main',
                'supported': ['anthropic', 'future_api'],
                'required': true,
                'current': {
                  'apiType': 'anthropic',
                  'baseUrl': 'https://api.example.com',
                },
              },
              {
                'providerId': 'backup',
                'supported': ['openai'],
                'required': false,
                'current': null,
              },
            ],
          },
        });
      case 'session/prompt':
        send({
          'jsonrpc': '2.0',
          'id': id,
          'result':
              promptResult ?? const <String, Object?>{'stopReason': 'end_turn'},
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
            as Map?)?['steering'],
        {'supported': true},
      );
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
      expect(
        ((initializeParams['clientCapabilities'] as Map?)?['_meta']
            as Map?)?['x.ai/incrementalBashOutput'],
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

    test('keeps what the bridge last said waits in each session, with the '
        'content it gave once', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);
      var told = 0;
      client.sharedQueues.listen((_) => told++);
      Future<void> queue(String session, Object? prompts) async {
        transport.send({
          'jsonrpc': '2.0',
          'method': kAcpQueueMethod,
          'params': {'sessionId': session, 'prompts': prompts},
        });
        await Future<void>.delayed(Duration.zero);
      }

      Map<String, Object?> listed(String id, int rev, [String? text]) => {
        'id': id,
        'rev': rev,
        if (text != null)
          'prompt': [
            {'type': 'text', 'text': text},
          ],
      };
      List<String> waiting(String session) => [
        for (final prompt in client.sharedQueueFor(session)!.prompts)
          [
            '${prompt.id}@${prompt.revision}',
            if (prompt.heldElsewhere) ' held',
            '=${prompt.content?.whereType<AcpTextContent>().single.text}',
          ].join(),
      ];

      expect(client.sharedQueueFor('s'), isNull);
      await queue('s', [listed('a', 1, 'first')]);
      expect(waiting('s'), ['a@1=first']);

      // The bridge then names a prompt alone. One it never gave the content
      // of has none, and a malformed or repeated one is left out.
      await queue('s', [
        listed('b', 2, 'second'),
        listed('a', 1)..['held'] = true,
        listed('c', 3),
        listed('', 4, 'unnamed'),
        'not a prompt',
        listed('b', 9, 'again'),
        {'id': 'd', 'rev': 'one'},
      ]);
      expect(waiting('s'), ['b@2=second', 'a@1 held=first', 'c@3=null']);
      expect(told, 2);

      // Content it gave for one revision is not another's.
      await queue('s', [listed('a', 2), listed('b', 2)]);
      expect(waiting('s'), ['a@2=null', 'b@2=second']);

      // Each session has its own, and a frame that is not a queue changes
      // nothing.
      await queue('t', const <Object?>[]);
      await queue('s', 7);
      await queue('', [listed('a', 1, 'nowhere')]);
      expect(waiting('t'), isEmpty);
      expect(waiting('s'), ['a@2=null', 'b@2=second']);
      expect(told, 4);

      // No more than a queue holds, for no more sessions than a bridge
      // keeps queues for.
      await queue('s', [for (var i = 0; i < 20; i++) listed('p$i', 1, 'x')]);
      expect(waiting('s'), hasLength(16));
      for (var i = 0; i < 64; i++) {
        await queue('more-$i', const <Object?>[]);
      }
      expect(client.sharedQueueFor('t'), isNull);
      expect(client.sharedQueueFor('more-0'), isNotNull);
    });

    test('reads the answers to its changes to a queue, and how the turn of '
        'a queued prompt ended', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      addTearDown(client.close);
      final replies = <String>[];
      final done = <String>[];
      client.queueReplies.listen(
        (reply) => replies.add('${reply.ref} ${reply.ok} ${reply.reason}'),
      );
      client.queueDone.listen(
        (turn) => done.add(
          '${turn.sessionId} ${turn.id} ${turn.requestId} '
          '${turn.result?['stopReason']} ${turn.error?['code']} ${turn.busy}',
        ),
      );
      for (final (method, params) in <(String, Object?)>[
        (kAcpQueueReplyMethod, {'ref': 'r1', 'ok': true}),
        (kAcpQueueReplyMethod, {'ref': 'r2', 'ok': false, 'reason': 'held'}),
        (kAcpQueueReplyMethod, {'ref': '', 'ok': true}),
        (kAcpQueueReplyMethod, {'ref': 'r3'}),
        (kAcpQueueReplyMethod, 'r4'),
        (
          kAcpQueueDoneMethod,
          {
            'sessionId': 's',
            'id': 'a',
            'requestId': 'monkeymux-host-1',
            'result': {'stopReason': 'end_turn'},
            'busy': true,
          },
        ),
        (
          kAcpQueueDoneMethod,
          {
            'sessionId': 's',
            'id': 'b',
            'requestId': 7,
            'error': {'code': -32000, 'message': 'no'},
          },
        ),
        // Neither an answer nor an error, both, and no request.
        (kAcpQueueDoneMethod, {'sessionId': 's', 'id': 'c', 'requestId': 1}),
        (
          kAcpQueueDoneMethod,
          {
            'sessionId': 's',
            'id': 'c',
            'requestId': 1,
            'result': <String, Object?>{},
            'error': <String, Object?>{},
          },
        ),
        (
          kAcpQueueDoneMethod,
          {'sessionId': 's', 'id': 'c', 'result': <String, Object?>{}},
        ),
        (
          kAcpQueueDoneMethod,
          {'sessionId': 's', 'id': '', 'requestId': 1, 'result': {}},
        ),
      ]) {
        transport.send({'jsonrpc': '2.0', 'method': method, 'params': params});
      }
      await Future<void>.delayed(Duration.zero);
      expect(replies, ['r1 true null', 'r2 false held']);
      expect(done, [
        's a monkeymux-host-1 end_turn null true',
        's b 7 null -32000 false',
      ]);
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

    test('gates unstable session and auth methods on capabilities', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      await client.initialize();

      await expectLater(
        client.setSessionTitle('session-1', 'x'),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      await expectLater(
        client.sessionStatus('session-1'),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      await expectLater(
        client.sessionOptions(cwd: '/repo'),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      await expectLater(
        client.authStatus(),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      await expectLater(
        client.listProviders(),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      // Session setup checks capabilities synchronously, like session/load.
      expect(
        () => client.newSession(
          cwd: '/repo',
          initialConfigOptions: const {'model': 'm1'},
        ),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      expect(transport.requests.map((request) => request['method']), [
        'initialize',
      ]);
      await client.close();
    });

    test('sends unstable session, auth and provider requests', () async {
      final transport = _ServerTransport()..advertiseExtras = true;
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final initialization = await client.initialize();
      final capabilities = initialization.agentCapabilities;
      expect(capabilities.session.title, isTrue);
      expect(capabilities.session.options, isTrue);
      expect(capabilities.session.status, isTrue);
      expect(capabilities.auth.status, isTrue);
      expect(capabilities.providers, isTrue);

      expect(
        await client.setSessionTitle('session-1', '  Renamed  '),
        'Renamed',
      );
      expect(await client.sessionStatus('session-1'), AcpSessionStatus.saved);
      final options = await client.sessionOptions(
        cwd: '/repo',
        sessionId: 'session-1',
      );
      expect(options.configOptions.single.id, 'model');
      final auth = await client.authStatus();
      expect(auth.state, AcpAuthState.authenticated);
      expect(auth.accounts.single.label, 'Claude');
      expect(auth.accounts.single.active, isTrue);
      final providers = await client.listProviders();
      expect(providers.map((p) => p.providerId), ['main', 'backup']);
      expect(providers.first.current?.baseUrl, 'https://api.example.com');
      expect(providers.first.required, isTrue);
      expect(providers.last.disabled, isTrue);
      await client.setProvider(
        providerId: 'main',
        apiType: 'anthropic',
        baseUrl: 'https://gateway.example.com',
        headers: const {'Authorization': 'Bearer t'},
      );
      await client.disableProvider('backup');
      await client.newSession(
        cwd: '/repo',
        initialConfigOptions: const {'model': 'm1', 'fast': true},
      );
      await client.forkSession(
        sessionId: 'session-1',
        cwd: '/repo',
        cursorId: 'cursor-7',
      );

      Map<String, Object?> paramsOf(String method) =>
          transport.requests.lastWhere(
                (request) => request['method'] == method,
              )['params']!
              as Map<String, Object?>;
      expect(paramsOf('session/set_title'), {
        'sessionId': 'session-1',
        'title': '  Renamed  ',
      });
      expect(paramsOf('session/options'), {
        'cwd': '/repo',
        'sessionId': 'session-1',
      });
      expect(paramsOf('providers/set'), {
        'providerId': 'main',
        'apiType': 'anthropic',
        'baseUrl': 'https://gateway.example.com',
        'headers': {'Authorization': 'Bearer t'},
      });
      expect(paramsOf('providers/disable'), {'providerId': 'backup'});
      expect(paramsOf('session/new')['configOptions'], [
        {'configId': 'model', 'value': 'm1'},
        {'configId': 'fast', 'type': 'boolean', 'value': true},
      ]);
      expect(paramsOf('session/fork')['cursorId'], 'cursor-7');
      expect(paramsOf('session/fork').containsKey('configOptions'), isFalse);
      await client.close();
    });

    test('surfaces auth/status_update notifications', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final update = client.authStatusUpdates.first;
      transport
        ..send({
          'jsonrpc': '2.0',
          'method': 'auth/status_update',
          'params': {'accounts': <Object?>[]},
        })
        ..send({
          'jsonrpc': '2.0',
          'method': 'auth/status_update',
          'params': {'state': 'something_new'},
        });
      expect((await update).state, AcpAuthState.unknown);
      await client.close();
    });

    test('gates session/archive, session/unarchive, and archived list filter '
        'on sessionCapabilities.archive', () async {
      final unsupportedTransport = _ServerTransport();
      final unsupported = AcpClient(
        AcpJsonRpcConnection(transport: unsupportedTransport),
      );
      await unsupported.initialize();
      expect(
        () => unsupported.archiveSession('s1'),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      expect(
        () => unsupported.unarchiveSession('s1'),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      expect(
        () => unsupported.listSessions(archived: AcpSessionArchiveFilter.only),
        throwsA(isA<AcpUnsupportedCapabilityException>()),
      );
      await unsupported.close();

      final transport = _ServerTransport()..advertiseArchive = true;
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final init = await client.initialize();
      expect(init.agentCapabilities.session.archive, isTrue);

      await client.listSessions();
      await client.listSessions(archived: AcpSessionArchiveFilter.include);
      await client.listSessions(archived: AcpSessionArchiveFilter.only);
      await client.archiveSession('session-1');
      await client.unarchiveSession('session-1');

      final listRequests = transport.requests
          .where((r) => r['method'] == 'session/list')
          .map((r) => r['params']! as Map<String, Object?>)
          .toList();
      expect(listRequests[0].containsKey('archived'), isFalse);
      expect(listRequests[1]['archived'], 'include');
      expect(listRequests[2]['archived'], 'only');

      final archiveReq = transport.requests.singleWhere(
        (r) => r['method'] == 'session/archive',
      );
      expect(archiveReq['params'], {'sessionId': 'session-1'});
      final unarchiveReq = transport.requests.singleWhere(
        (r) => r['method'] == 'session/unarchive',
      );
      expect(unarchiveReq['params'], {'sessionId': 'session-1'});
      await client.close();
    });

    test(
      'encodes systemPrompt on new/load/resume/fork and gates override mode',
      () async {
        final appendTransport = _ServerTransport()
          ..advertiseLoad = true
          ..advertiseSystemPrompt = true;
        final appendClient = AcpClient(
          AcpJsonRpcConnection(transport: appendTransport),
        );
        await appendClient.initialize();

        expect(
          () => appendClient.newSession(
            cwd: '/repo',
            instructions: 'Replace prompt',
            systemPromptMode: AcpSystemPromptMode.override,
          ),
          throwsA(isA<AcpUnsupportedCapabilityException>()),
        );

        await appendClient.forkSession(
          sessionId: 's1',
          cwd: '/repo',
          instructions: 'Follow style guide',
        );
        // Whitespace-only instructions must not send an empty content list.
        await appendClient.forkSession(
          sessionId: 's1',
          cwd: '/repo',
          instructions: '   ',
        );
        final forkReqs = appendTransport.requests
            .where((r) => r['method'] == 'session/fork')
            .map((r) => r['params']! as Map<String, Object?>)
            .toList();
        expect(forkReqs[0]['systemPrompt'], {
          'mode': 'append',
          'content': [
            {'type': 'text', 'text': 'Follow style guide'},
          ],
        });
        expect(forkReqs[1].containsKey('systemPrompt'), isFalse);
        await appendClient.close();

        final overrideTransport = _ServerTransport()
          ..advertiseLoad = true
          ..advertiseSystemPromptOverride = true;
        final overrideClient = AcpClient(
          AcpJsonRpcConnection(transport: overrideTransport),
        );
        await overrideClient.initialize();

        await overrideClient.newSession(
          cwd: '/repo',
          instructions: 'Custom root prompt',
          systemPromptMode: AcpSystemPromptMode.override,
        );
        await overrideClient.loadSession(
          sessionId: 's1',
          cwd: '/repo',
          instructions: 'Custom root prompt',
          systemPromptMode: AcpSystemPromptMode.override,
        );
        await overrideClient.resumeSession(
          sessionId: 's1',
          cwd: '/repo',
          instructions: 'Custom root prompt',
          systemPromptMode: AcpSystemPromptMode.override,
        );
        await overrideClient.forkSession(
          sessionId: 's1',
          cwd: '/repo',
          instructions: 'Custom root prompt',
          systemPromptMode: AcpSystemPromptMode.override,
        );
        for (final method in const [
          'session/new',
          'session/load',
          'session/resume',
          'session/fork',
        ]) {
          final params =
              overrideTransport.requests.lastWhere(
                    (r) => r['method'] == method,
                  )['params']!
                  as Map<String, Object?>;
          expect(params['systemPrompt'], {
            'mode': 'override',
            'content': [
              {'type': 'text', 'text': 'Custom root prompt'},
            ],
          });
        }
        await overrideClient.close();
      },
    );

    test('parses turn usage on session/prompt result', () async {
      final transport = _ServerTransport()
        ..promptResult = {
          'stopReason': 'end_turn',
          'usage': {
            'totalTokens': 150,
            'inputTokens': 100,
            'outputTokens': 50,
            'cachedReadTokens': 20,
          },
        };
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      await client.initialize();
      final result = await client.prompt(
        sessionId: 's1',
        content: const [AcpTextContent('Hello')],
      );
      expect(result.stopReason, AcpStopReason.endTurn);
      expect(
        result.usage,
        const AcpTokenUsage(
          totalTokens: 150,
          inputTokens: 100,
          outputTokens: 50,
          cachedReadTokens: 20,
        ),
      );
      await client.close();
    });
  });
}
