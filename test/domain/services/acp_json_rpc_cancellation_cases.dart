import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';

final class _Transport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  final messages = <Map<String, Object?>>[];

  /// Holds back what is written.
  Future<void>? gate;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  void send(Map<String, Object?> message) =>
      _incoming.add(utf8.encode('${jsonEncode(message)}\n'));

  void sendRequest(Object id, String method, [Object? params]) =>
      send({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params});

  void sendCancel(Object? requestId) => send({
    'jsonrpc': '2.0',
    'method': acpCancelRequestMethod,
    'params': {'requestId': requestId},
  });

  List<Map<String, Object?>> responsesFor(Object id) => [
    for (final message in messages)
      if (message['id'] == id &&
          message['id'].runtimeType == id.runtimeType &&
          !message.containsKey('method'))
        message,
  ];

  List<Map<String, Object?>> notifications(String method) => [
    for (final message in messages)
      if (message['method'] == method && !message.containsKey('id')) message,
  ];

  @override
  Future<void> write(List<int> bytes) async {
    await gate;
    messages.add(
      (jsonDecode(utf8.decode(bytes).trim()) as Map).cast<String, Object?>(),
    );
  }

  @override
  Future<void> close() {
    final done = _incoming.close();
    return _incoming.hasListener ? done : Future<void>.value();
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

/// Registers tests from acp_json_rpc_cancellation_test.dart.
void registerDomainServicesAcpJsonRpcCancellationTests() {
  group('acp_json_rpc_cancellation', () {
    group(r'inbound $/cancel_request', () {
      late _Transport transport;
      late AcpJsonRpcConnection connection;
      final requests = <AcpJsonRpcServerRequest>[];

      setUp(() {
        requests.clear();
        transport = _Transport();
        connection = AcpJsonRpcConnection(transport: transport)
          ..serverRequests.listen(requests.add);
      });

      tearDown(() => connection.close());

      test('answers an open request once with -32800', () async {
        transport.sendRequest('req-1', 'terminal/wait_for_exit');
        await _settle();
        final request = requests.single;
        final cancelled = request.cancelled;
        transport.sendCancel('req-1');
        await _settle();
        await cancelled;

        expect(request.isCancelled, isTrue);
        expect(request.isAnswered, isTrue);
        expect(transport.responsesFor('req-1'), [
          {
            'jsonrpc': '2.0',
            'id': 'req-1',
            'error': {'code': -32800, 'message': 'Request cancelled'},
          },
        ]);

        // Work that finishes after cancellation never double-answers.
        await request.respond({'exitCode': 0});
        await request.respondError(-32000, 'late failure');
        expect(transport.responsesFor('req-1'), hasLength(1));
      });

      test('ignores an already answered request', () async {
        transport.sendRequest(7, 'session/request_permission');
        await _settle();
        await requests.single.respond({'outcome': 'selected'});
        transport.sendCancel(7);
        await _settle();
        expect(requests.single.isCancelled, isFalse);
        expect(transport.responsesFor(7), hasLength(1));
      });

      test('matches JSON-RPC ids by exact type', () async {
        transport
          ..sendRequest(1, 'numeric')
          ..sendRequest('1', 'string');
        await _settle();
        transport.sendCancel('1');
        await _settle();
        final numeric = requests.firstWhere((r) => r.method == 'numeric');
        final string = requests.firstWhere((r) => r.method == 'string');
        expect(string.isCancelled, isTrue);
        expect(numeric.isCancelled, isFalse);
        expect(transport.responsesFor(1), isEmpty);
        expect(transport.responsesFor('1'), hasLength(1));
      });

      test('ignores unknown, malformed, and fractional ids', () async {
        transport.sendRequest(2, 'open');
        await _settle();
        transport
          ..sendCancel('missing')
          ..sendCancel(2.5)
          ..sendCancel(null)
          ..send({'jsonrpc': '2.0', 'method': acpCancelRequestMethod});
        await _settle();
        expect(requests.single.isAnswered, isFalse);
        expect(connection.isClosed, isFalse);
      });

      test('still forwards the notification to listeners', () async {
        final notifications = <String>[];
        connection.notifications.listen((n) => notifications.add(n.method));
        transport.sendCancel('unknown');
        await _settle();
        expect(notifications, [acpCancelRequestMethod]);
      });

      test('a non-cancelled double answer is still a programming error', () {
        transport.sendRequest('x', 'm');
        return _settle().then((_) async {
          await requests.single.respond();
          expect(() => requests.single.respond(), throwsStateError);
        });
      });
    });

    group('a request from before the connection was lost', () {
      late _Transport transport;
      late AcpJsonRpcConnection connection;
      late AcpJsonRpcServerRequest before;
      final reported = <AcpJsonRpcServerRequest>[];

      setUp(() async {
        reported.clear();
        final lost = _Transport();
        final first = AcpJsonRpcConnection(transport: lost)
          ..serverRequests.listen(reported.add);
        lost.sendRequest(7, 'session/request_permission', {'sessionId': 's'});
        await _settle();
        before = reported.single;
        await first.close();
        reported.clear();
        transport = _Transport();
        connection = AcpJsonRpcConnection(transport: transport)
          ..serverRequests.listen(reported.add);
        addTearDown(connection.close);
      });

      test('stays unanswered when the answer cannot go out', () async {
        await expectLater(
          before.respond('yes'),
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await expectLater(
          before.respondError(-32000, 'no'),
          throwsA(isA<AcpConnectionClosedException>()),
        );
        expect(before.isAnswered, isFalse);
      });

      test('stays unanswered when the connection closes while the answer '
          'waits behind other output', () async {
        final gate = Completer<void>();
        transport
          ..gate = gate.future
          ..sendRequest(8, 'session/request_permission');
        await _settle();
        final request = reported.single;
        final before = connection.notify('session/cancel');
        final answer = expectLater(
          request.respond('yes'),
          throwsA(isA<AcpConnectionClosedException>()),
        );
        expect(request.isAnswered, isTrue);
        expect(() => request.respond('no'), throwsStateError);
        await _settle();
        unawaited(connection.close());
        gate.complete();
        await before;
        await answer;
        expect(transport.responsesFor(8), isEmpty);
        expect(request.isAnswered, isFalse);
        expect(request.isStranded, isTrue);
      });

      test('is answered on the next connection, once', () async {
        final request = connection.adoptInboundRequest(before)!;
        await _settle();
        expect(reported, isEmpty);
        expect(request.params, {'sessionId': 's'});
        await request.respond('yes');
        expect(transport.responsesFor(7), [
          {'jsonrpc': '2.0', 'id': 7, 'result': 'yes'},
        ]);
        expect(() => request.respond('yes'), throwsStateError);
      });

      test('can be withdrawn like any other', () async {
        final request = connection.adoptInboundRequest(before)!;
        transport.sendCancel(7);
        await _settle();
        expect(request.isCancelled, isTrue);
        await request.respond('yes');
        expect(transport.responsesFor(7).single['error'], {
          'code': -32800,
          'message': 'Request cancelled',
        });
      });

      test('is not taken over once the peer has used its id again', () async {
        transport.sendRequest(7, 'fs/write_text_file');
        await _settle();
        expect(connection.adoptInboundRequest(before), isNull);
        await reported.single.respond('written');
        expect(transport.responsesFor(7).single['result'], 'written');
      });
    });

    group('AcpClient cancellation routing', () {
      test(
        'never surfaces a queued request the agent already withdrew',
        () async {
          final transport = _Transport();
          final client = AcpClient(AcpJsonRpcConnection(transport: transport));
          addTearDown(client.close);
          final cancelledIds = <Object>[];
          client.serverRequestCancellations.listen(cancelledIds.add);
          transport
            ..sendRequest('queued', 'session/request_permission')
            ..sendRequest('kept', 'session/request_permission');
          await _settle();
          transport.sendCancel('queued');
          await _settle();

          final routed = <String>[];
          client.serverRequests.listen(
            (request) => routed.add('${request.id}'),
          );
          await _settle();
          expect(routed, ['kept']);
          expect(cancelledIds, ['queued']);
          expect(transport.responsesFor('queued').single['error'], {
            'code': -32800,
            'message': 'Request cancelled',
          });
        },
      );

      test('a request another client answered is withdrawn '
          'unanswered', () async {
        final transport = _Transport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        addTearDown(client.close);
        final cancelledIds = <Object>[];
        client.serverRequestCancellations.listen(cancelledIds.add);
        final routed = <AcpJsonRpcServerRequest>[];
        client.serverRequests.listen(routed.add);
        transport.sendRequest('shared', 'session/request_permission');
        await _settle();
        final request = routed.single;
        final cancelled = request.cancelled;
        transport.send({
          'jsonrpc': '2.0',
          'method': kAcpPeerRequestResolvedMethod,
          'params': {'requestId': 'shared'},
        });
        await _settle();
        await cancelled;

        expect(cancelledIds, ['shared']);
        expect(request.isCancelled, isTrue);
        // The agent has its answer from the other client: none goes out,
        // now or when a choice made here arrives late.
        await request.respond({'outcome': 'selected'});
        expect(transport.responsesFor('shared'), isEmpty);
      });

      test('forwards elicitation completions by id once the router '
          'listens', () async {
        final transport = _Transport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        addTearDown(client.close);
        final completed = <String>[];
        client.elicitationCompletions.listen(completed.add);
        transport
          ..send({
            'jsonrpc': '2.0',
            'method': 'elicitation/complete',
            'params': {'elicitationId': 'oauth-1'},
          })
          ..send({
            'jsonrpc': '2.0',
            'method': 'elicitation/complete',
            'params': {'elicitationId': 42},
          });
        await _settle();
        // Held with any queued requests until a capability router attaches.
        expect(completed, isEmpty);

        client.serverRequests.listen((_) {});
        await _settle();
        expect(completed, ['oauth-1']);
      });
    });

    group(r'outbound $/cancel_request', () {
      test('a timed-out request asks the agent to stop', () async {
        final transport = _Transport();
        final connection = AcpJsonRpcConnection(
          transport: transport,
          requestIdFactory: () => 'slow-1',
        );
        addTearDown(connection.close);
        await expectLater(
          connection.request('authenticate', timeout: Duration.zero),
          throwsA(isA<AcpRequestTimeoutException>()),
        );
        await _settle();
        expect(transport.notifications(acpCancelRequestMethod), [
          {
            'jsonrpc': '2.0',
            'method': acpCancelRequestMethod,
            'params': {'requestId': 'slow-1'},
          },
        ]);
      });

      test('cancelRequest fails locally and ignores a late response', () async {
        final transport = _Transport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final pending = connection.request('authenticate', id: 9);
        final failure = expectLater(
          pending,
          throwsA(
            isA<AcpRequestCancelledException>()
                .having((e) => e.cancelledLocally, 'cancelledLocally', isTrue)
                .having((e) => e.code, 'code', -32800),
          ),
        );
        await _settle();
        expect(connection.cancelRequest(9), isTrue);
        expect(connection.cancelRequest(9), isFalse);
        expect(connection.cancelRequest('9'), isFalse);
        await failure;
        await _settle();
        expect(
          transport.notifications(acpCancelRequestMethod).single['params'],
          {'requestId': 9},
        );
        transport.send({
          'jsonrpc': '2.0',
          'id': 9,
          'result': <String, Object?>{},
        });
        await _settle();
        expect(connection.isClosed, isFalse);
      });

      test('a cancellation handle cancels exactly its request', () async {
        final transport = _Transport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final cancellation = AcpRequestCancellation();
        final pending = connection.request(
          'authenticate',
          id: 'auth',
          noTimeout: true,
          cancellation: cancellation,
        );
        final other = connection.request('other', id: 'other');
        final failure = expectLater(
          pending,
          throwsA(isA<AcpRequestCancelledException>()),
        );
        await _settle();
        cancellation
          ..cancel()
          ..cancel();
        await failure;
        await _settle();
        expect(
          transport.notifications(acpCancelRequestMethod).single['params'],
          {'requestId': 'auth'},
        );
        transport.send({'jsonrpc': '2.0', 'id': 'other', 'result': 'ok'});
        expect(await other, 'ok');

        // An already cancelled handle never sends its request.
        await expectLater(
          connection.request('late', id: 'late', cancellation: cancellation),
          throwsA(isA<AcpRequestCancelledException>()),
        );
        await _settle();
        expect(transport.messages.where((m) => m['id'] == 'late'), isEmpty);
      });

      test('a request cancelled while queued is dropped unsent', () async {
        final transport = _Transport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final pending = connection.request('authenticate', id: 'queued');
        final failure = expectLater(
          pending,
          throwsA(isA<AcpRequestCancelledException>()),
        );
        // The frame's write has not started, so the agent never sees the
        // request and needs no cancel for it.
        expect(connection.cancelRequest('queued'), isTrue);
        await failure;
        await _settle();
        expect(transport.messages.where((m) => m['id'] == 'queued'), isEmpty);
        expect(transport.notifications(acpCancelRequestMethod), isEmpty);
      });

      test('a settled request unbinds its cancellation handle', () async {
        final transport = _Transport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final cancellation = AcpRequestCancellation();
        final pending = connection.request(
          'authenticate',
          id: 'done',
          cancellation: cancellation,
        );
        transport.send({'jsonrpc': '2.0', 'id': 'done', 'result': 'ok'});
        expect(await pending, 'ok');
        cancellation.cancel();
        await _settle();
        expect(transport.notifications(acpCancelRequestMethod), isEmpty);
      });

      test(
        'a remote -32800 maps to a cancellation, not a protocol error',
        () async {
          final transport = _Transport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          final pending = connection.request('session/load', id: 'load');
          transport.send({
            'jsonrpc': '2.0',
            'id': 'load',
            'error': {'code': -32800, 'message': 'Cancelled by agent'},
          });
          await expectLater(
            pending,
            throwsA(
              isA<AcpRequestCancelledException>()
                  .having(
                    (e) => e.cancelledLocally,
                    'cancelledLocally',
                    isFalse,
                  )
                  .having((e) => e.message, 'message', 'Cancelled by agent'),
            ),
          );
        },
      );
    });
  });
}
