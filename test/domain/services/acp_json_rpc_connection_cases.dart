import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';

import 'acp_client_cases.dart';
import 'acp_ssh_exec_transport_cases.dart';

final class _MemoryTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  final writes = <List<int>>[];
  bool closed = false;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  void add(List<int> bytes) => _incoming.add(bytes);

  @override
  Future<void> write(List<int> bytes) async {
    writes.add(List<int>.of(bytes));
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _incoming.close();
  }
}

/// Every answer waits behind a history that got further [historyAllowance]
/// ago, or not at all lately.
final class _HistoryMemoryTransport extends _MemoryTransport
    implements AcpHistoryTransport {
  @override
  Duration historyAllowance = Duration.zero;
}

final class _DecodedMemoryTransport extends _MemoryTransport
    implements AcpDecodedTransport {
  final frames = StreamController<AcpDecodedFrame>();

  @override
  Stream<List<int>> get incoming => throw StateError('Do not decode twice');

  @override
  Stream<AcpDecodedFrame> get incomingFrames => frames.stream;

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await frames.close();
  }
}

Map<String, Object?> _decodeWrite(List<int> bytes) {
  final decoded = jsonDecode(utf8.decode(bytes).trim());
  return (decoded as Map).map((key, value) => MapEntry(key as String, value));
}

List<int> _encodeMessage(Map<String, Object?> message) =>
    utf8.encode('${jsonEncode(message)}\n');

final class _GatedTransport extends _MemoryTransport {
  final writeStarted = Completer<void>();
  final finishWrite = Completer<void>();
  final closeStarted = Completer<void>();
  final finishClose = Completer<void>();

  @override
  Future<void> write(List<int> bytes) async {
    await super.write(bytes);
    if (!writeStarted.isCompleted) writeStarted.complete();
    await finishWrite.future;
  }

  @override
  Future<void> close() async {
    if (!closeStarted.isCompleted) closeStarted.complete();
    await finishClose.future;
    await super.close();
  }
}

/// Fails every write with [error], as a transport does when it closed after
/// the connection last checked, or when its channel fails mid-write.
final class _RejectingTransport extends _MemoryTransport {
  _RejectingTransport(this.error);

  final Exception error;

  @override
  Future<void> write(List<int> bytes) async => throw error;
}

/// Registers tests from acp_json_rpc_connection_test.dart.
void registerDomainServicesAcpJsonRpcConnectionTests() {
  group('acp_json_rpc_connection', () {
    group('acp_json_rpc_connection', () {
      group('reports whether a request reached the peer', () {
        test('when it is written', () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          var started = false;
          final pending = connection.request(
            'session/prompt',
            id: 1,
            noTimeout: true,
            onWriteStarted: () => started = true,
          );
          await Future<void>.delayed(Duration.zero);
          expect(started, isTrue);
          transport.add(
            _encodeMessage({'jsonrpc': '2.0', 'id': 1, 'result': 'ok'}),
          );
          expect(await pending, 'ok');
        });

        test('not when the connection is already closed', () async {
          final connection = AcpJsonRpcConnection(
            transport: _MemoryTransport(),
          );
          await connection.close();
          var started = false;
          expect(
            () => connection.request(
              'session/prompt',
              onWriteStarted: () => started = true,
            ),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          expect(started, isFalse);
        });

        test('not when the transport has already closed', () async {
          final transport = _RejectingTransport(
            const AcpTransportClosedException(),
          );
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          var started = false;
          await expectLater(
            connection.request(
              'session/prompt',
              noTimeout: true,
              onWriteStarted: () => started = true,
            ),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          expect(started, isFalse);
        });

        test('when the transport fails partway through the write', () async {
          final transport = _RejectingTransport(Exception('channel reset'));
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          var started = false;
          await expectLater(
            connection.request(
              'session/prompt',
              noTimeout: true,
              onWriteStarted: () => started = true,
            ),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          expect(started, isTrue);
        });

        test('not when the frame is too large', () async {
          final connection = AcpJsonRpcConnection(
            transport: _MemoryTransport(),
            maxFrameSize: 64,
          );
          addTearDown(connection.close);
          var started = false;
          await expectLater(
            connection.request(
              'session/prompt',
              params: {'text': 'x' * 200},
              noTimeout: true,
              onWriteStarted: () => started = true,
            ),
            throwsA(isA<AcpProtocolException>()),
          );
          expect(started, isFalse);
        });

        test(
          'not when the connection closes while it waits to be written',
          () async {
            final transport = _GatedTransport();
            final connection = AcpJsonRpcConnection(transport: transport);
            transport.finishClose.complete();
            final first = connection.notify('first');
            await transport.writeStarted.future;
            var started = false;
            final queued = connection.request(
              'session/prompt',
              noTimeout: true,
              onWriteStarted: () => started = true,
            );
            final closing = connection.close();
            await expectLater(
              queued,
              throwsA(isA<AcpConnectionClosedException>()),
            );
            transport.finishWrite.complete();
            await first.catchError((Object _) {});
            await closing;
            expect(started, isFalse);
          },
        );
      });

      for (final reuseId in [false, true]) {
        test(
          'expired queued requests are not sent, reuse ID=$reuseId',
          () async {
            final transport = _GatedTransport();
            final connection = AcpJsonRpcConnection(transport: transport);
            transport.finishClose.complete();
            addTearDown(connection.close);
            final first = connection.notify('first');
            await transport.writeStarted.future;

            await expectLater(
              connection.request('expired', id: 'same', timeout: Duration.zero),
              throwsA(isA<AcpRequestTimeoutException>()),
            );
            final replacement = reuseId
                ? connection.request('replacement', id: 'same', noTimeout: true)
                : null;
            final flushed = connection.notify('after');
            transport.finishWrite.complete();
            await Future.wait([first, flushed]);
            if (replacement != null) {
              transport.add(
                _encodeMessage({
                  'jsonrpc': '2.0',
                  'id': 'same',
                  'result': 'ok',
                }),
              );
              expect(await replacement, 'ok');
            }

            expect(
              transport.writes.map((bytes) => _decodeWrite(bytes)['method']),
              ['first', if (reuseId) 'replacement', 'after'],
            );
            expect(connection.isClosed, isFalse);
          },
        );
      }

      test('queued requests without a timeout are still sent', () async {
        final transport = _GatedTransport();
        final connection = AcpJsonRpcConnection(
          transport: transport,
          defaultRequestTimeout: Duration.zero,
        );
        transport.finishClose.complete();
        addTearDown(connection.close);
        final first = connection.notify('first');
        await transport.writeStarted.future;
        final pending = connection.request('prompt', id: 7, noTimeout: true);
        await Future<void>.delayed(Duration.zero);
        final flushed = connection.notify('after');
        transport.finishWrite.complete();
        await Future.wait([first, flushed]);
        transport.add(
          _encodeMessage({'jsonrpc': '2.0', 'id': 7, 'result': 'ok'}),
        );
        expect(await pending, 'ok');
        expect(transport.writes.map((bytes) => _decodeWrite(bytes)['method']), [
          'first',
          'prompt',
          'after',
        ]);
      });

      test('queued writes do not reach the transport after close', () async {
        final transport = _GatedTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        final first = connection.notify('first');
        await transport.writeStarted.future;
        final second = connection.notify('second');
        final rejected = expectLater(
          second,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        final closing = connection.close();
        transport.finishClose.complete();
        await closing;
        transport.finishWrite.complete();
        await first;
        await rejected;
        expect(transport.writes, hasLength(1));
      });

      test(
        'close awaits cleanup already started by a protocol failure',
        () async {
          final transport = _GatedTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          transport.add(utf8.encode('not json\n'));
          await transport.closeStarted.future;
          var finished = false;
          final closing = connection.close().then((_) => finished = true);
          await Future<void>.delayed(Duration.zero);
          final finishedBeforeCleanup = finished;
          transport.finishClose.complete();
          await closing;
          expect(finishedBeforeCleanup, isFalse);
          expect(transport.closed, isTrue);
        },
      );

      test('encoding failures settle and remove the pending request', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final cyclic = <Object?>[];
        cyclic.add(cyclic);
        await expectLater(
          Future<Object?>.sync(
            () => connection.request('invalid', id: 'reusable', params: cyclic),
          ),
          throwsA(isA<JsonCyclicError>()),
        );
        final next = connection.request('valid', id: 'reusable');
        transport.add(
          _encodeMessage({'jsonrpc': '2.0', 'id': 'reusable', 'result': 'ok'}),
        );
        expect(await next, 'ok');
      });

      for (final outcome in ['response', 'timeout', 'encoding']) {
        test('request ID can be reused after $outcome', () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          final cyclic = <Object?>[];
          cyclic.add(cyclic);
          final original = connection.request(
            'original',
            id: 7,
            params: outcome == 'encoding' ? cyclic : null,
            timeout: outcome == 'timeout' ? Duration.zero : null,
          );
          switch (outcome) {
            case 'response':
              transport.add(
                _encodeMessage({
                  'jsonrpc': '2.0',
                  'id': 7,
                  'result': 'original',
                }),
              );
              expect(await original, 'original');
            case 'timeout':
              await expectLater(
                original,
                throwsA(isA<AcpRequestTimeoutException>()),
              );
            case 'encoding':
              await expectLater(original, throwsA(isA<JsonCyclicError>()));
          }
          final replacement = connection.request('replacement', id: 7);
          final response = expectLater(replacement, completion('replacement'));
          transport.add(
            _encodeMessage({
              'jsonrpc': '2.0',
              'id': 7,
              'result': 'replacement',
            }),
          );
          await response;
          expect(connection.isClosed, isFalse);
        });
      }

      test('completed request timer does not expire a reused ID', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final original = connection.request(
          'original',
          id: 'same',
          timeout: Duration.zero,
        );
        transport.add(
          _encodeMessage({
            'jsonrpc': '2.0',
            'id': 'same',
            'result': 'original',
          }),
        );
        expect(await original, 'original');
        final replacement = connection.request(
          'replacement',
          id: 'same',
          noTimeout: true,
        );
        final response = expectLater(replacement, completion('ok'));
        await Future<void>.delayed(Duration.zero);
        transport.add(
          _encodeMessage({'jsonrpc': '2.0', 'id': 'same', 'result': 'ok'}),
        );
        await response;
      });

      test(
        'duplicate active ID rejection preserves the original request',
        () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          final original = connection.request('original', id: 'same');
          expect(
            () => connection.request('duplicate', id: 'same'),
            throwsStateError,
          );
          await Future<void>.delayed(Duration.zero);
          expect(_decodeWrite(transport.writes.single)['method'], 'original');
          transport.add(
            _encodeMessage({'jsonrpc': '2.0', 'id': 'same', 'result': 'ok'}),
          );
          expect(await original, 'ok');
        },
      );

      test(
        'old transport write failure still terminates a reused ID',
        () async {
          final transport = _GatedTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          final original = connection.request('original', id: 'same');
          await transport.writeStarted.future;
          transport.add(
            _encodeMessage({
              'jsonrpc': '2.0',
              'id': 'same',
              'result': 'original',
            }),
          );
          expect(await original, 'original');
          final replacement = connection.request('replacement', id: 'same');
          final rejected = expectLater(
            replacement,
            throwsA(isA<AcpConnectionClosedException>()),
          );
          final error = expectLater(
            connection.errors.first,
            completion(isA<AcpConnectionClosedException>()),
          );
          transport.finishClose.complete();
          transport.finishWrite.completeError(StateError('write failed'));
          await Future.wait([rejected, error]);
          await connection.close();
          expect(connection.isClosed, isTrue);
          expect(transport.closed, isTrue);
          expect(
            () => connection.request('after failure'),
            throwsA(isA<AcpConnectionClosedException>()),
          );
        },
      );

      test(
        'decoded input skips byte parsing and preserves immutable identity',
        () async {
          final transport = _DecodedMemoryTransport();
          final connection = AcpJsonRpcConnection(transport: transport);
          addTearDown(connection.close);
          final message = AcpJson.immutableObject({
            'jsonrpc': '2.0',
            'method': 'history',
            'params': {'text': 'hello'},
          });
          final received = connection.notifications.first;
          transport.frames.add(
            AcpDecodedFrame(message: message, byteLength: 80),
          );
          expect(identical((await received).raw, message), isTrue);
        },
      );

      test(
        'decoded input still validates size, version and request IDs',
        () async {
          for (final frame in [
            const AcpDecodedFrame(
              message: {'jsonrpc': '2.0', 'method': 'history'},
              byteLength: 129,
            ),
            const AcpDecodedFrame(
              message: {'jsonrpc': '2.0', 'method': 'history'},
              byteLength: -1,
            ),
            const AcpDecodedFrame(
              message: {'jsonrpc': '1.0', 'method': 'history'},
              byteLength: 64,
            ),
            const AcpDecodedFrame(
              message: {'jsonrpc': '2.0', 'method': 'permission', 'id': true},
              byteLength: 64,
            ),
          ]) {
            final transport = _DecodedMemoryTransport();
            final connection = AcpJsonRpcConnection(
              transport: transport,
              maxFrameSize: 128,
            );
            final error = connection.errors.first;
            transport.frames.add(frame);
            expect(await error, isA<AcpProtocolException>());
            expect(connection.isClosed, isTrue);
            await connection.close();
          }
        },
      );

      test('generates UUID string request IDs by default', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        final pending = connection.request('example');
        final expectation = expectLater(
          pending,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await Future<void>.delayed(Duration.zero);

        final request = _decodeWrite(transport.writes.single);
        expect(
          request['id'],
          matches(
            RegExp(
              r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
            ),
          ),
        );
        await connection.close();
        await expectation;
      });

      test('decodes split UTF-8 and NDJSON response frames', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(
          transport: transport,
          requestIdFactory: () => 'request-id',
        );
        final resultFuture = connection.request('example');
        await Future<void>.delayed(Duration.zero);

        final response = _encodeMessage({
          'jsonrpc': '2.0',
          'id': 'request-id',
          'result': {'text': 'café 🚀'},
        });
        final split = response.indexOf(0xf0) + 2;
        transport
          ..add(response.sublist(0, split))
          ..add(response.sublist(split));

        expect(await resultFuture, {'text': 'café 🚀'});
        await connection.close();
      });

      test(
        'routes mixed responses, notifications, and server requests',
        () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(
            transport: transport,
            requestIdFactory: () => 'client-request',
          );
          final notificationFuture = connection.notifications.first;
          final serverRequestFuture = connection.serverRequests.first;
          final resultFuture = connection.request('client/method');
          await Future<void>.delayed(Duration.zero);

          transport.add(
            utf8.encode(
              '${jsonEncode({
                'jsonrpc': '2.0',
                'method': 'session/update',
                'params': {'sessionId': 'session-1'},
              })}\n'
              '${jsonEncode({
                'jsonrpc': '2.0',
                'id': 7,
                'method': 'session/request_permission',
                'params': {'sessionId': 'session-1'},
              })}\n'
              '${jsonEncode({
                'jsonrpc': '2.0',
                'id': 'client-request',
                'result': {'ok': true},
              })}\n',
            ),
          );

          expect((await notificationFuture).method, 'session/update');
          final serverRequest = await serverRequestFuture;
          expect(serverRequest.id, 7);
          expect(await resultFuture, {'ok': true});

          await serverRequest.respond({'accepted': true});
          final response = _decodeWrite(transport.writes.last);
          expect(response['id'], 7);
          expect(response['result'], {'accepted': true});
          await connection.close();
        },
      );

      test('completes the request with callback error when onResult throws and keeps processing later frames', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final failing = connection.request(
          'first',
          id: 1,
          noTimeout: true,
          onResult: (_) => throw StateError('callback failed'),
        );
        final succeeding = connection.request('second', id: 2, noTimeout: true);
        final notificationFuture = connection.notifications.first;
        final failureExpectation = expectLater(
          failing,
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'callback failed',
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        // Deliver the throwing response, a notification, and the second
        // response in a single transport read chunk.
        transport.add(
          utf8.encode(
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'result': {'ok': true},
            })}\n'
            '${jsonEncode({
              'jsonrpc': '2.0',
              'method': 'session/update',
              'params': {'sessionId': 's-1'},
            })}\n'
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 2,
              'result': {'second': true},
            })}\n',
          ),
        );

        await failureExpectation;
        expect((await notificationFuture).method, 'session/update');
        expect(await succeeding, {'second': true});
        expect(connection.isClosed, isFalse);
      });

      test('invokes onError synchronously in wire order before later frames and isolates callback throws', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);
        final events = <String>[];

        final cancelled = connection.request(
          'first',
          id: 1,
          noTimeout: true,
          onError: (error) => events.add('error:${error.runtimeType}'),
        );
        final accepted = connection.request(
          'second',
          id: 2,
          noTimeout: true,
          onResult: (_) => events.add('result:2'),
        );
        final throwingErrorCallback = connection.request(
          'third',
          id: 3,
          noTimeout: true,
          onError: (_) => throw StateError('onError failed'),
        );
        final fourth = connection.request('fourth', id: 4, noTimeout: true);
        final cancelledExpectation = expectLater(
          cancelled,
          throwsA(isA<AcpRequestCancelledException>()),
        );
        final callbackErrorExpectation = expectLater(
          throwingErrorCallback,
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'onError failed',
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        transport.add(
          utf8.encode(
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 1,
              'error': {'code': -32800, 'message': 'Cancelled'},
            })}\n'
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 2,
              'result': {'ok': true},
            })}\n'
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 3,
              'error': {'code': -32603, 'message': 'Remote error'},
            })}\n'
            '${jsonEncode({
              'jsonrpc': '2.0',
              'id': 4,
              'result': {'fourth': true},
            })}\n',
          ),
        );

        await cancelledExpectation;
        await callbackErrorExpectation;
        expect(await accepted, {'ok': true});
        expect(await fourth, {'fourth': true});
        expect(events, ['error:AcpRequestCancelledException', 'result:2']);
        expect(connection.isClosed, isFalse);
      });

      test(
        'rejects an error response without an integer code as protocol data',
        () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(
            transport: transport,
            requestIdFactory: () => 'request-id',
          );
          final result = connection.request('example');
          await Future<void>.delayed(Duration.zero);

          transport.add(
            _encodeMessage({
              'jsonrpc': '2.0',
              'id': 'request-id',
              'error': {'message': 'Missing code'},
            }),
          );

          await expectLater(result, throwsA(isA<AcpProtocolException>()));
          expect(connection.isClosed, isTrue);
        },
      );

      test('times out and closes pending requests deterministically', () async {
        final transport = _MemoryTransport();
        var nextId = 0;
        final connection = AcpJsonRpcConnection(
          transport: transport,
          defaultRequestTimeout: const Duration(milliseconds: 10),
          requestIdFactory: () => 'request-${nextId++}',
        );

        await expectLater(
          connection.request('slow'),
          throwsA(isA<AcpRequestTimeoutException>()),
        );

        final pending = connection.request(
          'pending',
          timeout: const Duration(seconds: 1),
        );
        final closeExpectation = expectLater(
          pending,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await connection.close();
        await closeExpectation;
        expect(transport.closed, isTrue);
      });

      group('a request behind history that is still arriving', () {
        const timeout = Duration(seconds: 60);

        void run(
          void Function(
            FakeAsync async,
            _HistoryMemoryTransport transport,
            AcpJsonRpcConnection connection,
            List<Object?> outcomes,
            AcpRequestCancellation cancellation,
          )
          body,
        ) => fakeAsync((async) {
          final transport = _HistoryMemoryTransport()
            ..historyAllowance = const Duration(seconds: 20);
          final connection = AcpJsonRpcConnection(
            transport: transport,
            defaultRequestTimeout: timeout,
            requestIdFactory: () => 'request',
          );
          final outcomes = <Object?>[];
          final cancellation = AcpRequestCancellation();
          unawaited(
            connection
                .request('session/list', cancellation: cancellation)
                .then<void>(outcomes.add, onError: outcomes.add),
          );
          body(async, transport, connection, outcomes, cancellation);
          expect(outcomes, hasLength(1));
          expect(async.pendingTimers, isEmpty);
          unawaited(connection.close());
          async.flushMicrotasks();
          expect(outcomes, hasLength(1));
        });

        List<Object?> methods(_MemoryTransport transport) => [
          for (final write in transport.writes)
            (jsonDecode(utf8.decode(write)) as Map)['method'],
        ];

        test('is answered after its own time', () {
          run((async, transport, connection, outcomes, _) {
            async.elapse(const Duration(minutes: 5));
            expect(outcomes, isEmpty);
            transport.add(
              utf8.encode(
                '{"jsonrpc":"2.0","id":"request","result":"answer"}\n',
              ),
            );
            async.flushMicrotasks();
            expect(outcomes, ['answer']);
            expect(methods(transport), ['session/list']);
          });
        });

        test('times out once when the history stands still', () {
          run((async, transport, connection, outcomes, _) {
            async.elapse(const Duration(seconds: 90));
            transport.historyAllowance = Duration.zero;
            async.elapse(const Duration(seconds: 9));
            expect(outcomes, isEmpty);
            async.elapse(const Duration(seconds: 1));
            expect(outcomes, [isA<AcpRequestTimeoutException>()]);
            expect(methods(transport), [
              'session/list',
              acpCancelRequestMethod,
            ]);
          });
        });

        test('can be cancelled, or closed, while it waits longer', () {
          run((async, transport, connection, outcomes, cancellation) {
            async.elapse(const Duration(seconds: 70));
            cancellation.cancel();
            async.flushMicrotasks();
            expect(outcomes, [isA<AcpRequestCancelledException>()]);
            expect(methods(transport), [
              'session/list',
              acpCancelRequestMethod,
            ]);
          });
          run((async, transport, connection, outcomes, _) {
            async.elapse(const Duration(seconds: 70));
            unawaited(connection.close());
            async.flushMicrotasks();
            expect(outcomes, [isA<AcpConnectionClosedException>()]);
          });
        });

        test('that is already complete changes nothing', () {
          run((async, transport, connection, outcomes, _) {
            transport.historyAllowance = Duration.zero;
            async.elapse(timeout - const Duration(milliseconds: 1));
            expect(outcomes, isEmpty);
            async.elapse(const Duration(milliseconds: 1));
            expect(outcomes, [isA<AcpRequestTimeoutException>()]);
          });
        });
      });

      test(
        'rejects oversized frames with an explicit protocol error',
        () async {
          final transport = _MemoryTransport();
          final connection = AcpJsonRpcConnection(
            transport: transport,
            maxFrameSize: 8,
          );
          final errorFuture = connection.errors.first;

          transport.add(utf8.encode('123456789'));

          expect(await errorFuture, isA<AcpProtocolException>());
          expect(connection.isClosed, isTrue);
        },
      );

      test('rejects oversized outbound frames before writing', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(
          transport: transport,
          maxFrameSize: 128,
        );

        await expectLater(
          connection.notify('large', params: {'image': 'x' * 256}),
          throwsA(isA<AcpProtocolException>()),
        );

        expect(transport.writes, isEmpty);
        expect(connection.isClosed, isFalse);
        await connection.close();
      });

      test('outbound frame limit excludes only the NDJSON newline', () async {
        final transport = _MemoryTransport();
        final message = <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'example',
          'params': {'text': 'café 🚀'},
        };
        final bytes = _encodeMessage(message);
        final connection = AcpJsonRpcConnection(
          transport: transport,
          maxFrameSize: bytes.length - 1,
        );
        addTearDown(connection.close);

        await connection.notify('example', params: message['params']);
        await expectLater(
          connection.notify('example', params: {'text': 'café 🚀x'}),
          throwsA(isA<AcpProtocolException>()),
        );

        expect(transport.writes.single, bytes);
        expect(connection.isClosed, isFalse);
      });

      for (final delimiter in ['\n', '\r\n']) {
        test('inbound frame limit excludes ${jsonEncode(delimiter)}', () async {
          final transport = _MemoryTransport();
          final message = <String, Object?>{
            'jsonrpc': '2.0',
            'method': 'example',
            'params': {'text': 'café 🚀'},
          };
          final frame = utf8.encode(jsonEncode(message));
          final connection = AcpJsonRpcConnection(
            transport: transport,
            maxFrameSize: frame.length,
          );
          addTearDown(connection.close);
          final received = expectLater(
            connection.notifications.first,
            completion(
              isA<AcpJsonRpcNotification>().having(
                (notification) => notification.raw,
                'message',
                message,
              ),
            ),
          );
          transport.add(frame);
          // Delimiters can arrive in separate SSH packets.
          for (final byte in utf8.encode(delimiter)) {
            transport.add([byte]);
          }
          await received;
          expect(connection.isClosed, isFalse);
        });
      }

      for (final nextByte in [0x0d, 0x78]) {
        test(
          'a trailing CR only exempts one delimiter byte, next=$nextByte',
          () async {
            final transport = _MemoryTransport();
            final connection = AcpJsonRpcConnection(
              transport: transport,
              maxFrameSize: 8,
            );
            addTearDown(connection.close);
            final error = expectLater(
              connection.errors.first,
              completion(isA<AcpProtocolException>()),
            );
            transport.add(utf8.encode('12345678\r'));
            await Future<void>.delayed(Duration.zero);
            expect(connection.isClosed, isFalse);
            transport.add([nextByte]);
            await error;
            expect(connection.isClosed, isTrue);
          },
        );
      }

      test('decoded input accepts the exact frame limit', () async {
        final transport = _DecodedMemoryTransport();
        final message = AcpJson.immutableObject({
          'jsonrpc': '2.0',
          'method': 'example',
          'params': {'text': 'café 🚀'},
        });
        final byteLength = utf8.encode(jsonEncode(message)).length;
        final connection = AcpJsonRpcConnection(
          transport: transport,
          maxFrameSize: byteLength,
        );
        addTearDown(connection.close);
        final received = connection.notifications.first;
        transport.frames.add(
          AcpDecodedFrame(message: message, byteLength: byteLength),
        );
        expect((await received).raw, same(message));
        expect(connection.isClosed, isFalse);
      });

      test('default frame budget covers base64-expanded display images', () {
        expect(
          acpJsonRpcDefaultMaxFrameBytes,
          greaterThan(10 * 1024 * 1024 * 4 ~/ 3),
        );
      });

      test('redacts malformed frame content from protocol errors', () async {
        final transport = _MemoryTransport();
        final connection = AcpJsonRpcConnection(transport: transport);
        final errorFuture = connection.errors.first;
        const secrets = <String>[
          'secret-token-value',
          '/Users/private/project',
          'private prompt contents',
        ];

        transport.add(
          utf8.encode(
            '{"jsonrpc":"2.0","token":"${secrets[0]}",'
            '"path":"${secrets[1]}","prompt":"${secrets[2]}"\n',
          ),
        );

        final error = await errorFuture;
        expect(error, isA<AcpProtocolException>());
        expect(error.message, 'Invalid ACP JSON frame');
        for (final secret in secrets) {
          expect(error.message, isNot(contains(secret)));
          expect(error.toString(), isNot(contains(secret)));
        }
        expect(connection.isClosed, isTrue);
      });
    });
    registerAcpClientTests();
    registerAcpSshExecTransportTests();
  });
}
