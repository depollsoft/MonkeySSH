import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/services/acp_ssh_exec_transport.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';

class _MockSession extends Mock implements SSHSession {}

void registerAcpSshExecTransportTests() {
  group('acp_ssh_exec_transport', () {
    setUpAll(() => registerFallbackValue(Uint8List(0)));

    test('forwards stdout and writes while draining stderr errors', () async {
      final session = _MockSession();
      final stdout = StreamController<Uint8List>();
      final stderr = StreamController<Uint8List>();
      when(() => session.stdout).thenAnswer((_) => stdout.stream);
      when(() => session.stderr).thenAnswer((_) => stderr.stream);
      final writes = <Uint8List>[];
      when(() => session.write(any())).thenAnswer((call) {
        writes.add(call.positionalArguments.single as Uint8List);
      });
      final transport = AcpSshExecTransport(session);
      final received = transport.incoming.toList();
      stdout.add(Uint8List.fromList([1, 2]));
      stderr
        ..add(Uint8List.fromList([3]))
        ..addError(StateError('private provider error'));
      final input = <int>[4, 5];
      await transport.write(input);
      input[0] = 0;
      expect(writes.single, [4, 5]);
      await stdout.close();
      expect(await received, [
        [1, 2],
      ]);
      await transport.close();
      await stderr.close();
      verify(session.close).called(1);
    });

    test(
      'close marks shutdown before invoking cancellation callbacks',
      () async {
        final session = _MockSession();
        late AcpSshExecTransport transport;
        late Future<void> reentrantClose;
        late Future<void> rejectedWrite;
        final stderr = StreamController<Uint8List>(
          onCancel: () {
            reentrantClose = transport.close();
            rejectedWrite = expectLater(
              transport.write([1]),
              throwsA(isA<AcpTransportClosedException>()),
            );
          },
        );
        when(() => session.stderr).thenAnswer((_) => stderr.stream);
        transport = AcpSshExecTransport(session);
        final closing = transport.close();
        await closing;
        await rejectedWrite;
        await stderr.close();
        expect(reentrantClose, same(closing));
        verify(session.close).called(1);
        verifyNever(() => session.write(any()));
      },
    );

    for (final failCancellation in [false, true]) {
      test('close shares cleanup and closes the channel with '
          'cancellation failure=$failCancellation', () async {
        final session = _MockSession();
        final cancellationStarted = Completer<void>();
        final finishCancellation = Completer<void>();
        final stderr = StreamController<Uint8List>(
          onCancel: () {
            cancellationStarted.complete();
            return finishCancellation.future;
          },
        );
        when(() => session.stderr).thenAnswer((_) => stderr.stream);
        final transport = AcpSshExecTransport(session);
        final first = transport.close();
        await cancellationStarted.future;
        var secondFinished = false;
        final second = transport.close();
        final observed = second.then<void>(
          (_) => secondFinished = true,
          onError: (Object _, StackTrace _) => secondFinished = true,
        );
        final firstCheck = expectLater(
          first,
          failCancellation ? throwsStateError : completes,
        );
        final secondCheck = expectLater(
          second,
          failCancellation ? throwsStateError : completes,
        );
        await expectLater(
          transport.write([1]),
          throwsA(isA<AcpTransportClosedException>()),
        );
        final finishedBeforeCleanup = secondFinished;
        if (failCancellation) {
          finishCancellation.completeError(StateError('cancel failed'));
        } else {
          finishCancellation.complete();
        }
        await Future.wait([firstCheck, secondCheck, observed]);
        await stderr.close();
        expect(finishedBeforeCleanup, isFalse);
        verify(session.close).called(1);
        expect(transport.close(), same(first));
        verifyNever(() => session.write(any()));
      });
    }

    test('listRemoteAcpSessionsOverExec gates archived filter on capability', () async {
      Future<
        ({
          AcpExecSessionListResult result,
          List<Map<String, Object?>> listParams,
        })
      >
      run({
        required bool supportsArchive,
        required AcpSessionArchiveFilter? archived,
      }) async {
        final session = _MockSession();
        final stdout = StreamController<Uint8List>();
        final stderr = StreamController<Uint8List>();
        final listParams = <Map<String, Object?>>[];
        when(() => session.stdout).thenAnswer((_) => stdout.stream);
        when(() => session.stderr).thenAnswer((_) => stderr.stream);
        when(() => session.write(any())).thenAnswer((call) {
          final bytes = call.positionalArguments.single as Uint8List;
          final msg =
              jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
          final id = msg['id'];
          if (msg['method'] == 'initialize') {
            stdout.add(
              Uint8List.fromList(
                utf8.encode(
                  '${jsonEncode({
                    'jsonrpc': '2.0',
                    'id': id,
                    'result': {
                      'protocolVersion': 1,
                      'agentCapabilities': {
                        'sessionCapabilities': {'list': <String, Object?>{}, if (supportsArchive) 'archive': <String, Object?>{}},
                      },
                    },
                  })}\n',
                ),
              ),
            );
          } else if (msg['method'] == 'session/list') {
            final params = (msg['params']! as Map).cast<String, Object?>();
            listParams.add(params);
            stdout.add(
              Uint8List.fromList(
                utf8.encode(
                  '${jsonEncode({
                    'jsonrpc': '2.0',
                    'id': id,
                    'result': {
                      'sessions': [
                        {'sessionId': 's1', 'cwd': '/repo', if (supportsArchive) 'archived': true},
                      ],
                    },
                  })}\n',
                ),
              ),
            );
          }
        });
        final result = await listRemoteAcpSessionsOverExec(
          session,
          timeout: const Duration(seconds: 2),
          max: 10,
          archived: archived,
        );
        await stdout.close();
        await stderr.close();
        return (result: result, listParams: listParams);
      }

      final supported = await run(
        supportsArchive: true,
        archived: AcpSessionArchiveFilter.include,
      );
      expect(supported.result.supported, isTrue);
      expect(supported.result.sessions.single.archived, isTrue);
      expect(supported.listParams.single['archived'], 'include');

      final unsupportedInclude = await run(
        supportsArchive: false,
        archived: AcpSessionArchiveFilter.include,
      );
      expect(
        unsupportedInclude.listParams.single.containsKey('archived'),
        isFalse,
      );

      final unsupportedOnly = await run(
        supportsArchive: false,
        archived: AcpSessionArchiveFilter.only,
      );
      expect(unsupportedOnly.result.supported, isTrue);
      expect(unsupportedOnly.result.sessions, isEmpty);
      expect(unsupportedOnly.listParams, isEmpty);
    });
  });
}
